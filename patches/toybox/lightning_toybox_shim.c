#define LIGHTNING_TOYBOX_SHIM_IMPL 1

#include "toys.h"

#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <langinfo.h>
#include <limits.h>
#include <locale.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <regex.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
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

#if defined(__APPLE__)
# include <TargetConditionals.h>
# if __has_include(<xlocale.h>)
#  include <xlocale.h>
# endif
#endif

extern int ltb_toybox_main_entry(int argc, char *argv[]);
extern void ltb_reset_lib_tls(void);
extern const int ltb_toy_list_count;

/* =========================================================================
 * Constants & Per-Thread Context
 * ========================================================================= */

#define LTB_MAX_VFDS      128
#define LTB_MAX_MMAPS     128
#define LTB_MAX_REGEXES   256
#define LTB_MAX_FILES     128
#define LTB_MAX_DIRS      64
#define LTB_MAX_REENTRY   32
#define LTB_MAX_POPENS    32
#define LTB_ALLOC_MAGIC   0x4C5442415A593031ULL /* "LTBAZY01" */

typedef struct LtbAllocHdr {
    struct LtbAllocHdr *prev;
    struct LtbAllocHdr *next;
    uint64_t magic;
    size_t size;
} LtbAllocHdr; /* 32 bytes on LP64, preserves 16-byte alignment */

typedef struct LtbVfd {
    int real_fd;
    int in_use;
    int is_tty;
    char *dir_path;
} LtbVfd;

typedef struct LtbFileRec {
    FILE *fp;
    int vfd;
    int in_use;
    int close_vfd_on_fclose;
} LtbFileRec;

typedef struct LtbMmapRec {
    void *addr;
    size_t len;
    int in_use;
} LtbMmapRec;

typedef struct LtbRegexRec {
    regex_t *preg;
    int in_use;
} LtbRegexRec;

typedef struct LtbPopenRec {
    FILE *fp;
    int pid;
    int in_use;
} LtbPopenRec;

typedef struct LtbLocalChild {
    int pid;
    int done;
    int status;
    pthread_t thr;
    int joined;
    int stdin_fd;
    int stdout_fd;
    int stderr_fd;
    char *cwd;
    char **argv;
    int argc;
    char **envp;
    int is_tty;
    int tty_rows;
    int tty_cols;
    char *tmpdir;
    char *zsh_bin_dir;
    const volatile uint8_t *cancel_flag;
    LightningToyboxCallbacks cb;
    int has_cb;
    struct LtbLocalChild *next;
} LtbLocalChild;

typedef struct LtbThreadCtx {
    LtbAllocHdr *alloc_head;
    LtbMmapRec mmaps[LTB_MAX_MMAPS];
    LtbRegexRec regexes[LTB_MAX_REGEXES];

    LtbVfd vfds[LTB_MAX_VFDS];
    LtbFileRec files[LTB_MAX_FILES];
    DIR *dirs[LTB_MAX_DIRS];
    LtbPopenRec popens[LTB_MAX_POPENS];

    FILE *tls_stdin;
    FILE *tls_stdout;
    FILE *tls_stderr;

    char **env_vec;
    int env_cap;
    int env_count;

    char cwd[PATH_MAX];
    char tmpdir[PATH_MAX];
    char zsh_bin_dir[PATH_MAX];
    char dev_fd_path[64];

    struct termios termios_state;
    int is_tty;
    int tty_rows;
    int tty_cols;
    mode_t umask_val;

    const volatile uint8_t *cancel_flag;
    LightningToyboxCallbacks cb;
    int has_cb;

    sigjmp_buf top_jmp;
    int has_top_jmp;
    int broken_pipe;
    int exiting;
    int is_nommu_reentry;

    pthread_mutex_t child_mu;
    LtbLocalChild *local_children;
    int next_local_pid;
} LtbThreadCtx;

static _Thread_local LtbThreadCtx *g_tls = NULL;
_Thread_local unsigned ltb_tls_epoch = 1;

/* =========================================================================
 * UTF-8 Locale Initialization (Once Per Process, Zero Leak)
 * ========================================================================= */

static pthread_once_t g_utf8_once = PTHREAD_ONCE_INIT;
#if defined(__APPLE__) || defined(__linux__)
static locale_t g_utf8_loc = (locale_t)0;
#endif

static void init_utf8_locale_once(void) {
#if defined(__APPLE__) || defined(__linux__)
    g_utf8_loc = newlocale(LC_CTYPE_MASK, "C.UTF-8", (locale_t)0);
    if (!g_utf8_loc) g_utf8_loc = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", (locale_t)0);
    if (!g_utf8_loc) g_utf8_loc = newlocale(LC_CTYPE_MASK, "UTF-8", (locale_t)0);
#endif
}

void ltb_apply_utf8_locale(void) {
    (void)pthread_once(&g_utf8_once, init_utf8_locale_once);
#if defined(__APPLE__) || defined(__linux__)
    if (g_utf8_loc) uselocale(g_utf8_loc);
#endif
}

/* =========================================================================
 * Cancellation & Exit Helpers
 * ========================================================================= */

static void ltb_check_cancel(void) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx || ctx->exiting) return;
    if (ctx->cancel_flag && *ctx->cancel_flag != 0) {
        ctx->exiting = 1;
        toys.exitval = (char)130;
        if (toys.rebound) {
            sigjmp_buf *jb = toys.rebound;
            toys.rebound = NULL;
            siglongjmp(*jb, 1);
        }
        if (ctx->has_top_jmp) siglongjmp(ctx->top_jmp, 1);
    }
}

void ltb_abort_thread(int code) {
    LtbThreadCtx *ctx = g_tls;
    toys.exitval = (char)(code & 0xff);
    if (toys.rebound) {
        sigjmp_buf *jb = toys.rebound;
        toys.rebound = NULL;
        siglongjmp(*jb, 1);
    }
    if (ctx && ctx->has_top_jmp) {
        siglongjmp(ctx->top_jmp, 1);
    }
    abort();
}

static void ltb_on_epipe(void) {
    LtbThreadCtx *ctx = g_tls;
    if (ctx) {
        ctx->broken_pipe = 1;
        toys.exitval = (char)141;
        if (ctx->has_top_jmp) {
            toys.rebound = NULL;
            siglongjmp(ctx->top_jmp, 1);
        }
    }
}

/* =========================================================================
 * Tracked Heap, mmap & regex
 * ========================================================================= */

static void *raw_malloc_checked(size_t sz) {
    void *p = malloc(sz ? sz : 1);
    return p;
}

void *ltb_malloc(size_t size) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return malloc(size ? size : 1);
    size_t req = size ? size : 1;
    if (req > SIZE_MAX - sizeof(LtbAllocHdr)) {
        errno = ENOMEM;
        return NULL;
    }
    LtbAllocHdr *hdr = (LtbAllocHdr *)malloc(sizeof(LtbAllocHdr) + req);
    if (!hdr) return NULL;
    hdr->magic = LTB_ALLOC_MAGIC;
    hdr->size = size;
    hdr->prev = NULL;
    hdr->next = ctx->alloc_head;
    if (ctx->alloc_head) ctx->alloc_head->prev = hdr;
    ctx->alloc_head = hdr;
    return (void *)(hdr + 1);
}

void *ltb_calloc(size_t count, size_t size) {
    if (count && size > SIZE_MAX / count) {
        errno = ENOMEM;
        return NULL;
    }
    size_t total = count * size;
    void *p = ltb_malloc(total ? total : 1);
    if (p) memset(p, 0, total ? total : 1);
    return p;
}

void *ltb_realloc(void *ptr, size_t size) {
    LtbThreadCtx *ctx = g_tls;
    if (!ptr) return ltb_malloc(size);
    if (!ctx) return realloc(ptr, size ? size : 1);
    LtbAllocHdr *old_hdr = ((LtbAllocHdr *)ptr) - 1;
    if (old_hdr->magic != LTB_ALLOC_MAGIC) {
        /* Fallback: copy from unknown buffer size or realloc directly */
        return realloc(ptr, size ? size : 1);
    }
    size_t req = size ? size : 1;
    if (req > SIZE_MAX - sizeof(LtbAllocHdr)) {
        errno = ENOMEM;
        return NULL;
    }
    /* Check if any tracked regex_t lives at ptr before reallocating?
       Caller wouldn't realloc an active regex_t; handle standard block. */
    LtbAllocHdr *prev = old_hdr->prev;
    LtbAllocHdr *next = old_hdr->next;
    LtbAllocHdr *new_hdr = (LtbAllocHdr *)realloc(old_hdr, sizeof(LtbAllocHdr) + req);
    if (!new_hdr) return NULL;
    new_hdr->size = size;
    if (prev) prev->next = new_hdr;
    else ctx->alloc_head = new_hdr;
    if (next) next->prev = new_hdr;
    return (void *)(new_hdr + 1);
}

static void untrack_regex_in_block(LtbThreadCtx *ctx, const void *ptr, size_t size) {
    if (!ctx || size < sizeof(regex_t)) return;
    uintptr_t start = (uintptr_t)ptr;
    uintptr_t end = start + size;
    for (int i = 0; i < LTB_MAX_REGEXES; i++) {
        if (!ctx->regexes[i].in_use) continue;
        uintptr_t rp = (uintptr_t)ctx->regexes[i].preg;
        if (rp >= start && rp + sizeof(regex_t) <= end) {
            ctx->regexes[i].in_use = 0;
            ctx->regexes[i].preg = NULL;
        }
    }
}

void ltb_free(void *ptr) {
    if (!ptr) return;
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) {
        free(ptr);
        return;
    }
    LtbAllocHdr *hdr = ((LtbAllocHdr *)ptr) - 1;
    if (hdr->magic != LTB_ALLOC_MAGIC) {
        free(ptr);
        return;
    }
    untrack_regex_in_block(ctx, ptr, hdr->size);
    if (hdr->prev) hdr->prev->next = hdr->next;
    else ctx->alloc_head = hdr->next;
    if (hdr->next) hdr->next->prev = hdr->prev;
    hdr->magic = 0;
    free(hdr);
}

char *ltb_strdup(const char *s) {
    if (!s) return NULL;
    size_t len = strlen(s) + 1;
    char *d = (char *)ltb_malloc(len);
    if (d) memcpy(d, s, len);
    return d;
}

char *ltb_strndup(const char *s, size_t n) {
    if (!s) return NULL;
    size_t len = strnlen(s, n);
    char *d = (char *)ltb_malloc(len + 1);
    if (!d) return NULL;
    memcpy(d, s, len);
    d[len] = 0;
    return d;
}

int ltb_vasprintf(char **ret, const char *fmt, va_list ap) {
    va_list ap2;
    va_copy(ap2, ap);
    int n = vsnprintf(NULL, 0, fmt, ap2);
    va_end(ap2);
    if (n < 0) {
        *ret = NULL;
        return -1;
    }
    char *buf = (char *)ltb_malloc((size_t)n + 1);
    if (!buf) {
        *ret = NULL;
        return -1;
    }
    vsnprintf(buf, (size_t)n + 1, fmt, ap);
    *ret = buf;
    return n;
}

int ltb_asprintf(char **ret, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int r = ltb_vasprintf(ret, fmt, ap);
    va_end(ap);
    return r;
}

static int vfd_get_real(LtbThreadCtx *ctx, int vfd, int *out_is_tty, const char **out_dir);

void *ltb_mmap(void *addr, size_t length, int prot, int flags, int vfd, off_t off) {
    int real_fd = vfd;
    if (vfd >= 0) {
        real_fd = vfd_get_real(g_tls, vfd, NULL, NULL);
        if (real_fd < 0) return MAP_FAILED;
    }
    void *p = mmap(addr, length, prot, flags, real_fd, off);
    if (p != MAP_FAILED && g_tls) {
        for (int i = 0; i < LTB_MAX_MMAPS; i++) {
            if (!g_tls->mmaps[i].in_use) {
                g_tls->mmaps[i].in_use = 1;
                g_tls->mmaps[i].addr = p;
                g_tls->mmaps[i].len = length;
                break;
            }
        }
    }
    return p;
}

int ltb_munmap(void *addr, size_t length) {
    if (g_tls) {
        for (int i = 0; i < LTB_MAX_MMAPS; i++) {
            if (g_tls->mmaps[i].in_use && g_tls->mmaps[i].addr == addr) {
                g_tls->mmaps[i].in_use = 0;
                g_tls->mmaps[i].addr = NULL;
                g_tls->mmaps[i].len = 0;
                break;
            }
        }
    }
    return munmap(addr, length);
}

