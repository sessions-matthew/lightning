#ifndef LIGHTNING_TOYBOX_SHIM_H
#define LIGHTNING_TOYBOX_SHIM_H

/* Included by toys.h AFTER all system headers and generated/config.h */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <locale.h>
#include <poll.h>
#include <regex.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <utime.h>

#if defined(__APPLE__) && __has_include(<sys/xattr.h>)
# include <sys/xattr.h>
#endif
#if defined(__linux__) && __has_include(<sys/xattr.h>)
# include <sys/xattr.h>
#endif

#if defined(__GNUC__) || defined(__clang__)
# define LTB_EXPORT __attribute__((visibility("default")))
#else
# define LTB_EXPORT
#endif

typedef struct LightningToyboxCallbacks {
    void *ctx;
    int (*spawn_cmd)(
        void *ctx,
        const char *prog,
        const char *const *argv,
        const char *const *envp,
        const char *cwd,
        int stdin_fd,
        int stdout_fd,
        int stderr_fd,
        int *out_errno
    );
    int (*wait_cmd)(void *ctx, int pid, int *status_out, int options);
    int (*kill_cmd)(void *ctx, int pid, int sig);
} LightningToyboxCallbacks;

#ifdef __cplusplus
extern "C" {
#endif

/* Public C-ABI entrypoints exported to Zig (`src/ui/native_toybox.zig`) */
LTB_EXPORT int lightning_toybox_has_applet(const char *name);
LTB_EXPORT int lightning_toybox_applet_count(void);
LTB_EXPORT const char *lightning_toybox_applet_name(int index);
LTB_EXPORT int lightning_toybox_run(
    int argc,
    char **argv,
    char **envp,
    const char *cwd,
    int stdin_fd,
    int stdout_fd,
    int stderr_fd,
    int is_tty,
    int tty_rows,
    int tty_cols,
    const char *tmpdir,
    const char *zsh_bin_dir,
    const volatile uint8_t *cancel_flag,
    const LightningToyboxCallbacks *callbacks
);

/* Shim hooks called by patched Toybox files */
void ltb_abort_thread(int code) __attribute__((noreturn));
void ltb_apply_utf8_locale(void);
void ltb_xexec(char **argv) __attribute__((noreturn));
pid_t ltb_xpopen_setup(char **argv, int *pipes, void (*callback)(char **argv));
pid_t ltb_xargs_spawn(char **argv, int pass_stdin, int use_tty_if_redirected);
void ltb_execve_and_exit(const char *prog, char **argv, char **envp) __attribute__((noreturn));
char *ltb_xabspath(const char *path, int flags);
void ltb_reset_lib_tls(void);
extern _Thread_local unsigned ltb_tls_epoch;

/* Tracked heap & regex */
void *ltb_malloc(size_t size);
void *ltb_calloc(size_t count, size_t size);
void *ltb_realloc(void *ptr, size_t size);
void ltb_free(void *ptr);
char *ltb_strdup(const char *s);
char *ltb_strndup(const char *s, size_t n);
int ltb_asprintf(char **ret, const char *fmt, ...);
int ltb_vasprintf(char **ret, const char *fmt, va_list ap);
void *ltb_mmap(void *addr, size_t length, int prot, int flags, int vfd, off_t off);
int ltb_munmap(void *addr, size_t length);
int ltb_regcomp(regex_t *preg, const char *regex, int cflags);
void ltb_regfree(regex_t *preg);

/* Per-thread environment */
char ***ltb_environ_ptr(void);
char *ltb_getenv(const char *name);
int ltb_setenv(const char *name, const char *value, int overwrite);
int ltb_unsetenv(const char *name);
int ltb_putenv(char *string);

/* Per-thread stdio & descriptors */
FILE *ltb_stdin(void);
FILE *ltb_stdout(void);
FILE *ltb_stderr(void);
FILE *ltb_fopen(const char *path, const char *mode);
FILE *ltb_freopen(const char *path, const char *mode, FILE *stream);
FILE *ltb_fdopen(int vfd, const char *mode);
int ltb_fclose(FILE *fp);
int ltb_fflush(FILE *fp);
int ltb_fileno(FILE *fp);
int ltb_printf(const char *fmt, ...);
int ltb_vprintf(const char *fmt, va_list ap);
int ltb_puts(const char *s);
int ltb_putchar(int c);
int ltb_getchar(void);
void ltb_perror(const char *s);
int ltb_dprintf(int vfd, const char *fmt, ...);
int ltb_vdprintf(int vfd, const char *fmt, va_list ap);
ssize_t ltb_getline(char **lineptr, size_t *n, FILE *stream);
ssize_t ltb_getdelim(char **lineptr, size_t *n, int delim, FILE *stream);
FILE *ltb_popen(const char *command, const char *type);
int ltb_pclose(FILE *stream);

int ltb_open(const char *path, int oflag, ...);
int ltb_openat(int dirvfd, const char *path, int oflag, ...);
int ltb_creat(const char *path, mode_t mode);
int ltb_close(int vfd);
int ltb_dup(int oldvfd);
int ltb_dup2(int oldvfd, int newvfd);
int ltb_pipe(int pipefd[2]);
ssize_t ltb_read(int vfd, void *buf, size_t count);
ssize_t ltb_write(int vfd, const void *buf, size_t count);
ssize_t ltb_readv(int vfd, const struct iovec *iov, int iovcnt);
ssize_t ltb_writev(int vfd, const struct iovec *iov, int iovcnt);
off_t ltb_lseek(int vfd, off_t offset, int whence);
int ltb_fcntl(int vfd, int cmd, ...);
int ltb_ioctl(int vfd, unsigned long request, ...);
int ltb_poll(struct pollfd *fds, nfds_t nfds, int timeout);
int ltb_isatty(int vfd);
char *ltb_ttyname(int vfd);
int ltb_tcgetattr(int vfd, struct termios *t);
int ltb_tcsetattr(int vfd, int opt_actions, const struct termios *t);
int ltb_tcflush(int vfd, int queue_selector);

/* Filesystem, directory, and metadata calls */
int ltb_chdir(const char *path);
int ltb_fchdir(int vfd);
char *ltb_getcwd(char *buf, size_t size);
int ltb_stat(const char *path, struct stat *st);
int ltb_lstat(const char *path, struct stat *st);
int ltb_fstat(int vfd, struct stat *st);
int ltb_fstatat(int dirvfd, const char *path, struct stat *st, int flag);
int ltb_access(const char *path, int amode);
int ltb_faccessat(int dirvfd, const char *path, int amode, int flag);
DIR *ltb_opendir(const char *name);
DIR *ltb_fdopendir(int vfd);
struct dirent *ltb_readdir(DIR *dirp);
int ltb_closedir(DIR *dirp);
int ltb_unlink(const char *path);
int ltb_unlinkat(int dirvfd, const char *path, int flag);
int ltb_rmdir(const char *path);
int ltb_mkdir(const char *path, mode_t mode);
int ltb_mkdirat(int dirvfd, const char *path, mode_t mode);
int ltb_mkfifo(const char *path, mode_t mode);
int ltb_mknod(const char *path, mode_t mode, dev_t dev);
int ltb_rename(const char *oldpath, const char *newpath);
int ltb_renameat(int olddirvfd, const char *oldpath, int newdirvfd, const char *newpath);
int ltb_link(const char *oldpath, const char *newpath);
int ltb_linkat(int olddirvfd, const char *oldpath, int newdirvfd, const char *newpath, int flag);
int ltb_symlink(const char *target, const char *linkpath);
int ltb_symlinkat(const char *target, int newdirvfd, const char *linkpath);
ssize_t ltb_readlink(const char *path, char *buf, size_t bufsiz);
ssize_t ltb_readlinkat(int dirvfd, const char *path, char *buf, size_t bufsiz);
int ltb_chmod(const char *path, mode_t mode);
int ltb_fchmod(int vfd, mode_t mode);
int ltb_fchmodat(int dirvfd, const char *path, mode_t mode, int flag);
int ltb_chown(const char *path, uid_t owner, gid_t group);
int ltb_lchown(const char *path, uid_t owner, gid_t group);
int ltb_fchown(int vfd, uid_t owner, gid_t group);
int ltb_fchownat(int dirvfd, const char *path, uid_t owner, gid_t group, int flag);
int ltb_truncate(const char *path, off_t length);
int ltb_ftruncate(int vfd, off_t length);
int ltb_utime(const char *path, const struct utimbuf *times);
int ltb_utimes(const char *path, const struct timeval times[2]);
int ltb_utimensat(int dirvfd, const char *path, const struct timespec times[2], int flag);
int ltb_futimens(int vfd, const struct timespec times[2]);
int ltb_statvfs(const char *path, struct statvfs *buf);
int ltb_fstatvfs(int vfd, struct statvfs *buf);
int ltb_statfs(const char *path, struct statfs *buf);
int ltb_fstatfs(int vfd, struct statfs *buf);
char *ltb_realpath(const char *path, char *resolved_path);
int ltb_mkstemp(char *tmpl);
char *ltb_mkdtemp(char *tmpl);
int ltb_posix_fallocate(int vfd, off_t offset, off_t length);
int ltb_uname(struct utsname *uts);

/* Process, time, signal, misc virtual calls */
unsigned int ltb_sleep(unsigned int seconds);
int ltb_usleep(useconds_t usec);
int ltb_nanosleep(const struct timespec *req, struct timespec *rem);
int ltb_system(const char *cmd);
pid_t ltb_waitpid(pid_t pid, int *status, int options);
pid_t ltb_wait4(pid_t pid, int *status, int options, struct rusage *rusage);
int ltb_kill(pid_t pid, int sig);
void (*ltb_signal(int sig, void (*func)(int)))(int);
int ltb_sigaction(int sig, const struct sigaction *act, struct sigaction *oact);
mode_t ltb_umask(mode_t mask);
int ltb_sethostname(const char *name, size_t len);
int ltb_chroot(const char *path);
int ltb_setuid(uid_t uid);
int ltb_setgid(gid_t gid);
uid_t ltb_getuid(void);
uid_t ltb_geteuid(void);
gid_t ltb_getgid(void);
gid_t ltb_getegid(void);

#ifdef __cplusplus
}
#endif

