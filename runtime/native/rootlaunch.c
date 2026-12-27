/*
 * rootlaunch.c — 独立 mount namespace 原生 chroot + 降权启动器（Android arm64）
 *
 * 目的：在 Root 设备上彻底绕开 PRoot/tawcroot 用户态拦截，实现零虚拟化损耗运行容器；
 * 同时通过 unshare(CLONE_NEWNS) + MS_PRIVATE 隔离所有挂载点，保证进程退出时内核自动卸载，
 * 绝不向 Android 宿主根命名空间泄漏挂载，防止清理容器时误删宿主 /sdcard 或 /data。
 *
 * 用法：
 *   librootlaunch.so \
 *     --rootfs /data/user/0/.../rootfs \
 *     --uid 10345 --gid 10345 --groups 3003,9997,20345 \
 *     --bind /sdcard:/sdcard \
 *     --bind /data/user/0/.../host-bridge:/run/agentbox-host \
 *     --cwd /root \
 *     --env HOME=/root --env PATH=... \
 *     -- /opt/node/bin/node /opt/agent-host/bin/dsh-go-agents.js serve ...
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#define MAX_BINDS 64
#define MAX_ENVS  256
#define MAX_GRPS  64

typedef struct {
    const char *src;
    const char *dst;
} BindSpec;

static void die(const char *msg) {
    fprintf(stderr, "[rootlaunch] error: %s: %s (errno=%d)\n", msg, strerror(errno), errno);
    _exit(126);
}

static int is_valid_guest_rel(const char *guest_dst, char *rel_out, size_t rel_cap) {
    if (!guest_dst || !rel_out || rel_cap == 0) return 0;
    const char *p = guest_dst;
    while (*p == '/') p++;
    if (!*p) return 0;
    size_t pos = 0;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != '/') p++;
        size_t len = (size_t)(p - start);
        if (len == 1 && start[0] == '.') continue;
        if (len == 2 && start[0] == '.' && start[1] == '.') return 0;
        if (pos > 0) {
            if (pos + 1 >= rel_cap) return 0;
            rel_out[pos++] = '/';
        }
        if (len >= rel_cap - pos) return 0;
        memcpy(rel_out + pos, start, len);
        pos += len;
    }
    if (pos == 0) return 0;
    rel_out[pos] = '\0';
    return 1;
}

static int path_exists(const char *p) {
    struct stat st;
    return stat(p, &st) == 0;
}

static int lstat_is_dir(const char *p) {
    struct stat st;
    return lstat(p, &st) == 0 && S_ISDIR(st.st_mode);
}

static int is_dir(const char *p) {
    struct stat st;
    return stat(p, &st) == 0 && S_ISDIR(st.st_mode);
}

static int verify_no_symlink_under(const char *rootfs, const char *guest_rel, int expect_dir) {
    char rel[PATH_MAX];
    if (!is_valid_guest_rel(guest_rel, rel, sizeof(rel))) return -1;
    char cur[PATH_MAX];
    int n = snprintf(cur, sizeof(cur), "%s", rootfs);
    if (n < 0 || (size_t)n >= sizeof(cur)) return -1;
    size_t pos = (size_t)n;
    while (pos > 1 && cur[pos - 1] == '/') cur[--pos] = '\0';

    char *p = rel;
    while (*p) {
        char *slash = strchr(p, '/');
        if (slash) *slash = '\0';
        size_t len = strlen(p);
        if (pos + 1 + len >= sizeof(cur)) return -1;
        cur[pos++] = '/';
        memcpy(cur + pos, p, len);
        pos += len;
        cur[pos] = '\0';
        struct stat st;
        if (lstat(cur, &st) == 0) {
            if (S_ISLNK(st.st_mode)) {
                fprintf(stderr, "[rootlaunch] refusing symlink component: %s\n", cur);
                return -1;
            }
            if ((slash != NULL || expect_dir) && !S_ISDIR(st.st_mode)) {
                fprintf(stderr, "[rootlaunch] expected directory component: %s\n", cur);
                return -1;
            }
        }
        if (!slash) break;
        p = slash + 1;
    }
    return 0;
}

static int mkdir_p_under(const char *rootfs, const char *guest_rel, mode_t mode,
                         int should_chown, uid_t uid, gid_t gid) {
    char rel[PATH_MAX];
    if (!is_valid_guest_rel(guest_rel, rel, sizeof(rel))) return -1;
    char cur[PATH_MAX];
    int n = snprintf(cur, sizeof(cur), "%s", rootfs);
    if (n < 0 || (size_t)n >= sizeof(cur)) return -1;
    size_t pos = (size_t)n;
    while (pos > 1 && cur[pos - 1] == '/') cur[--pos] = '\0';

    char *p = rel;
    while (*p) {
        char *slash = strchr(p, '/');
        if (slash) *slash = '\0';
        size_t len = strlen(p);
        if (pos + 1 + len >= sizeof(cur)) return -1;
        cur[pos++] = '/';
        memcpy(cur + pos, p, len);
        pos += len;
        cur[pos] = '\0';

        struct stat st;
        if (lstat(cur, &st) == 0) {
            if (S_ISLNK(st.st_mode) || !S_ISDIR(st.st_mode)) {
                fprintf(stderr, "[rootlaunch] refusing unsafe path component: %s\n", cur);
                return -1;
            }
        } else if (errno == ENOENT) {
            if (mkdir(cur, mode) != 0 && errno != EEXIST) return -1;
            if (lstat(cur, &st) != 0 || S_ISLNK(st.st_mode) || !S_ISDIR(st.st_mode)) {
                fprintf(stderr, "[rootlaunch] created path is not a real dir: %s\n", cur);
                return -1;
            }
            if (should_chown) (void)lchown(cur, uid, gid);
        } else {
            return -1;
        }
        if (!slash) break;
        p = slash + 1;
    }
    return 0;
}

static int ensure_bind_target_under(const char *rootfs, const char *guest_rel, const char *src,
                                    char *target_out, size_t target_cap,
                                    int should_chown, uid_t uid, gid_t gid) {
    char rel[PATH_MAX];
    if (!is_valid_guest_rel(guest_rel, rel, sizeof(rel))) return -1;
    int n = snprintf(target_out, target_cap, "%s/%s", rootfs, rel);
    if (n < 0 || (size_t)n >= target_cap) return -1;

    if (is_dir(src)) {
        return mkdir_p_under(rootfs, rel, 0755, should_chown, uid, gid);
    }

    char parent_rel[PATH_MAX];
    snprintf(parent_rel, sizeof(parent_rel), "%s", rel);
    char *slash = strrchr(parent_rel, '/');
    if (slash) {
        *slash = '\0';
        if (mkdir_p_under(rootfs, parent_rel, 0755, should_chown, uid, gid) != 0) return -1;
    }

    struct stat st;
    if (lstat(target_out, &st) == 0) {
        if (S_ISLNK(st.st_mode) || S_ISDIR(st.st_mode)) {
            fprintf(stderr, "[rootlaunch] refusing unsafe file bind target: %s\n", target_out);
            return -1;
        }
        return 0;
    }
    int fd = open(target_out, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd >= 0) {
        if (should_chown) (void)fchown(fd, uid, gid);
        close(fd);
        return 0;
    }
    if (errno == EEXIST) {
        if (lstat(target_out, &st) == 0 && !S_ISLNK(st.st_mode) && !S_ISDIR(st.st_mode)) return 0;
    }
    return -1;
}

static void do_bind(const char *rootfs, const char *src, const char *guest_dst, int recursive, int optional,
                    int should_chown, uid_t uid, gid_t gid) {
    if (!path_exists(src)) {
        if (optional) return;
        fprintf(stderr, "[rootlaunch] bind source missing: %s\n", src);
        _exit(126);
    }
    char target[PATH_MAX];
    if (ensure_bind_target_under(rootfs, guest_dst, src, target, sizeof(target), should_chown, uid, gid) != 0 ||
        verify_no_symlink_under(rootfs, guest_dst, is_dir(src)) != 0) {
        if (optional) {
            fprintf(stderr, "[rootlaunch] optional bind rejected %s -> %s\n", src, guest_dst);
            return;
        }
        fprintf(stderr, "[rootlaunch] bind rejected %s -> %s\n", src, guest_dst);
        _exit(126);
    }

    unsigned long flags = MS_BIND | (recursive ? MS_REC : 0);
    if (mount(src, target, NULL, flags, NULL) != 0) {
        if (optional) {
            fprintf(stderr, "[rootlaunch] optional bind failed %s -> %s: %s\n", src, target, strerror(errno));
            return;
        }
        fprintf(stderr, "[rootlaunch] bind failed %s -> %s: %s\n", src, target, strerror(errno));
        _exit(126);
    }
    /* 将挂载点设为 private，避免子进程内再挂载传播到外部 */
    mount(NULL, target, NULL, MS_REC | MS_PRIVATE, NULL);
}