int ltb_regcomp(regex_t *preg, const char *regex, int cflags) {
    int rc = regcomp(preg, regex, cflags);
    if (rc == 0 && g_tls) {
        for (int i = 0; i < LTB_MAX_REGEXES; i++) {
            if (g_tls->regexes[i].in_use && g_tls->regexes[i].preg == preg) return 0;
        }
        for (int i = 0; i < LTB_MAX_REGEXES; i++) {
            if (!g_tls->regexes[i].in_use) {
                g_tls->regexes[i].in_use = 1;
                g_tls->regexes[i].preg = preg;
                break;
            }
        }
    }
    return rc;
}

void ltb_regfree(regex_t *preg) {
    if (!preg) return;
    if (g_tls) {
        for (int i = 0; i < LTB_MAX_REGEXES; i++) {
            if (g_tls->regexes[i].in_use && g_tls->regexes[i].preg == preg) {
                g_tls->regexes[i].in_use = 0;
                g_tls->regexes[i].preg = NULL;
                break;
            }
        }
    }
    regfree(preg);
}

static void cleanup_heap_and_resources(LtbThreadCtx *ctx) {
    /* 1. Close tracked stdio FILE*s first (they may reference tracked setvbuf buffers) */
    for (int i = 0; i < LTB_MAX_FILES; i++) {
        if (ctx->files[i].in_use && ctx->files[i].fp) {
            fflush(ctx->files[i].fp);
            fclose(ctx->files[i].fp);
            ctx->files[i].in_use = 0;
            ctx->files[i].fp = NULL;
        }
    }
    if (ctx->tls_stdout) {
        fflush(ctx->tls_stdout);
        fclose(ctx->tls_stdout);
        ctx->tls_stdout = NULL;
    }
    if (ctx->tls_stderr) {
        fflush(ctx->tls_stderr);
        fclose(ctx->tls_stderr);
        ctx->tls_stderr = NULL;
    }
    if (ctx->tls_stdin) {
        fclose(ctx->tls_stdin);
        ctx->tls_stdin = NULL;
    }

    /* 2. Close tracked DIR* handles */
    for (int i = 0; i < LTB_MAX_DIRS; i++) {
        if (ctx->dirs[i]) {
            closedir(ctx->dirs[i]);
            ctx->dirs[i] = NULL;
        }
    }

    /* 3. Close remaining open VFDs */
    for (int i = 0; i < LTB_MAX_VFDS; i++) {
        if (ctx->vfds[i].in_use) {
            if (ctx->vfds[i].real_fd >= 0) close(ctx->vfds[i].real_fd);
            if (ctx->vfds[i].dir_path) free(ctx->vfds[i].dir_path);
            ctx->vfds[i].in_use = 0;
            ctx->vfds[i].real_fd = -1;
            ctx->vfds[i].dir_path = NULL;
        }
    }

    /* 4. Free any still-registered regex_t before freeing their backing blocks */
    for (int i = 0; i < LTB_MAX_REGEXES; i++) {
        if (ctx->regexes[i].in_use && ctx->regexes[i].preg) {
            regfree(ctx->regexes[i].preg);
            ctx->regexes[i].in_use = 0;
            ctx->regexes[i].preg = NULL;
        }
    }

    /* 5. Unmap remaining mmaps */
    for (int i = 0; i < LTB_MAX_MMAPS; i++) {
        if (ctx->mmaps[i].in_use && ctx->mmaps[i].addr) {
            munmap(ctx->mmaps[i].addr, ctx->mmaps[i].len);
            ctx->mmaps[i].in_use = 0;
            ctx->mmaps[i].addr = NULL;
        }
    }

    /* 6. Sweep tracked heap */
    LtbAllocHdr *cur = ctx->alloc_head;
    ctx->alloc_head = NULL;
    while (cur) {
        LtbAllocHdr *next = cur->next;
        cur->magic = 0;
        free(cur);
        cur = next;
    }

    /* 7. Free raw environment array */
    if (ctx->env_vec) {
        for (int i = 0; i < ctx->env_count; i++) {
            free(ctx->env_vec[i]);
        }
        free(ctx->env_vec);
        ctx->env_vec = NULL;
        ctx->env_cap = 0;
        ctx->env_count = 0;
    }

    /* 8. Reset cached TLS statics inside lib/lib.c */
    ltb_reset_lib_tls();
    ltb_tls_epoch++;
}

/* =========================================================================
 * Per-Thread Environment
 * ========================================================================= */

static void env_init_from(LtbThreadCtx *ctx, char **envp) {
    int count = 0;
    if (envp) {
        while (envp[count]) count++;
    }
    int cap = count + 32;
    ctx->env_vec = (char **)calloc((size_t)cap + 1, sizeof(char *));
    ctx->env_cap = cap;
    ctx->env_count = 0;
    if (!ctx->env_vec) return;
    if (envp) {
        for (int i = 0; i < count; i++) {
            ctx->env_vec[ctx->env_count++] = strdup(envp[i]);
        }
    }
    ctx->env_vec[ctx->env_count] = NULL;
}

static int find_env_idx(LtbThreadCtx *ctx, const char *name, size_t nlen) {
    if (!ctx || !ctx->env_vec) return -1;
    for (int i = 0; i < ctx->env_count; i++) {
        const char *e = ctx->env_vec[i];
        if (e && strncmp(e, name, nlen) == 0 && e[nlen] == '=') return i;
    }
    return -1;
}

static int env_set_kv(LtbThreadCtx *ctx, const char *kv) {
    if (!ctx || !kv) return -1;
    const char *eq = strchr(kv, '=');
    if (!eq || eq == kv) {
        errno = EINVAL;
        return -1;
    }
    size_t klen = (size_t)(eq - kv);
    int idx = find_env_idx(ctx, kv, klen);
    char *copy = strdup(kv);
    if (!copy) return -1;
    if (idx >= 0) {
        free(ctx->env_vec[idx]);
        ctx->env_vec[idx] = copy;
        return 0;
    }
    if (ctx->env_count >= ctx->env_cap) {
        int new_cap = ctx->env_cap ? ctx->env_cap * 2 : 32;
        char **nv = (char **)realloc(ctx->env_vec, (size_t)(new_cap + 1) * sizeof(char *));
        if (!nv) {
            free(copy);
            return -1;
        }
        ctx->env_vec = nv;
        ctx->env_cap = new_cap;
    }
    ctx->env_vec[ctx->env_count++] = copy;
    ctx->env_vec[ctx->env_count] = NULL;
    return 0;
}

static char *g_fallback_null_env = NULL;

char ***ltb_environ_ptr(void) {
    if (!g_tls) return (char ***)&g_fallback_null_env;
    return &g_tls->env_vec;
}

char *ltb_getenv(const char *name) {
    if (!name || !*name || !g_tls || !g_tls->env_vec) return NULL;
    size_t len = strlen(name);
    /* Toybox xsetenv reassigns `environ` pointer directly when lib/env.c runs!
       Scan *ltb_environ_ptr() instead of assuming g_tls->env_count if modified. */
    char **ev = *ltb_environ_ptr();
    if (!ev) return NULL;
    for (size_t i = 0; ev[i]; i++) {
        if (strncmp(ev[i], name, len) == 0 && ev[i][len] == '=') {
            return ev[i] + len + 1;
        }
    }
    return NULL;
}

int ltb_setenv(const char *name, const char *value, int overwrite) {
    if (!g_tls || !name || !*name || strchr(name, '=')) {
        errno = EINVAL;
        return -1;
    }
    if (!overwrite && ltb_getenv(name)) return 0;
    size_t klen = strlen(name);
    size_t vlen = value ? strlen(value) : 0;
    char *kv = (char *)malloc(klen + 1 + vlen + 1);
    if (!kv) return -1;
    memcpy(kv, name, klen);
    kv[klen] = '=';
    if (vlen) memcpy(kv + klen + 1, value, vlen);
    kv[klen + 1 + vlen] = 0;
    int rc = env_set_kv(g_tls, kv);
    free(kv);
    return rc;
}

int ltb_unsetenv(const char *name) {
    if (!g_tls || !g_tls->env_vec || !name || !*name || strchr(name, '=')) {
        errno = EINVAL;
        return -1;
    }
    size_t klen = strlen(name);
    int idx = find_env_idx(g_tls, name, klen);
    if (idx < 0) return 0;
    free(g_tls->env_vec[idx]);
    for (int i = idx; i < g_tls->env_count - 1; i++) {
        g_tls->env_vec[i] = g_tls->env_vec[i + 1];
    }
    g_tls->env_count--;
    g_tls->env_vec[g_tls->env_count] = NULL;
    return 0;
}

int ltb_putenv(char *string) {
    if (!string) {
        errno = EINVAL;
        return -1;
    }
    return env_set_kv(g_tls, string);
}

/* =========================================================================
 * Path Normalization & Virtual Sandbox /bin /dev Resolution
 * ========================================================================= */

static void normalize_path(const char *in, char *out, size_t cap) {
    if (!in || !*in) {
        snprintf(out, cap, "/");
        return;
    }
    char temp[PATH_MAX];
    snprintf(temp, sizeof(temp), "%s", in);

    const char *segs[512];
    int nsegs = 0;
    char *p = temp;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        char *start = p;
        while (*p && *p != '/') p++;
        if (*p == '/') *p++ = 0;
        if (strcmp(start, ".") == 0) continue;
        if (strcmp(start, "..") == 0) {
            if (nsegs > 0) nsegs--;
            continue;
        }
        if (nsegs < 512) segs[nsegs++] = start;
    }

    size_t pos = 0;
    out[pos++] = '/';
    for (int i = 0; i < nsegs; i++) {
        size_t sl = strlen(segs[i]);
        if (pos + sl + 2 >= cap) break;
        if (pos > 1) out[pos++] = '/';
        memcpy(out + pos, segs[i], sl);
        pos += sl;
    }
    out[pos] = 0;
}

static int parse_dev_fd(const char *path, int *out_fd) {
    if (!path) return 0;
    if (strncmp(path, "/dev/fd/", 8) == 0) {
        const char *p = path + 8;
        if (!*p) return 0;
        char *end = NULL;
        long v = strtol(p, &end, 10);
        if (end && *end == 0 && v >= 0 && v <= INT_MAX) {
            *out_fd = (int)v;
            return 1;
        }
    }
    return 0;
}

static int is_virtual_tty_path(const char *path) {
    if (!path) return 0;
    return strcmp(path, "/dev/tty") == 0 || strcmp(path, "/dev/ttys000") == 0;
}

static int is_executable_bin_path(const char *path) {
    if (!path) return 0;
    LtbThreadCtx *ctx = g_tls;
    if (ctx && ctx->zsh_bin_dir[0]) {
        size_t blen = strlen(ctx->zsh_bin_dir);
        if (strncmp(path, ctx->zsh_bin_dir, blen) == 0 &&
            (path[blen] == '/' || path[blen] == 0)) {
            return 1;
        }
    }
    return strstr(path, "/.zsh-bin/") != NULL || strstr(path, "/.local/bin/") != NULL;
}