/* Inside Toybox translation units (NOT inside lightning_toybox_shim.c): */
#ifndef LIGHTNING_TOYBOX_SHIM_IMPL

/* Heap & regex redirections (object-like where function pointers are passed) */
# define malloc ltb_malloc
# define calloc ltb_calloc
# define realloc ltb_realloc
# define free ltb_free
# define strdup ltb_strdup
# define strndup ltb_strndup
# undef asprintf
# define asprintf ltb_asprintf
# undef vasprintf
# define vasprintf ltb_vasprintf
# define mmap(a, l, p, f, fd, o) ltb_mmap((a), (l), (p), (f), (fd), (o))
# define munmap(a, l) ltb_munmap((a), (l))
# define regcomp(p, r, c) ltb_regcomp((p), (r), (c))
# define regfree(p) ltb_regfree(p)

/* Environment */
# undef environ
# define environ (*ltb_environ_ptr())
# define getenv(n) ltb_getenv(n)
# define setenv(n, v, o) ltb_setenv((n), (v), (o))
# define unsetenv(n) ltb_unsetenv(n)
# define putenv(s) ltb_putenv(s)

/* Stdio & FILE* */
# undef stdin
# undef stdout
# undef stderr
# define stdin (ltb_stdin())
# define stdout (ltb_stdout())
# define stderr (ltb_stderr())
# define fopen ltb_fopen
# define freopen(p, m, s) ltb_freopen((p), (m), (s))
# define fdopen(f, m) ltb_fdopen((f), (m))
# define fclose ltb_fclose
# define fflush(fp) ltb_fflush(fp)
# undef fileno
# define fileno(fp) ltb_fileno(fp)
# undef printf
# define printf(...) ltb_printf(__VA_ARGS__)
# undef vprintf
# define vprintf(fmt, ap) ltb_vprintf((fmt), (ap))
# undef puts
# define puts(s) ltb_puts(s)
# undef putchar
# define putchar(c) ltb_putchar(c)
# undef getchar
# define getchar() ltb_getchar()
# define perror(s) ltb_perror(s)
# undef dprintf
# define dprintf(fd, ...) ltb_dprintf((fd), __VA_ARGS__)
# undef vdprintf
# define vdprintf(fd, fmt, ap) ltb_vdprintf((fd), (fmt), (ap))
# define getline(lp, np, fp) ltb_getline((lp), (np), (fp))
# define getdelim(lp, np, d, fp) ltb_getdelim((lp), (np), (d), (fp))
# define popen ltb_popen
# define pclose ltb_pclose

