#ifndef LIGHTNING_ZSH_SHIM_H
#define LIGHTNING_ZSH_SHIM_H

/* Match zsh_system.h feature macros before pulling in any OS system headers */
#if defined(__linux__) || defined(__linux) || defined(__GNU__)
# ifndef _GNU_SOURCE
#  define _GNU_SOURCE 1
# endif
# ifndef _POSIX_C_SOURCE
#  define _POSIX_C_SOURCE 200809L
# endif
#endif

#ifndef ZSH_NO_XOPEN
# ifndef _XOPEN_SOURCE_EXTENDED
#  define _XOPEN_SOURCE_EXTENDED 1
# endif
#endif

#ifndef _STRPTIME_DONTZERO
# define _STRPTIME_DONTZERO 1
#endif

#include "config.h"

/* Include system headers BEFORE any macro shims or #pragma clang section */
#ifdef HAVE_ALLOCA_H
# include <alloca.h>
#endif
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <langinfo.h>
#include <limits.h>
#include <locale.h>
#include <math.h>
#include <poll.h>
#include <pwd.h>
#include <regex.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <utime.h>
#include <wchar.h>
#include <wctype.h>
#include <sys/types.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/param.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/times.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#ifdef HAVE_SYS_FILIO_H
# include <sys/filio.h>
#endif
#ifdef HAVE_SYS_XATTR_H
# include <sys/xattr.h>
#endif
#ifdef HAVE_ICONV
# include <iconv.h>
#endif
#ifdef HAVE_PRCTL
# include <sys/prctl.h>
#endif

#ifdef LIGHTNING_ZSH_SLOT_ID
# include "zsh_slot_remap.h"
#endif

#if defined(__GNUC__) || defined(__clang__)
# define LIGHTNING_EXPORT __attribute__((visibility("default")))
#else
# define LIGHTNING_EXPORT
#endif

#define LIGHTNING_MAX_VFDS 256

typedef struct LightningSubshJmp {
    sigjmp_buf buf;
    int exit_code;
} LightningSubshJmp;

typedef struct LightningZshCallbacks {
    void *ctx;
    int (*spawn_external)(
        void *ctx,
        const char *prog,
        char *const *argv,
        char *const *envp,
        const char *cwd,
        int stdin_fd,
        int stdout_fd,
        int stderr_fd,
        int is_fg,
        int *out_immediate_errno
    );
    int (*wait_external)(void *ctx, int pid, int *status_out, int options);
    int (*send_signal)(void *ctx, int pid, int sig);
    int (*is_canceled)(void *ctx);
} LightningZshCallbacks;