static const char *resolve_vpath_base(const char *base_dir, const char *path, char *buf, size_t cap, int allow_bin_fallback) {
    if (!path || !*path) {
        snprintf(buf, cap, "%s", base_dir && *base_dir ? base_dir : "/");
        return buf;
    }
    if (strcmp(path, "/dev/null") == 0 || strcmp(path, "/dev/zero") == 0 || strcmp(path, "/dev/urandom") == 0) {
        return path;
    }

    LtbThreadCtx *ctx = g_tls;
    if (strcmp(path, "/tmp") == 0 && ctx && ctx->tmpdir[0]) {
        snprintf(buf, cap, "%s", ctx->tmpdir);
        return buf;
    }
    if (strncmp(path, "/tmp/", 5) == 0 && ctx && ctx->tmpdir[0]) {
        snprintf(buf, cap, "%s/%s", ctx->tmpdir, path + 5);
        return buf;
    }

    char joined[PATH_MAX];
    if (path[0] == '/') {
        snprintf(joined, sizeof(joined), "%s", path);
    } else {
        const char *b = (base_dir && *base_dir) ? base_dir : (ctx && ctx->cwd[0] ? ctx->cwd : "/");
        if (strcmp(b, "/") == 0) {
            snprintf(joined, sizeof(joined), "/%s", path);
        } else {
            snprintf(joined, sizeof(joined), "%s/%s", b, path);
        }
    }
    normalize_path(joined, buf, cap);

    if (strcmp(buf, "/home/mobile") == 0 || strncmp(buf, "/home/mobile/", 13) == 0 ||
        strcmp(buf, "/root") == 0 || strncmp(buf, "/root/", 6) == 0) {
        const char *prefix = (buf[1] == 'h') ? "/home/mobile" : "/root";
        const char *home = ltb_getenv("HOME");
        if (home && *home && strcmp(home, prefix) != 0) {
            struct stat hst;
            if (lstat(prefix, &hst) != 0) {
                const char *rest = buf + ((buf[1] == 'h') ? 12 : 5);
                char rewritten[PATH_MAX];
                if (*rest) snprintf(rewritten, sizeof(rewritten), "%s%s", home, rest);
                else snprintf(rewritten, sizeof(rewritten), "%s", home);
                normalize_path(rewritten, buf, cap);
            }
        }
    }

    if (allow_bin_fallback && ctx && path[0] == '/') {
        struct stat st;
        if (lstat(buf, &st) != 0) {
            const char *name = NULL;
            if (strncmp(buf, "/usr/bin/", 9) == 0) name = buf + 9;
            else if (strncmp(buf, "/bin/", 5) == 0) name = buf + 5;
            else if (strncmp(buf, "/usr/local/bin/", 15) == 0) name = buf + 15;
            if (name && *name && strchr(name, '/') == NULL) {
                char cand[PATH_MAX];
                if (ctx->zsh_bin_dir[0]) {
                    snprintf(cand, sizeof(cand), "%s/%s", ctx->zsh_bin_dir, name);
                    if (lstat(cand, &st) == 0) {
                        snprintf(buf, cap, "%s", cand);
                        return buf;
                    }
                }
                const char *home = ltb_getenv("HOME");
                if (home && *home) {
                    snprintf(cand, sizeof(cand), "%s/.local/bin/%s", home, name);
                    if (lstat(cand, &st) == 0) {
                        snprintf(buf, cap, "%s", cand);
                        return buf;
                    }
                }
            }
        }
    }
    return buf;
}

static const char *resolve_vpath(const char *path, char *buf, size_t cap, int allow_bin_fallback) {
    const char *cwd = (g_tls && g_tls->cwd[0]) ? g_tls->cwd : "/";
    return resolve_vpath_base(cwd, path, buf, cap, allow_bin_fallback);
}

static int resolve_at_base(int dirvfd, char *out_base, size_t cap) {
    LtbThreadCtx *ctx = g_tls;
    if (dirvfd == AT_FDCWD) {
        snprintf(out_base, cap, "%s", (ctx && ctx->cwd[0]) ? ctx->cwd : "/");
        return 0;
    }
    const char *dp = NULL;
    if (vfd_get_real(ctx, dirvfd, NULL, &dp) < 0) return -1;
    if (dp && *dp) {
        snprintf(out_base, cap, "%s", dp);
        return 0;
    }
    return 1; /* valid open dir fd without recorded path; use real *at syscall */
}

/* =========================================================================
 * Virtual File Descriptors & stdio
 * ========================================================================= */

static void set_nosigpipe(int fd) {
#ifdef SO_NOSIGPIPE
    (void)fd;
#endif
#ifdef F_SETNOSIGPIPE
    (void)fcntl(fd, F_SETNOSIGPIPE, 1);
#endif
}

static int vfd_get_real(LtbThreadCtx *ctx, int vfd, int *out_is_tty, const char **out_dir) {
    if (!ctx || vfd < 0 || vfd >= LTB_MAX_VFDS || !ctx->vfds[vfd].in_use) {
        errno = EBADF;
        return -1;
    }
    if (out_is_tty) *out_is_tty = ctx->vfds[vfd].is_tty;
    if (out_dir) *out_dir = ctx->vfds[vfd].dir_path;
    return ctx->vfds[vfd].real_fd;
}

static int resolve_dev_fd_to_real(int fd_num) {
    LtbThreadCtx *ctx = g_tls;
    if (ctx && fd_num >= 0 && fd_num < LTB_MAX_VFDS && ctx->vfds[fd_num].in_use) {
        return ctx->vfds[fd_num].real_fd;
    }
    if (fd_num >= 0 && fcntl(fd_num, F_GETFD) >= 0) {
        return fd_num;
    }
    errno = EBADF;
    return -1;
}

static void fix_pipe_stat_ino(int rfd, int rc, struct stat *st) {
    if (rc == 0 && st && st->st_ino == 0 && (S_ISFIFO(st->st_mode) || S_ISSOCK(st->st_mode))) {
        st->st_ino = (ino_t)(0x70000000ULL + (unsigned)rfd);
    }
}

static int vfd_alloc_slot(LtbThreadCtx *ctx, int min_vfd, int real_fd, int is_tty, const char *dir_path) {
    if (!ctx) {
        errno = EBADF;
        return -1;
    }
    for (int i = min_vfd; i < LTB_MAX_VFDS; i++) {
        if (!ctx->vfds[i].in_use) {
            set_nosigpipe(real_fd);
            ctx->vfds[i].in_use = 1;
            ctx->vfds[i].real_fd = real_fd;
            ctx->vfds[i].is_tty = is_tty;
            ctx->vfds[i].dir_path = dir_path ? strdup(dir_path) : NULL;
            return i;
        }
    }
    errno = EMFILE;
    return -1;
}

static int dup_real_for_child(int vfd) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return (vfd >= 0) ? dup(vfd) : -1;
    int rfd = vfd_get_real(ctx, vfd, NULL, NULL);
    if (rfd < 0) return -1;
    int dfd = fcntl(rfd, F_DUPFD_CLOEXEC, 3);
    if (dfd < 0) dfd = dup(rfd);
    return dfd;
}

static void refresh_stdio_stream(LtbThreadCtx *ctx, int std_vfd) {
    if (!ctx || std_vfd < 0 || std_vfd > 2) return;
    int rfd = ctx->vfds[std_vfd].in_use ? ctx->vfds[std_vfd].real_fd : -1;
    if (rfd < 0) return;
    int dfd = dup(rfd);
    if (dfd < 0) return;
    const char *mode = (std_vfd == 0) ? "r" : "w";
    FILE *nfp = fdopen(dfd, mode);
    if (!nfp) {
        close(dfd);
        return;
    }
    if (std_vfd == 2) setvbuf(nfp, NULL, _IONBF, 0);
    if (std_vfd == 0) {
        if (ctx->tls_stdin) fclose(ctx->tls_stdin);
        ctx->tls_stdin = nfp;
    } else if (std_vfd == 1) {
        if (ctx->tls_stdout) {
            fflush(ctx->tls_stdout);
            fclose(ctx->tls_stdout);
        }
        ctx->tls_stdout = nfp;
    } else {
        if (ctx->tls_stderr) {
            fflush(ctx->tls_stderr);
            fclose(ctx->tls_stderr);
        }
        ctx->tls_stderr = nfp;
    }
}

FILE *ltb_stdin(void) {
    return (g_tls && g_tls->tls_stdin) ? g_tls->tls_stdin : stdin;
}

FILE *ltb_stdout(void) {
    return (g_tls && g_tls->tls_stdout) ? g_tls->tls_stdout : stdout;
}

FILE *ltb_stderr(void) {
    return (g_tls && g_tls->tls_stderr) ? g_tls->tls_stderr : stderr;
}

static void register_file(LtbThreadCtx *ctx, FILE *fp, int vfd, int close_vfd) {
    if (!ctx || !fp) return;
    for (int i = 0; i < LTB_MAX_FILES; i++) {
        if (!ctx->files[i].in_use) {
            ctx->files[i].in_use = 1;
            ctx->files[i].fp = fp;
            ctx->files[i].vfd = vfd;
            ctx->files[i].close_vfd_on_fclose = close_vfd;
            return;
        }
    }
}

FILE *ltb_fopen(const char *path, const char *mode) {
    if (!path || !mode) {
        errno = EINVAL;
        return NULL;
    }
    int rd = 0, wr = 0, ap = 0, pl = 0, tr = 0, cr = 0, ex = 0;
    for (const char *m = mode; *m; m++) {
        if (*m == 'r') rd = 1;
        else if (*m == 'w') { wr = 1; tr = 1; cr = 1; }
        else if (*m == 'a') { wr = 1; ap = 1; cr = 1; }
        else if (*m == '+') pl = 1;
        else if (*m == 'x') ex = 1;
    }
    int flags = pl ? O_RDWR : (wr ? O_WRONLY : (rd ? O_RDONLY : O_RDONLY));
    if (cr) flags |= O_CREAT;
    if (tr) flags |= O_TRUNC;
    if (ap) flags |= O_APPEND;
    if (ex) flags |= O_EXCL;

    int vfd = ltb_open(path, flags, 0666);
    if (vfd < 0) return NULL;
    int rfd = vfd_get_real(g_tls, vfd, NULL, NULL);
    int dfd = dup(rfd);
    if (dfd < 0) {
        ltb_close(vfd);
        return NULL;
    }
    FILE *fp = fdopen(dfd, mode);
    if (!fp) {
        int e = errno;
        close(dfd);
        ltb_close(vfd);
        errno = e;
        return NULL;
    }
    register_file(g_tls, fp, vfd, 1);
    return fp;
}

FILE *ltb_fdopen(int vfd, const char *mode) {
    if (!g_tls) return fdopen(vfd, mode);
    int rfd = vfd_get_real(g_tls, vfd, NULL, NULL);
    if (rfd < 0) return NULL;
    int dfd = dup(rfd);
    if (dfd < 0) return NULL;
    FILE *fp = fdopen(dfd, mode);
    if (!fp) {
        int e = errno;
        close(dfd);
        errno = e;
        return NULL;
    }
    register_file(g_tls, fp, vfd, 1);
    return fp;
}

FILE *ltb_freopen(const char *path, const char *mode, FILE *stream) {
    if (!path) return freopen(NULL, mode, stream);
    FILE *nfp = ltb_fopen(path, mode);
    if (!nfp) return NULL;
    if (g_tls) {
        if (stream == g_tls->tls_stdin) {
            if (g_tls->tls_stdin) fclose(g_tls->tls_stdin);
            g_tls->tls_stdin = nfp;
            return nfp;
        }
        if (stream == g_tls->tls_stdout) {
            if (g_tls->tls_stdout) { fflush(g_tls->tls_stdout); fclose(g_tls->tls_stdout); }
            g_tls->tls_stdout = nfp;
            return nfp;
        }
        if (stream == g_tls->tls_stderr) {
            if (g_tls->tls_stderr) { fflush(g_tls->tls_stderr); fclose(g_tls->tls_stderr); }
            g_tls->tls_stderr = nfp;
            return nfp;
        }
    }
    ltb_fclose(stream);
    return nfp;
}

int ltb_fclose(FILE *fp) {
    if (!fp) return EOF;
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return fclose(fp);

    /* Never accidentally close tls_std* twice */
    if (fp == ctx->tls_stdin) {
        int rc = fclose(fp);
        ctx->tls_stdin = NULL;
        return rc;
    }
    if (fp == ctx->tls_stdout) {
        int rc = fclose(fp);
        if (rc == EOF && errno == EPIPE) ltb_on_epipe();
        ctx->tls_stdout = NULL;
        return rc;
    }
    if (fp == ctx->tls_stderr) {
        int rc = fclose(fp);
        ctx->tls_stderr = NULL;
        return rc;
    }

    int close_vfd = -1;
    for (int i = 0; i < LTB_MAX_FILES; i++) {
        if (ctx->files[i].in_use && ctx->files[i].fp == fp) {
            if (ctx->files[i].close_vfd_on_fclose) close_vfd = ctx->files[i].vfd;
            ctx->files[i].in_use = 0;
            ctx->files[i].fp = NULL;
            break;
        }
    }
    int rc = fclose(fp);
    if (close_vfd > 2) ltb_close(close_vfd);
    return rc;
}

int ltb_fflush(FILE *fp) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return fflush(fp);
    if (fp == NULL) {
        int rc = 0;
        if (ctx->tls_stdout && fflush(ctx->tls_stdout) != 0) {
            if (errno == EPIPE) ltb_on_epipe();
            rc = EOF;
        }
        if (ctx->tls_stderr && fflush(ctx->tls_stderr) != 0) rc = EOF;
        for (int i = 0; i < LTB_MAX_FILES; i++) {
            if (ctx->files[i].in_use && ctx->files[i].fp) {
                if (fflush(ctx->files[i].fp) != 0) rc = EOF;
            }
        }
        return rc;
    }
    int rc = fflush(fp);
    if (rc == EOF && errno == EPIPE && fp == ctx->tls_stdout) ltb_on_epipe();
    return rc;
}

int ltb_fileno(FILE *fp) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx || !fp) return fileno(fp);
    if (fp == ctx->tls_stdin) return 0;
    if (fp == ctx->tls_stdout) return 1;
    if (fp == ctx->tls_stderr) return 2;
    for (int i = 0; i < LTB_MAX_FILES; i++) {
        if (ctx->files[i].in_use && ctx->files[i].fp == fp) {
            return ctx->files[i].vfd;
        }
    }
    return fileno(fp);
}

