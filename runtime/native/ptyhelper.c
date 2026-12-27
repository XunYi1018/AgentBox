/*
 * ptyhelper.c — 零依赖极简 POSIX PTY 启动助手（用于 agent-host 独立容器终端）
 *
 * 编译为静态 arm64 ELF，放在容器 /opt/agent-host/bin/pty-helper，同时兼容
 * Root chroot、tawcroot 与 proot，完全取代臃肿且需原生编译的 node-pty。
 *
 * 用法：
 *   pty-helper --cols 80 --rows 24 --cwd /root -- /bin/bash -i
 *
 * 通信约定：
 *   - stdin (fd 0)  -> 写入 PTY master（终端键盘输入）
 *   - stdout (fd 1) <- 读取 PTY master（终端屏幕输出）
 *   - fd 3 (可选控制管道) <- 每行一条文本指令："R <cols> <rows>\n" 动态触发 TIOCSWINSZ
 *   - 进程退出码与子 shell 一致
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

static volatile sig_atomic_t g_child_pid = 0;

static void forward_sig(int sig) {
    pid_t p = (pid_t)g_child_pid;
    if (p > 0) kill(-p, sig);
}

static int open_pty_pair(int *master_out, int *slave_out) {
    int m = open("/dev/ptmx", O_RDWR | O_NOCTTY);
    if (m < 0) return -1;
    int unlock = 0;
    if (ioctl(m, TIOCSPTLCK, &unlock) != 0) {
        close(m);
        return -1;
    }
    unsigned int ptn = 0;
    if (ioctl(m, TIOCGPTN, &ptn) != 0) {
        close(m);
        return -1;
    }
    char name[64];
    snprintf(name, sizeof(name), "/dev/pts/%u", ptn);
    int s = open(name, O_RDWR | O_NOCTTY);
    if (s < 0) {
        close(m);
        return -1;
    }
    *master_out = m;
    *slave_out = s;
    return 0;
}

static void apply_size(int master_fd, int cols, int rows) {
    if (cols < 1) cols = 80;
    if (rows < 1) rows = 24;
    if (cols > 500) cols = 500;
    if (rows > 200) rows = 200;
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    ioctl(master_fd, TIOCSWINSZ, &ws);
}

int main(int argc, char **argv) {
    int cols = 80;
    int rows = 24;
    const char *cwd = NULL;
    int cmd_idx = -1;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--") == 0) {
            cmd_idx = i + 1;
            break;
        } else if (strcmp(argv[i], "--cols") == 0 && i + 1 < argc) {
            cols = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--rows") == 0 && i + 1 < argc) {
            rows = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--cwd") == 0 && i + 1 < argc) {
            cwd = argv[++i];
        }
    }

    if (cmd_idx < 0 || cmd_idx >= argc) {
        fprintf(stderr, "usage: pty-helper [--cols N] [--rows N] [--cwd DIR] -- CMD [ARGS...]\n");
        return 2;
    }

    /* Probe fd 3 before open_pty_pair() so master_fd cannot alias the control pipe. */
    int has_ctrl = (fcntl(3, F_GETFD) != -1);

    int master_fd = -1, slave_fd = -1;
    if (open_pty_pair(&master_fd, &slave_fd) != 0) {
        perror("open_pty_pair");
        return 126;
    }
    apply_size(master_fd, cols, rows);

    pid_t pid = fork();
    if (pid < 0) {
        perror("fork");
        close(master_fd);
        close(slave_fd);
        return 126;
    }
    if (pid == 0) {
        close(master_fd);
        setsid();
        ioctl(slave_fd, TIOCSCTTY, 0);
        dup2(slave_fd, STDIN_FILENO);
        dup2(slave_fd, STDOUT_FILENO);
        dup2(slave_fd, STDERR_FILENO);
        if (slave_fd > 2) close(slave_fd);
        if (has_ctrl) close(3);
        if (cwd && *cwd) {
            if (chdir(cwd) != 0) { /* 忽略无效目录，保留父进程 cwd */ }
        }
        setenv("TERM", "xterm-256color", 1);
        setenv("COLORTERM", "truecolor", 1);
        execvp(argv[cmd_idx], &argv[cmd_idx]);
        perror("execvp");
        _exit(127);
    }

    close(slave_fd);
    g_child_pid = pid;
    signal(SIGTERM, forward_sig);
    signal(SIGINT, forward_sig);
    signal(SIGHUP, forward_sig);
    signal(SIGPIPE, SIG_IGN);

    int stdin_open = 1;
    int master_open = 1;
    char ctrl_buf[256];
    size_t ctrl_used = 0;
    unsigned char buf[16384];

    while (master_open) {
        struct pollfd pfds[3];
        int nfds = 0;
        int idx_m = -1, idx_in = -1, idx_c = -1;

        idx_m = nfds; pfds[nfds].fd = master_fd; pfds[nfds].events = POLLIN; nfds++;
        if (stdin_open) { idx_in = nfds; pfds[nfds].fd = STDIN_FILENO; pfds[nfds].events = POLLIN; nfds++; }
        if (has_ctrl) { idx_c = nfds; pfds[nfds].fd = 3; pfds[nfds].events = POLLIN; nfds++; }

        int pr = poll(pfds, (nfds_t)nfds, 500);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) {
            int st = 0;
            if (waitpid(pid, &st, WNOHANG) == pid) {
                g_child_pid = 0;
                /* Switch to non-blocking + zero-timeout poll so descendants holding slave PTY cannot hang exit. */
                int fl = fcntl(master_fd, F_GETFL, 0);
                if (fl >= 0) fcntl(master_fd, F_SETFL, fl | O_NONBLOCK);
                for (int rounds = 0; rounds < 64; rounds++) {
                    struct pollfd dpfd = { .fd = master_fd, .events = POLLIN };
                    int dr = poll(&dpfd, 1, 0);
                    if (dr <= 0 || !(dpfd.revents & POLLIN)) break;
                    ssize_t n = read(master_fd, buf, sizeof(buf));
                    if (n <= 0) break;
                    ssize_t off = 0;
                    while (off < n) {
                        ssize_t w = write(STDOUT_FILENO, buf + off, (size_t)(n - off));
                        if (w <= 0) {
                            if (w < 0 && errno == EINTR) continue;
                            break;
                        }
                        off += w;
                    }
                }
                close(master_fd);
                return WIFEXITED(st) ? WEXITSTATUS(st) : (WIFSIGNALED(st) ? 128 + WTERMSIG(st) : 0);
            }
            continue;
        }

        if (idx_m >= 0 && (pfds[idx_m].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(master_fd, buf, sizeof(buf));
            if (n > 0) {
                ssize_t off = 0;
                while (off < n) {
                    ssize_t w = write(STDOUT_FILENO, buf + off, (size_t)(n - off));
                    if (w < 0) {
                        if (errno == EINTR) continue;
                        master_open = 0;
                        break;
                    }
                    off += w;
                }
            } else {
                master_open = 0;
            }
        }

        if (idx_in >= 0 && (pfds[idx_in].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
            if (n > 0) {
                ssize_t off = 0;
                while (off < n) {
                    ssize_t w = write(master_fd, buf + off, (size_t)(n - off));
                    if (w < 0) {
                        if (errno == EINTR) continue;
                        break;
                    }
                    off += w;
                }
            } else {
                stdin_open = 0;
            }
        }

        if (idx_c >= 0 && (pfds[idx_c].revents & (POLLIN | POLLHUP | POLLERR))) {
            if (ctrl_used >= sizeof(ctrl_buf) - 1) {
                ctrl_used = 0;
            }
            ssize_t n = read(3, ctrl_buf + ctrl_used, sizeof(ctrl_buf) - 1 - ctrl_used);
            if (n > 0) {
                ctrl_used += (size_t)n;
                ctrl_buf[ctrl_used] = '\0';
                char *line = ctrl_buf;
                char *nl;
                while ((nl = strchr(line, '\n')) != NULL) {
                    *nl = '\0';
                    int nc = 0, nr = 0;
                    if (sscanf(line, "R %d %d", &nc, &nr) == 2) {
                        apply_size(master_fd, nc, nr);
                    }
                    line = nl + 1;
                }
                size_t rem = strlen(line);
                memmove(ctrl_buf, line, rem);
                ctrl_used = rem;
                if (ctrl_used >= sizeof(ctrl_buf) - 1) {
                    ctrl_used = 0;
                }
            } else if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN)) {
                has_ctrl = 0;
            }
        }
    }

    close(master_fd);
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    g_child_pid = 0;
    return WIFEXITED(st) ? WEXITSTATUS(st) : (WIFSIGNALED(st) ? 128 + WTERMSIG(st) : 0);
}
