/*
 * hostbridge.c — Android 宿主命令透明直通守护 + 静态客户端垫片（双模式单文件）
 *
 * 架构：
 *  1) 宿主侧（以 su 在 Android 原生命名空间常驻）：
 *     libhostbridge.so server --socket <PATH> --allow-uid <APP_UID> --exec-uid <0|2000>
 *     - 监听 Unix Domain Socket，严格通过 SO_PEERCRED 校验调用方 UID（仅允许 App UID 或 Root）；
 *     - 完整保留 Android 宿主环境变量（BOOTCLASSPATH / SYSTEMSERVERCLASSPATH / ANDROID_ROOT / PATH 等）；
 *     - 流式转发 stdin / stdout / stderr / signal / exitCode。
 *
 *  2) 容器侧（编译为静态 arm64 ELF，放在 /usr/local/bin/host-exec，并将 am/pm/cmd/dumpsys/
 *     settings/input/svc/getprop/setprop/logcat/screencap/wm/content/monkey/su/host-sh 软链指向它）：
 *     - 通过 argv[0] 自动识别被调用的命令名；
 *     - 通过环境变量 AGENTBOX_HOST_SOCKET（默认 /run/agentbox-host/bridge.sock）连接宿主守护进程；
 *     - 支持 SIGINT/SIGTERM 透传、管道流式读写与原样退出码返回。
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define DEFAULT_SOCK "/run/agentbox-host/bridge.sock"

/* 帧类型 */
enum {
    FRAME_REQ    = 1, /* payload: [u32 cwd_len][cwd][u32 argc]([u32 len][arg])* */
    FRAME_STDIN  = 2,
    FRAME_EOF    = 3,
    FRAME_STDOUT = 4,
    FRAME_STDERR = 5,
    FRAME_EXIT     = 6, /* payload: int32 network byte order */
    FRAME_SIGNAL   = 7, /* payload: int32 network byte order */
    FRAME_SHUTDOWN = 8  /* 控制帧：要求宿主桥优雅退出，避免 App 降权进程杀不掉 root 守护 */
};

static volatile sig_atomic_t g_client_sig = 0;

static void on_client_signal(int sig) {
    g_client_sig = sig;
}

static int write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static int read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static int send_frame(int fd, uint8_t type, const void *data, uint32_t len) {
    uint8_t hdr[5];
    hdr[0] = type;
    uint32_t netlen = htonl(len);
    memcpy(hdr + 1, &netlen, 4);
    if (write_all(fd, hdr, 5) < 0) return -1;
    if (len > 0 && write_all(fd, data, len) < 0) return -1;
    return 0;
}

static int recv_frame(int fd, uint8_t *type, uint8_t **data_out, uint32_t *len_out) {
    uint8_t hdr[5];
    if (read_all(fd, hdr, 5) < 0) return -1;
    *type = hdr[0];
    uint32_t netlen = 0;
    memcpy(&netlen, hdr + 1, 4);
    uint32_t len = ntohl(netlen);
    if (len > 4 * 1024 * 1024) return -1;
    uint8_t *buf = NULL;
    if (len > 0) {
        buf = (uint8_t *)malloc(len + 1);
        if (!buf) return -1;
        if (read_all(fd, buf, len) < 0) {
            free(buf);
            return -1;
        }
        buf[len] = 0;
    }
    *data_out = buf;
    *len_out = len;
    return 0;
}

static const char *base_name(const char *path) {
    const char *s = strrchr(path, '/');
    return s ? s + 1 : path;
}

/* ==================== CLIENT MODE ==================== */

static int run_client(int argc, char **argv) {
    const char *sock_path = getenv("AGENTBOX_HOST_SOCKET");
    if (!sock_path || !*sock_path) sock_path = DEFAULT_SOCK;

    const char *invoked = base_name(argv[0]);
    int arg_start = 1;
    const char *cmd_name = invoked;
    if (strcmp(invoked, "host-exec") == 0 || strcmp(invoked, "libhostbridge.so") == 0) {
        if (argc < 2) {
            fprintf(stderr, "usage: host-exec <android-cmd> [args...]\n");
            return 2;
        }
        cmd_name = argv[1];
        arg_start = 2;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        fprintf(stderr, "[host-exec] socket failed: %s\n", strerror(errno));
        return 126;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(sock_path) >= sizeof(addr.sun_path)) {
        close(fd);
        fprintf(stderr, "[host-exec] socket path too long\n");
        return 126;
    }
    strcpy(addr.sun_path, sock_path);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        fprintf(stderr, "[host-exec] 无法连接 Android 宿主直通服务（%s）：请确认已开启 Root 模式与宿主命令直通开关 (%s)\n",
                sock_path, strerror(errno));
        close(fd);
        return 126;
    }

    /* 打包请求帧：cwd + [cmd_name, argv[arg_start..argc-1]] */
    char cwd[PATH_MAX];
    if (!getcwd(cwd, sizeof(cwd))) strcpy(cwd, "/");
    uint32_t cwd_len = (uint32_t)strlen(cwd);
    uint32_t total_args = (uint32_t)(1 + (argc - arg_start));

    size_t payload_sz = 4 + cwd_len + 4 + 4 + strlen(cmd_name);
    for (int i = arg_start; i < argc; i++) payload_sz += 4 + strlen(argv[i]);
    uint8_t *payload = (uint8_t *)malloc(payload_sz);
    if (!payload) { close(fd); return 126; }

    size_t off = 0;
    uint32_t nl = htonl(cwd_len);
    memcpy(payload + off, &nl, 4); off += 4;
    memcpy(payload + off, cwd, cwd_len); off += cwd_len;
    nl = htonl(total_args);
    memcpy(payload + off, &nl, 4); off += 4;

    uint32_t cl = (uint32_t)strlen(cmd_name);
    nl = htonl(cl);
    memcpy(payload + off, &nl, 4); off += 4;
    memcpy(payload + off, cmd_name, cl); off += cl;

    for (int i = arg_start; i < argc; i++) {
        uint32_t al = (uint32_t)strlen(argv[i]);
        nl = htonl(al);
        memcpy(payload + off, &nl, 4); off += 4;
        memcpy(payload + off, argv[i], al); off += al;
    }

    if (send_frame(fd, FRAME_REQ, payload, (uint32_t)payload_sz) < 0) {
        free(payload);
        close(fd);
        return 126;
    }
    free(payload);

    signal(SIGINT, on_client_signal);
    signal(SIGTERM, on_client_signal);
    signal(SIGPIPE, SIG_IGN);

    int stdin_open = 1;
    int exit_code = 1;
    uint8_t io_buf[16384];

    for (;;) {
        if (g_client_sig != 0) {
            int32_t ns = htonl((int32_t)g_client_sig);
            g_client_sig = 0;
            send_frame(fd, FRAME_SIGNAL, &ns, 4);
        }

        struct pollfd pfds[2];
        int nfds = 1;
        pfds[0].fd = fd;
        pfds[0].events = POLLIN;
        if (stdin_open) {
            pfds[1].fd = STDIN_FILENO;
            pfds[1].events = POLLIN;
            nfds = 2;
        }

        int pr = poll(pfds, (nfds_t)nfds, 200);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

        if (stdin_open && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(STDIN_FILENO, io_buf, sizeof(io_buf));
            if (n > 0) {
                if (send_frame(fd, FRAME_STDIN, io_buf, (uint32_t)n) < 0) break;
            } else {
                stdin_open = 0;
                send_frame(fd, FRAME_EOF, NULL, 0);
            }
        }

        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            uint8_t type = 0;
            uint8_t *data = NULL;
            uint32_t len = 0;
            if (recv_frame(fd, &type, &data, &len) < 0) break;
            if (type == FRAME_STDOUT && len > 0) {
                write_all(STDOUT_FILENO, data, len);
            } else if (type == FRAME_STDERR && len > 0) {
                write_all(STDERR_FILENO, data, len);
            } else if (type == FRAME_EXIT && len == 4) {
                int32_t net_code = 0;
                memcpy(&net_code, data, 4);
                exit_code = (int)ntohl((uint32_t)net_code);
                free(data);
                break;
            }
            free(data);
        }
    }

    close(fd);
    return exit_code;
}