int ltb_printf(const char *fmt, ...) {
    ltb_check_cancel();
    va_list ap;
    va_start(ap, fmt);
    int r = vfprintf(ltb_stdout(), fmt, ap);
    va_end(ap);
    if (r < 0 && errno == EPIPE) ltb_on_epipe();
    return r;
}

int ltb_vprintf(const char *fmt, va_list ap) {
    ltb_check_cancel();
    int r = vfprintf(ltb_stdout(), fmt, ap);
    if (r < 0 && errno == EPIPE) ltb_on_epipe();
    return r;
}

int ltb_puts(const char *s) {
    ltb_check_cancel();
    FILE *out = ltb_stdout();
    if (fputs(s ? s : "", out) == EOF || fputc('\n', out) == EOF) {
        if (errno == EPIPE) ltb_on_epipe();
        return EOF;
    }
    return 0;
}

int ltb_putchar(int c) {
    ltb_check_cancel();
    int r = fputc(c, ltb_stdout());
    if (r == EOF && errno == EPIPE) ltb_on_epipe();
    return r;
}

int ltb_getchar(void) {
    ltb_check_cancel();
    return fgetc(ltb_stdin());
}

void ltb_perror(const char *s) {
    int e = errno;
    if (s && *s) fprintf(ltb_stderr(), "%s: %s\n", s, strerror(e));
    else fprintf(ltb_stderr(), "%s\n", strerror(e));
}

int ltb_vdprintf(int vfd, const char *fmt, va_list ap) {
    ltb_check_cancel();
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    if (rfd < 0) return -1;
    int r = vdprintf(rfd, fmt, ap);
    if (r < 0 && errno == EPIPE && vfd == 1) ltb_on_epipe();
    return r;
}

int ltb_dprintf(int vfd, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int r = ltb_vdprintf(vfd, fmt, ap);
    va_end(ap);
    return r;
}

ssize_t ltb_getdelim(char **lineptr, size_t *n, int delim, FILE *stream) {
    if (!lineptr || !n || !stream) {
        errno = EINVAL;
        return -1;
    }
    ltb_check_cancel();
    char *buf = *lineptr;
    size_t cap = buf ? *n : 0;
    if (!buf || cap < 64) {
        size_t ncap = cap < 128 ? 128 : cap;
        char *nb = (char *)ltb_realloc(buf, ncap);
        if (!nb) return -1;
        buf = nb;
        cap = ncap;
        *lineptr = buf;
        *n = cap;
    }
    size_t len = 0;
    for (;;) {
        int c = fgetc(stream);
        if (c == EOF) {
            if (len == 0) return -1;
            break;
        }
        if (len + 2 > cap) {
            size_t ncap = cap * 2;
            char *nb = (char *)ltb_realloc(buf, ncap);
            if (!nb) return -1;
            buf = nb;
            cap = ncap;
            *lineptr = buf;
            *n = cap;
        }
        buf[len++] = (char)c;
        if ((len & 1023) == 0) ltb_check_cancel();
        if (c == delim) break;
    }
    buf[len] = 0;
    return (ssize_t)len;
}

ssize_t ltb_getline(char **lineptr, size_t *n, FILE *stream) {
    return ltb_getdelim(lineptr, n, '\n', stream);
}

/* =========================================================================
 * Open / Close / Read / Write / Pipes / Poll / TTY
 * ========================================================================= */

int ltb_open(const char *path, int oflag, ...) {
    if (!path) {
        errno = EFAULT;
        return -1;
    }
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }

    int dev_fd = -1;
    if (parse_dev_fd(path, &dev_fd)) {
        int rfd = resolve_dev_fd_to_real(dev_fd);
        if (rfd < 0) return -1;
        int dfd = dup(rfd);
        if (dfd < 0) return -1;
        int nvfd = vfd_alloc_slot(g_tls, 3, dfd, 0, NULL);
        if (nvfd < 0) {
            int e = errno;
            close(dfd);
            errno = e;
        }
        return nvfd;
    }
    if (is_virtual_tty_path(path)) {
        if (!g_tls || !g_tls->is_tty) {
            errno = ENXIO;
            return -1;
        }
        int src = (g_tls->vfds[0].in_use && g_tls->vfds[0].is_tty) ? 0
                : (g_tls->vfds[1].in_use && g_tls->vfds[1].is_tty) ? 1 : -1;
        if (src < 0) {
            errno = ENXIO;
            return -1;
        }
        int dfd = dup(g_tls->vfds[src].real_fd);
        if (dfd < 0) return -1;
        int nvfd = vfd_alloc_slot(g_tls, 3, dfd, 1, NULL);
        if (nvfd < 0) close(dfd);
        return nvfd;
    }

    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(path, resolved, sizeof(resolved), 1);
    int rfd = (oflag & O_CREAT) ? open(rp, oflag, mode) : open(rp, oflag);
    if (rfd < 0) return -1;

    struct stat st;
    int is_dir = (fstat(rfd, &st) == 0 && S_ISDIR(st.st_mode));
    int vfd = vfd_alloc_slot(g_tls, 3, rfd, 0, is_dir ? rp : NULL);
    if (vfd < 0) {
        int e = errno;
        close(rfd);
        errno = e;
    }
    return vfd;
}

int ltb_openat(int dirvfd, const char *path, int oflag, ...) {
    if (!path) {
        errno = EFAULT;
        return -1;
    }
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (path[0] == '/') {
        return (oflag & O_CREAT) ? ltb_open(path, oflag, mode) : ltb_open(path, oflag);
    }

    char base[PATH_MAX];
    int brc = resolve_at_base(dirvfd, base, sizeof(base));
    if (brc < 0) return -1;
    if (brc == 0) {
        char rp[PATH_MAX];
        resolve_vpath_base(base, path, rp, sizeof(rp), 0);
        int rfd = (oflag & O_CREAT) ? open(rp, oflag, mode) : open(rp, oflag);
        if (rfd < 0) return -1;
        struct stat st;
        int is_dir = (fstat(rfd, &st) == 0 && S_ISDIR(st.st_mode));
        int vfd = vfd_alloc_slot(g_tls, 3, rfd, 0, is_dir ? rp : NULL);
        if (vfd < 0) { int e = errno; close(rfd); errno = e; }
        return vfd;
    }

    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    if (real_dir < 0) return -1;
    int rfd = (oflag & O_CREAT) ? openat(real_dir, path, oflag, mode) : openat(real_dir, path, oflag);
    if (rfd < 0) return -1;
    int vfd = vfd_alloc_slot(g_tls, 3, rfd, 0, NULL);
    if (vfd < 0) { int e = errno; close(rfd); errno = e; }
    return vfd;
}

int ltb_creat(const char *path, mode_t mode) {
    return ltb_open(path, O_WRONLY | O_CREAT | O_TRUNC, mode);
}

int ltb_close(int vfd) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return close(vfd);
    if (vfd < 0 || vfd >= LTB_MAX_VFDS || !ctx->vfds[vfd].in_use) {
        errno = EBADF;
        return -1;
    }
    int rfd = ctx->vfds[vfd].real_fd;
    char *dp = ctx->vfds[vfd].dir_path;
    ctx->vfds[vfd].in_use = 0;
    ctx->vfds[vfd].real_fd = -1;
    ctx->vfds[vfd].is_tty = 0;
    ctx->vfds[vfd].dir_path = NULL;
    if (dp) free(dp);
    if (vfd == 0 && ctx->tls_stdin) { fclose(ctx->tls_stdin); ctx->tls_stdin = NULL; }
    if (vfd == 1 && ctx->tls_stdout) { fflush(ctx->tls_stdout); fclose(ctx->tls_stdout); ctx->tls_stdout = NULL; }
    if (vfd == 2 && ctx->tls_stderr) { fflush(ctx->tls_stderr); fclose(ctx->tls_stderr); ctx->tls_stderr = NULL; }
    return (rfd >= 0) ? close(rfd) : 0;
}

int ltb_dup(int oldvfd) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return dup(oldvfd);
    int tty = 0;
    const char *dp = NULL;
    int rfd = vfd_get_real(ctx, oldvfd, &tty, &dp);
    if (rfd < 0) return -1;
    int nrfd = dup(rfd);
    if (nrfd < 0) return -1;
    int nvfd = vfd_alloc_slot(ctx, 0, nrfd, tty, dp);
    if (nvfd < 0) {
        int e = errno;
        close(nrfd);
        errno = e;
    }
    return nvfd;
}

int ltb_dup2(int oldvfd, int newvfd) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return dup2(oldvfd, newvfd);
    if (newvfd < 0 || newvfd >= LTB_MAX_VFDS) {
        errno = EBADF;
        return -1;
    }
    int tty = 0;
    const char *dp = NULL;
    int rfd = vfd_get_real(ctx, oldvfd, &tty, &dp);
    if (rfd < 0) return -1;
    if (oldvfd == newvfd) return newvfd;

    int nrfd = dup(rfd);
    if (nrfd < 0) return -1;
    if (ctx->vfds[newvfd].in_use) {
        if (ctx->vfds[newvfd].real_fd >= 0) close(ctx->vfds[newvfd].real_fd);
        if (ctx->vfds[newvfd].dir_path) free(ctx->vfds[newvfd].dir_path);
    }
    set_nosigpipe(nrfd);
    ctx->vfds[newvfd].in_use = 1;
    ctx->vfds[newvfd].real_fd = nrfd;
    ctx->vfds[newvfd].is_tty = tty;
    ctx->vfds[newvfd].dir_path = dp ? strdup(dp) : NULL;
    if (newvfd >= 0 && newvfd <= 2) refresh_stdio_stream(ctx, newvfd);
    return newvfd;
}

int ltb_pipe(int pipefd[2]) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return pipe(pipefd);
    int rpipes[2];
    if (pipe(rpipes) != 0) return -1;
    int v0 = vfd_alloc_slot(ctx, 3, rpipes[0], 0, NULL);
    if (v0 < 0) {
        int e = errno;
        close(rpipes[0]);
        close(rpipes[1]);
        errno = e;
        return -1;
    }
    int v1 = vfd_alloc_slot(ctx, 3, rpipes[1], 0, NULL);
    if (v1 < 0) {
        int e = errno;
        ltb_close(v0);
        close(rpipes[1]);
        errno = e;
        return -1;
    }
    pipefd[0] = v0;
    pipefd[1] = v1;
    return 0;
}

ssize_t ltb_read(int vfd, void *buf, size_t count) {
    ltb_check_cancel();
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    if (rfd < 0) return -1;
    return read(rfd, buf, count);
}

ssize_t ltb_write(int vfd, const void *buf, size_t count) {
    ltb_check_cancel();
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    if (rfd < 0) return -1;
    ssize_t r = write(rfd, buf, count);
    if (r < 0 && errno == EPIPE && vfd == 1) ltb_on_epipe();
    return r;
}

ssize_t ltb_readv(int vfd, const struct iovec *iov, int iovcnt) {
    ltb_check_cancel();
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    if (rfd < 0) return -1;
    return readv(rfd, iov, iovcnt);
}

ssize_t ltb_writev(int vfd, const struct iovec *iov, int iovcnt) {
    ltb_check_cancel();
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    if (rfd < 0) return -1;
    ssize_t r = writev(rfd, iov, iovcnt);
    if (r < 0 && errno == EPIPE && vfd == 1) ltb_on_epipe();
    return r;
}

off_t ltb_lseek(int vfd, off_t offset, int whence) {
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    if (rfd < 0) return -1;
    return lseek(rfd, offset, whence);
}

int ltb_fcntl(int vfd, int cmd, ...) {
    LtbThreadCtx *ctx = g_tls;
    va_list ap;
    va_start(ap, cmd);
    long arg = va_arg(ap, long);
    va_end(ap);

    if (!ctx) return fcntl(vfd, cmd, arg);
    if (cmd == F_DUPFD || cmd == F_DUPFD_CLOEXEC) {
        int tty = 0;
        const char *dp = NULL;
        int rfd = vfd_get_real(ctx, vfd, &tty, &dp);
        if (rfd < 0) return -1;
        int minv = (int)arg;
        if (minv < 0) minv = 0;
        int nrfd = dup(rfd);
        if (nrfd < 0) return -1;
        int nvfd = vfd_alloc_slot(ctx, minv, nrfd, tty, dp);
        if (nvfd < 0) close(nrfd);
        return nvfd;
    }
    if (cmd == F_GETFD || cmd == F_SETFD) return 0;
    int rfd = vfd_get_real(ctx, vfd, NULL, NULL);
    if (rfd < 0) return -1;
    return fcntl(rfd, cmd, arg);
}