static int parse_groups(const char *csv, gid_t *out, int max_count) {
    int count = 0;
    if (!csv || !*csv) return 0;
    char *dup = strdup(csv);
    if (!dup) return 0;
    char *save = NULL;
    for (char *tok = strtok_r(dup, ",", &save); tok && count < max_count; tok = strtok_r(NULL, ",", &save)) {
        char *end = NULL;
        unsigned long v = strtoul(tok, &end, 10);
        if (end && *end == '\0') {
            int seen = 0;
            for (int i = 0; i < count; i++) {
                if (out[i] == (gid_t)v) { seen = 1; break; }
            }
            if (!seen) out[count++] = (gid_t)v;
        }
    }
    free(dup);
    return count;
}

int main(int argc, char **argv) {
    const char *rootfs = NULL;
    const char *cwd = "/root";
    uid_t target_uid = 0;
    gid_t target_gid = 0;
    int has_uid = 0;
    int has_gid = 0;
    gid_t groups[MAX_GRPS];
    int ngroups = 0;

    BindSpec binds[MAX_BINDS];
    int nbinds = 0;
    const char *envs[MAX_ENVS];
    int nenvs = 0;

    int cmd_idx = -1;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--") == 0) {
            cmd_idx = i + 1;
            break;
        } else if (strcmp(argv[i], "--rootfs") == 0 && i + 1 < argc) {
            rootfs = argv[++i];
        } else if (strcmp(argv[i], "--cwd") == 0 && i + 1 < argc) {
            cwd = argv[++i];
        } else if (strcmp(argv[i], "--uid") == 0 && i + 1 < argc) {
            target_uid = (uid_t)strtoul(argv[++i], NULL, 10);
            has_uid = 1;
        } else if (strcmp(argv[i], "--gid") == 0 && i + 1 < argc) {
            target_gid = (gid_t)strtoul(argv[++i], NULL, 10);
            has_gid = 1;
        } else if (strcmp(argv[i], "--groups") == 0 && i + 1 < argc) {
            ngroups = parse_groups(argv[++i], groups, MAX_GRPS);
        } else if (strcmp(argv[i], "--bind") == 0 && i + 1 < argc) {
            if (nbinds >= MAX_BINDS) die("too many --bind entries");
            char *spec = argv[++i];
            char *colon = strchr(spec, ':');
            if (colon) {
                *colon = '\0';
                binds[nbinds].src = spec;
                binds[nbinds].dst = colon + 1;
            } else {
                binds[nbinds].src = spec;
                binds[nbinds].dst = spec;
            }
            nbinds++;
        } else if (strcmp(argv[i], "--env") == 0 && i + 1 < argc) {
            if (nenvs >= MAX_ENVS) die("too many --env entries");
            envs[nenvs++] = argv[++i];
        } else {
            fprintf(stderr, "[rootlaunch] unknown argument: %s\n", argv[i]);
            return 2;
        }
    }

    if (!rootfs || !*rootfs || cmd_idx < 0 || cmd_idx >= argc) {
        fprintf(stderr, "usage: rootlaunch --rootfs DIR [--uid U --gid G --groups G1,G2] [--bind H:G ...] [--cwd DIR] [--env K=V ...] -- CMD [ARGS...]\n");
        return 2;
    }

    if (geteuid() != 0) {
        fprintf(stderr, "[rootlaunch] must run as root (euid=%u)\n", (unsigned)geteuid());
        return 126;
    }

    int should_chown = (has_uid || has_gid);
    uid_t owner_uid = has_uid ? target_uid : (uid_t)target_gid;
    gid_t owner_gid = has_gid ? target_gid : (gid_t)target_uid;

    /* 若宿主 su 包装进程被终止，容器主进程同步收到 SIGTERM 避免变成孤儿进程 */
    prctl(PR_SET_PDEATHSIG, SIGTERM, 0, 0, 0);

    /* 1. 创建进程私有 mount namespace 并隔离挂载传播 */
    if (unshare(CLONE_NEWNS) != 0) die("unshare(CLONE_NEWNS)");
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) die("mount MS_PRIVATE /");

    /* 2. 挂载容器基础内核文件系统 */
    char pbuf[PATH_MAX];
    if (mkdir_p_under(rootfs, "proc", 0755, should_chown, owner_uid, owner_gid) != 0) die("prepare /proc");
    snprintf(pbuf, sizeof(pbuf), "%s/proc", rootfs);
    if (mount("proc", pbuf, "proc", MS_NOSUID | MS_NOEXEC | MS_NODEV, NULL) != 0) {
        /* 部分内核/SELinux 策略限制二次 mount proc，回退为 bind /proc */
        do_bind(rootfs, "/proc", "/proc", 1, 0, should_chown, owner_uid, owner_gid);
    }

    do_bind(rootfs, "/sys", "/sys", 1, 1, should_chown, owner_uid, owner_gid);
    do_bind(rootfs, "/dev", "/dev", 1, 0, should_chown, owner_uid, owner_gid);

    /* /dev is a recursive bind mount of host /dev; do not mkdir/chmod/overwrite /dev/pts. */
    snprintf(pbuf, sizeof(pbuf), "%s/dev/shm", rootfs);
    if (lstat_is_dir(pbuf)) {
        if (mount("tmpfs", pbuf, "tmpfs", MS_NOSUID | MS_NODEV, "mode=1777,size=64m") != 0) {
            /* Fall back to container-private shm directory without mutating host /dev. */
            char shm_src[PATH_MAX];
            snprintf(shm_src, sizeof(shm_src), "%s/var/lib/dsh-app/shm", rootfs);
            if (verify_no_symlink_under(rootfs, "var/lib/dsh-app/shm", 1) == 0 && lstat_is_dir(shm_src)) {
                if (mount(shm_src, pbuf, NULL, MS_BIND, NULL) == 0) {
                    mount(NULL, pbuf, NULL, MS_REC | MS_PRIVATE, NULL);
                }
            }
        }
    }

    /* 确保 /tmp 存在且非软链；chmod 01777 延迟到 chroot(".") 之后执行 */
    if (mkdir_p_under(rootfs, "tmp", 0755, should_chown, owner_uid, owner_gid) != 0) die("prepare /tmp");

    /* 3. 绑定用户与业务目录（/sdcard、/run/agentbox-host 等） */
    for (int i = 0; i < nbinds; i++) {
        do_bind(rootfs, binds[i].src, binds[i].dst, 1, 1, should_chown, owner_uid, owner_gid);
    }

    /* 4. 切换根目录 */
    if (chdir(rootfs) != 0) die("chdir(rootfs)");
    if (chroot(".") != 0) die("chroot(.)");

    struct stat tmp_st;
    if (lstat("/tmp", &tmp_st) == 0 && S_ISDIR(tmp_st.st_mode)) {
        int tfd = open("/tmp", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (tfd >= 0) {
            (void)fchmod(tfd, 01777);
            close(tfd);
        }
    }

    if (chdir(cwd) != 0) {
        if (chdir("/") != 0) die("chdir(/)");
    }

    /* 5. 降权至 App UID（并保留 Android 联网组 3003 等附加组） */
    if (has_uid || has_gid) {
        gid_t gid = has_gid ? target_gid : (gid_t)target_uid;
        /* Android 内核 PARANOID_NETWORK 需要 3003(AID_INET) 才能创建网络 socket */
        int has_inet = 0;
        for (int i = 0; i < ngroups; i++) {
            if (groups[i] == 3003) { has_inet = 1; break; }
        }
        if (!has_inet && ngroups < MAX_GRPS) groups[ngroups++] = 3003;
        if (ngroups > 0) {
            if (setgroups((size_t)ngroups, groups) != 0) die("setgroups");
        }
        if (setresgid(gid, gid, gid) != 0) die("setresgid");
        if (has_uid) {
            if (setresuid(target_uid, target_uid, target_uid) != 0) die("setresuid");
            /* 降权后恢复 PR_SET_DUMPABLE，确保 App UID 可正常读取 /proc/<pid>/environ 并可靠回收子进程 */
            prctl(PR_SET_DUMPABLE, 1, 0, 0, 0);
        }
    }

    /* 6. 构造干净环境并执行容器内入口进程 */
    char *child_env[MAX_ENVS + 1];
    for (int i = 0; i < nenvs; i++) child_env[i] = (char *)envs[i];
    child_env[nenvs] = NULL;

    execve(argv[cmd_idx], &argv[cmd_idx], child_env);
    fprintf(stderr, "[rootlaunch] execve(%s) failed: %s\n", argv[cmd_idx], strerror(errno));
    return 127;
}