#ifdef __cplusplus
extern "C" {
#endif

/* Public C-ABI session entrypoints for Zig host (`src/ui/native_zsh.zig`) */
LIGHTNING_EXPORT int lightning_zsh_run_session(
    int argc,
    char **argv,
    char **envp,
    const char *initial_cwd,
    int stdin_fd,
    int stdout_fd,
    int stderr_fd,
    int is_tty,
    int rows,
    int cols,
    const char *tmpdir,
    const char *zsh_bin_dir,
    const LightningZshCallbacks *callbacks
);

LIGHTNING_EXPORT void lightning_zsh_notify_winsize(int rows, int cols);
LIGHTNING_EXPORT void lightning_zsh_get_winsize(int *rows, int *cols);
LIGHTNING_EXPORT void lightning_zsh_request_interrupt(void);
LIGHTNING_EXPORT void lightning_zsh_request_cancel(void);
LIGHTNING_EXPORT int lightning_zsh_get_is_raw_tty(void);
LIGHTNING_EXPORT int lightning_zsh_get_onlcr(void);
LIGHTNING_EXPORT int lightning_zsh_get_echo(void);
LIGHTNING_EXPORT int lightning_zsh_get_isig(void);
LIGHTNING_EXPORT const char *lightning_zsh_current_cwd(void);
LIGHTNING_EXPORT void lightning_zsh_notify_child_exit(void);
LIGHTNING_EXPORT int lightning_zsh_session_pid(void);

/* Runtime hooks used by zsh patched sources (`#ifdef LIGHTNING_EMBEDDED_ZSH`) */
LIGHTNING_EXPORT void *lightning_zsh_malloc(size_t size);
LIGHTNING_EXPORT void *lightning_zsh_calloc(size_t count, size_t size);
LIGHTNING_EXPORT void *lightning_zsh_realloc(void *ptr, size_t size);
LIGHTNING_EXPORT void lightning_zsh_free(void *ptr);
LIGHTNING_EXPORT char *lightning_zsh_strdup(const char *s);

LIGHTNING_EXPORT void lightning_zsh_exit(int code) __attribute__((noreturn));
LIGHTNING_EXPORT int lightning_zsh_push_subsh_jmp(LightningSubshJmp *frame);
LIGHTNING_EXPORT void lightning_zsh_pop_subsh_jmp(LightningSubshJmp *frame);

LIGHTNING_EXPORT int lightning_zsh_open_temp_rw(void);
LIGHTNING_EXPORT int lightning_zsh_dup_real_fd(int vfd, int is_write);
LIGHTNING_EXPORT int lightning_zsh_spawn_external(
    const char *prog,
    char *const *argv,
    char *const *envp,
    const char *cwd,
    int vfd_in,
    int vfd_out,
    int vfd_err,
    int is_fg,
    int *out_errno
);
LIGHTNING_EXPORT int lightning_zsh_record_completed_proc(int exit_code);
LIGHTNING_EXPORT void lightning_zsh_spawn_multio_worker(
    int is_tee,
    int pipe_vfd,
    int *fds,
    int count
);
LIGHTNING_EXPORT void lightning_zsh_wait_multio_workers(void);

LIGHTNING_EXPORT int lightning_zsh_open(const char *path, int oflag, ...);
LIGHTNING_EXPORT int lightning_zsh_creat(const char *path, mode_t mode);
LIGHTNING_EXPORT int lightning_zsh_close(int vfd);
LIGHTNING_EXPORT int lightning_zsh_dup(int oldvfd);
LIGHTNING_EXPORT int lightning_zsh_dup2(int oldvfd, int newvfd);
LIGHTNING_EXPORT int lightning_zsh_pipe(int pipefd[2]);
LIGHTNING_EXPORT ssize_t lightning_zsh_read(int vfd, void *buf, size_t count);
LIGHTNING_EXPORT ssize_t lightning_zsh_write(int vfd, const void *buf, size_t count);
LIGHTNING_EXPORT off_t lightning_zsh_lseek(int vfd, off_t offset, int whence);
LIGHTNING_EXPORT int lightning_zsh_fcntl(int vfd, int cmd, ...);
LIGHTNING_EXPORT int lightning_zsh_ioctl(int vfd, unsigned long request, ...);
LIGHTNING_EXPORT int lightning_zsh_select(int nfds, fd_set *readfds, fd_set *writefds, fd_set *exceptfds, struct timeval *timeout);
LIGHTNING_EXPORT int lightning_zsh_poll(struct pollfd *fds, nfds_t nfds, int timeout);

LIGHTNING_EXPORT FILE *lightning_zsh_stdin(void);
LIGHTNING_EXPORT FILE *lightning_zsh_stdout(void);
LIGHTNING_EXPORT FILE *lightning_zsh_stderr(void);
LIGHTNING_EXPORT FILE *lightning_zsh_fopen(const char *path, const char *mode);
LIGHTNING_EXPORT FILE *lightning_zsh_fdopen(int vfd, const char *mode);
LIGHTNING_EXPORT int lightning_zsh_fclose(FILE *fp);
LIGHTNING_EXPORT int lightning_zsh_fileno(FILE *fp);
LIGHTNING_EXPORT int lightning_zsh_puts(const char *s);
LIGHTNING_EXPORT void lightning_zsh_perror(const char *s);

LIGHTNING_EXPORT int lightning_zsh_chdir(const char *path);
LIGHTNING_EXPORT int lightning_zsh_fchdir(int vfd);
LIGHTNING_EXPORT char *lightning_zsh_getcwd(char *buf, size_t size);
LIGHTNING_EXPORT int lightning_zsh_stat(const char *path, struct stat *st);
LIGHTNING_EXPORT int lightning_zsh_lstat(const char *path, struct stat *st);
LIGHTNING_EXPORT int lightning_zsh_fstat(int vfd, struct stat *st);
LIGHTNING_EXPORT int lightning_zsh_access(const char *path, int amode);
LIGHTNING_EXPORT DIR *lightning_zsh_opendir(const char *name);
LIGHTNING_EXPORT int lightning_zsh_unlink(const char *path);
LIGHTNING_EXPORT int lightning_zsh_mkdir(const char *path, mode_t mode);
LIGHTNING_EXPORT int lightning_zsh_rmdir(const char *path);
LIGHTNING_EXPORT int lightning_zsh_rename(const char *oldpath, const char *newpath);
LIGHTNING_EXPORT int lightning_zsh_symlink(const char *target, const char *linkpath);
LIGHTNING_EXPORT int lightning_zsh_link(const char *oldpath, const char *newpath);
LIGHTNING_EXPORT ssize_t lightning_zsh_readlink(const char *path, char *buf, size_t bufsiz);
LIGHTNING_EXPORT int lightning_zsh_chmod(const char *path, mode_t mode);
LIGHTNING_EXPORT int lightning_zsh_fchmod(int vfd, mode_t mode);
LIGHTNING_EXPORT int lightning_zsh_chown(const char *path, uid_t owner, gid_t group);
LIGHTNING_EXPORT int lightning_zsh_lchown(const char *path, uid_t owner, gid_t group);
LIGHTNING_EXPORT int lightning_zsh_fchown(int vfd, uid_t owner, gid_t group);
LIGHTNING_EXPORT int lightning_zsh_utimes(const char *path, const struct timeval times[2]);
LIGHTNING_EXPORT char *lightning_zsh_realpath(const char *path, char *resolved_path);
LIGHTNING_EXPORT int lightning_zsh_mkstemp(char *tmpl);
LIGHTNING_EXPORT long lightning_zsh_pathconf(const char *path, int name);
LIGHTNING_EXPORT long lightning_zsh_sysconf(int name);
LIGHTNING_EXPORT int lightning_zsh_truncate(const char *path, off_t length);
LIGHTNING_EXPORT int lightning_zsh_ftruncate(int vfd, off_t length);
LIGHTNING_EXPORT long lightning_zsh_getxattr(const char *path, const char *name, void *value, size_t size, ...);

LIGHTNING_EXPORT int lightning_zsh_isatty(int vfd);
LIGHTNING_EXPORT char *lightning_zsh_ttyname(int vfd);
LIGHTNING_EXPORT int lightning_zsh_tcgetattr(int vfd, struct termios *t);
LIGHTNING_EXPORT int lightning_zsh_tcsetattr(int vfd, int opt_actions, const struct termios *t);
LIGHTNING_EXPORT pid_t lightning_zsh_tcgetpgrp(int vfd);
LIGHTNING_EXPORT int lightning_zsh_tcsetpgrp(int vfd, pid_t pgrp);

LIGHTNING_EXPORT pid_t lightning_zsh_getpid(void);
LIGHTNING_EXPORT pid_t lightning_zsh_getppid(void);
LIGHTNING_EXPORT pid_t lightning_zsh_getpgrp(void);
LIGHTNING_EXPORT pid_t lightning_zsh_getpgid(pid_t pid);
LIGHTNING_EXPORT int lightning_zsh_setpgid(pid_t pid, pid_t pgid);
LIGHTNING_EXPORT pid_t lightning_zsh_setsid(void);
LIGHTNING_EXPORT pid_t lightning_zsh_getsid(pid_t pid);
LIGHTNING_EXPORT int lightning_zsh_kill(pid_t pid, int sig);
LIGHTNING_EXPORT int lightning_zsh_killpg(pid_t pgrp, int sig);
LIGHTNING_EXPORT int lightning_zsh_sigaction(int sig, const struct sigaction *act, struct sigaction *oact);
LIGHTNING_EXPORT int lightning_zsh_sigprocmask(int how, const sigset_t *set, sigset_t *oset);
LIGHTNING_EXPORT int lightning_zsh_sigsuspend(const sigset_t *mask);
LIGHTNING_EXPORT unsigned int lightning_zsh_alarm(unsigned int seconds);
LIGHTNING_EXPORT int lightning_zsh_getrusage(int who, struct rusage *r_usage);
LIGHTNING_EXPORT pid_t lightning_zsh_wait(int *status);
LIGHTNING_EXPORT pid_t lightning_zsh_waitpid(pid_t pid, int *status, int options);
LIGHTNING_EXPORT pid_t lightning_zsh_wait3(int *status, int options, struct rusage *rusage);

LIGHTNING_EXPORT char *lightning_zsh_getenv(const char *name);
LIGHTNING_EXPORT int lightning_zsh_setenv(const char *name, const char *value, int overwrite);
LIGHTNING_EXPORT int lightning_zsh_unsetenv(const char *name);
LIGHTNING_EXPORT int lightning_zsh_putenv(char *string);
extern LIGHTNING_EXPORT char **lightning_zsh_environ;

LIGHTNING_EXPORT void lightning_zsh_deliver_pending_signals(void);

/* Built-in xterm-256color termcap implementation (avoids libncurses dependency/collisions) */
LIGHTNING_EXPORT int lightning_zsh_tgetent(char *bp, char *name);
LIGHTNING_EXPORT int lightning_zsh_tgetnum(char *id);
LIGHTNING_EXPORT int lightning_zsh_tgetflag(char *id);
LIGHTNING_EXPORT char *lightning_zsh_tgetstr(char *id, char **area);
LIGHTNING_EXPORT char *lightning_zsh_tgoto(const char *cap, int col, int row);
LIGHTNING_EXPORT int lightning_zsh_tputs(char *cp, int affcnt, int (*outc)(int));
extern LIGHTNING_EXPORT char lightning_zsh_PC;
extern LIGHTNING_EXPORT char *lightning_zsh_BC;
extern LIGHTNING_EXPORT char *lightning_zsh_UP;
extern LIGHTNING_EXPORT short lightning_zsh_ospeed;

#ifdef __cplusplus
}
#endif