int ltb_ioctl(int vfd, unsigned long request, ...) {
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) return ioctl(vfd, request, arg);
    int tty = 0;
    int rfd = vfd_get_real(ctx, vfd, &tty, NULL);
    if (rfd < 0) return -1;
#ifdef TIOCGWINSZ
    if (request == TIOCGWINSZ && arg) {
        if (!tty) {
            errno = ENOTTY;
            return -1;
        }
        struct winsize *ws = (struct winsize *)arg;
        memset(ws, 0, sizeof(*ws));
        ws->ws_row = (unsigned short)(ctx->tty_rows > 0 ? ctx->tty_rows : 24);
        ws->ws_col = (unsigned short)(ctx->tty_cols > 0 ? ctx->tty_cols : 80);
        return 0;
    }
#endif
    return ioctl(rfd, request, arg);
}

int ltb_poll(struct pollfd *fds, nfds_t nfds, int timeout) {
    ltb_check_cancel();
    LtbThreadCtx *ctx = g_tls;
    if (!ctx || !fds || nfds == 0) return poll(fds, nfds, timeout);
    struct pollfd stack_pfds[32];
    struct pollfd *pfds = (nfds <= 32) ? stack_pfds : (struct pollfd *)malloc(nfds * sizeof(struct pollfd));
    if (!pfds) return -1;
    for (nfds_t i = 0; i < nfds; i++) {
        pfds[i] = fds[i];
        if (fds[i].fd >= 0) {
            pfds[i].fd = vfd_get_real(ctx, fds[i].fd, NULL, NULL);
        }
    }
    int rc = poll(pfds, nfds, timeout);
    for (nfds_t i = 0; i < nfds; i++) {
        fds[i].revents = pfds[i].revents;
    }
    if (pfds != stack_pfds) free(pfds);
    return rc;
}

int ltb_isatty(int vfd) {
    if (!g_tls) return isatty(vfd);
    int tty = 0;
    if (vfd_get_real(g_tls, vfd, &tty, NULL) < 0) return 0;
    return tty ? 1 : 0;
}

char *ltb_ttyname(int vfd) {
    if (ltb_isatty(vfd)) return "/dev/tty";
    errno = ENOTTY;
    return NULL;
}

int ltb_tcgetattr(int vfd, struct termios *t) {
    if (!g_tls) return tcgetattr(vfd, t);
    int tty = 0;
    if (vfd_get_real(g_tls, vfd, &tty, NULL) < 0) return -1;
    if (!tty) {
        errno = ENOTTY;
        return -1;
    }
    if (t) *t = g_tls->termios_state;
    return 0;
}

int ltb_tcsetattr(int vfd, int opt_actions, const struct termios *t) {
    (void)opt_actions;
    if (!g_tls) return tcsetattr(vfd, opt_actions, t);
    int tty = 0;
    if (vfd_get_real(g_tls, vfd, &tty, NULL) < 0) return -1;
    if (!tty) {
        errno = ENOTTY;
        return -1;
    }
    if (t) g_tls->termios_state = *t;
    return 0;
}

int ltb_tcflush(int vfd, int queue_selector) {
    (void)queue_selector;
    if (!ltb_isatty(vfd)) {
        errno = ENOTTY;
        return -1;
    }
    return 0;
}

/* =========================================================================
 * Filesystem & Metadata Syscalls
 * ========================================================================= */

int ltb_chdir(const char *path) {
    if (!g_tls) return chdir(path);
    char rp[PATH_MAX];
    resolve_vpath(path, rp, sizeof(rp), 0);
    struct stat st;
    if (stat(rp, &st) != 0) return -1;
    if (!S_ISDIR(st.st_mode)) {
        errno = ENOTDIR;
        return -1;
    }
    char abs_real[PATH_MAX];
    if (realpath(rp, abs_real)) snprintf(g_tls->cwd, sizeof(g_tls->cwd), "%s", abs_real);
    else snprintf(g_tls->cwd, sizeof(g_tls->cwd), "%s", rp);
    return 0;
}

int ltb_fchdir(int vfd) {
    if (!g_tls) return fchdir(vfd);
    const char *dp = NULL;
    if (vfd_get_real(g_tls, vfd, NULL, &dp) < 0) return -1;
    if (!dp || !*dp) {
        errno = ENOTDIR;
        return -1;
    }
    return ltb_chdir(dp);
}

char *ltb_getcwd(char *buf, size_t size) {
    const char *cwd = (g_tls && g_tls->cwd[0]) ? g_tls->cwd : "/";
    size_t len = strlen(cwd) + 1;
    if (!buf) {
        size_t alloc_sz = (size > len) ? size : len;
        char *out = (char *)ltb_malloc(alloc_sz);
        if (!out) return NULL;
        memcpy(out, cwd, len);
        return out;
    }
    if (size < len) {
        errno = ERANGE;
        return NULL;
    }
    memcpy(buf, cwd, len);
    return buf;
}

int ltb_stat(const char *path, struct stat *st) {
    int dev_fd = -1;
    if (parse_dev_fd(path, &dev_fd)) {
        int rfd = resolve_dev_fd_to_real(dev_fd);
        if (rfd < 0) return -1;
        int rc = fstat(rfd, st);
        fix_pipe_stat_ino(rfd, rc, st);
        return rc;
    }
    if (is_virtual_tty_path(path)) {
        if (!g_tls || !g_tls->is_tty) { errno = ENXIO; return -1; }
        if (st) { memset(st, 0, sizeof(*st)); st->st_mode = S_IFCHR | 0666; }
        return 0;
    }
    char rp[PATH_MAX];
    const char *resolved = resolve_vpath(path, rp, sizeof(rp), 1);
    int rc = stat(resolved, st);
    if (rc == 0 && st && S_ISREG(st->st_mode) && is_executable_bin_path(resolved)) {
        st->st_mode |= 0111;
    }
    return rc;
}

int ltb_lstat(const char *path, struct stat *st) {
    int dev_fd = -1;
    if (parse_dev_fd(path, &dev_fd)) {
        int rfd = resolve_dev_fd_to_real(dev_fd);
        if (rfd < 0) return -1;
        int rc = fstat(rfd, st);
        fix_pipe_stat_ino(rfd, rc, st);
        return rc;
    }
    if (is_virtual_tty_path(path)) {
        if (!g_tls || !g_tls->is_tty) { errno = ENXIO; return -1; }
        if (st) { memset(st, 0, sizeof(*st)); st->st_mode = S_IFCHR | 0666; }
        return 0;
    }
    char rp[PATH_MAX];
    const char *resolved = resolve_vpath(path, rp, sizeof(rp), 1);
    int rc = lstat(resolved, st);
    if (rc == 0 && st && S_ISREG(st->st_mode) && is_executable_bin_path(resolved)) {
        st->st_mode |= 0111;
    }
    return rc;
}

int ltb_fstat(int vfd, struct stat *st) {
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    if (rfd < 0) return -1;
    int rc = fstat(rfd, st);
    fix_pipe_stat_ino(rfd, rc, st);
    return rc;
}

int ltb_fstatat(int dirvfd, const char *path, struct stat *st, int flag) {
    if (!path) { errno = EFAULT; return -1; }
    if (path[0] == '/') return (flag & AT_SYMLINK_NOFOLLOW) ? ltb_lstat(path, st) : ltb_stat(path, st);
    char base[PATH_MAX];
    int brc = resolve_at_base(dirvfd, base, sizeof(base));
    if (brc < 0) return -1;
    if (brc == 0) {
        char rp[PATH_MAX];
        resolve_vpath_base(base, path, rp, sizeof(rp), 0);
        int rc = (flag & AT_SYMLINK_NOFOLLOW) ? lstat(rp, st) : stat(rp, st);
        if (rc == 0 && st && S_ISREG(st->st_mode) && is_executable_bin_path(rp)) {
            st->st_mode |= 0111;
        }
        return rc;
    }
    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : fstatat(real_dir, path, st, flag);
}

static int check_access_stat(const char *rp, int amode) {
    struct stat st;
    if (stat(rp, &st) != 0) return -1;
    if (amode == F_OK) return 0;
    if (is_executable_bin_path(rp) && S_ISREG(st.st_mode)) return 0;
    /* Handle iOS MNT_NOEXEC: if file has +x mode bits, allow X_OK */
    if ((amode & X_OK) && (st.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) == 0 && !S_ISDIR(st.st_mode)) {
        errno = EACCES;
        return -1;
    }
    if ((amode & R_OK) && (st.st_mode & (S_IRUSR | S_IRGRP | S_IROTH)) == 0) {
        errno = EACCES;
        return -1;
    }
    if ((amode & W_OK) && (st.st_mode & (S_IWUSR | S_IWGRP | S_IWOTH)) == 0) {
        errno = EACCES;
        return -1;
    }
    return 0;
}

int ltb_access(const char *path, int amode) {
    int dev_fd = -1;
    if (parse_dev_fd(path, &dev_fd)) return resolve_dev_fd_to_real(dev_fd) >= 0 ? 0 : -1;
    if (is_virtual_tty_path(path)) {
        if (!g_tls || !g_tls->is_tty) { errno = ENOENT; return -1; }
        return 0;
    }
    char rp[PATH_MAX];
    const char *resolved = resolve_vpath(path, rp, sizeof(rp), 1);
    if (access(resolved, amode) == 0) return 0;
    if (is_executable_bin_path(resolved) || (errno == EACCES && (amode & X_OK))) {
        return check_access_stat(resolved, amode);
    }
    return -1;
}

int ltb_faccessat(int dirvfd, const char *path, int amode, int flag) {
    if (!path) { errno = EFAULT; return -1; }
    if (path[0] == '/') return ltb_access(path, amode);
    char base[PATH_MAX];
    int brc = resolve_at_base(dirvfd, base, sizeof(base));
    if (brc < 0) return -1;
    if (brc == 0) {
        char rp[PATH_MAX];
        resolve_vpath_base(base, path, rp, sizeof(rp), 0);
        if (access(rp, amode) == 0) return 0;
        if (is_executable_bin_path(rp) || (errno == EACCES && (amode & X_OK))) {
            return check_access_stat(rp, amode);
        }
        return -1;
    }
    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : faccessat(real_dir, path, amode, flag);
}

static void register_dir(LtbThreadCtx *ctx, DIR *d) {
    if (!ctx || !d) return;
    for (int i = 0; i < LTB_MAX_DIRS; i++) {
        if (!ctx->dirs[i]) { ctx->dirs[i] = d; return; }
    }
}

DIR *ltb_opendir(const char *name) {
    char rp[PATH_MAX];
    const char *resolved = resolve_vpath(name, rp, sizeof(rp), 0);
    DIR *d = opendir(resolved);
    if (d) register_dir(g_tls, d);
    return d;
}

DIR *ltb_fdopendir(int vfd) {
    if (!g_tls) return fdopendir(vfd);
    int rfd = vfd_get_real(g_tls, vfd, NULL, NULL);
    if (rfd < 0) return NULL;
    int dfd = dup(rfd);
    if (dfd < 0) return NULL;
    DIR *d = fdopendir(dfd);
    if (!d) {
        int e = errno;
        close(dfd);
        errno = e;
        return NULL;
    }
    register_dir(g_tls, d);
    /* Toybox fdopendir callers expect vfd ownership transferred */
    ltb_close(vfd);
    return d;
}

struct dirent *ltb_readdir(DIR *dirp) {
    ltb_check_cancel();
    return readdir(dirp);
}

int ltb_closedir(DIR *dirp) {
    if (g_tls) {
        for (int i = 0; i < LTB_MAX_DIRS; i++) {
            if (g_tls->dirs[i] == dirp) { g_tls->dirs[i] = NULL; break; }
        }
    }
    return closedir(dirp);
}

int ltb_unlink(const char *path) {
    char rp[PATH_MAX];
    return unlink(resolve_vpath(path, rp, sizeof(rp), 0));
}

int ltb_unlinkat(int dirvfd, const char *path, int flag) {
    if (!path) { errno = EFAULT; return -1; }
    if (path[0] == '/') return (flag & AT_REMOVEDIR) ? ltb_rmdir(path) : ltb_unlink(path);
    char base[PATH_MAX];
    int brc = resolve_at_base(dirvfd, base, sizeof(base));
    if (brc < 0) return -1;
    if (brc == 0) {
        char rp[PATH_MAX];
        resolve_vpath_base(base, path, rp, sizeof(rp), 0);
        return (flag & AT_REMOVEDIR) ? rmdir(rp) : unlink(rp);
    }
    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : unlinkat(real_dir, path, flag);
}