/* ==================== SERVER MODE ==================== */

static const char *g_rootfs = NULL;
static const char *g_rootlaunch = NULL;
static const char *g_audit_file = NULL;
static const char *g_guard_file = NULL;
static uid_t g_allow_uid = (uid_t)-1;

#define CMD_GUARD_BUF_SIZE 16384

static void build_cmd_summary(uint32_t argc, char **argv, char *out, size_t cap) {
    if (cap == 0) return;
    size_t pos = 0;
    for (uint32_t i = 0; i < argc && pos + 2 < cap; i++) {
        if (i > 0) out[pos++] = ' ';
        const char *a = argv[i] ? argv[i] : "";
        while (*a && pos + 1 < cap) {
            out[pos++] = (*a == '\n' || *a == '\r') ? ' ' : *a;
            a++;
        }
    }
    out[pos] = '\0';
}

static void build_cmd_full(uint32_t argc, char **argv, char *out, size_t cap, int *truncated_out) {
    if (truncated_out) *truncated_out = 0;
    if (cap == 0) {
        if (truncated_out) *truncated_out = 1;
        return;
    }
    size_t pos = 0;
    for (uint32_t i = 0; i < argc; i++) {
        if (i > 0) {
            if (pos + 1 >= cap) {
                if (truncated_out) *truncated_out = 1;
                break;
            }
            out[pos++] = ' ';
        }
        const char *a = argv[i] ? argv[i] : "";
        while (*a) {
            if (pos + 1 >= cap) {
                if (truncated_out) *truncated_out = 1;
                out[pos] = '\0';
                return;
            }
            out[pos++] = (*a == '\n' || *a == '\r') ? ' ' : *a;
            a++;
        }
    }
    out[pos] = '\0';
}

static void normalize_lower(const char *src, char *dst, size_t cap) {
    if (cap == 0) return;
    size_t pos = 0;
    int prev_space = 1;
    while (*src && pos + 1 < cap) {
        unsigned char c = (unsigned char)*src++;
        if (isspace(c)) {
            if (!prev_space) {
                dst[pos++] = ' ';
                prev_space = 1;
            }
        } else {
            dst[pos++] = (char)tolower(c);
            prev_space = 0;
        }
    }
    if (pos > 0 && dst[pos - 1] == ' ') pos--;
    dst[pos] = '\0';
}

static void collapse_dequoted_lower(const char *src, char *dst, size_t cap) {
    if (cap == 0) return;
    size_t pos = 0;
    int prev_space = 1;
    while (*src && pos + 1 < cap) {
        unsigned char c = (unsigned char)*src++;
        if (c == '"' || c == '\'' || c == '\\') continue;
        if (isspace(c)) {
            if (!prev_space) {
                dst[pos++] = ' ';
                prev_space = 1;
            }
            continue;
        }
        c = (unsigned char)tolower(c);
        if (c == '/' && pos > 0 && dst[pos - 1] == '/') continue;
        /* Collapse "/./" sequences in place. */
        if (c == '/' && pos >= 2 && dst[pos - 1] == '.' && dst[pos - 2] == '/') {
            pos -= 1;
            prev_space = 0;
            continue;
        }
        dst[pos++] = (char)c;
        prev_space = 0;
    }
    if (pos > 0 && dst[pos - 1] == ' ') pos--;
    dst[pos] = '\0';
}

static void normalize_posix_path(const char *in, char *out, size_t cap) {
    if (cap == 0) return;
    char tmp[1024];
    size_t tn = 0;
    while (*in && tn + 1 < sizeof(tmp)) {
        char c = *in++;
        if (c == '"' || c == '\'' || c == '\\' || c == ';' || c == ')') continue;
        tmp[tn++] = c;
    }
    tmp[tn] = '\0';

    if (tmp[0] != '/') {
        while (tn > 1 && tmp[tn - 1] == '/') tmp[--tn] = '\0';
        snprintf(out, cap, "%s", tmp);
        return;
    }

    const char *segs[64];
    size_t seg_lens[64];
    int depth = 0;
    const char *p = tmp;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != '/') p++;
        size_t slen = (size_t)(p - start);
        if (slen == 1 && start[0] == '.') continue;
        if (slen == 2 && start[0] == '.' && start[1] == '.') {
            if (depth > 0) depth--;
            continue;
        }
        if (depth < 64) {
            segs[depth] = start;
            seg_lens[depth] = slen;
            depth++;
        }
    }

    if (depth == 0) {
        snprintf(out, cap, "/");
        return;
    }
    size_t pos = 0;
    for (int i = 0; i < depth && pos + 1 < cap; i++) {
        out[pos++] = '/';
        size_t copy_len = seg_lens[i];
        if (copy_len >= cap - pos) copy_len = cap - pos - 1;
        memcpy(out + pos, segs[i], copy_len);
        pos += copy_len;
    }
    out[pos] = '\0';
}

static int is_shell_sep_char(char c) {
    return c == ';' || c == '&' || c == '|' || c == '(' || c == ')' || c == '`';
}