/* Inside zsh compilation units (NOT inside lightning_zsh_shim.c): */
#ifndef LIGHTNING_ZSH_SHIM_IMPL

/* Isolate all zsh mutable globals and static locals into per-slot resettable sections */
# if defined(__APPLE__)
#  if defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 0
#   pragma clang section data="__DATA,__zsh_d0" bss="__DATA,__zsh_b0"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 1
#   pragma clang section data="__DATA,__zsh_d1" bss="__DATA,__zsh_b1"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 2
#   pragma clang section data="__DATA,__zsh_d2" bss="__DATA,__zsh_b2"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 3
#   pragma clang section data="__DATA,__zsh_d3" bss="__DATA,__zsh_b3"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 4
#   pragma clang section data="__DATA,__zsh_d4" bss="__DATA,__zsh_b4"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 5
#   pragma clang section data="__DATA,__zsh_d5" bss="__DATA,__zsh_b5"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 6
#   pragma clang section data="__DATA,__zsh_d6" bss="__DATA,__zsh_b6"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 7
#   pragma clang section data="__DATA,__zsh_d7" bss="__DATA,__zsh_b7"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 8
#   pragma clang section data="__DATA,__zsh_d8" bss="__DATA,__zsh_b8"
#  else
#   pragma clang section data="__DATA,__zsh_data" bss="__DATA,__zsh_bss"
#  endif
# elif defined(__ELF__)
#  if defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 0
#   pragma clang section data="zsh_d0" bss="zsh_b0"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 1
#   pragma clang section data="zsh_d1" bss="zsh_b1"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 2
#   pragma clang section data="zsh_d2" bss="zsh_b2"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 3
#   pragma clang section data="zsh_d3" bss="zsh_b3"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 4
#   pragma clang section data="zsh_d4" bss="zsh_b4"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 5
#   pragma clang section data="zsh_d5" bss="zsh_b5"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 6
#   pragma clang section data="zsh_d6" bss="zsh_b6"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 7
#   pragma clang section data="zsh_d7" bss="zsh_b7"
#  elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 8
#   pragma clang section data="zsh_d8" bss="zsh_b8"
#  else
#   pragma clang section data="zsh_data" bss="zsh_bss"
#  endif
# endif