int ltb_rmdir(const char *path) {
    char rp[PATH_MAX];
    return rmdir(resolve_vpath(path, rp, sizeof(rp), 0));
}

int ltb_mkdir(const char *path, mode_t mode) {
    char rp[PATH_MAX];
    return mkdir(resolve_vpath(path, rp, sizeof(rp), 0), mode);
}

int ltb_mkdirat(int dirvfd, const char *path, mode_t mode) {
    if (!path) { errno = EFAULT; return -1; }
    if (path[0] == '/') return ltb_mkdir(path, mode);
    char base[PATH_MAX];
    int brc = resolve_at_base(dirvfd, base, sizeof(base));
    if (brc < 0) return -1;
    if (brc == 0) {
        char rp[PATH_MAX];
        resolve_vpath_base(base, path, rp, sizeof(rp), 0);
        return mkdir(rp, mode);
    }
    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : mkdirat(real_dir, path, mode);
}

int ltb_mkfifo(const char *path, mode_t mode) {
    char rp[PATH_MAX];
    return mkfifo(resolve_vpath(path, rp, sizeof(rp), 0), mode);
}

int ltb_mknod(const char *path, mode_t mode, dev_t dev) {
    (void)dev;
    if (S_ISFIFO(mode)) {
        return ltb_mkfifo(path, mode & 0777);
    }
    errno = EPERM;
    return -1;
}

int ltb_rename(const char *oldpath, const char *newpath) {
    char r1[PATH_MAX], r2[PATH_MAX];
    return rename(resolve_vpath(oldpath, r1, sizeof(r1), 0),
                  resolve_vpath(newpath, r2, sizeof(r2), 0));
}

int ltb_renameat(int olddirvfd, const char *oldpath, int newdirvfd, const char *newpath) {
    char r1[PATH_MAX], r2[PATH_MAX], b1[PATH_MAX], b2[PATH_MAX];
    const char *p1 = oldpath, *p2 = newpath;
    if (oldpath && oldpath[0] == '/') {
        p1 = resolve_vpath(oldpath, r1, sizeof(r1), 0);
    } else if (resolve_at_base(olddirvfd, b1, sizeof(b1)) == 0) {
        p1 = resolve_vpath_base(b1, oldpath, r1, sizeof(r1), 0);
    } else {
        return renameat(vfd_get_real(g_tls, olddirvfd, NULL, NULL), oldpath,
                        vfd_get_real(g_tls, newdirvfd, NULL, NULL), newpath);
    }
    if (newpath && newpath[0] == '/') {
        p2 = resolve_vpath(newpath, r2, sizeof(r2), 0);
    } else if (resolve_at_base(newdirvfd, b2, sizeof(b2)) == 0) {
        p2 = resolve_vpath_base(b2, newpath, r2, sizeof(r2), 0);
    } else {
        return renameat(AT_FDCWD, p1, vfd_get_real(g_tls, newdirvfd, NULL, NULL), newpath);
    }
    return rename(p1, p2);
}

int ltb_link(const char *oldpath, const char *newpath) {
    char r1[PATH_MAX], r2[PATH_MAX];
    return link(resolve_vpath(oldpath, r1, sizeof(r1), 0),
                resolve_vpath(newpath, r2, sizeof(r2), 0));
}

int ltb_linkat(int olddirvfd, const char *oldpath, int newdirvfd, const char *newpath, int flag) {
    char r1[PATH_MAX], r2[PATH_MAX], b1[PATH_MAX], b2[PATH_MAX];
    const char *p1 = oldpath, *p2 = newpath;
    int od = AT_FDCWD, nd = AT_FDCWD;
    if (oldpath && oldpath[0] == '/') p1 = resolve_vpath(oldpath, r1, sizeof(r1), 0);
    else if (resolve_at_base(olddirvfd, b1, sizeof(b1)) == 0) p1 = resolve_vpath_base(b1, oldpath, r1, sizeof(r1), 0);
    else od = vfd_get_real(g_tls, olddirvfd, NULL, NULL);

    if (newpath && newpath[0] == '/') p2 = resolve_vpath(newpath, r2, sizeof(r2), 0);
    else if (resolve_at_base(newdirvfd, b2, sizeof(b2)) == 0) p2 = resolve_vpath_base(b2, newpath, r2, sizeof(r2), 0);
    else nd = vfd_get_real(g_tls, newdirvfd, NULL, NULL);

    return linkat(od, p1, nd, p2, flag);
}

int ltb_symlink(const char *target, const char *linkpath) {
    char r2[PATH_MAX];
    return symlink(target, resolve_vpath(linkpath, r2, sizeof(r2), 0));
}