static int next_cmd_tok(const char **pp, char *tok, size_t cap, int *is_sep) {
    const char *p = *pp;
    *is_sep = 0;
    while (*p == ' ') p++;
    if (!*p) {
        *pp = p;
        return 0;
    }
    if (is_shell_sep_char(*p)) {
        *is_sep = 1;
        tok[0] = *p;
        tok[1] = '\0';
        *pp = p + 1;
        return 1;
    }
    /* Split attached -c"..." / -c'...' so inner commands are inspected as command tokens. */
    if (p[0] == '-' && p[1] == 'c' && (p[2] == '"' || p[2] == '\'')) {
        snprintf(tok, cap, "-c");
        *pp = p + 2;
        return 1;
    }
    size_t n = 0;
    while (*p && *p != ' ' && !is_shell_sep_char(*p)) {
        char c = *p++;
        if (c == '"' || c == '\'' || c == '\\') continue;
        if (n + 1 < cap) tok[n++] = c;
    }
    tok[n] = '\0';
    *pp = p;
    return 1;
}

static int is_dangerous_rm_target(const char *tok) {
    char clean[1024];
    normalize_posix_path(tok, clean, sizeof(clean));
    static const char *const bad[] = {
        "/", "/*",
        "/data", "/data/*", "/data/adb", "/data/adb/*", "/data/data", "/data/data/*", "/data/user", "/data/user/*",
        "/system", "/system/*", "/vendor", "/vendor/*", "/product", "/product/*", "/apex", "/apex/*",
        "/sdcard", "/sdcard/*", "/storage", "/storage/*",
        "/storage/emulated", "/storage/emulated/0", "/storage/emulated/0/*",
        "/dev", "/proc", "/sys", "/etc", "/boot",
        NULL
    };
    for (int i = 0; bad[i] != NULL; i++) {
        if (strcmp(clean, bad[i]) == 0) return 1;
    }
    return 0;
}

static int is_dangerous_dd_of(const char *tok) {
    if (strncmp(tok, "of=", 3) != 0) return 0;
    char clean[1024];
    normalize_posix_path(tok + 3, clean, sizeof(clean));
    return strncmp(clean, "/dev/block", 10) == 0 ||
           strncmp(clean, "/dev/mmcblk", 11) == 0 ||
           strncmp(clean, "/dev/sd", 7) == 0 ||
           strncmp(clean, "/dev/nvme", 9) == 0;
}

static int is_uninspected_shell_invocation(uint32_t argc, char **argv) {
    if (argc == 0 || !argv[0]) return 0;
    const char *cmd = base_name(argv[0]);
    if (strcmp(cmd, "su") == 0) {
        for (uint32_t i = 1; i < argc; i++) {
            const char *a = argv[i];
            if (!a) continue;
            if (strcmp(a, "-c") == 0) {
                return (i + 1 < argc && argv[i + 1] && argv[i + 1][0] != '\0') ? 0 : 1;
            }
            if (strncmp(a, "-c", 2) == 0 && a[2] != '\0') {
                return 0;
            }
        }
        return 1;
    }
    if (strcmp(cmd, "host-sh") == 0) {
        for (uint32_t i = 1; i < argc; i++) {
            const char *a = argv[i];
            if (!a || a[0] == '\0') continue;
            if (strcmp(a, "-s") == 0) return 1;
            if (strcmp(a, "-c") == 0) {
                return (i + 1 < argc && argv[i + 1] && argv[i + 1][0] != '\0') ? 0 : 1;
            }
            if (strncmp(a, "-c", 2) == 0 && a[2] != '\0') {
                return 0;
            }
            if (strcmp(a, "--") == 0) {
                if (i + 1 >= argc || !argv[i + 1] || strcmp(argv[i + 1], "-") == 0) return 1;
                const char *sb = base_name(argv[i + 1]);
                if (strcmp(sb, "sh") == 0 || strcmp(sb, "bash") == 0 || strcmp(sb, "ash") == 0) return 1;
                return 0;
            }
            if (a[0] == '-') continue;
            const char *sb = base_name(a);
            if (strcmp(sb, "sh") == 0 || strcmp(sb, "bash") == 0 || strcmp(sb, "ash") == 0) return 1;
            return 0;
        }
        return 1;
    }
    return 0;
}