/* Redirect standard heap & environment calls */
# define malloc(sz) lightning_zsh_malloc(sz)
# define calloc(n, sz) lightning_zsh_calloc((n), (sz))
# define realloc(p, sz) lightning_zsh_realloc((p), (sz))
# define free(p) lightning_zsh_free(p)
# define strdup(s) lightning_zsh_strdup(s)

# define environ lightning_zsh_environ
# define getenv(n) lightning_zsh_getenv(n)
# define setenv(n, v, o) lightning_zsh_setenv((n), (v), (o))
# define unsetenv(n) lightning_zsh_unsetenv(n)
# define putenv(s) lightning_zsh_putenv(s)

/* Redirect process exit & signals */
# define exit(c) lightning_zsh_exit(c)
# define _exit(c) lightning_zsh_exit(c)

# define getpid() lightning_zsh_getpid()
# define getppid() lightning_zsh_getppid()
# define getpgrp() lightning_zsh_getpgrp()
# define getpgid(p) lightning_zsh_getpgid(p)
# define setpgid(p, g) lightning_zsh_setpgid((p), (g))
# define setsid() lightning_zsh_setsid()
# define getsid(p) lightning_zsh_getsid(p)
# define kill(p, s) lightning_zsh_kill((p), (s))
# define killpg(p, s) lightning_zsh_killpg((p), (s))
# define sigaction(s, a, o) lightning_zsh_sigaction((s), (a), (o))
# define sigprocmask(h, s, o) lightning_zsh_sigprocmask((h), (s), (o))
# define sigsuspend(m) lightning_zsh_sigsuspend(m)
# define alarm(s) lightning_zsh_alarm(s)
# define getrusage(w, r) lightning_zsh_getrusage((w), (r))
# define wait(s) lightning_zsh_wait(s)
# define waitpid(p, s, o) lightning_zsh_waitpid((p), (s), (o))
# define wait3(s, o, r) lightning_zsh_wait3((s), (o), (r))