int ltb_symlinkat(const char *target, int newdirvfd, const char *linkpath) {
    if (linkpath && linkpath[0] == '/') return ltb_symlink(target, linkpath);
    char b[PATH_MAX];
    if (resolve_at_base(newdirvfd, b, sizeof(b)) == 0) {
        char r2[PATH_MAX];
        return symlink(target, resolve_vpath_base(b, linkpath, r2, sizeof(r2), 0));
    }
    int real_dir = vfd_get_real(g_tls, newdirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : symlinkat(target, real_dir, linkpath);
}

ssize_t ltb_readlink(const char *path, char *buf, size_t bufsiz) {
    char rp[PATH_MAX];
    return readlink(resolve_vpath(path, rp, sizeof(rp), 0), buf, bufsiz);
}

ssize_t ltb_readlinkat(int dirvfd, const char *path, char *buf, size_t bufsiz) {
    if (path && path[0] == '/') return ltb_readlink(path, buf, bufsiz);
    char b[PATH_MAX];
    if (resolve_at_base(dirvfd, b, sizeof(b)) == 0) {
        char rp[PATH_MAX];
        return readlink(resolve_vpath_base(b, path, rp, sizeof(rp), 0), buf, bufsiz);
    }
    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : readlinkat(real_dir, path, buf, bufsiz);
}

int ltb_chmod(const char *path, mode_t mode) {
    char rp[PATH_MAX];
    return chmod(resolve_vpath(path, rp, sizeof(rp), 0), mode);
}

int ltb_fchmod(int vfd, mode_t mode) {
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    return (rfd < 0) ? -1 : fchmod(rfd, mode);
}

int ltb_fchmodat(int dirvfd, const char *path, mode_t mode, int flag) {
    char rp[PATH_MAX];
    if (path && path[0] == '/') return fchmodat(AT_FDCWD, resolve_vpath(path, rp, sizeof(rp), 0), mode, flag);
    char b[PATH_MAX];
    if (resolve_at_base(dirvfd, b, sizeof(b)) == 0) {
        return fchmodat(AT_FDCWD, resolve_vpath_base(b, path, rp, sizeof(rp), 0), mode, flag);
    }
    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : fchmodat(real_dir, path, mode, flag);
}

int ltb_chown(const char *path, uid_t owner, gid_t group) {
    char rp[PATH_MAX];
    return chown(resolve_vpath(path, rp, sizeof(rp), 0), owner, group);
}

int ltb_lchown(const char *path, uid_t owner, gid_t group) {
    char rp[PATH_MAX];
    return lchown(resolve_vpath(path, rp, sizeof(rp), 0), owner, group);
}

int ltb_fchown(int vfd, uid_t owner, gid_t group) {
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    return (rfd < 0) ? -1 : fchown(rfd, owner, group);
}

int ltb_fchownat(int dirvfd, const char *path, uid_t owner, gid_t group, int flag) {
    char rp[PATH_MAX], b[PATH_MAX];
    if (path && path[0] == '/') return fchownat(AT_FDCWD, resolve_vpath(path, rp, sizeof(rp), 0), owner, group, flag);
    if (resolve_at_base(dirvfd, b, sizeof(b)) == 0) {
        return fchownat(AT_FDCWD, resolve_vpath_base(b, path, rp, sizeof(rp), 0), owner, group, flag);
    }
    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : fchownat(real_dir, path, owner, group, flag);
}

int ltb_truncate(const char *path, off_t length) {
    char rp[PATH_MAX];
    return truncate(resolve_vpath(path, rp, sizeof(rp), 0), length);
}

int ltb_ftruncate(int vfd, off_t length) {
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    return (rfd < 0) ? -1 : ftruncate(rfd, length);
}

int ltb_utime(const char *path, const struct utimbuf *times) {
    char rp[PATH_MAX];
    return utime(resolve_vpath(path, rp, sizeof(rp), 0), times);
}

int ltb_utimes(const char *path, const struct timeval times[2]) {
    char rp[PATH_MAX];
    return utimes(resolve_vpath(path, rp, sizeof(rp), 0), times);
}

int ltb_utimensat(int dirvfd, const char *path, const struct timespec times[2], int flag) {
    char rp[PATH_MAX], b[PATH_MAX];
    if (path && path[0] == '/') return utimensat(AT_FDCWD, resolve_vpath(path, rp, sizeof(rp), 0), times, flag);
    if (resolve_at_base(dirvfd, b, sizeof(b)) == 0) {
        return utimensat(AT_FDCWD, resolve_vpath_base(b, path, rp, sizeof(rp), 0), times, flag);
    }
    int real_dir = vfd_get_real(g_tls, dirvfd, NULL, NULL);
    return (real_dir < 0) ? -1 : utimensat(real_dir, path, times, flag);
}

int ltb_futimens(int vfd, const struct timespec times[2]) {
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    return (rfd < 0) ? -1 : futimens(rfd, times);
}

int ltb_statvfs(const char *path, struct statvfs *buf) {
    char rp[PATH_MAX];
    return statvfs(resolve_vpath(path, rp, sizeof(rp), 0), buf);
}

int ltb_fstatvfs(int vfd, struct statvfs *buf) {
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    return (rfd < 0) ? -1 : fstatvfs(rfd, buf);
}

int ltb_statfs(const char *path, struct statfs *buf) {
    char rp[PATH_MAX];
    return statfs(resolve_vpath(path, rp, sizeof(rp), 0), buf);
}

int ltb_fstatfs(int vfd, struct statfs *buf) {
    int rfd = g_tls ? vfd_get_real(g_tls, vfd, NULL, NULL) : vfd;
    return (rfd < 0) ? -1 : fstatfs(rfd, buf);
}

char *ltb_realpath(const char *path, char *resolved_path) {
    char rp[PATH_MAX];
    const char *cand = resolve_vpath(path, rp, sizeof(rp), 0);
    if (resolved_path) return realpath(cand, resolved_path);
    char tmp[PATH_MAX];
    if (!realpath(cand, tmp)) return NULL;
    return ltb_strdup(tmp);
}

int ltb_mkstemp(char *tmpl) {
    if (!tmpl) { errno = EINVAL; return -1; }
    if (tmpl[0] == '/' && strncmp(tmpl, "/tmp/", 5) != 0) {
        int rfd = mkstemp(tmpl);
        if (rfd < 0) return -1;
        int vfd = vfd_alloc_slot(g_tls, 3, rfd, 0, NULL);
        if (vfd < 0) close(rfd);
        return vfd;
    }
    char rp[PATH_MAX];
    const char *base = (g_tls && g_tls->cwd[0]) ? g_tls->cwd : "/";
    if (strncmp(tmpl, "/tmp/", 5) == 0 && g_tls && g_tls->tmpdir[0]) {
        snprintf(rp, sizeof(rp), "%s/%s", g_tls->tmpdir, tmpl + 5);
    } else if (tmpl[0] == '/') {
        snprintf(rp, sizeof(rp), "%s", tmpl);
    } else {
        snprintf(rp, sizeof(rp), "%s/%s", base, tmpl);
    }
    int rfd = mkstemp(rp);
    if (rfd < 0) return -1;
    /* Copy generated XXXXXX suffix back into caller's tmpl */
    size_t tlen = strlen(tmpl);
    size_t rlen = strlen(rp);
    if (tlen >= 6 && rlen >= 6) {
        memcpy(tmpl + tlen - 6, rp + rlen - 6, 6);
    }
    int vfd = vfd_alloc_slot(g_tls, 3, rfd, 0, NULL);
    if (vfd < 0) close(rfd);
    return vfd;
}

char *ltb_mkdtemp(char *tmpl) {
    if (!tmpl) { errno = EINVAL; return NULL; }
    if (tmpl[0] == '/' && strncmp(tmpl, "/tmp/", 5) != 0) {
        return mkdtemp(tmpl);
    }
    char rp[PATH_MAX];
    const char *base = (g_tls && g_tls->cwd[0]) ? g_tls->cwd : "/";
    if (strncmp(tmpl, "/tmp/", 5) == 0 && g_tls && g_tls->tmpdir[0]) {
        snprintf(rp, sizeof(rp), "%s/%s", g_tls->tmpdir, tmpl + 5);
    } else {
        snprintf(rp, sizeof(rp), "%s/%s", base, tmpl);
    }
    if (!mkdtemp(rp)) return NULL;
    size_t tlen = strlen(tmpl);
    size_t rlen = strlen(rp);
    if (tlen >= 6 && rlen >= 6) {
        memcpy(tmpl + tlen - 6, rp + rlen - 6, 6);
    }
    return tmpl;
}

/* Sandbox-safe replacement for Toybox xabspath() (does not require open("/", O_PATH)) */
char *ltb_xabspath(const char *path, int flags) {
    if (!path) return NULL;
    char rp[PATH_MAX];
    resolve_vpath(path, rp, sizeof(rp), 0);

    if (flags & (ABS_FILE | ABS_PATH)) {
        if (!(flags & (ABS_KEEP | ABS_LAST))) {
            char realbuf[PATH_MAX];
            if (realpath(rp, realbuf)) return ltb_strdup(realbuf);
            /* Try resolving parent if ABS_PATH (last component might not exist) */
            if (!(flags & ABS_FILE)) {
                char *slash = strrchr(rp, '/');
                if (slash && slash > rp) {
                    *slash = 0;
                    char pbuf[PATH_MAX];
                    if (realpath(rp, pbuf)) {
                        char joined[PATH_MAX];
                        snprintf(joined, sizeof(joined), "%s/%s", pbuf, slash + 1);
                        return ltb_strdup(joined);
                    }
                    *slash = '/';
                }
            }
            return NULL;
        }
        struct stat st;
        if (lstat(rp, &st) != 0) {
            if (flags & ABS_FILE) return NULL;
            char *slash = strrchr(rp, '/');
            if (slash && slash > rp) {
                *slash = 0;
                int ok = (lstat(rp, &st) == 0);
                *slash = '/';
                if (!ok) return NULL;
            }
        }
    } else if (!(flags & ABS_KEEP)) {
        char realbuf[PATH_MAX];
        if (realpath(rp, realbuf)) return ltb_strdup(realbuf);
    }
    return ltb_strdup(rp);
}

int ltb_uname(struct utsname *uts) {
    int rc = uname(uts);
    if (rc == 0 && uts) {
        snprintf(uts->sysname, sizeof(uts->sysname), "Linux");
#if defined(__aarch64__) || defined(__arm64__)
        snprintf(uts->machine, sizeof(uts->machine), "aarch64");
#endif
    }
    return rc;
}

/* =========================================================================
 * Timing, Signals, Subprocess Spawning & Cancellation
 * ========================================================================= */

int ltb_nanosleep(const struct timespec *req, struct timespec *rem) {
    if (!req) { errno = EINVAL; return -1; }
    int64_t total_ns = (int64_t)req->tv_sec * 1000000000LL + (int64_t)req->tv_nsec;
    while (total_ns > 0) {
        ltb_check_cancel();
        int64_t chunk_ns = (total_ns > 20000000LL) ? 20000000LL : total_ns;
        struct timespec ts;
        ts.tv_sec = (time_t)(chunk_ns / 1000000000LL);
        ts.tv_nsec = (long)(chunk_ns % 1000000000LL);
        nanosleep(&ts, NULL);
        total_ns -= chunk_ns;
    }
    ltb_check_cancel();
    if (rem) { rem->tv_sec = 0; rem->tv_nsec = 0; }
    return 0;
}

unsigned int ltb_sleep(unsigned int seconds) {
    struct timespec ts = { (time_t)seconds, 0 };
    ltb_nanosleep(&ts, NULL);
    return 0;
}

int ltb_usleep(useconds_t usec) {
    struct timespec ts = { (time_t)(usec / 1000000U), (long)((usec % 1000000U) * 1000U) };
    return ltb_nanosleep(&ts, NULL);
}

void (*ltb_signal(int sig, void (*func)(int)))(int) {
    (void)sig;
    (void)func;
    return SIG_DFL;
}

int ltb_sigaction(int sig, const struct sigaction *act, struct sigaction *oact) {
    (void)sig;
    (void)act;
    if (oact) memset(oact, 0, sizeof(*oact));
    return 0;
}

mode_t ltb_umask(mode_t mask) {
    if (!g_tls) return umask(mask);
    mode_t old = g_tls->umask_val;
    g_tls->umask_val = mask & 0777;
    return old;
}

int ltb_sethostname(const char *name, size_t len) {
    (void)name;
    (void)len;
    errno = EPERM;
    return -1;
}

int ltb_chroot(const char *path) {
    (void)path;
    errno = EPERM;
    return -1;
}

int ltb_setuid(uid_t uid) { (void)uid; return 0; }
int ltb_setgid(gid_t gid) { (void)gid; return 0; }
uid_t ltb_getuid(void) { return getuid(); }
uid_t ltb_geteuid(void) { return geteuid(); }
gid_t ltb_getgid(void) { return getgid(); }
gid_t ltb_getegid(void) { return getegid(); }

/* Local nommu re-entry worker thread (used by tar -xz on non-seekable pipes & cpio -p) */
static int run_toybox_internal(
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
    const LightningToyboxCallbacks *callbacks,
    int is_nommu_reentry
);

static void *local_child_thread_main(void *arg) {
    LtbLocalChild *ch = (LtbLocalChild *)arg;
    int rc = run_toybox_internal(
        ch->argc,
        ch->argv,
        ch->envp,
        ch->cwd ? ch->cwd : "/",
        ch->stdin_fd,
        ch->stdout_fd,
        ch->stderr_fd,
        ch->is_tty,
        ch->tty_rows,
        ch->tty_cols,
        ch->tmpdir,
        ch->zsh_bin_dir,
        ch->cancel_flag,
        ch->has_cb ? &ch->cb : NULL,
        1
    );
    if (ch->stdin_fd >= 0) { close(ch->stdin_fd); ch->stdin_fd = -1; }
    if (ch->stdout_fd >= 0) { close(ch->stdout_fd); ch->stdout_fd = -1; }
    if (ch->stderr_fd >= 0) { close(ch->stderr_fd); ch->stderr_fd = -1; }

    /* Synchronize done bit via mutex in parent context? Lockless release not needed if mutex acquired,
       just set done atomically under __atomic_store_n. */
    __atomic_store_n(&ch->status, (rc & 0xff) << 8, __ATOMIC_RELEASE);
    __atomic_store_n(&ch->done, 1, __ATOMIC_RELEASE);
    return NULL;
}

static void cleanup_local_children(LtbThreadCtx *ctx) {
    LtbLocalChild *cur = ctx->local_children;
    ctx->local_children = NULL;
    while (cur) {
        LtbLocalChild *next = cur->next;
        if (!cur->joined) pthread_join(cur->thr, NULL);
        if (cur->stdin_fd >= 0) close(cur->stdin_fd);
        if (cur->stdout_fd >= 0) close(cur->stdout_fd);
        if (cur->stderr_fd >= 0) close(cur->stderr_fd);
        if (cur->cwd) free(cur->cwd);
        if (cur->argv) {
            for (int i = 0; i < cur->argc; i++) free(cur->argv[i]);
            free(cur->argv);
        }
        if (cur->envp) {
            for (int i = 0; cur->envp[i]; i++) free(cur->envp[i]);
            free(cur->envp);
        }
        if (cur->tmpdir) free(cur->tmpdir);
        if (cur->zsh_bin_dir) free(cur->zsh_bin_dir);
        free(cur);
        cur = next;
    }
    pthread_mutex_destroy(&ctx->child_mu);
}

pid_t ltb_xpopen_setup(char **argv, int *pipes, void (*callback)(char **argv)) {
    (void)callback;
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) {
        errno = ENOSYS;
        return -1;
    }

    int p_in[2] = {-1, -1};
    int p_out[2] = {-1, -1};
    int in_vfd = pipes ? pipes[0] : 0;
    int out_vfd = pipes ? pipes[1] : 1;

    if (pipes && pipes[0] == -1) {
        if (ltb_pipe(p_in) != 0) return -1;
        in_vfd = p_in[0];
    }
    if (pipes && pipes[1] == -1) {
        if (ltb_pipe(p_out) != 0) {
            if (p_in[0] >= 0) { ltb_close(p_in[0]); ltb_close(p_in[1]); }
            return -1;
        }
        out_vfd = p_out[1];
    }

    int child_in_real = dup_real_for_child(in_vfd);
    int child_out_real = dup_real_for_child(out_vfd);
    int child_err_real = dup_real_for_child(2);

    if (!argv) {
        /* Local nommu re-entry into current toy (tar/cpio) */
        LtbLocalChild *ch = (LtbLocalChild *)calloc(1, sizeof(LtbLocalChild));
        if (!ch) goto err_close;
        ch->stdin_fd = child_in_real;
        ch->stdout_fd = child_out_real;
        ch->stderr_fd = child_err_real;
        ch->cwd = strdup(ctx->cwd[0] ? ctx->cwd : "/");
        ch->is_tty = 0;
        ch->tty_rows = ctx->tty_rows;
        ch->tty_cols = ctx->tty_cols;
        ch->tmpdir = ctx->tmpdir[0] ? strdup(ctx->tmpdir) : NULL;
        ch->zsh_bin_dir = ctx->zsh_bin_dir[0] ? strdup(ctx->zsh_bin_dir) : NULL;
        ch->cancel_flag = ctx->cancel_flag;
        if (ctx->has_cb) {
            ch->cb = ctx->cb;
            ch->has_cb = 1;
        }
        int ac = 0;
        while (toys.argv && toys.argv[ac]) ac++;
        ch->argc = ac;
        ch->argv = (char **)calloc((size_t)ac + 1, sizeof(char *));
        for (int i = 0; i < ac; i++) ch->argv[i] = strdup(toys.argv[i]);
        char **ev = *ltb_environ_ptr();
        int ec = 0;
        while (ev && ev[ec]) ec++;
        ch->envp = (char **)calloc((size_t)ec + 1, sizeof(char *));
        for (int i = 0; i < ec; i++) ch->envp[i] = strdup(ev[i]);

        pthread_mutex_lock(&ctx->child_mu);
        int pid = ctx->next_local_pid--;
        ch->pid = pid;
        ch->next = ctx->local_children;
        ctx->local_children = ch;
        pthread_mutex_unlock(&ctx->child_mu);

        if (pthread_create(&ch->thr, NULL, local_child_thread_main, ch) != 0) {
            ch->joined = 1;
            ch->done = 1;
            errno = EAGAIN;
            return -1;
        }
        if (pipes) {
            if (p_in[0] >= 0) { ltb_close(p_in[0]); pipes[0] = p_in[1]; }
            if (p_out[1] >= 0) { ltb_close(p_out[1]); pipes[1] = p_out[0]; }
        }
        return (pid_t)pid;
    }

    if (!ctx->has_cb || !ctx->cb.spawn_cmd) {
        errno = ENOSYS;
        goto err_close;
    }

    int immediate_errno = 0;
    const char *prog = argv[0];
    char **ev = *ltb_environ_ptr();
    int pid = ctx->cb.spawn_cmd(
        ctx->cb.ctx,
        prog,
        (const char *const *)argv,
        (const char *const *)ev,
        ctx->cwd[0] ? ctx->cwd : "/",
        child_in_real,
        child_out_real,
        child_err_real,
        &immediate_errno
    );
    if (pid <= 0) {
        if (child_in_real >= 0) close(child_in_real);
        if (child_out_real >= 0) close(child_out_real);
        if (child_err_real >= 0) close(child_err_real);
        if (p_in[0] >= 0) { ltb_close(p_in[0]); ltb_close(p_in[1]); }
        if (p_out[0] >= 0) { ltb_close(p_out[0]); ltb_close(p_out[1]); }
        errno = immediate_errno ? immediate_errno : ENOENT;
        return -1;
    }
    if (pipes) {
        if (p_in[0] >= 0) { ltb_close(p_in[0]); pipes[0] = p_in[1]; }
        if (p_out[1] >= 0) { ltb_close(p_out[1]); pipes[1] = p_out[0]; }
    }
    return (pid_t)pid;

err_close:
    if (child_in_real >= 0) close(child_in_real);
    if (child_out_real >= 0) close(child_out_real);
    if (child_err_real >= 0) close(child_err_real);
    if (p_in[0] >= 0) { ltb_close(p_in[0]); ltb_close(p_in[1]); }
    if (p_out[0] >= 0) { ltb_close(p_out[0]); ltb_close(p_out[1]); }
    return -1;
}