/* File descriptors */
# define open(p, ...) ltb_open((p), __VA_ARGS__)
# define openat(d, p, ...) ltb_openat((d), (p), __VA_ARGS__)
# define creat(p, m) ltb_creat((p), (m))
# define close(fd) ltb_close(fd)
# define dup(fd) ltb_dup(fd)
# define dup2(o, n) ltb_dup2((o), (n))
# define pipe(p) ltb_pipe(p)
# define read(fd, b, c) ltb_read((fd), (b), (c))
# define write(fd, b, c) ltb_write((fd), (b), (c))
# define readv(fd, i, c) ltb_readv((fd), (i), (c))
# define writev(fd, i, c) ltb_writev((fd), (i), (c))
# define lseek(fd, o, w) ltb_lseek((fd), (o), (w))
# define fcntl(fd, ...) ltb_fcntl((fd), __VA_ARGS__)
# define ioctl(fd, ...) ltb_ioctl((fd), __VA_ARGS__)
# define poll(f, n, t) ltb_poll((f), (n), (t))
# define isatty(fd) ltb_isatty(fd)
# define ttyname(fd) ltb_ttyname(fd)
# define tcgetattr(fd, t) ltb_tcgetattr((fd), (t))
# define tcsetattr(fd, a, t) ltb_tcsetattr((fd), (a), (t))
# define tcflush(fd, q) ltb_tcflush((fd), (q))