/* Redirect FDs, PTYs, and FILE* streams */
# define open(p, ...) lightning_zsh_open((p), __VA_ARGS__)
# define creat(p, m) lightning_zsh_creat((p), (m))
# define close(fd) lightning_zsh_close(fd)
# define dup(fd) lightning_zsh_dup(fd)
# define dup2(o, n) lightning_zsh_dup2((o), (n))
# define pipe(p) lightning_zsh_pipe(p)
# define read(fd, b, c) lightning_zsh_read((fd), (b), (c))
# define write(fd, b, c) lightning_zsh_write((fd), (b), (c))
# define lseek(fd, o, w) lightning_zsh_lseek((fd), (o), (w))
# define fcntl(fd, ...) lightning_zsh_fcntl((fd), __VA_ARGS__)
# define ioctl(fd, ...) lightning_zsh_ioctl((fd), __VA_ARGS__)
# define select(n, r, w, e, t) lightning_zsh_select((n), (r), (w), (e), (t))
# define poll(f, n, t) lightning_zsh_poll((f), (n), (t))

# undef stdin
# undef stdout
# undef stderr
# define stdin (lightning_zsh_stdin())
# define stdout (lightning_zsh_stdout())
# define stderr (lightning_zsh_stderr())
# define fopen(p, m) lightning_zsh_fopen((p), (m))
# define fdopen(fd, m) lightning_zsh_fdopen((fd), (m))
# define fclose(fp) lightning_zsh_fclose(fp)
# undef fileno
# define fileno(fp) lightning_zsh_fileno(fp)
# undef printf
# define printf(...) fprintf(lightning_zsh_stdout(), __VA_ARGS__)
# undef vprintf
# define vprintf(fmt, ap) vfprintf(lightning_zsh_stdout(), (fmt), (ap))
# undef puts
# define puts(s) lightning_zsh_puts(s)
# undef putchar
# define putchar(c) fputc((c), lightning_zsh_stdout())
# undef getchar
# define getchar() fgetc(lightning_zsh_stdin())
# define perror(s) lightning_zsh_perror(s)