void ltb_xexec(char **argv) {
    if (!argv || !argv[0]) ltb_abort_thread(127);
    pid_t pid = ltb_xpopen_setup(argv, NULL, NULL);
    if (pid < 0) {
        toys.exitval = (errno == ENOENT) ? 127 : 126;
        perror_msg("exec %s", argv[0]);
        ltb_abort_thread(toys.exitval);
    }
    int status = 0;
    while (ltb_waitpid(pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        ltb_abort_thread(127);
    }
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : (WTERMSIG(status) + 128);
    ltb_abort_thread(code);
}

pid_t ltb_xargs_spawn(char **argv, int pass_stdin, int open_tty_for_stdin) {
    int pipes[2] = {0, 1};
    int opened_vfd = -1;
    if (!pass_stdin) {
        opened_vfd = ltb_open(open_tty_for_stdin ? "/dev/tty" : "/dev/null", O_RDONLY);
        pipes[0] = (opened_vfd >= 0) ? opened_vfd : 0;
    }
    pid_t pid = ltb_xpopen_setup(argv, pipes, NULL);
    if (opened_vfd >= 0) ltb_close(opened_vfd);
    return pid;
}

void ltb_execve_and_exit(const char *prog, char **argv, char **envp) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx || !ctx->has_cb || !ctx->cb.spawn_cmd) {
        errno = ENOSYS;
        return;
    }
    int in_real = dup_real_for_child(0);
    int out_real = dup_real_for_child(1);
    int err_real = dup_real_for_child(2);
    int immediate_errno = 0;
    int pid = ctx->cb.spawn_cmd(
        ctx->cb.ctx,
        prog,
        (const char *const *)argv,
        (const char *const *)envp,
        ctx->cwd[0] ? ctx->cwd : "/",
        in_real,
        out_real,
        err_real,
        &immediate_errno
    );
    if (pid <= 0) {
        if (in_real >= 0) close(in_real);
        if (out_real >= 0) close(out_real);
        if (err_real >= 0) close(err_real);
        errno = immediate_errno ? immediate_errno : ENOENT;
        return;
    }
    int status = 0;
    while (ltb_waitpid((pid_t)pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        ltb_abort_thread(127);
    }
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : (WTERMSIG(status) + 128);
    ltb_abort_thread(code);
}

FILE *ltb_popen(const char *command, const char *type) {
    if (!command || !type || !g_tls) { errno = EINVAL; return NULL; }
    int is_read = (*type == 'r');
    int pipes[2] = { is_read ? 0 : -1, is_read ? -1 : 1 };
    char *sh_argv[] = { "sh", "-c", (char *)command, NULL };
    pid_t pid = ltb_xpopen_setup(sh_argv, pipes, NULL);
    if (pid < 0) return NULL;
    int pfd = is_read ? pipes[1] : pipes[0];
    FILE *fp = ltb_fdopen(pfd, type);
    if (!fp) {
        ltb_close(pfd);
        int st = 0;
        (void)ltb_waitpid(pid, &st, 0);
        return NULL;
    }
    for (int i = 0; i < LTB_MAX_POPENS; i++) {
        if (!g_tls->popens[i].in_use) {
            g_tls->popens[i].in_use = 1;
            g_tls->popens[i].fp = fp;
            g_tls->popens[i].pid = (int)pid;
            break;
        }
    }
    return fp;
}

int ltb_pclose(FILE *stream) {
    if (!stream || !g_tls) { errno = EINVAL; return -1; }
    int pid = -1;
    for (int i = 0; i < LTB_MAX_POPENS; i++) {
        if (g_tls->popens[i].in_use && g_tls->popens[i].fp == stream) {
            pid = g_tls->popens[i].pid;
            g_tls->popens[i].in_use = 0;
            g_tls->popens[i].fp = NULL;
            g_tls->popens[i].pid = 0;
            break;
        }
    }
    ltb_fclose(stream);
    if (pid <= 0 && pid >= -1) { errno = ECHILD; return -1; }
    int status = 0;
    while (ltb_waitpid((pid_t)pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        return -1;
    }
    return status;
}

int ltb_system(const char *cmd) {
    if (!cmd) return 1;
    char *sh_argv[] = { "sh", "-c", (char *)cmd, NULL };
    pid_t pid = ltb_xpopen_setup(sh_argv, NULL, NULL);
    if (pid < 0) return -1;
    int status = 0;
    while (ltb_waitpid(pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        return -1;
    }
    return status;
}

pid_t ltb_waitpid(pid_t pid, int *status, int options) {
    LtbThreadCtx *ctx = g_tls;
    if (!ctx) {
        errno = ECHILD;
        return -1;
    }
    /* Negative local PID (used for local pthread reentry like tar/cpio) */
    if (pid < -1 || pid == -1) {
        for (;;) {
            LtbLocalChild *match = NULL;
            pthread_mutex_lock(&ctx->child_mu);
            for (LtbLocalChild *c = ctx->local_children; c; c = c->next) {
                if ((pid == -1 || c->pid == (int)pid) && !c->joined) {
                    if (__atomic_load_n(&c->done, __ATOMIC_ACQUIRE)) {
                        match = c;
                        c->joined = 1;
                        break;
                    }
                }
            }
            pthread_mutex_unlock(&ctx->child_mu);
            if (match) {
                pthread_join(match->thr, NULL);
                if (status) *status = __atomic_load_n(&match->status, __ATOMIC_ACQUIRE);
                return (pid_t)match->pid;
            }
            if (pid < -1) {
                ltb_check_cancel();
                if (options & WNOHANG) return 0;
                struct timespec ts = { 0, 2000000L };
                nanosleep(&ts, NULL);
                continue;
            }
            break;
        }
    }
    if (!ctx->has_cb || !ctx->cb.wait_cmd) {
        errno = ECHILD;
        return -1;
    }
    ltb_check_cancel();
    int st = 0;
    int r = ctx->cb.wait_cmd(ctx->cb.ctx, (int)pid, &st, options);
    if (r < 0) {
        errno = ECHILD;
        return -1;
    }
    if (status) *status = st;
    return (pid_t)r;
}

pid_t ltb_wait4(pid_t pid, int *status, int options, struct rusage *rusage) {
    pid_t r = ltb_waitpid(pid, status, options);
    if (r > 0 && rusage) memset(rusage, 0, sizeof(*rusage));
    return r;
}

int ltb_kill(pid_t pid, int sig) {
    LtbThreadCtx *ctx = g_tls;
    if (ctx && ctx->has_cb && ctx->cb.kill_cmd) {
        return ctx->cb.kill_cmd(ctx->cb.ctx, (int)(pid < 0 ? -pid : pid), sig);
    }
    errno = ESRCH;
    return -1;
}

/* =========================================================================
 * Public Entrypoints & Registry Introspection
 * ========================================================================= */

static int toy_array_count(void) {
    return ltb_toy_list_count;
}

LTB_EXPORT int lightning_toybox_applet_count(void) {
    return toy_array_count();
}

LTB_EXPORT const char *lightning_toybox_applet_name(int index) {
    extern struct toy_list toy_list[];
    if (index < 0 || index >= ltb_toy_list_count) return NULL;
    return toy_list[index].name;
}

LTB_EXPORT int lightning_toybox_has_applet(const char *name) {
    if (!name || !*name) return 0;
    if (strcmp(name, "toybox") == 0) return 1;
    return toy_find((char *)name) != NULL ? 1 : 0;
}

static int run_toybox_internal(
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
    const LightningToyboxCallbacks *callbacks,
    int is_nommu_reentry
) {
    if (argc <= 0 || !argv || !argv[0]) return 127;

    LtbThreadCtx *prev_tls = g_tls;
    LtbThreadCtx *ctx = (LtbThreadCtx *)calloc(1, sizeof(LtbThreadCtx));
    if (!ctx) return 1;
    pthread_mutex_init(&ctx->child_mu, NULL);
    ctx->next_local_pid = -1000;
    ctx->is_nommu_reentry = is_nommu_reentry;
    ctx->cancel_flag = cancel_flag;
    ctx->is_tty = is_tty ? 1 : 0;
    ctx->tty_rows = tty_rows > 0 ? tty_rows : 24;
    ctx->tty_cols = tty_cols > 0 ? tty_cols : 80;
    ctx->umask_val = 022;
    if (callbacks) {
        ctx->cb = *callbacks;
        ctx->has_cb = 1;
    }

    /* Reasonable POSIX termios defaults */
    memset(&ctx->termios_state, 0, sizeof(ctx->termios_state));
    ctx->termios_state.c_iflag = ICRNL | IXON;
    ctx->termios_state.c_oflag = OPOST | ONLCR;
    ctx->termios_state.c_cflag = CS8 | CREAD;
    ctx->termios_state.c_lflag = ICANON | ECHO | ISIG;

    if (cwd && *cwd) normalize_path(cwd, ctx->cwd, sizeof(ctx->cwd));
    else snprintf(ctx->cwd, sizeof(ctx->cwd), "/");
    if (tmpdir && *tmpdir) snprintf(ctx->tmpdir, sizeof(ctx->tmpdir), "%s", tmpdir);
    if (zsh_bin_dir && *zsh_bin_dir) snprintf(ctx->zsh_bin_dir, sizeof(ctx->zsh_bin_dir), "%s", zsh_bin_dir);

    env_init_from(ctx, envp);

    /* Duplicate stdio descriptors into virtual FDs 0, 1, 2 */
    int raw0 = (stdin_fd >= 0) ? dup(stdin_fd) : open("/dev/null", O_RDONLY);
    int raw1 = (stdout_fd >= 0) ? dup(stdout_fd) : open("/dev/null", O_WRONLY);
    int raw2 = (stderr_fd >= 0) ? dup(stderr_fd) : open("/dev/null", O_WRONLY);
    if (raw0 < 0) raw0 = open("/dev/null", O_RDONLY);
    if (raw1 < 0) raw1 = open("/dev/null", O_WRONLY);
    if (raw2 < 0) raw2 = open("/dev/null", O_WRONLY);

    set_nosigpipe(raw0);
    set_nosigpipe(raw1);
    set_nosigpipe(raw2);

    ctx->vfds[0] = (LtbVfd){ .real_fd = raw0, .in_use = 1, .is_tty = (is_tty && stdin_fd >= 0), .dir_path = NULL };
    ctx->vfds[1] = (LtbVfd){ .real_fd = raw1, .in_use = 1, .is_tty = (is_tty && stdout_fd >= 0), .dir_path = NULL };
    ctx->vfds[2] = (LtbVfd){ .real_fd = raw2, .in_use = 1, .is_tty = (is_tty && stderr_fd >= 0), .dir_path = NULL };

    refresh_stdio_stream(ctx, 0);
    refresh_stdio_stream(ctx, 1);
    refresh_stdio_stream(ctx, 2);

    /* Reset thread-local Toybox structs BEFORE running */
    memset(&toys, 0, sizeof(toys));
    memset(&this, 0, sizeof(this));
    memset(toybuf, 0, sizeof(toybuf));
    memset(libbuf, 0, sizeof(libbuf));
    ltb_reset_lib_tls();

    g_tls = ctx;
    toys.rebound = &ctx->top_jmp;
    ctx->has_top_jmp = 1;

    /* Copy argv into tracked heap with argv_buf[0]="toybox" so main.c `argv - 1` is always valid */
    char **argv_buf = (char **)ltb_calloc((size_t)argc + 2, sizeof(char *));
    argv_buf[0] = ltb_strdup("toybox");
    char **argv_copy = argv_buf + 1;
    for (int i = 0; i < argc; i++) argv_copy[i] = ltb_strdup(argv[i]);
    argv_copy[argc] = NULL;

    if (sigsetjmp(ctx->top_jmp, 1) == 0) {
        if (is_nommu_reentry) {
            /* Set high bit of argv[0][0] just like Toybox nommu protocol */
            argv_copy[0][0] = (char)((unsigned char)argv_copy[0][0] | 0x80U);
        }
        (void)ltb_toybox_main_entry(argc, argv_copy);
    }

    int exit_code = (int)(unsigned char)toys.exitval;
    toys.rebound = NULL;
    ctx->has_top_jmp = 0;

    cleanup_local_children(ctx);
    cleanup_heap_and_resources(ctx);

    memset(&toys, 0, sizeof(toys));
    memset(&this, 0, sizeof(this));

    g_tls = prev_tls;
    free(ctx);
    return exit_code;
}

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
) {
    return run_toybox_internal(
        argc, argv, envp, cwd,
        stdin_fd, stdout_fd, stderr_fd,
        is_tty, tty_rows, tty_cols,
        tmpdir, zsh_bin_dir, cancel_flag, callbacks, 0
    );
}