static void load_guard_config(int *enabled_out, char custom_rules[32][128], int *custom_count_out) {
    int enabled = 1;
    int custom_count = 0;
    if (g_guard_file && *g_guard_file) {
        int fd = open(g_guard_file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        FILE *fp = (fd >= 0) ? fdopen(fd, "r") : NULL;
        if (fd >= 0 && !fp) close(fd);
        if (fp) {
            char line[256];
            while (fgets(line, sizeof(line), fp)) {
                size_t l = strlen(line);
                while (l > 0 && (line[l - 1] == '\n' || line[l - 1] == '\r')) line[--l] = '\0';
                if (strcmp(line, "enabled=0") == 0) {
                    enabled = 0;
                } else if (strcmp(line, "enabled=1") == 0) {
                    enabled = 1;
                } else if (strncmp(line, "deny=", 5) == 0 && line[5] != '\0' && custom_count < 32) {
                    normalize_lower(line + 5, custom_rules[custom_count], sizeof(custom_rules[custom_count]));
                    if (custom_rules[custom_count][0] != '\0') custom_count++;
                }
            }
            fclose(fp);
        }
    }
    *enabled_out = enabled;
    *custom_count_out = custom_count;
}

static int matches_protected_file(const char *norm, const char *deq, const char *path) {
    if (!path || !*path) return 0;
    char pnorm[PATH_MAX];
    char pdeq[PATH_MAX];
    normalize_lower(path, pnorm, sizeof(pnorm));
    collapse_dequoted_lower(path, pdeq, sizeof(pdeq));
    return (pnorm[0] && strstr(norm, pnorm) != NULL) ||
           (pdeq[0] && strstr(deq, pdeq) != NULL);
}

static int check_command_guard_tokens(const char *norm, char *rule_out, size_t rule_cap) {
    const char *p = norm;
    char tok[1024];
    int is_sep = 0;
    int in_rm = 0, rm_after_ddash = 0, rm_recursive = 0, rm_bad = 0;
    int in_dd = 0;
    int pm_stage = 0;  /* 1 after pm */
    int cmd_stage = 0; /* 1 after cmd, 2 after cmd package */

    while (next_cmd_tok(&p, tok, sizeof(tok), &is_sep)) {
        if (is_sep) {
            if (in_rm && rm_recursive && rm_bad) {
                snprintf(rule_out, rule_cap, "rm-critical-path");
                return 1;
            }
            in_rm = rm_after_ddash = rm_recursive = rm_bad = 0;
            in_dd = 0;
            pm_stage = 0;
            cmd_stage = 0;
            continue;
        }
        if (tok[0] == '\0') continue;
        const char *bn = base_name(tok);

        if (pm_stage == 1 && (strcmp(tok, "uninstall") == 0 || strcmp(tok, "clear") == 0)) {
            snprintf(rule_out, rule_cap, "pm-destructive");
            return 1;
        }
        if (cmd_stage == 2 && strcmp(tok, "uninstall") == 0) {
            snprintf(rule_out, rule_cap, "pm-destructive");
            return 1;
        }
        pm_stage = (strcmp(bn, "pm") == 0) ? 1 : 0;
        if (cmd_stage == 1 && strcmp(tok, "package") == 0) {
            cmd_stage = 2;
        } else {
            cmd_stage = (strcmp(bn, "cmd") == 0) ? 1 : 0;
        }

        if (in_rm) {
            if (!rm_after_ddash && strcmp(tok, "--") == 0) {
                rm_after_ddash = 1;
            } else if (!rm_after_ddash && tok[0] == '-' && tok[1] != '\0') {
                if (strcmp(tok, "--recursive") == 0 ||
                    (tok[1] != '-' && (strchr(tok + 1, 'r') != NULL || strchr(tok + 1, 'R') != NULL))) {
                    rm_recursive = 1;
                }
            } else if (is_dangerous_rm_target(tok)) {
                rm_bad = 1;
            }
            if (rm_recursive && rm_bad) {
                snprintf(rule_out, rule_cap, "rm-critical-path");
                return 1;
            }
        }
        if (strcmp(bn, "rm") == 0 && !in_rm) {
            in_rm = 1;
            rm_after_ddash = rm_recursive = rm_bad = 0;
        }

        if (in_dd && is_dangerous_dd_of(tok)) {
            snprintf(rule_out, rule_cap, "dd-raw-block");
            return 1;
        }
        if (strcmp(bn, "dd") == 0 && !in_dd) {
            in_dd = 1;
        }
    }
    if (in_rm && rm_recursive && rm_bad) {
        snprintf(rule_out, rule_cap, "rm-critical-path");
        return 1;
    }
    return 0;
}

static int check_command_guard_with_config(const char *raw_cmd, int truncated,
                                           int enabled, char custom_rules[32][128], int custom_count,
                                           char *rule_out, size_t rule_cap) {
    if (!enabled) return 0;
    if (truncated) {
        snprintf(rule_out, rule_cap, "command-too-long");
        return 1;
    }

    char *norm = (char *)malloc(CMD_GUARD_BUF_SIZE);
    char *deq = (char *)malloc(CMD_GUARD_BUF_SIZE);
    if (!norm || !deq) {
        free(norm);
        free(deq);
        snprintf(rule_out, rule_cap, "guard-oom");
        return 1;
    }
    normalize_lower(raw_cmd, norm, CMD_GUARD_BUF_SIZE);
    collapse_dequoted_lower(raw_cmd, deq, CMD_GUARD_BUF_SIZE);

    int blocked = 0;
    if (strstr(norm, "host-guard.conf") != NULL || strstr(deq, "host-guard.conf") != NULL ||
        strstr(norm, "host-audit.jsonl") != NULL || strstr(deq, "host-audit.jsonl") != NULL ||
        matches_protected_file(norm, deq, g_guard_file) ||
        matches_protected_file(norm, deq, g_audit_file)) {
        snprintf(rule_out, rule_cap, "guard-tamper");
        blocked = 1;
    } else if (check_command_guard_tokens(norm, rule_out, rule_cap)) {
        blocked = 1;
    } else if (strstr(deq, "mkfs") != NULL || strstr(deq, "mke2fs") != NULL ||
               strstr(deq, "wipefs") != NULL || strstr(deq, "blkdiscard") != NULL) {
        snprintf(rule_out, rule_cap, "filesystem-format");
        blocked = 1;
    } else if (strstr(deq, "reboot bootloader") != NULL || strstr(deq, "reboot recovery") != NULL ||
               strstr(deq, "reboot edl") != NULL || strstr(deq, "reboot fastboot") != NULL ||
               strstr(deq, "--wipe_data") != NULL) {
        snprintf(rule_out, rule_cap, "dangerous-reboot");
        blocked = 1;
    } else {
        for (int i = 0; i < custom_count; i++) {
            if (strstr(norm, custom_rules[i]) != NULL || strstr(deq, custom_rules[i]) != NULL) {
                snprintf(rule_out, rule_cap, "custom:%s", custom_rules[i]);
                blocked = 1;
                break;
            }
        }
    }

    free(norm);
    free(deq);
    return blocked;
}

static int check_command_guard_argv(uint32_t argc, char **argv, char *rule_out, size_t rule_cap) {
    int enabled = 1;
    char custom_rules[32][128];
    int custom_count = 0;
    load_guard_config(&enabled, custom_rules, &custom_count);
    if (!enabled) return 0;

    if (is_uninspected_shell_invocation(argc, argv)) {
        snprintf(rule_out, rule_cap, "uninspected-shell-stdin");
        return 1;
    }

    char *full = (char *)malloc(CMD_GUARD_BUF_SIZE);
    if (!full) {
        snprintf(rule_out, rule_cap, "guard-oom");
        return 1;
    }
    int truncated = 0;
    build_cmd_full(argc, argv, full, CMD_GUARD_BUF_SIZE, &truncated);
    int blocked = check_command_guard_with_config(full, truncated, enabled, custom_rules, custom_count, rule_out, rule_cap);
    free(full);
    return blocked;
}

static void json_escape_append(char *dst, size_t cap, size_t *pos, const char *src) {
    if (cap == 0 || *pos >= cap) return;
    if (!src) src = "";
    while (*src && *pos + 8 < cap) {
        unsigned char c = (unsigned char)*src++;
        if (c == '"' || c == '\\') {
            dst[(*pos)++] = '\\';
            dst[(*pos)++] = (char)c;
        } else if (c == '\n') {
            dst[(*pos)++] = '\\'; dst[(*pos)++] = 'n';
        } else if (c == '\r') {
            dst[(*pos)++] = '\\'; dst[(*pos)++] = 'r';
        } else if (c == '\t') {
            dst[(*pos)++] = '\\'; dst[(*pos)++] = 't';
        } else if (c < 0x20) {
            size_t rem = cap - *pos;
            int n = snprintf(dst + *pos, rem, "\\u%04x", (unsigned)c);
            if (n > 0) *pos += ((size_t)n < rem ? (size_t)n : rem - 1);
        } else {
            dst[(*pos)++] = (char)c;
        }
    }
    dst[*pos] = '\0';
}

static size_t format_audit_line(char *line, size_t line_cap, long long ts_ms,
                                uid_t peer_uid, uid_t exec_uid, const char *cwd,
                                const char *cmd, int exit_code, int blocked, const char *rule) {
    if (line_cap <= 4) return 0;
    const size_t body_cap = line_cap - 4; /* reserve "\"}\n\0" */
    size_t pos = 0;
    int n = snprintf(
        line, body_cap,
        "{\"ts\":%lld,\"uid\":%u,\"execUid\":%u,\"exitCode\":%d,\"blocked\":%s,\"rule\":\"",
        ts_ms, (unsigned)peer_uid, (unsigned)exec_uid, exit_code, blocked ? "true" : "false"
    );
    if (n > 0) pos += ((size_t)n < body_cap ? (size_t)n : body_cap - 1);
    json_escape_append(line, body_cap, &pos, rule ? rule : "");

    const char *cwd_sep = "\",\"cwd\":\"";
    const size_t cwd_sep_len = strlen(cwd_sep);
    if (pos < body_cap && body_cap - pos > cwd_sep_len) {
        size_t rem = body_cap - pos;
        n = snprintf(line + pos, rem, "%s", cwd_sep);
        if (n > 0) pos += ((size_t)n < rem ? (size_t)n : rem - 1);
        json_escape_append(line, body_cap, &pos, cwd ? cwd : "/");

        const char *cmd_sep = "\",\"cmd\":\"";
        const size_t cmd_sep_len = strlen(cmd_sep);
        if (pos < body_cap && body_cap - pos > cmd_sep_len) {
            rem = body_cap - pos;
            n = snprintf(line + pos, rem, "%s", cmd_sep);
            if (n > 0) pos += ((size_t)n < rem ? (size_t)n : rem - 1);
            json_escape_append(line, body_cap, &pos, cmd ? cmd : "");
        }
    }
    if (pos + 4 <= line_cap) {
        memcpy(line + pos, "\"}\n", 3);
        pos += 3;
        line[pos] = '\0';
    }
    return pos;
}

static void append_audit_log(uid_t peer_uid, uid_t exec_uid, const char *cwd,
                             const char *cmd, int exit_code, int blocked, const char *rule) {
    if (!g_audit_file || !*g_audit_file) return;
    int fd = open(g_audit_file, O_CREAT | O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return;
    if (flock(fd, LOCK_EX) != 0) {
        close(fd);
        return;
    }

    struct timeval tv;
    gettimeofday(&tv, NULL);
    long long ts_ms = (long long)tv.tv_sec * 1000LL + (long long)(tv.tv_usec / 1000);

    char line[3072];
    size_t pos = format_audit_line(line, sizeof(line), ts_ms, peer_uid, exec_uid, cwd, cmd, exit_code, blocked, rule);
    if (pos > 0) (void)write_all(fd, line, pos);

    /* Ring-buffer cap: keep audit log <= 64 KB */
    struct stat st;
    if (fstat(fd, &st) == 0 && st.st_size > 65536) {
        size_t sz = (size_t)st.st_size;
        char *buf = (char *)malloc(sz + 1);
        if (buf) {
            if (lseek(fd, 0, SEEK_SET) == 0) {
                ssize_t nr = read(fd, buf, sz);
                if (nr > 32768) {
                    char *cut = (char *)memchr(buf + (nr / 2), '\n', (size_t)(nr - nr / 2));
                    if (cut && cut + 1 < buf + nr) {
                        size_t keep = (size_t)((buf + nr) - (cut + 1));
                        if (ftruncate(fd, 0) == 0 && lseek(fd, 0, SEEK_SET) == 0) {
                            (void)write_all(fd, cut + 1, keep);
                        }
                    }
                }
            }
            free(buf);
        }
    }

    if (g_allow_uid != (uid_t)-1) {
        (void)fchown(fd, g_allow_uid, g_allow_uid);
    }
    (void)fchmod(fd, 0600);
    (void)flock(fd, LOCK_UN);
    close(fd);
}

static void handle_client(int cfd, uid_t peer_uid, uid_t exec_uid) {
    uint8_t type = 0;
    uint8_t *payload = NULL;
    uint32_t len = 0;
    if (recv_frame(cfd, &type, &payload, &len) < 0 || type != FRAME_REQ || len < 8) {
        free(payload);
        close(cfd);
        return;
    }

    size_t off = 0;
    uint32_t nl = 0;
    memcpy(&nl, payload + off, 4); off += 4;
    uint32_t cwd_len = ntohl(nl);
    if (cwd_len > PATH_MAX || cwd_len > len - off || (len - off - cwd_len) < 4) {
        free(payload); close(cfd); return;
    }
    char *cwd = (char *)malloc((size_t)cwd_len + 1);
    if (!cwd) { free(payload); close(cfd); return; }
    memcpy(cwd, payload + off, cwd_len); cwd[cwd_len] = '\0';
    off += cwd_len;

    memcpy(&nl, payload + off, 4); off += 4;
    uint32_t argc = ntohl(nl);
    if (argc == 0 || argc > 512) { free(cwd); free(payload); close(cfd); return; }

    char **argv = (char **)calloc(argc + 4, sizeof(char *));
    if (!argv) { free(cwd); free(payload); close(cfd); return; }
    for (uint32_t i = 0; i < argc; i++) {
        if ((len - off) < 4) {
            for (uint32_t j = 0; j < i; j++) free(argv[j]);
            free(cwd); free(payload); free(argv); close(cfd); return;
        }
        memcpy(&nl, payload + off, 4); off += 4;
        uint32_t al = ntohl(nl);
        if (al > len - off) {
            for (uint32_t j = 0; j < i; j++) free(argv[j]);
            free(cwd); free(payload); free(argv); close(cfd); return;
        }
        argv[i] = (char *)malloc((size_t)al + 1);
        if (!argv[i]) {
            for (uint32_t j = 0; j < i; j++) free(argv[j]);
            free(cwd); free(payload); free(argv); close(cfd); return;
        }
        memcpy(argv[i], payload + off, al);
        argv[i][al] = '\0';
        off += al;
    }
    free(payload);

    char cmd_summary[1536];
    build_cmd_summary(argc, argv, cmd_summary, sizeof(cmd_summary));

    /* 高危命令护栏校验（默认开启，支持 App 实时启停与自定义拦截词） */
    char blocked_rule[160];
    blocked_rule[0] = '\0';
    if (check_command_guard_argv(argc, argv, blocked_rule, sizeof(blocked_rule))) {
        char msg[512];
        snprintf(
            msg, sizeof(msg),
            "[host-guard] 高危宿主命令已拦截（规则: %s）：%s\n"
            "如需放行，请在 AgentBox → 引擎设置 → 宿主安全护栏中临时关闭或调整规则。\n",
            blocked_rule, cmd_summary
        );
        send_frame(cfd, FRAME_STDERR, msg, (uint32_t)strlen(msg));
        int32_t nc = htonl(126);
        send_frame(cfd, FRAME_EXIT, &nc, 4);
        append_audit_log(peer_uid, exec_uid, cwd, cmd_summary, 126, 1, blocked_rule);
        for (uint32_t i = 0; i < argc; i++) free(argv[i]);
        free(argv);
        free(cwd);
        close(cfd);
        return;
    }

    /* 构造实际要执行的命令：host-sh 和 su 走 /system/bin/sh；sudo 在容器内以 root 运行 */
    char **exec_argv = argv;
    char *sh_argv[516];
    const char *cmd = base_name(argv[0]);
    if (strcmp(cmd, "sudo") == 0 && g_rootfs && g_rootlaunch) {
        if (exec_uid != 0) {
            const char *msg = "[host-exec] 当前提权模式为 Shell (UID 2000)，已拒绝 sudo；请在设置中切为 Root (UID 0)\n";
            send_frame(cfd, FRAME_STDERR, msg, (uint32_t)strlen(msg));
            int32_t nc = htonl(126);
            send_frame(cfd, FRAME_EXIT, &nc, 4);
            append_audit_log(peer_uid, exec_uid, cwd, cmd_summary, 126, 1, "exec-uid-restricted");
            for (uint32_t i = 0; i < argc; i++) free(argv[i]);
            free(argv);
            free(cwd);
            close(cfd);
            return;
        }
        uint32_t in_i = 1;
        while (in_i < argc && argv[in_i][0] == '-') {
            if (strcmp(argv[in_i], "--") == 0) { in_i++; break; }
            in_i++;
        }
        if (in_i >= argc) {
            const char *msg = "usage: sudo <command> [args...]\n";
            send_frame(cfd, FRAME_STDERR, msg, (uint32_t)strlen(msg));
            int32_t nc = htonl(2);
            send_frame(cfd, FRAME_EXIT, &nc, 4);
            for (uint32_t i = 0; i < argc; i++) free(argv[i]);
            free(argv);
            free(cwd);
            close(cfd);
            return;
        }
        uint32_t o = 0;
        sh_argv[o++] = (char *)g_rootlaunch;
        sh_argv[o++] = "--rootfs";
        sh_argv[o++] = (char *)g_rootfs;
        sh_argv[o++] = "--cwd";
        sh_argv[o++] = cwd;
        sh_argv[o++] = "--env";
        sh_argv[o++] = "HOME=/root";
        sh_argv[o++] = "--env";
        sh_argv[o++] = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/node/bin";
        sh_argv[o++] = "--env";
        sh_argv[o++] = "DEBIAN_FRONTEND=noninteractive";
        sh_argv[o++] = "--env";
        sh_argv[o++] = "TERM=xterm-256color";
        sh_argv[o++] = "--";
        sh_argv[o++] = "/usr/bin/env";
        while (in_i < argc && o < 514) sh_argv[o++] = argv[in_i++];
        sh_argv[o] = NULL;
        exec_argv = sh_argv;
    } else if (strcmp(cmd, "host-sh") == 0) {
        sh_argv[0] = "/system/bin/sh";
        for (uint32_t i = 1; i < argc; i++) sh_argv[i] = argv[i];
        sh_argv[argc] = NULL;
        exec_argv = sh_argv;
    } else if (strcmp(cmd, "su") == 0) {
        if (exec_uid != 0) {
            const char *msg = "[host-exec] 当前提权模式为 Shell (UID 2000)，已拒绝 su；请在设置中切为 Root (UID 0)\n";
            send_frame(cfd, FRAME_STDERR, msg, (uint32_t)strlen(msg));
            int32_t nc = htonl(126);
            send_frame(cfd, FRAME_EXIT, &nc, 4);
            append_audit_log(peer_uid, exec_uid, cwd, cmd_summary, 126, 1, "exec-uid-restricted");
            for (uint32_t i = 0; i < argc; i++) free(argv[i]);
            free(argv);
            free(cwd);
            close(cfd);
            return;
        }
        /* 解析常见 su -c "..." / su -mm -c "..." / su 0 sh -c "..." */
        sh_argv[0] = "/system/bin/sh";
        uint32_t out_i = 1;
        uint32_t in_i = 1;
        while (in_i < argc) {
            if (strcmp(argv[in_i], "-mm") == 0 || strcmp(argv[in_i], "-M") == 0 ||
                strcmp(argv[in_i], "--mount-master") == 0 || strcmp(argv[in_i], "0") == 0 ||
                strcmp(argv[in_i], "root") == 0) {
                in_i++;
                continue;
            }
            if (strcmp(argv[in_i], "-c") == 0 && in_i + 1 < argc) {
                sh_argv[out_i++] = "-c";
                sh_argv[out_i++] = argv[in_i + 1];
                in_i += 2;
                break;
            }
            sh_argv[out_i++] = argv[in_i++];
        }
        sh_argv[out_i] = NULL;
        exec_argv = sh_argv;
    }

    int in_p[2] = {-1, -1}, out_p[2] = {-1, -1}, err_p[2] = {-1, -1};
    if (pipe(in_p) < 0 || pipe(out_p) < 0 || pipe(err_p) < 0) {
        if (in_p[0] >= 0) { close(in_p[0]); close(in_p[1]); }
        if (out_p[0] >= 0) { close(out_p[0]); close(out_p[1]); }
        if (err_p[0] >= 0) { close(err_p[0]); close(err_p[1]); }
        const char *msg = "[host-exec] pipe() failed\n";
        send_frame(cfd, FRAME_STDERR, msg, (uint32_t)strlen(msg));
        int32_t nc = htonl(126);
        send_frame(cfd, FRAME_EXIT, &nc, 4);
        for (uint32_t i = 0; i < argc; i++) free(argv[i]);
        free(argv);
        free(cwd);
        close(cfd);
        return;
    }

    pid_t pid = fork();
    if (pid < 0) {
        int saved_errno = errno;
        close(in_p[0]); close(in_p[1]);
        close(out_p[0]); close(out_p[1]);
        close(err_p[0]); close(err_p[1]);
        char msg[256];
        snprintf(msg, sizeof(msg), "[host-exec] fork() failed: %s\n", strerror(saved_errno));
        send_frame(cfd, FRAME_STDERR, msg, (uint32_t)strlen(msg));
        int32_t nc = htonl(126);
        send_frame(cfd, FRAME_EXIT, &nc, 4);
        for (uint32_t i = 0; i < argc; i++) free(argv[i]);
        free(argv);
        free(cwd);
        close(cfd);
        return;
    }
    if (pid == 0) {
        close(cfd);
        dup2(in_p[0], STDIN_FILENO);
        dup2(out_p[1], STDOUT_FILENO);
        dup2(err_p[1], STDERR_FILENO);
        close(in_p[0]); close(in_p[1]);
        close(out_p[0]); close(out_p[1]);
        close(err_p[0]); close(err_p[1]);

        /* 仅在容器目录映射到宿主真实目录时切换 cwd（如 /sdcard / /storage） */
        if (strncmp(cwd, "/sdcard", 7) == 0 || strncmp(cwd, "/storage", 8) == 0 || strncmp(cwd, "/data", 5) == 0) {
            if (chdir(cwd) != 0) chdir("/sdcard");
        } else {
            if (chdir("/sdcard") != 0) chdir("/");
        }

        /* 补全 Android 原生 PATH（保留已有系统环境如 BOOTCLASSPATH） */
        const char *old_path = getenv("PATH");
        char new_path[1024];
        snprintf(new_path, sizeof(new_path),
                 "/system/bin:/system/xbin:/vendor/bin:/apex/com.android.runtime/bin:/data/adb/ksu/bin:%s",
                 old_path ? old_path : "");
        setenv("PATH", new_path, 1);
        if (!getenv("ANDROID_ROOT")) setenv("ANDROID_ROOT", "/system", 1);
        if (!getenv("ANDROID_DATA")) setenv("ANDROID_DATA", "/data", 1);

        if (exec_uid != 0) {
            gid_t shell_groups[] = { 2000, 1004, 1007, 1011, 1015, 1028, 3001, 3002, 3003, 3006 };
            if (setgroups(sizeof(shell_groups) / sizeof(shell_groups[0]), shell_groups) != 0 ||
                setresgid(exec_uid, exec_uid, exec_uid) != 0 ||
                setresuid(exec_uid, exec_uid, exec_uid) != 0) {
                fprintf(stderr, "[host-exec] failed to drop privileges to uid=%u: %s\n",
                        (unsigned)exec_uid, strerror(errno));
                _exit(126);
            }
        }

        execvp(exec_argv[0], exec_argv);
        fprintf(stderr, "[host-exec] exec(%s) failed: %s\n", exec_argv[0], strerror(errno));
        _exit(127);
    }

    close(in_p[0]);
    close(out_p[1]);
    close(err_p[1]);

    int out_open = 1, err_open = 1, sock_open = 1;
    uint8_t buf[16384];

    while (out_open || err_open) {
        struct pollfd pfds[3];
        int nfds = 0;
        int idx_out = -1, idx_err = -1, idx_sock = -1;
        if (out_open) { idx_out = nfds; pfds[nfds].fd = out_p[0]; pfds[nfds].events = POLLIN; nfds++; }
        if (err_open) { idx_err = nfds; pfds[nfds].fd = err_p[0]; pfds[nfds].events = POLLIN; nfds++; }
        if (sock_open) { idx_sock = nfds; pfds[nfds].fd = cfd; pfds[nfds].events = POLLIN; nfds++; }

        int pr = poll(pfds, (nfds_t)nfds, 500);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

        if (idx_out >= 0 && (pfds[idx_out].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(out_p[0], buf, sizeof(buf));
            if (n > 0) send_frame(cfd, FRAME_STDOUT, buf, (uint32_t)n);
            else { close(out_p[0]); out_open = 0; }
        }
        if (idx_err >= 0 && (pfds[idx_err].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(err_p[0], buf, sizeof(buf));
            if (n > 0) send_frame(cfd, FRAME_STDERR, buf, (uint32_t)n);
            else { close(err_p[0]); err_open = 0; }
        }
        if (idx_sock >= 0 && (pfds[idx_sock].revents & (POLLIN | POLLHUP | POLLERR))) {
            uint8_t ft = 0;
            uint8_t *fd_data = NULL;
            uint32_t fd_len = 0;
            if (recv_frame(cfd, &ft, &fd_data, &fd_len) < 0) {
                sock_open = 0;
                if (in_p[1] >= 0) { close(in_p[1]); in_p[1] = -1; }
                if (pid > 0) kill(pid, SIGTERM);
            } else {
                if (ft == FRAME_STDIN && fd_len > 0 && in_p[1] >= 0) {
                    write_all(in_p[1], fd_data, fd_len);
                } else if (ft == FRAME_EOF && in_p[1] >= 0) {
                    close(in_p[1]); in_p[1] = -1;
                } else if (ft == FRAME_SIGNAL && fd_len == 4) {
                    int32_t ns = 0;
                    memcpy(&ns, fd_data, 4);
                    int sig = (int)ntohl((uint32_t)ns);
                    if (pid > 0 && (sig == SIGINT || sig == SIGTERM || sig == SIGHUP || sig == SIGKILL)) {
                        kill(pid, sig);
                    }
                }
                free(fd_data);
            }
        }
    }

    if (in_p[1] >= 0) close(in_p[1]);
    if (out_open) close(out_p[0]);
    if (err_open) close(err_p[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : (WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1);
    int32_t net_code = htonl((uint32_t)code);
    send_frame(cfd, FRAME_EXIT, &net_code, 4);
    append_audit_log(peer_uid, exec_uid, cwd, cmd_summary, code, 0, "");

    for (uint32_t i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    free(cwd);
    close(cfd);
}

static int run_stop(int argc, char **argv) {
    const char *sock_path = DEFAULT_SOCK;
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            sock_path = argv[++i];
        }
    }
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return 1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(sock_path) >= sizeof(addr.sun_path)) {
        close(fd);
        return 1;
    }
    strcpy(addr.sun_path, sock_path);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return 0; /* 未在运行 */
    }
    send_frame(fd, FRAME_SHUTDOWN, NULL, 0);
    /* 等待服务端关闭连接 */
    uint8_t tmp[8];
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    if (poll(&pfd, 1, 1000) > 0) (void)read(fd, tmp, sizeof(tmp));
    close(fd);
    return 0;
}

static volatile sig_atomic_t g_server_stop = 0;

static void on_server_term(int sig) {
    (void)sig;
    g_server_stop = 1;
}

static void kill_stale_pidfile(const char *pid_path) {
    int pfd = open(pid_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (pfd < 0) return;
    FILE *fp = fdopen(pfd, "r");
    if (!fp) {
        close(pfd);
        return;
    }
    long old_pid = 0;
    if (fscanf(fp, "%ld", &old_pid) == 1 && old_pid > 1 && old_pid != (long)getpid()) {
        char cmdpath[128], cmdline[256];
        snprintf(cmdpath, sizeof(cmdpath), "/proc/%ld/cmdline", old_pid);
        FILE *cf = fopen(cmdpath, "r");
        if (cf) {
            size_t n = fread(cmdline, 1, sizeof(cmdline) - 1, cf);
            fclose(cf);
            for (size_t i = 0; i < n; i++) {
                if (cmdline[i] == '\0') cmdline[i] = ' ';
            }
            cmdline[n] = '\0';
            if (strstr(cmdline, "libhostbridge.so") != NULL) {
                kill((pid_t)old_pid, SIGTERM);
                for (int i = 0; i < 15; i++) {
                    if (kill((pid_t)old_pid, 0) != 0) break;
                    usleep(50000);
                }
                if (kill((pid_t)old_pid, 0) == 0) kill((pid_t)old_pid, SIGKILL);
            }
        }
    }
    fclose(fp);
    unlink(pid_path);
}

static int run_server(int argc, char **argv) {
    const char *sock_path = NULL;
    const char *pid_file_arg = NULL;
    uid_t allow_uid = (uid_t)-1;
    uid_t exec_uid = 0;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            sock_path = argv[++i];
        } else if (strcmp(argv[i], "--pid-file") == 0 && i + 1 < argc) {
            pid_file_arg = argv[++i];
        } else if (strcmp(argv[i], "--allow-uid") == 0 && i + 1 < argc) {
            allow_uid = (uid_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--exec-uid") == 0 && i + 1 < argc) {
            exec_uid = (uid_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--rootfs") == 0 && i + 1 < argc) {
            g_rootfs = argv[++i];
        } else if (strcmp(argv[i], "--rootlaunch") == 0 && i + 1 < argc) {
            g_rootlaunch = argv[++i];
        } else if (strcmp(argv[i], "--audit-file") == 0 && i + 1 < argc) {
            g_audit_file = argv[++i];
        } else if (strcmp(argv[i], "--guard-file") == 0 && i + 1 < argc) {
            g_guard_file = argv[++i];
        }
    }
    if (!sock_path || allow_uid == (uid_t)-1) {
        fprintf(stderr, "usage: libhostbridge.so server --socket PATH --allow-uid UID [--exec-uid 0|2000] [--pid-file PATH]\n");
        return 2;
    }
    g_allow_uid = allow_uid;

    prctl(PR_SET_PDEATHSIG, SIGTERM, 0, 0, 0);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN); /* 自动回收子连接 handler 进程，零僵尸 */
    signal(SIGTERM, on_server_term);
    signal(SIGINT, on_server_term);

    char sock_dir[PATH_MAX];
    snprintf(sock_dir, sizeof(sock_dir), "%s", sock_path);
    char *slash = strrchr(sock_dir, '/');
    if (slash) {
        if (slash == sock_dir) sock_dir[1] = '\0';
        else *slash = '\0';
        struct stat dst;
        if (lstat(sock_dir, &dst) != 0 || !S_ISDIR(dst.st_mode)) {
            fprintf(stderr, "unsafe socket directory: %s\n", sock_dir);
            return 1;
        }
    }

    char pid_path[PATH_MAX];
    if (pid_file_arg && *pid_file_arg) {
        if (strlen(pid_file_arg) >= sizeof(pid_path)) {
            fprintf(stderr, "pid file path too long\n");
            return 1;
        }
        snprintf(pid_path, sizeof(pid_path), "%s", pid_file_arg);
    } else {
        int pn = snprintf(pid_path, sizeof(pid_path), "%s.pid", sock_path);
        if (pn < 0 || (size_t)pn >= sizeof(pid_path)) {
            fprintf(stderr, "pid file path too long\n");
            return 1;
        }
    }
    kill_stale_pidfile(pid_path);

    unlink(sock_path);
    int sfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (sfd < 0) { perror("socket"); return 1; }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(sock_path) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "socket path too long\n");
        close(sfd);
        return 1;
    }
    strcpy(addr.sun_path, sock_path);

    if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) < 0) { perror("bind"); close(sfd); return 1; }
    /* 仅允许 App UID 读写连接，并配合 SO_PEERCRED 双重校验 */
    struct stat sst;
    if (lstat(sock_path, &sst) != 0 || !S_ISSOCK(sst.st_mode)) {
        fprintf(stderr, "socket path is not a socket after bind: %s\n", sock_path);
        close(sfd);
        unlink(sock_path);
        return 1;
    }
    (void)chown(sock_path, allow_uid, allow_uid);
    (void)chmod(sock_path, 0600);

    int pid_fd = open(pid_path, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (pid_fd >= 0) {
        char pbuf[32];
        int plen = snprintf(pbuf, sizeof(pbuf), "%ld\n", (long)getpid());
        if (plen > 0) (void)write_all(pid_fd, pbuf, (size_t)plen);
        (void)fchown(pid_fd, allow_uid, allow_uid);
        (void)fchmod(pid_fd, 0600);
        close(pid_fd);
    } else if (errno == ELOOP) {
        fprintf(stderr, "refusing symlink pid file: %s\n", pid_path);
        close(sfd);
        unlink(sock_path);
        return 1;
    }

    if (listen(sfd, 32) < 0) { perror("listen"); close(sfd); unlink(sock_path); unlink(pid_path); return 1; }
    fprintf(stdout, "HOSTBRIDGE_READY %s uid=%u exec_uid=%u\n", sock_path, (unsigned)allow_uid, (unsigned)exec_uid);
    fflush(stdout);

    while (!g_server_stop) {
        struct pollfd apfd = { .fd = sfd, .events = POLLIN };
        int apr = poll(&apfd, 1, 500);
        if (apr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (apr == 0) continue;

        int cfd = accept4(sfd, NULL, NULL, SOCK_CLOEXEC);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        struct ucred cred;
        socklen_t clen = sizeof(cred);
        if (getsockopt(cfd, SOL_SOCKET, SO_PEERCRED, &cred, &clen) != 0 ||
            (cred.uid != allow_uid && cred.uid != 0)) {
            close(cfd);
            continue;
        }
        /* 快速窥探首字节：若为 FRAME_SHUTDOWN 控制帧，直接优雅退出守护进程 */
        uint8_t peek_type = 0;
        struct pollfd cpfd = { .fd = cfd, .events = POLLIN };
        if (poll(&cpfd, 1, 200) > 0 && recv(cfd, &peek_type, 1, MSG_PEEK) == 1 && peek_type == FRAME_SHUTDOWN) {
            close(cfd);
            g_server_stop = 1;
            break;
        }
        pid_t worker = fork();
        if (worker == 0) {
            close(sfd);
            signal(SIGCHLD, SIG_DFL);
            signal(SIGTERM, SIG_DFL);
            signal(SIGINT, SIG_DFL);
            handle_client(cfd, cred.uid, exec_uid);
            _exit(0);
        }
        close(cfd);
    }

    close(sfd);
    unlink(sock_path);
    unlink(pid_path);
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "server") == 0) {
        return run_server(argc, argv);
    }
    if (argc >= 2 && strcmp(argv[1], "stop") == 0) {
        return run_stop(argc, argv);
    }
    return run_client(argc, argv);
}