/* Redirect filesystem & directory calls */
# define chdir(p) lightning_zsh_chdir(p)
# define fchdir(fd) lightning_zsh_fchdir(fd)
# define getcwd(b, s) lightning_zsh_getcwd((b), (s))
# define stat(p, s) lightning_zsh_stat((p), (s))
# define lstat(p, s) lightning_zsh_lstat((p), (s))
# define fstat(f, s) lightning_zsh_fstat((f), (s))
# define access(p, m) lightning_zsh_access((p), (m))
# define opendir(p) lightning_zsh_opendir(p)
# define unlink(p) lightning_zsh_unlink(p)
# define mkdir(p, m) lightning_zsh_mkdir((p), (m))
# define rmdir(p) lightning_zsh_rmdir(p)
# define rename(o, n) lightning_zsh_rename((o), (n))
# define symlink(t, l) lightning_zsh_symlink((t), (l))
# define link(o, n) lightning_zsh_link((o), (n))
# define readlink(p, b, s) lightning_zsh_readlink((p), (b), (s))
# define chmod(p, m) lightning_zsh_chmod((p), (m))
# define fchmod(f, m) lightning_zsh_fchmod((f), (m))
# define chown(p, o, g) lightning_zsh_chown((p), (o), (g))
# define lchown(p, o, g) lightning_zsh_lchown((p), (o), (g))
# define fchown(f, o, g) lightning_zsh_fchown((f), (o), (g))
# define utimes(p, t) lightning_zsh_utimes((p), (t))
# define realpath(p, r) lightning_zsh_realpath((p), (r))
# define mkstemp(t) lightning_zsh_mkstemp(t)
# define pathconf(p, n) lightning_zsh_pathconf((p), (n))
# define sysconf(n) lightning_zsh_sysconf(n)
# define truncate(p, l) lightning_zsh_truncate((p), (l))
# define ftruncate(f, l) lightning_zsh_ftruncate((f), (l))
# ifdef HAVE_GETXATTR
#  define getxattr(p, ...) lightning_zsh_getxattr((p), __VA_ARGS__)
# endif

/* Redirect TTY calls */
# define isatty(fd) lightning_zsh_isatty(fd)
# define ttyname(fd) lightning_zsh_ttyname(fd)
# define tcgetattr(fd, t) lightning_zsh_tcgetattr((fd), (t))
# define tcsetattr(fd, a, t) lightning_zsh_tcsetattr((fd), (a), (t))
# define tcgetpgrp(fd) lightning_zsh_tcgetpgrp(fd)
# define tcsetpgrp(fd, p) lightning_zsh_tcsetpgrp((fd), (p))

/* Redirect Termcap calls */
# define tgetent lightning_zsh_tgetent
# define tgetnum lightning_zsh_tgetnum
# define tgetflag lightning_zsh_tgetflag
# define tgetstr lightning_zsh_tgetstr
# define tgoto lightning_zsh_tgoto
# define tputs lightning_zsh_tputs
# define PC lightning_zsh_PC
# define BC lightning_zsh_BC
# define UP lightning_zsh_UP
# define ospeed lightning_zsh_ospeed

#endif /* !LIGHTNING_ZSH_SHIM_IMPL */
#endif /* LIGHTNING_ZSH_SHIM_H */