/* Filesystem, directory & path operations (function-like where struct names or locals exist) */
# define chdir(p) ltb_chdir(p)
# define fchdir(fd) ltb_fchdir(fd)
# define getcwd(b, s) ltb_getcwd((b), (s))
# define stat(p, s) ltb_stat((p), (s))
# define lstat(p, s) ltb_lstat((p), (s))
# define fstat(f, s) ltb_fstat((f), (s))
# define fstatat(d, p, s, f) ltb_fstatat((d), (p), (s), (f))
# define access(p, m) ltb_access((p), (m))
# define faccessat(d, p, m, f) ltb_faccessat((d), (p), (m), (f))
# define opendir(p) ltb_opendir(p)
# define fdopendir(f) ltb_fdopendir(f)
# define readdir(d) ltb_readdir(d)
# define closedir(d) ltb_closedir(d)
# define unlink(p) ltb_unlink(p)
# define unlinkat(d, p, f) ltb_unlinkat((d), (p), (f))
# define rmdir(p) ltb_rmdir(p)
# define mkdir(p, m) ltb_mkdir((p), (m))
# define mkdirat(d, p, m) ltb_mkdirat((d), (p), (m))
# define mkfifo(p, m) ltb_mkfifo((p), (m))
# define mknod(p, m, d) ltb_mknod((p), (m), (d))
# define rename(o, n) ltb_rename((o), (n))
# define renameat(od, o, nd, n) ltb_renameat((od), (o), (nd), (n))
# define link(o, n) ltb_link((o), (n))
# define linkat(od, o, nd, n, f) ltb_linkat((od), (o), (nd), (n), (f))
# define symlink(t, l) ltb_symlink((t), (l))
# define symlinkat(t, nd, l) ltb_symlinkat((t), (nd), (l))
# define readlink(p, b, s) ltb_readlink((p), (b), (s))
# define readlinkat(d, p, b, s) ltb_readlinkat((d), (p), (b), (s))
# define chmod(p, m) ltb_chmod((p), (m))
# define fchmod(f, m) ltb_fchmod((f), (m))
# define fchmodat(d, p, m, f) ltb_fchmodat((d), (p), (m), (f))
# define chown(p, o, g) ltb_chown((p), (o), (g))
# define lchown(p, o, g) ltb_lchown((p), (o), (g))
# define fchown(f, o, g) ltb_fchown((f), (o), (g))
# define fchownat(d, p, o, g, f) ltb_fchownat((d), (p), (o), (g), (f))
# define truncate(p, l) ltb_truncate((p), (l))
# define ftruncate(f, l) ltb_ftruncate((f), (l))
# define utime(p, t) ltb_utime((p), (t))
# define utimes(p, t) ltb_utimes((p), (t))
# define utimensat(d, p, t, f) ltb_utimensat((d), (p), (t), (f))
# define futimens(f, t) ltb_futimens((f), (t))
# define statvfs(p, b) ltb_statvfs((p), (b))
# define fstatvfs(f, b) ltb_fstatvfs((f), (b))
# define statfs(p, b) ltb_statfs((p), (b))
# define fstatfs(f, b) ltb_fstatfs((f), (b))
# define realpath(p, r) ltb_realpath((p), (r))
# define mkstemp(t) ltb_mkstemp(t)
# define mkdtemp(t) ltb_mkdtemp(t)
# define uname(u) ltb_uname(u)

/* Process, signals, timing & cancellation */
# define sleep(s) ltb_sleep(s)
# define usleep(u) ltb_usleep(u)
# define nanosleep(r, m) ltb_nanosleep((r), (m))
# define system(c) ltb_system(c)
# define waitpid(p, s, o) ltb_waitpid((p), (s), (o))
# define wait4(p, s, o, r) ltb_wait4((p), (s), (o), (r))
# define kill(p, s) ltb_kill((p), (s))
# define signal(s, f) ltb_signal((s), (f))
# define sigaction(s, a, o) ltb_sigaction((s), (a), (o))
# define umask(m) ltb_umask(m)
# define sethostname(n, l) ltb_sethostname((n), (l))
# define chroot(p) ltb_chroot(p)
# define setuid(u) ltb_setuid(u)
# define setgid(g) ltb_setgid(g)
# define getuid() ltb_getuid()
# define geteuid() ltb_geteuid()
# define getgid() ltb_getgid()
# define getegid() ltb_getegid()

/* Virtual exit (if any applet calls exit()) */
# define exit(c) ltb_abort_thread(c)

#endif /* !LIGHTNING_TOYBOX_SHIM_IMPL */
#endif /* LIGHTNING_TOYBOX_SHIM_H */
