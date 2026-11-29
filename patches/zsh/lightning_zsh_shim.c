#define LIGHTNING_ZSH_SHIM_IMPL 1
#include "lightning_zsh_shim.h"

#include <pthread.h>
#include <sys/ioctl.h>
#include <sys/stat.h>

#if defined(__APPLE__)
# include <crt_externs.h>
#endif

/* Zsh entrypoint linked into zsh_embedded (main.c is omitted) */
extern int zsh_main(int argc, char **argv);

/* =========================================================================
 * Resettable Per-Slot Zsh Data/BSS Section Boundaries
 * ========================================================================= */
#if defined(__APPLE__)
# if defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 0
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d0");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d0");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b0");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b0");
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 1
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d1");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d1");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b1");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b1");
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 2
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d2");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d2");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b2");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b2");
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 3
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d3");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d3");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b3");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b3");
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 4
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d4");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d4");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b4");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b4");
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 5
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d5");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d5");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b5");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b5");
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 6
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d6");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d6");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b6");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b6");
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 7
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d7");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d7");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b7");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b7");
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 8
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_d8");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_d8");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_b8");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_b8");
# else
extern uint8_t lzsh_sec_data_start __asm("section$start$__DATA$__zsh_data");
extern uint8_t lzsh_sec_data_end   __asm("section$end$__DATA$__zsh_data");
extern uint8_t lzsh_sec_bss_start  __asm("section$start$__DATA$__zsh_bss");
extern uint8_t lzsh_sec_bss_end    __asm("section$end$__DATA$__zsh_bss");
# endif
#elif defined(__ELF__)
# if defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 0
extern uint8_t __start_zsh_d0[] __attribute__((weak));
extern uint8_t __stop_zsh_d0[]  __attribute__((weak));
extern uint8_t __start_zsh_b0[]  __attribute__((weak));
extern uint8_t __stop_zsh_b0[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d0
#  define lzsh_sec_data_end   __stop_zsh_d0
#  define lzsh_sec_bss_start  __start_zsh_b0
#  define lzsh_sec_bss_end    __stop_zsh_b0
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 1
extern uint8_t __start_zsh_d1[] __attribute__((weak));
extern uint8_t __stop_zsh_d1[]  __attribute__((weak));
extern uint8_t __start_zsh_b1[]  __attribute__((weak));
extern uint8_t __stop_zsh_b1[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d1
#  define lzsh_sec_data_end   __stop_zsh_d1
#  define lzsh_sec_bss_start  __start_zsh_b1
#  define lzsh_sec_bss_end    __stop_zsh_b1
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 2
extern uint8_t __start_zsh_d2[] __attribute__((weak));
extern uint8_t __stop_zsh_d2[]  __attribute__((weak));
extern uint8_t __start_zsh_b2[]  __attribute__((weak));
extern uint8_t __stop_zsh_b2[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d2
#  define lzsh_sec_data_end   __stop_zsh_d2
#  define lzsh_sec_bss_start  __start_zsh_b2
#  define lzsh_sec_bss_end    __stop_zsh_b2
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 3
extern uint8_t __start_zsh_d3[] __attribute__((weak));
extern uint8_t __stop_zsh_d3[]  __attribute__((weak));
extern uint8_t __start_zsh_b3[]  __attribute__((weak));
extern uint8_t __stop_zsh_b3[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d3
#  define lzsh_sec_data_end   __stop_zsh_d3
#  define lzsh_sec_bss_start  __start_zsh_b3
#  define lzsh_sec_bss_end    __stop_zsh_b3
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 4
extern uint8_t __start_zsh_d4[] __attribute__((weak));
extern uint8_t __stop_zsh_d4[]  __attribute__((weak));
extern uint8_t __start_zsh_b4[]  __attribute__((weak));
extern uint8_t __stop_zsh_b4[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d4
#  define lzsh_sec_data_end   __stop_zsh_d4
#  define lzsh_sec_bss_start  __start_zsh_b4
#  define lzsh_sec_bss_end    __stop_zsh_b4
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 5
extern uint8_t __start_zsh_d5[] __attribute__((weak));
extern uint8_t __stop_zsh_d5[]  __attribute__((weak));
extern uint8_t __start_zsh_b5[]  __attribute__((weak));
extern uint8_t __stop_zsh_b5[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d5
#  define lzsh_sec_data_end   __stop_zsh_d5
#  define lzsh_sec_bss_start  __start_zsh_b5
#  define lzsh_sec_bss_end    __stop_zsh_b5
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 6
extern uint8_t __start_zsh_d6[] __attribute__((weak));
extern uint8_t __stop_zsh_d6[]  __attribute__((weak));
extern uint8_t __start_zsh_b6[]  __attribute__((weak));
extern uint8_t __stop_zsh_b6[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d6
#  define lzsh_sec_data_end   __stop_zsh_d6
#  define lzsh_sec_bss_start  __start_zsh_b6
#  define lzsh_sec_bss_end    __stop_zsh_b6
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 7
extern uint8_t __start_zsh_d7[] __attribute__((weak));
extern uint8_t __stop_zsh_d7[]  __attribute__((weak));
extern uint8_t __start_zsh_b7[]  __attribute__((weak));
extern uint8_t __stop_zsh_b7[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d7
#  define lzsh_sec_data_end   __stop_zsh_d7
#  define lzsh_sec_bss_start  __start_zsh_b7
#  define lzsh_sec_bss_end    __stop_zsh_b7
# elif defined(LIGHTNING_ZSH_SLOT_ID) && LIGHTNING_ZSH_SLOT_ID == 8
extern uint8_t __start_zsh_d8[] __attribute__((weak));
extern uint8_t __stop_zsh_d8[]  __attribute__((weak));
extern uint8_t __start_zsh_b8[]  __attribute__((weak));
extern uint8_t __stop_zsh_b8[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_d8
#  define lzsh_sec_data_end   __stop_zsh_d8
#  define lzsh_sec_bss_start  __start_zsh_b8
#  define lzsh_sec_bss_end    __stop_zsh_b8
# else
extern uint8_t __start_zsh_data[] __attribute__((weak));
extern uint8_t __stop_zsh_data[]  __attribute__((weak));
extern uint8_t __start_zsh_bss[]  __attribute__((weak));
extern uint8_t __stop_zsh_bss[]   __attribute__((weak));
#  define lzsh_sec_data_start __start_zsh_data
#  define lzsh_sec_data_end   __stop_zsh_data
#  define lzsh_sec_bss_start  __start_zsh_bss
#  define lzsh_sec_bss_end    __stop_zsh_bss
# endif
#endif

static uint8_t *g_data_snapshot = NULL;
static size_t g_data_snapshot_size = 0;

static void reset_or_snapshot_zsh_sections(void) {
#if defined(__APPLE__)
    uint8_t *d_start = &lzsh_sec_data_start;
    uint8_t *d_end = &lzsh_sec_data_end;
    uint8_t *b_start = &lzsh_sec_bss_start;
    uint8_t *b_end = &lzsh_sec_bss_end;
#elif defined(__ELF__)
    uint8_t *d_start = lzsh_sec_data_start;
    uint8_t *d_end = lzsh_sec_data_end;
    uint8_t *b_start = lzsh_sec_bss_start;
    uint8_t *b_end = lzsh_sec_bss_end;
#else
    uint8_t *d_start = NULL, *d_end = NULL, *b_start = NULL, *b_end = NULL;
#endif
    if (d_start && d_end && d_end > d_start) {
        size_t d_sz = (size_t)(d_end - d_start);
        if (!g_data_snapshot) {
            g_data_snapshot = (uint8_t *)malloc(d_sz);
            if (g_data_snapshot) {
                memcpy(g_data_snapshot, d_start, d_sz);
                g_data_snapshot_size = d_sz;
            }
        } else if (g_data_snapshot_size == d_sz) {
            memcpy(d_start, g_data_snapshot, d_sz);
        }
    }
    if (b_start && b_end && b_end > b_start) {
        memset(b_start, 0, (size_t)(b_end - b_start));
    }
}

/* =========================================================================
 * Tracked Heap Allocator (clean session-end teardown)
 * ========================================================================= */
#define HEAP_TOMBSTONE ((void *)(uintptr_t)1)

static pthread_mutex_t g_heap_mu = PTHREAD_MUTEX_INITIALIZER;
static void **g_heap_slots = NULL;
static size_t g_heap_cap = 0;
static size_t g_heap_count = 0;
static size_t g_heap_used = 0;

static inline size_t ptr_hash(uintptr_t v) {
    v ^= v >> 33;
    v *= 0xff51afd7ed558ccdULL;
    v ^= v >> 33;
    v *= 0xc4ceb9fe1a85ec53ULL;
    v ^= v >> 33;
    return (size_t)v;
}

static void heap_rehash_locked(size_t new_cap) {
    void **new_slots = (void **)calloc(new_cap, sizeof(void *));
    if (!new_slots) return;
    size_t mask = new_cap - 1;
    for (size_t i = 0; i < g_heap_cap; i++) {
        void *p = g_heap_slots[i];
        if (p != NULL && p != HEAP_TOMBSTONE) {
            size_t idx = ptr_hash((uintptr_t)p) & mask;
            while (new_slots[idx] != NULL) {
                idx = (idx + 1) & mask;
            }
            new_slots[idx] = p;
        }
    }
    free(g_heap_slots);
    g_heap_slots = new_slots;
    g_heap_cap = new_cap;
    g_heap_used = g_heap_count;
}

static void heap_track_insert(void *p) {
    if (!p) return;
    pthread_mutex_lock(&g_heap_mu);
    if (g_heap_cap == 0) {
        heap_rehash_locked(4096);
    } else if ((g_heap_used + 1) * 10 >= g_heap_cap * 6) {
        size_t next_cap = g_heap_count * 2 >= g_heap_cap ? g_heap_cap * 2 : g_heap_cap;
        if (next_cap < 4096) next_cap = 4096;
        heap_rehash_locked(next_cap);
    }
    if (g_heap_slots) {
        size_t mask = g_heap_cap - 1;
        size_t idx = ptr_hash((uintptr_t)p) & mask;
        size_t first_tomb = (size_t)-1;
        for (;;) {
            void *cur = g_heap_slots[idx];
            if (cur == NULL) {
                size_t dst = (first_tomb != (size_t)-1) ? first_tomb : idx;
                g_heap_slots[dst] = p;
                g_heap_count++;
                if (first_tomb == (size_t)-1) g_heap_used++;
                break;
            }
            if (cur == p) break;
            if (cur == HEAP_TOMBSTONE && first_tomb == (size_t)-1) {
                first_tomb = idx;
            }
            idx = (idx + 1) & mask;
        }
    }
    pthread_mutex_unlock(&g_heap_mu);
}

static int heap_track_remove(void *p) {
    if (!p) return 0;
    int found = 0;
    pthread_mutex_lock(&g_heap_mu);
    if (g_heap_slots && g_heap_cap > 0) {
        size_t mask = g_heap_cap - 1;
        size_t idx = ptr_hash((uintptr_t)p) & mask;
        for (;;) {
            void *cur = g_heap_slots[idx];
            if (cur == NULL) break;
            if (cur == p) {
                g_heap_slots[idx] = HEAP_TOMBSTONE;
                if (g_heap_count > 0) g_heap_count--;
                found = 1;
                break;
            }
            idx = (idx + 1) & mask;
        }
    }
    pthread_mutex_unlock(&g_heap_mu);
    return found;
}

static void heap_free_all(void) {
    pthread_mutex_lock(&g_heap_mu);
    if (g_heap_slots) {
        for (size_t i = 0; i < g_heap_cap; i++) {
            void *p = g_heap_slots[i];
            if (p != NULL && p != HEAP_TOMBSTONE) {
                free(p);
            }
        }
        free(g_heap_slots);
        g_heap_slots = NULL;
    }
    g_heap_cap = 0;
    g_heap_count = 0;
    g_heap_used = 0;
    pthread_mutex_unlock(&g_heap_mu);
}

LIGHTNING_EXPORT void *lightning_zsh_malloc(size_t size) {
    void *p = malloc(size ? size : 1);
    heap_track_insert(p);
    return p;
}

LIGHTNING_EXPORT void *lightning_zsh_calloc(size_t count, size_t size) {
    void *p = calloc(count ? count : 1, size ? size : 1);
    heap_track_insert(p);
    return p;
}

LIGHTNING_EXPORT void *lightning_zsh_realloc(void *ptr, size_t size) {
    if (!ptr) return lightning_zsh_malloc(size);
    (void)heap_track_remove(ptr);
    void *np = realloc(ptr, size ? size : 1);
    if (np) {
        heap_track_insert(np);
    } else {
        heap_track_insert(ptr);
    }
    return np;
}

LIGHTNING_EXPORT void lightning_zsh_free(void *ptr) {
    if (!ptr) return;
    /* Remove if tracked; still free untracked buffers (e.g. open_memstream) safely. */
    (void)heap_track_remove(ptr);
    free(ptr);
}

LIGHTNING_EXPORT char *lightning_zsh_strdup(const char *s) {
    if (!s) return NULL;
    size_t len = strlen(s) + 1;
    char *copy = (char *)lightning_zsh_malloc(len);
    if (copy) memcpy(copy, s, len);
    return copy;
}

/* =========================================================================
 * Session Global State (Protected inside shim, NOT in __zsh_data)
 * ========================================================================= */
#define MAX_SUBSH_JMP 64
#define MAX_COMPLETED_PROCS 128
#define MAX_FP_MAP 256

typedef struct VfdEntry {
    int in_use;
    int real_fd;
    int is_tty;
    int cloexec;
    int fl;
} VfdEntry;

typedef struct CompletedProc {
    int pid;
    int status;
} CompletedProc;

typedef struct FpMapEntry {
    FILE *fp;
    int vfd;
    int is_std;
} FpMapEntry;

static VfdEntry g_vfds[LIGHTNING_MAX_VFDS];
static pthread_mutex_t g_vfd_mu = PTHREAD_MUTEX_INITIALIZER;

static FpMapEntry g_fp_map[MAX_FP_MAP];
static pthread_mutex_t g_fp_mu = PTHREAD_MUTEX_INITIALIZER;
static FILE *g_std_stdin = NULL;
static FILE *g_std_stdout = NULL;
static FILE *g_std_stderr = NULL;

static char g_session_cwd[PATH_MAX] = "/";
static char g_tmpdir[PATH_MAX] = "/tmp";
static char g_zsh_bin_dir[PATH_MAX] = "";
static int g_is_tty = 0;
static int g_tty_base_fd = -1;
static int g_rows = 24;
static int g_cols = 80;
static struct termios g_termios;
static pid_t g_session_pid = 1000;
static pid_t g_fg_pgrp = 1000;
static int g_last_fg_external_pid = -1;

static LightningZshCallbacks g_cb = {0};

static int g_wake_pipe[2] = {-1, -1};
static pthread_mutex_t g_wait_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_wait_cond = PTHREAD_COND_INITIALIZER;

static struct sigaction g_sig_actions[64];
static sigset_t g_sig_mask;
static uint64_t g_pending_sigs = 0;
static int g_delivering_sigs = 0;
static volatile int g_cancel_requested = 0;

static LightningSubshJmp *g_subsh_stack[MAX_SUBSH_JMP];
static int g_subsh_depth = 0;
static sigjmp_buf g_main_exit_jmp;
static int g_main_exit_code = 0;
static int g_in_session = 0;

static CompletedProc g_completed_procs[MAX_COMPLETED_PROCS];
static int g_completed_count = 0;
static int g_next_synth_pid = 20000;

#define MAX_SPAWN_EXTRA_FD_SLOTS 64
typedef struct SpawnExtraFds {
    int in_use;
    int pid;
    int fds[8];
    int count;
} SpawnExtraFds;
static SpawnExtraFds g_spawn_extra_fds[MAX_SPAWN_EXTRA_FD_SLOTS];

static pthread_mutex_t g_multio_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_multio_cond = PTHREAD_COND_INITIALIZER;
static int g_active_multio = 0;

static pthread_mutex_t g_env_mu = PTHREAD_MUTEX_INITIALIZER;
LIGHTNING_EXPORT char **lightning_zsh_environ = NULL;
static size_t g_env_cap = 0;

/* Built-in termcap globals */
LIGHTNING_EXPORT char lightning_zsh_PC = '\0';
LIGHTNING_EXPORT char *lightning_zsh_BC = NULL;
LIGHTNING_EXPORT char *lightning_zsh_UP = NULL;
LIGHTNING_EXPORT short lightning_zsh_ospeed = 15; /* B38400 */

/* =========================================================================
 * Wake Pipe Helpers
 * ========================================================================= */
static void wake_pipe_init(void) {
    if (pipe(g_wake_pipe) == 0) {
        for (int i = 0; i < 2; i++) {
            int fl = fcntl(g_wake_pipe[i], F_GETFL, 0);
            if (fl >= 0) fcntl(g_wake_pipe[i], F_SETFL, fl | O_NONBLOCK);
            fcntl(g_wake_pipe[i], F_SETFD, FD_CLOEXEC);
        }
    } else {
        g_wake_pipe[0] = -1;
        g_wake_pipe[1] = -1;
    }
}

static void wake_pipe_close(void) {
    for (int i = 0; i < 2; i++) {
        if (g_wake_pipe[i] >= 0) {
            close(g_wake_pipe[i]);
            g_wake_pipe[i] = -1;
        }
    }
}

static void wake_pipe_signal(void) {
    int wfd = g_wake_pipe[1];
    if (wfd >= 0) {
        char b = 1;
        ssize_t r = write(wfd, &b, 1);
        (void)r;
    }
}

static void wake_pipe_drain(void) {
    int rfd = g_wake_pipe[0];
    if (rfd >= 0) {
        char buf[64];
        while (read(rfd, buf, sizeof(buf)) > 0) {}
    }
}

/* =========================================================================
 * Virtual Path Translation (Never Calls Host chdir())
 * ========================================================================= */
static void normalize_abs_path(const char *in, char *out, size_t out_sz) {
    if (!out || out_sz == 0) return;
    const char *segs[128];
    size_t seg_lens[128];
    int depth = 0;
    const char *p = in;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != '/') p++;
        size_t len = (size_t)(p - start);
        if (len == 1 && start[0] == '.') {
            continue;
        } else if (len == 2 && start[0] == '.' && start[1] == '.') {
            if (depth > 0) depth--;
        } else if (depth < 128) {
            segs[depth] = start;
            seg_lens[depth] = len;
            depth++;
        }
    }
    if (depth == 0) {
        snprintf(out, out_sz, "/");
        return;
    }
    size_t pos = 0;
    for (int i = 0; i < depth; i++) {
        if (pos + 1 + seg_lens[i] >= out_sz) break;
        out[pos++] = '/';
        memcpy(out + pos, segs[i], seg_lens[i]);
        pos += seg_lens[i];
    }
    out[pos] = '\0';
}

static int parse_dev_fd(const char *path, int *out_vfd) {
    if (!path) return 0;
    const char *num = NULL;
    if (strncmp(path, "/dev/fd/", 8) == 0) {
        num = path + 8;
    } else if (strncmp(path, "/proc/self/fd/", 14) == 0) {
        num = path + 14;
    }
    if (!num || *num < '0' || *num > '9') return 0;
    char *end = NULL;
    long v = strtol(num, &end, 10);
    if (!end || *end != '\0' || v < 0 || v >= LIGHTNING_MAX_VFDS) return 0;
    *out_vfd = (int)v;
    return 1;
}

static int is_virtual_tty_path(const char *path) {
    if (!path) return 0;
    return strcmp(path, "/dev/tty") == 0 || strcmp(path, "/dev/ttys000") == 0;
}

static int is_executable_bin_path(const char *rp) {
    if (!rp || !*rp) return 0;
    if (g_zsh_bin_dir[0] != '\0') {
        size_t blen = strlen(g_zsh_bin_dir);
        if (strncmp(rp, g_zsh_bin_dir, blen) == 0 && (rp[blen] == '/' || rp[blen] == '\0')) {
            return 1;
        }
    }
    if (strstr(rp, "/.zsh-bin/") != NULL || strstr(rp, "/.local/bin/") != NULL) {
        return 1;
    }
    return 0;
}

static const char *resolve_vpath(const char *path, char *buf, size_t buf_sz, int try_bin_fallback) {
    if (!path || !*path) return path;

    char combined[PATH_MAX * 2];
    if (path[0] == '/') {
        snprintf(combined, sizeof(combined), "%s", path);
    } else {
        snprintf(combined, sizeof(combined), "%s/%s", g_session_cwd, path);
    }

    char norm[PATH_MAX];
    normalize_abs_path(combined, norm, sizeof(norm));

    /* Map /tmp and /tmp/... to session TMPDIR when redirected */
    if (g_tmpdir[0] != '\0' && strcmp(g_tmpdir, "/tmp") != 0) {
        if (strcmp(norm, "/tmp") == 0) {
            snprintf(buf, buf_sz, "%s", g_tmpdir);
            return buf;
        }
        if (strncmp(norm, "/tmp/", 5) == 0) {
            snprintf(buf, buf_sz, "%s/%s", g_tmpdir, norm + 5);
            return buf;
        }
    }

    /* Map /home/mobile and /root guest home paths to host HOME when absent on host */
    if (strcmp(norm, "/home/mobile") == 0 || strncmp(norm, "/home/mobile/", 13) == 0 ||
        strcmp(norm, "/root") == 0 || strncmp(norm, "/root/", 6) == 0) {
        const char *prefix = (norm[1] == 'h') ? "/home/mobile" : "/root";
        const char *home = lightning_zsh_getenv("HOME");
        if (home && *home && strcmp(home, prefix) != 0) {
            struct stat hst;
            if (lstat(prefix, &hst) != 0) {
                const char *rest = norm + ((norm[1] == 'h') ? 12 : 5);
                char rewritten[PATH_MAX];
                if (*rest) snprintf(rewritten, sizeof(rewritten), "%s%s", home, rest);
                else snprintf(rewritten, sizeof(rewritten), "%s", home);
                normalize_abs_path(rewritten, norm, sizeof(norm));
            }
        }
    }

    /* Fallback /bin/<cmd>, /usr/bin/<cmd>, /usr/local/bin/<cmd> to .zsh-bin if not found */
    if (try_bin_fallback && g_zsh_bin_dir[0] != '\0') {
        const char *cmd = NULL;
        if (strncmp(norm, "/bin/", 5) == 0) cmd = norm + 5;
        else if (strncmp(norm, "/usr/bin/", 9) == 0) cmd = norm + 9;
        else if (strncmp(norm, "/usr/local/bin/", 15) == 0) cmd = norm + 15;
        if (cmd && *cmd && !strchr(cmd, '/')) {
            struct stat st;
            if (lstat(norm, &st) != 0) {
                char alt[PATH_MAX];
                snprintf(alt, sizeof(alt), "%s/%s", g_zsh_bin_dir, cmd);
                if (lstat(alt, &st) == 0) {
                    snprintf(buf, buf_sz, "%s", alt);
                    return buf;
                }
                char alt_local_raw[PATH_MAX * 2];
                char alt_local[PATH_MAX];
                snprintf(alt_local_raw, sizeof(alt_local_raw), "%s/../.local/bin/%s", g_zsh_bin_dir, cmd);
                normalize_abs_path(alt_local_raw, alt_local, sizeof(alt_local));
                if (lstat(alt_local, &st) == 0) {
                    snprintf(buf, buf_sz, "%s", alt_local);
                    return buf;
                }
            }
        }
    }

    snprintf(buf, buf_sz, "%s", norm);
    return buf;
}

/* =========================================================================
 * Environment Variable Management (Isolated per Session)
 * ========================================================================= */
static void env_clear_all(void) {
    pthread_mutex_lock(&g_env_mu);
    if (lightning_zsh_environ) {
        for (size_t i = 0; lightning_zsh_environ[i] != NULL; i++) {
            (void)heap_track_remove(lightning_zsh_environ[i]);
            free(lightning_zsh_environ[i]);
        }
        (void)heap_track_remove(lightning_zsh_environ);
        free(lightning_zsh_environ);
        lightning_zsh_environ = NULL;
    }
    g_env_cap = 0;
    pthread_mutex_unlock(&g_env_mu);
}

static size_t env_count_locked(void) {
    if (!lightning_zsh_environ) return 0;
    size_t n = 0;
    while (lightning_zsh_environ[n] != NULL) n++;
    return n;
}

static ssize_t env_find_locked(const char *name, size_t name_len) {
    if (!lightning_zsh_environ) return -1;
    for (size_t i = 0; lightning_zsh_environ[i] != NULL; i++) {
        const char *e = lightning_zsh_environ[i];
        if (strncmp(e, name, name_len) == 0 && e[name_len] == '=') {
            return (ssize_t)i;
        }
    }
    return -1;
}

static int env_set_kv_locked(const char *kv_copy_src, const char *name, size_t name_len, int overwrite) {
    ssize_t idx = env_find_locked(name, name_len);
    if (idx >= 0) {
        if (!overwrite) return 0;
        char *dup = strdup(kv_copy_src);
        if (!dup) { errno = ENOMEM; return -1; }
        free(lightning_zsh_environ[idx]);
        lightning_zsh_environ[idx] = dup;
        return 0;
    }
    size_t n = env_count_locked();
    if (n + 2 > g_env_cap) {
        size_t new_cap = g_env_cap ? g_env_cap * 2 : 64;
        while (new_cap < n + 2) new_cap *= 2;
        char **narr = (char **)realloc(lightning_zsh_environ, new_cap * sizeof(char *));
        if (!narr) { errno = ENOMEM; return -1; }
        lightning_zsh_environ = narr;
        g_env_cap = new_cap;
    }
    char *dup = strdup(kv_copy_src);
    if (!dup) { errno = ENOMEM; return -1; }
    lightning_zsh_environ[n] = dup;
    lightning_zsh_environ[n + 1] = NULL;
    return 0;
}

static void env_init_from(char **initial_envp) {
    env_clear_all();
    pthread_mutex_lock(&g_env_mu);
    size_t count = 0;
    if (initial_envp) {
        while (initial_envp[count]) count++;
    }
    g_env_cap = count + 32;
    lightning_zsh_environ = (char **)calloc(g_env_cap, sizeof(char *));
    if (lightning_zsh_environ && initial_envp) {
        size_t out = 0;
        for (size_t i = 0; i < count; i++) {
            if (initial_envp[i]) {
                char *dup = strdup(initial_envp[i]);
                if (dup) lightning_zsh_environ[out++] = dup;
            }
        }
        lightning_zsh_environ[out] = NULL;
    }
    pthread_mutex_unlock(&g_env_mu);
}

LIGHTNING_EXPORT char *lightning_zsh_getenv(const char *name) {
    if (!name || !*name || strchr(name, '=')) return NULL;
    size_t nlen = strlen(name);
    pthread_mutex_lock(&g_env_mu);
    ssize_t idx = env_find_locked(name, nlen);
    char *ret = (idx >= 0) ? (lightning_zsh_environ[idx] + nlen + 1) : NULL;
    pthread_mutex_unlock(&g_env_mu);
    return ret;
}

LIGHTNING_EXPORT int lightning_zsh_setenv(const char *name, const char *value, int overwrite) {
    if (!name || !*name || strchr(name, '=')) {
        errno = EINVAL;
        return -1;
    }
    if (!value) value = "";
    size_t nlen = strlen(name);
    size_t vlen = strlen(value);
    char *kv = (char *)malloc(nlen + 1 + vlen + 1);
    if (!kv) { errno = ENOMEM; return -1; }
    memcpy(kv, name, nlen);
    kv[nlen] = '=';
    memcpy(kv + nlen + 1, value, vlen + 1);

    pthread_mutex_lock(&g_env_mu);
    int rc = env_set_kv_locked(kv, name, nlen, overwrite);
    pthread_mutex_unlock(&g_env_mu);
    free(kv);
    return rc;
}

LIGHTNING_EXPORT int lightning_zsh_unsetenv(const char *name) {
    if (!name || !*name || strchr(name, '=')) {
        errno = EINVAL;
        return -1;
    }
    size_t nlen = strlen(name);
    pthread_mutex_lock(&g_env_mu);
    ssize_t idx = env_find_locked(name, nlen);
    if (idx >= 0) {
        free(lightning_zsh_environ[idx]);
        size_t i = (size_t)idx;
        while (lightning_zsh_environ[i + 1] != NULL) {
            lightning_zsh_environ[i] = lightning_zsh_environ[i + 1];
            i++;
        }
        lightning_zsh_environ[i] = NULL;
    }
    pthread_mutex_unlock(&g_env_mu);
    return 0;
}

LIGHTNING_EXPORT int lightning_zsh_putenv(char *string) {
    if (!string) { errno = EINVAL; return -1; }
    const char *eq = strchr(string, '=');
    if (!eq || eq == string) {
        return lightning_zsh_unsetenv(string);
    }
    size_t nlen = (size_t)(eq - string);
    pthread_mutex_lock(&g_env_mu);
    int rc = env_set_kv_locked(string, string, nlen, 1);
    pthread_mutex_unlock(&g_env_mu);
    return rc;
}

/* =========================================================================
 * Signals & Subshell Stack
 * ========================================================================= */
static void raise_virtual_signal(int sig) {
    if (sig <= 0 || sig >= 64) return;
    pthread_mutex_lock(&g_wait_mu);
    g_pending_sigs |= (1ULL << sig);
    pthread_cond_broadcast(&g_wait_cond);
    pthread_mutex_unlock(&g_wait_mu);
    wake_pipe_signal();
}

LIGHTNING_EXPORT void lightning_zsh_deliver_pending_signals(void) {
    if (g_delivering_sigs) return;
    g_delivering_sigs = 1;
    for (;;) {
        pthread_mutex_lock(&g_wait_mu);
        uint64_t pending = g_pending_sigs;
        int delivered_sig = 0;
        struct sigaction act = {0};
        if (pending != 0) {
            for (int sig = 1; sig < 64; sig++) {
                if ((pending & (1ULL << sig)) && !sigismember(&g_sig_mask, sig)) {
                    g_pending_sigs &= ~(1ULL << sig);
                    act = g_sig_actions[sig];
                    delivered_sig = sig;
                    break;
                }
            }
        }
        pthread_mutex_unlock(&g_wait_mu);
        if (delivered_sig == 0) break;

        if ((act.sa_flags & SA_SIGINFO) && act.sa_sigaction) {
            siginfo_t info;
            memset(&info, 0, sizeof(info));
            info.si_signo = delivered_sig;
            act.sa_sigaction(delivered_sig, &info, NULL);
        } else if (act.sa_handler != SIG_DFL && act.sa_handler != SIG_IGN && act.sa_handler != NULL) {
            act.sa_handler(delivered_sig);
        } else if (delivered_sig == SIGTERM || delivered_sig == SIGHUP) {
            g_delivering_sigs = 0;
            lightning_zsh_exit(128 + delivered_sig);
        }
    }
    g_delivering_sigs = 0;
}

LIGHTNING_EXPORT int lightning_zsh_sigaction(int sig, const struct sigaction *act, struct sigaction *oact) {
    if (sig <= 0 || sig >= 64) { errno = EINVAL; return -1; }
    pthread_mutex_lock(&g_wait_mu);
    if (oact) *oact = g_sig_actions[sig];
    if (act) g_sig_actions[sig] = *act;
    pthread_mutex_unlock(&g_wait_mu);
    return 0;
}

LIGHTNING_EXPORT int lightning_zsh_sigprocmask(int how, const sigset_t *set, sigset_t *oset) {
    pthread_mutex_lock(&g_wait_mu);
    if (oset) *oset = g_sig_mask;
    if (set) {
        if (how == SIG_BLOCK) {
            for (int s = 1; s < 64; s++) {
                if (sigismember(set, s)) sigaddset(&g_sig_mask, s);
            }
        } else if (how == SIG_UNBLOCK) {
            for (int s = 1; s < 64; s++) {
                if (sigismember(set, s)) sigdelset(&g_sig_mask, s);
            }
        } else if (how == SIG_SETMASK) {
            g_sig_mask = *set;
        }
    }
    pthread_mutex_unlock(&g_wait_mu);
    if (set && (how == SIG_UNBLOCK || how == SIG_SETMASK)) {
        lightning_zsh_deliver_pending_signals();
    }
    return 0;
}

static int has_unmasked_pending_locked(const sigset_t *mask) {
    uint64_t p = g_pending_sigs;
    if (!p) return 0;
    for (int s = 1; s < 64; s++) {
        if ((p & (1ULL << s)) && (!mask || !sigismember(mask, s))) return 1;
    }
    return 0;
}

LIGHTNING_EXPORT int lightning_zsh_sigsuspend(const sigset_t *mask) {
    pthread_mutex_lock(&g_wait_mu);
    sigset_t old_mask = g_sig_mask;
    if (mask) {
        g_sig_mask = *mask;
    } else {
        sigemptyset(&g_sig_mask);
    }

    while (!has_unmasked_pending_locked(&g_sig_mask)) {
        if (g_cancel_requested || (g_cb.is_canceled && g_cb.is_canceled(g_cb.ctx))) {
            g_pending_sigs |= (1ULL << SIGTERM);
            break;
        }
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += 50 * 1000 * 1000L;
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec += 1;
            ts.tv_nsec -= 1000000000L;
        }
        pthread_cond_timedwait(&g_wait_cond, &g_wait_mu, &ts);
    }
    pthread_mutex_unlock(&g_wait_mu);

    lightning_zsh_deliver_pending_signals();

    pthread_mutex_lock(&g_wait_mu);
    g_sig_mask = old_mask;
    pthread_mutex_unlock(&g_wait_mu);

    errno = EINTR;
    return -1;
}

LIGHTNING_EXPORT void lightning_zsh_notify_winsize(int rows, int cols) {
    if (rows > 0) g_rows = rows;
    if (cols > 0) g_cols = cols;
    raise_virtual_signal(SIGWINCH);
}

LIGHTNING_EXPORT void lightning_zsh_get_winsize(int *rows, int *cols) {
    if (rows) *rows = g_rows;
    if (cols) *cols = g_cols;
}

LIGHTNING_EXPORT void lightning_zsh_request_interrupt(void) {
    if (g_last_fg_external_pid > 0 && g_cb.send_signal) {
        g_cb.send_signal(g_cb.ctx, g_last_fg_external_pid, SIGINT);
    }
    raise_virtual_signal(SIGINT);
}

LIGHTNING_EXPORT void lightning_zsh_request_cancel(void) {
    g_cancel_requested = 1;
    if (g_last_fg_external_pid > 0 && g_cb.send_signal) {
        g_cb.send_signal(g_cb.ctx, g_last_fg_external_pid, SIGTERM);
    }
    raise_virtual_signal(SIGTERM);
}

LIGHTNING_EXPORT int lightning_zsh_get_is_raw_tty(void) {
    return (g_termios.c_lflag & ICANON) == 0 ? 1 : 0;
}

LIGHTNING_EXPORT int lightning_zsh_get_onlcr(void) {
#ifdef ONLCR
    return (g_termios.c_oflag & ONLCR) != 0 ? 1 : 0;
#else
    return 1;
#endif
}

LIGHTNING_EXPORT int lightning_zsh_get_echo(void) {
    return (g_termios.c_lflag & ECHO) != 0 ? 1 : 0;
}

LIGHTNING_EXPORT int lightning_zsh_get_isig(void) {
    return (g_termios.c_lflag & ISIG) != 0 ? 1 : 0;
}

LIGHTNING_EXPORT const char *lightning_zsh_current_cwd(void) {
    return g_session_cwd;
}

LIGHTNING_EXPORT void lightning_zsh_notify_child_exit(void) {
    raise_virtual_signal(SIGCHLD);
}

LIGHTNING_EXPORT int lightning_zsh_session_pid(void) {
    return (int)g_session_pid;
}

LIGHTNING_EXPORT int lightning_zsh_push_subsh_jmp(LightningSubshJmp *frame) {
    if (!frame || g_subsh_depth >= MAX_SUBSH_JMP) return -1;
    frame->exit_code = 0;
    g_subsh_stack[g_subsh_depth++] = frame;
    return 0;
}

LIGHTNING_EXPORT void lightning_zsh_pop_subsh_jmp(LightningSubshJmp *frame) {
    if (g_subsh_depth > 0 && g_subsh_stack[g_subsh_depth - 1] == frame) {
        g_subsh_depth--;
    }
}

LIGHTNING_EXPORT void lightning_zsh_exit(int code) {
    if (g_subsh_depth > 0) {
        LightningSubshJmp *top = g_subsh_stack[g_subsh_depth - 1];
        top->exit_code = code & 0xff;
        siglongjmp(top->buf, 1);
    }
    g_main_exit_code = code;
    if (g_in_session) {
        siglongjmp(g_main_exit_jmp, 1);
    }
    abort();
}

/* =========================================================================
 * Virtual File Descriptors & stdio Bridge
 * ========================================================================= */
static void spawn_extra_fds_attach(int pid, const int *fds, int count) {
    if (pid <= 0 || !fds || count <= 0) return;
    pthread_mutex_lock(&g_wait_mu);
    for (int i = 0; i < MAX_SPAWN_EXTRA_FD_SLOTS; i++) {
        if (!g_spawn_extra_fds[i].in_use) {
            int n = count > 8 ? 8 : count;
            g_spawn_extra_fds[i].in_use = 1;
            g_spawn_extra_fds[i].pid = pid;
            g_spawn_extra_fds[i].count = n;
            for (int j = 0; j < n; j++) g_spawn_extra_fds[i].fds[j] = fds[j];
            pthread_mutex_unlock(&g_wait_mu);
            return;
        }
    }
    pthread_mutex_unlock(&g_wait_mu);
    for (int j = 0; j < count; j++) {
        if (fds[j] >= 0) close(fds[j]);
    }
}

static void spawn_extra_fds_release_pid(int pid) {
    if (pid <= 0) return;
    int to_close[8];
    int n = 0;
    pthread_mutex_lock(&g_wait_mu);
    for (int i = 0; i < MAX_SPAWN_EXTRA_FD_SLOTS; i++) {
        if (g_spawn_extra_fds[i].in_use && g_spawn_extra_fds[i].pid == pid) {
            n = g_spawn_extra_fds[i].count;
            for (int j = 0; j < n; j++) to_close[j] = g_spawn_extra_fds[i].fds[j];
            g_spawn_extra_fds[i].in_use = 0;
            g_spawn_extra_fds[i].pid = 0;
            g_spawn_extra_fds[i].count = 0;
            break;
        }
    }
    pthread_mutex_unlock(&g_wait_mu);
    for (int j = 0; j < n; j++) {
        if (to_close[j] >= 0) close(to_close[j]);
    }
}

static void spawn_extra_fds_reset_all(void) {
    pthread_mutex_lock(&g_wait_mu);
    for (int i = 0; i < MAX_SPAWN_EXTRA_FD_SLOTS; i++) {
        if (g_spawn_extra_fds[i].in_use) {
            for (int j = 0; j < g_spawn_extra_fds[i].count; j++) {
                if (g_spawn_extra_fds[i].fds[j] >= 0) close(g_spawn_extra_fds[i].fds[j]);
            }
            g_spawn_extra_fds[i].in_use = 0;
            g_spawn_extra_fds[i].pid = 0;
            g_spawn_extra_fds[i].count = 0;
        }
    }
    pthread_mutex_unlock(&g_wait_mu);
}

static void vfd_reset_all(void) {
    spawn_extra_fds_reset_all();
    pthread_mutex_lock(&g_vfd_mu);
    for (int i = 0; i < LIGHTNING_MAX_VFDS; i++) {
        if (g_vfds[i].in_use && g_vfds[i].real_fd >= 0) {
            close(g_vfds[i].real_fd);
        }
        g_vfds[i].in_use = 0;
        g_vfds[i].real_fd = -1;
        g_vfds[i].is_tty = 0;
        g_vfds[i].cloexec = 0;
        g_vfds[i].fl = 0;
    }
    pthread_mutex_unlock(&g_vfd_mu);
}

static int vfd_alloc_slot_locked(int min_vfd, int real_fd, int is_tty, int cloexec, int fl) {
    if (min_vfd < 0) min_vfd = 0;
    for (int i = min_vfd; i < LIGHTNING_MAX_VFDS; i++) {
        if (!g_vfds[i].in_use) {
            g_vfds[i].in_use = 1;
            g_vfds[i].real_fd = real_fd;
            g_vfds[i].is_tty = is_tty;
            g_vfds[i].cloexec = cloexec;
            g_vfds[i].fl = fl;
            return i;
        }
    }
    errno = EMFILE;
    return -1;
}

static int vfd_get_entry(int vfd, VfdEntry *out) {
    if (vfd < 0 || vfd >= LIGHTNING_MAX_VFDS) { errno = EBADF; return -1; }
    pthread_mutex_lock(&g_vfd_mu);
    if (!g_vfds[vfd].in_use) {
        pthread_mutex_unlock(&g_vfd_mu);
        errno = EBADF;
        return -1;
    }
    *out = g_vfds[vfd];
    pthread_mutex_unlock(&g_vfd_mu);
    return 0;
}

static int dup_real_cloexec(int real_fd) {
    int nfd = fcntl(real_fd, F_DUPFD_CLOEXEC, 0);
    if (nfd < 0) {
        nfd = dup(real_fd);
        if (nfd >= 0) fcntl(nfd, F_SETFD, FD_CLOEXEC);
    }
    return nfd;
}

LIGHTNING_EXPORT int lightning_zsh_open(const char *path, int oflag, ...) {
    mode_t mode = 0666;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (!path) { errno = EFAULT; return -1; }

    int dev_vfd = -1;
    if (parse_dev_fd(path, &dev_vfd)) {
        return lightning_zsh_dup(dev_vfd);
    }

    if (is_virtual_tty_path(path)) {
        if (!g_is_tty || g_tty_base_fd < 0) {
            errno = ENXIO;
            return -1;
        }
        int rfd = dup_real_cloexec(g_tty_base_fd);
        if (rfd < 0) return -1;
        pthread_mutex_lock(&g_vfd_mu);
        int vfd = vfd_alloc_slot_locked(0, rfd, 1, (oflag & O_CLOEXEC) ? 1 : 0, O_RDWR);
        pthread_mutex_unlock(&g_vfd_mu);
        if (vfd < 0) close(rfd);
        return vfd;
    }

    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(path, resolved, sizeof(resolved), (oflag & O_ACCMODE) == O_RDONLY);
    int rfd = open(rp, oflag | O_CLOEXEC, mode);
    if (rfd < 0) return -1;

    pthread_mutex_lock(&g_vfd_mu);
    int vfd = vfd_alloc_slot_locked(0, rfd, 0, (oflag & O_CLOEXEC) ? 1 : 0, oflag & ~O_CLOEXEC);
    pthread_mutex_unlock(&g_vfd_mu);
    if (vfd < 0) close(rfd);
    return vfd;
}

LIGHTNING_EXPORT int lightning_zsh_creat(const char *path, mode_t mode) {
    return lightning_zsh_open(path, O_WRONLY | O_CREAT | O_TRUNC, (int)mode);
}

LIGHTNING_EXPORT int lightning_zsh_close(int vfd) {
    if (vfd < 0 || vfd >= LIGHTNING_MAX_VFDS) { errno = EBADF; return -1; }
    pthread_mutex_lock(&g_vfd_mu);
    if (!g_vfds[vfd].in_use) {
        pthread_mutex_unlock(&g_vfd_mu);
        errno = EBADF;
        return -1;
    }
    int rfd = g_vfds[vfd].real_fd;
    g_vfds[vfd].in_use = 0;
    g_vfds[vfd].real_fd = -1;
    g_vfds[vfd].is_tty = 0;
    pthread_mutex_unlock(&g_vfd_mu);
    return rfd >= 0 ? close(rfd) : 0;
}

LIGHTNING_EXPORT int lightning_zsh_dup(int oldvfd) {
    VfdEntry ent;
    if (vfd_get_entry(oldvfd, &ent) < 0) return -1;
    int rfd = dup_real_cloexec(ent.real_fd);
    if (rfd < 0) return -1;
    pthread_mutex_lock(&g_vfd_mu);
    int nvfd = vfd_alloc_slot_locked(0, rfd, ent.is_tty, 0, ent.fl);
    pthread_mutex_unlock(&g_vfd_mu);
    if (nvfd < 0) close(rfd);
    return nvfd;
}

LIGHTNING_EXPORT int lightning_zsh_dup2(int oldvfd, int newvfd) {
    if (newvfd < 0 || newvfd >= LIGHTNING_MAX_VFDS) { errno = EBADF; return -1; }
    VfdEntry ent;
    if (vfd_get_entry(oldvfd, &ent) < 0) return -1;
    if (oldvfd == newvfd) return newvfd;

    int rfd = dup_real_cloexec(ent.real_fd);
    if (rfd < 0) return -1;

    int old_target_rfd = -1;
    pthread_mutex_lock(&g_vfd_mu);
    if (g_vfds[newvfd].in_use) old_target_rfd = g_vfds[newvfd].real_fd;
    g_vfds[newvfd].in_use = 1;
    g_vfds[newvfd].real_fd = rfd;
    g_vfds[newvfd].is_tty = ent.is_tty;
    g_vfds[newvfd].cloexec = 0;
    g_vfds[newvfd].fl = ent.fl;
    pthread_mutex_unlock(&g_vfd_mu);

    if (old_target_rfd >= 0) close(old_target_rfd);
    return newvfd;
}

LIGHTNING_EXPORT int lightning_zsh_pipe(int pipefd[2]) {
    if (!pipefd) { errno = EFAULT; return -1; }
    int rp[2];
    if (pipe(rp) < 0) return -1;
    fcntl(rp[0], F_SETFD, FD_CLOEXEC);
    fcntl(rp[1], F_SETFD, FD_CLOEXEC);

    pthread_mutex_lock(&g_vfd_mu);
    int v0 = vfd_alloc_slot_locked(0, rp[0], 0, 0, O_RDONLY);
    int v1 = (v0 >= 0) ? vfd_alloc_slot_locked(0, rp[1], 0, 0, O_WRONLY) : -1;
    if (v0 < 0 || v1 < 0) {
        if (v0 >= 0) g_vfds[v0].in_use = 0;
        pthread_mutex_unlock(&g_vfd_mu);
        close(rp[0]);
        close(rp[1]);
        return -1;
    }
    pthread_mutex_unlock(&g_vfd_mu);
    pipefd[0] = v0;
    pipefd[1] = v1;
    return 0;
}

LIGHTNING_EXPORT ssize_t lightning_zsh_read(int vfd, void *buf, size_t count) {
    lightning_zsh_deliver_pending_signals();
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;

    if (ent.is_tty || vfd == 0) {
        /* Poll real_fd + wake_pipe so idle ZLE sleeps 0% CPU and wakes on Ctrl-C/resize/cancel */
        for (;;) {
            if (g_cancel_requested || (g_cb.is_canceled && g_cb.is_canceled(g_cb.ctx))) {
                raise_virtual_signal(SIGTERM);
                lightning_zsh_deliver_pending_signals();
                errno = EINTR;
                return -1;
            }
            struct pollfd pfds[2];
            pfds[0].fd = ent.real_fd;
            pfds[0].events = POLLIN;
            pfds[0].revents = 0;
            nfds_t nfds = 1;
            if (g_wake_pipe[0] >= 0) {
                pfds[1].fd = g_wake_pipe[0];
                pfds[1].events = POLLIN;
                pfds[1].revents = 0;
                nfds = 2;
            }
            int pr = poll(pfds, nfds, 250);
            if (pr < 0) {
                if (errno == EINTR) continue;
                return -1;
            }
            if (nfds == 2 && (pfds[1].revents & POLLIN)) {
                wake_pipe_drain();
                uint64_t had_pending = g_pending_sigs;
                lightning_zsh_deliver_pending_signals();
                if (had_pending & ((1ULL << SIGINT) | (1ULL << SIGWINCH) | (1ULL << SIGTERM))) {
                    errno = EINTR;
                    return -1;
                }
                continue;
            }
            if (pr == 0) {
                if (g_pending_sigs != 0) {
                    lightning_zsh_deliver_pending_signals();
                }
                continue;
            }
            if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
                break;
            }
        }
    }

    for (;;) {
        ssize_t n = read(ent.real_fd, buf, count);
        if (n < 0 && errno == EINTR) {
            lightning_zsh_deliver_pending_signals();
            return -1;
        }
        return n;
    }
}

LIGHTNING_EXPORT ssize_t lightning_zsh_write(int vfd, const void *buf, size_t count) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    ssize_t n = write(ent.real_fd, buf, count);
    if (n < 0 && errno == EPIPE) {
        raise_virtual_signal(SIGPIPE);
        lightning_zsh_deliver_pending_signals();
    }
    return n;
}

LIGHTNING_EXPORT off_t lightning_zsh_lseek(int vfd, off_t offset, int whence) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    return lseek(ent.real_fd, offset, whence);
}

LIGHTNING_EXPORT int lightning_zsh_fcntl(int vfd, int cmd, ...) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;

    va_list ap;
    va_start(ap, cmd);
    int arg = 0;
    if (cmd == F_DUPFD ||
#ifdef F_DUPFD_CLOEXEC
        cmd == F_DUPFD_CLOEXEC ||
#endif
        cmd == F_SETFD || cmd == F_SETFL) {
        arg = va_arg(ap, int);
    }
    va_end(ap);

    if (cmd == F_DUPFD
#ifdef F_DUPFD_CLOEXEC
        || cmd == F_DUPFD_CLOEXEC
#endif
    ) {
        int clo = 0;
#ifdef F_DUPFD_CLOEXEC
        if (cmd == F_DUPFD_CLOEXEC) clo = 1;
#endif
        int rfd = dup_real_cloexec(ent.real_fd);
        if (rfd < 0) return -1;
        pthread_mutex_lock(&g_vfd_mu);
        int nvfd = vfd_alloc_slot_locked(arg, rfd, ent.is_tty, clo, ent.fl);
        pthread_mutex_unlock(&g_vfd_mu);
        if (nvfd < 0) close(rfd);
        return nvfd;
    }
    if (cmd == F_GETFD) {
        return ent.cloexec ? FD_CLOEXEC : 0;
    }
    if (cmd == F_SETFD) {
        pthread_mutex_lock(&g_vfd_mu);
        if (g_vfds[vfd].in_use) g_vfds[vfd].cloexec = (arg & FD_CLOEXEC) ? 1 : 0;
        pthread_mutex_unlock(&g_vfd_mu);
        return 0;
    }
    if (cmd == F_GETFL) {
        return fcntl(ent.real_fd, F_GETFL, 0);
    }
    if (cmd == F_SETFL) {
        pthread_mutex_lock(&g_vfd_mu);
        if (g_vfds[vfd].in_use) g_vfds[vfd].fl = arg;
        pthread_mutex_unlock(&g_vfd_mu);
        return fcntl(ent.real_fd, F_SETFL, arg);
    }
    return fcntl(ent.real_fd, cmd, arg);
}

LIGHTNING_EXPORT int lightning_zsh_ioctl(int vfd, unsigned long request, ...) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;

    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);

    if (request == TIOCGWINSZ) {
        if (!ent.is_tty) { errno = ENOTTY; return -1; }
        struct winsize *ws = (struct winsize *)arg;
        if (ws) {
            ws->ws_row = (unsigned short)g_rows;
            ws->ws_col = (unsigned short)g_cols;
            ws->ws_xpixel = 0;
            ws->ws_ypixel = 0;
        }
        return 0;
    }
    if (request == TIOCSWINSZ) {
        if (!ent.is_tty) { errno = ENOTTY; return -1; }
        const struct winsize *ws = (const struct winsize *)arg;
        if (ws) {
            if (ws->ws_row > 0) g_rows = ws->ws_row;
            if (ws->ws_col > 0) g_cols = ws->ws_col;
        }
        return 0;
    }
#ifdef FIONREAD
    if (request == FIONREAD) {
        return ioctl(ent.real_fd, FIONREAD, arg);
    }
#endif
    errno = ENOTTY;
    return -1;
}

LIGHTNING_EXPORT int lightning_zsh_select(int nfds, fd_set *readfds, fd_set *writefds, fd_set *exceptfds, struct timeval *timeout) {
    fd_set real_r, real_w, real_e;
    FD_ZERO(&real_r);
    FD_ZERO(&real_w);
    FD_ZERO(&real_e);

    int vfd_map[LIGHTNING_MAX_VFDS];
    int max_rfd = -1;
    int limit = nfds < LIGHTNING_MAX_VFDS ? nfds : LIGHTNING_MAX_VFDS;

    for (int i = 0; i < LIGHTNING_MAX_VFDS; i++) vfd_map[i] = -1;

    for (int v = 0; v < limit; v++) {
        int want_r = readfds && FD_ISSET(v, readfds);
        int want_w = writefds && FD_ISSET(v, writefds);
        int want_e = exceptfds && FD_ISSET(v, exceptfds);
        if (!want_r && !want_w && !want_e) continue;
        VfdEntry ent;
        if (vfd_get_entry(v, &ent) < 0) return -1;
        vfd_map[v] = ent.real_fd;
        if (ent.real_fd < FD_SETSIZE) {
            if (want_r) FD_SET(ent.real_fd, &real_r);
            if (want_w) FD_SET(ent.real_fd, &real_w);
            if (want_e) FD_SET(ent.real_fd, &real_e);
            if (ent.real_fd > max_rfd) max_rfd = ent.real_fd;
        }
    }

    if (g_wake_pipe[0] >= 0 && g_wake_pipe[0] < FD_SETSIZE) {
        FD_SET(g_wake_pipe[0], &real_r);
        if (g_wake_pipe[0] > max_rfd) max_rfd = g_wake_pipe[0];
    }

    int rc = select(max_rfd + 1, &real_r, writefds ? &real_w : NULL, exceptfds ? &real_e : NULL, timeout);
    if (rc < 0) return rc;

    if (g_wake_pipe[0] >= 0 && g_wake_pipe[0] < FD_SETSIZE && FD_ISSET(g_wake_pipe[0], &real_r)) {
        wake_pipe_drain();
        lightning_zsh_deliver_pending_signals();
        if (rc == 1) {
            errno = EINTR;
            return -1;
        }
    }

    int out_count = 0;
    if (readfds) FD_ZERO(readfds);
    if (writefds) FD_ZERO(writefds);
    if (exceptfds) FD_ZERO(exceptfds);
    for (int v = 0; v < limit; v++) {
        int rfd = vfd_map[v];
        if (rfd < 0 || rfd >= FD_SETSIZE) continue;
        if (readfds && FD_ISSET(rfd, &real_r)) { FD_SET(v, readfds); out_count++; }
        if (writefds && FD_ISSET(rfd, &real_w)) { FD_SET(v, writefds); out_count++; }
        if (exceptfds && FD_ISSET(rfd, &real_e)) { FD_SET(v, exceptfds); out_count++; }
    }
    return out_count;
}

LIGHTNING_EXPORT int lightning_zsh_poll(struct pollfd *fds, nfds_t nfds, int timeout) {
    struct pollfd *rfds = (struct pollfd *)calloc(nfds + 1, sizeof(struct pollfd));
    if (!rfds) { errno = ENOMEM; return -1; }
    for (nfds_t i = 0; i < nfds; i++) {
        VfdEntry ent;
        if (fds[i].fd >= 0 && vfd_get_entry(fds[i].fd, &ent) == 0) {
            rfds[i].fd = ent.real_fd;
            rfds[i].events = fds[i].events;
        } else {
            rfds[i].fd = -1;
        }
    }
    nfds_t real_n = nfds;
    if (g_wake_pipe[0] >= 0) {
        rfds[nfds].fd = g_wake_pipe[0];
        rfds[nfds].events = POLLIN;
        real_n = nfds + 1;
    }

    int rc = poll(rfds, real_n, timeout);
    if (rc < 0) {
        free(rfds);
        return -1;
    }
    int wake_hit = (g_wake_pipe[0] >= 0 && (rfds[nfds].revents & POLLIN)) ? 1 : 0;
    if (wake_hit) {
        wake_pipe_drain();
        lightning_zsh_deliver_pending_signals();
    }
    int out = 0;
    for (nfds_t i = 0; i < nfds; i++) {
        fds[i].revents = rfds[i].revents;
        if (rfds[i].revents != 0) out++;
    }
    free(rfds);
    if (wake_hit && out == 0) {
        errno = EINTR;
        return -1;
    }
    return out;
}

/* =========================================================================
 * stdio FILE* Virtualization (funopen on Apple/BSD/Android, fopencookie on Linux)
 * ========================================================================= */
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__ANDROID__)
static int vfd_stdio_read(void *cookie, char *buf, int len) {
    int vfd = (int)((intptr_t)cookie - 1);
    return (int)lightning_zsh_read(vfd, buf, (size_t)len);
}
static int vfd_stdio_write(void *cookie, const char *buf, int len) {
    int vfd = (int)((intptr_t)cookie - 1);
    return (int)lightning_zsh_write(vfd, buf, (size_t)len);
}
static fpos_t vfd_stdio_seek(void *cookie, fpos_t offset, int whence) {
    int vfd = (int)((intptr_t)cookie - 1);
    return (fpos_t)lightning_zsh_lseek(vfd, (off_t)offset, whence);
}
static int vfd_stdio_close(void *cookie) {
    int vfd = (int)((intptr_t)cookie - 1);
    return lightning_zsh_close(vfd);
}
static FILE *make_vfd_file(int vfd, const char *mode, int close_on_fclose) {
    void *cookie = (void *)(intptr_t)(vfd + 1);
    int rd = (strchr(mode, 'r') || strchr(mode, '+'));
    int wr = (strchr(mode, 'w') || strchr(mode, 'a') || strchr(mode, '+'));
    return funopen(
        cookie,
        rd ? vfd_stdio_read : NULL,
        wr ? vfd_stdio_write : NULL,
        vfd_stdio_seek,
        close_on_fclose ? vfd_stdio_close : NULL
    );
}
#else
static ssize_t vfd_cookie_read(void *cookie, char *buf, size_t len) {
    int vfd = (int)((intptr_t)cookie - 1);
    return lightning_zsh_read(vfd, buf, len);
}
static ssize_t vfd_cookie_write(void *cookie, const char *buf, size_t len) {
    int vfd = (int)((intptr_t)cookie - 1);
    return lightning_zsh_write(vfd, buf, len);
}
static int vfd_cookie_seek(void *cookie, off64_t *offset, int whence) {
    int vfd = (int)((intptr_t)cookie - 1);
    off_t r = lightning_zsh_lseek(vfd, (off_t)*offset, whence);
    if (r < 0) return -1;
    *offset = (off64_t)r;
    return 0;
}
static int vfd_cookie_close(void *cookie) {
    int vfd = (int)((intptr_t)cookie - 1);
    return lightning_zsh_close(vfd);
}
static FILE *make_vfd_file(int vfd, const char *mode, int close_on_fclose) {
    void *cookie = (void *)(intptr_t)(vfd + 1);
    cookie_io_functions_t funcs;
    funcs.read = vfd_cookie_read;
    funcs.write = vfd_cookie_write;
    funcs.seek = vfd_cookie_seek;
    funcs.close = close_on_fclose ? vfd_cookie_close : NULL;
    return fopencookie(cookie, mode, funcs);
}
#endif

static void fp_map_register(FILE *fp, int vfd, int is_std) {
    if (!fp) return;
    pthread_mutex_lock(&g_fp_mu);
    for (int i = 0; i < MAX_FP_MAP; i++) {
        if (g_fp_map[i].fp == NULL) {
            g_fp_map[i].fp = fp;
            g_fp_map[i].vfd = vfd;
            g_fp_map[i].is_std = is_std;
            break;
        }
    }
    pthread_mutex_unlock(&g_fp_mu);
}

static void fp_map_clear_all(void) {
    pthread_mutex_lock(&g_fp_mu);
    for (int i = 0; i < MAX_FP_MAP; i++) {
        if (g_fp_map[i].fp != NULL && g_fp_map[i].is_std) {
            fclose(g_fp_map[i].fp);
        }
        g_fp_map[i].fp = NULL;
        g_fp_map[i].vfd = -1;
        g_fp_map[i].is_std = 0;
    }
    g_std_stdin = NULL;
    g_std_stdout = NULL;
    g_std_stderr = NULL;
    pthread_mutex_unlock(&g_fp_mu);
}

LIGHTNING_EXPORT FILE *lightning_zsh_stdin(void) { return g_std_stdin ? g_std_stdin : stdin; }
LIGHTNING_EXPORT FILE *lightning_zsh_stdout(void) { return g_std_stdout ? g_std_stdout : stdout; }
LIGHTNING_EXPORT FILE *lightning_zsh_stderr(void) { return g_std_stderr ? g_std_stderr : stderr; }

LIGHTNING_EXPORT FILE *lightning_zsh_fdopen(int vfd, const char *mode) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return NULL;
    if (!mode) { errno = EINVAL; return NULL; }
    FILE *fp = make_vfd_file(vfd, mode, 1);
    if (fp) fp_map_register(fp, vfd, 0);
    return fp;
}

LIGHTNING_EXPORT FILE *lightning_zsh_fopen(const char *path, const char *mode) {
    if (!path || !mode) { errno = EINVAL; return NULL; }
    int has_plus = (strchr(mode, '+') != NULL);
    int oflag = 0;
    if (mode[0] == 'r') {
        oflag = has_plus ? O_RDWR : O_RDONLY;
    } else if (mode[0] == 'w') {
        oflag = (has_plus ? O_RDWR : O_WRONLY) | O_CREAT | O_TRUNC;
    } else if (mode[0] == 'a') {
        oflag = (has_plus ? O_RDWR : O_WRONLY) | O_CREAT | O_APPEND;
    } else {
        errno = EINVAL;
        return NULL;
    }
    int vfd = lightning_zsh_open(path, oflag, 0666);
    if (vfd < 0) return NULL;
    FILE *fp = lightning_zsh_fdopen(vfd, mode);
    if (!fp) lightning_zsh_close(vfd);
    return fp;
}

LIGHTNING_EXPORT int lightning_zsh_fclose(FILE *fp) {
    if (!fp) { errno = EBADF; return EOF; }
    int is_mapped = 0;
    int is_std = 0;
    pthread_mutex_lock(&g_fp_mu);
    for (int i = 0; i < MAX_FP_MAP; i++) {
        if (g_fp_map[i].fp == fp) {
            is_mapped = 1;
            is_std = g_fp_map[i].is_std;
            if (!is_std) {
                g_fp_map[i].fp = NULL;
                g_fp_map[i].vfd = -1;
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_fp_mu);
    if (is_mapped && is_std) {
        return fflush(fp);
    }
    return fclose(fp);
}

LIGHTNING_EXPORT int lightning_zsh_fileno(FILE *fp) {
    if (!fp) { errno = EBADF; return -1; }
    int ret = -1;
    pthread_mutex_lock(&g_fp_mu);
    for (int i = 0; i < MAX_FP_MAP; i++) {
        if (g_fp_map[i].fp == fp) {
            ret = g_fp_map[i].vfd;
            break;
        }
    }
    pthread_mutex_unlock(&g_fp_mu);
    if (ret >= 0) return ret;
    return fileno(fp);
}

LIGHTNING_EXPORT int lightning_zsh_puts(const char *s) {
    FILE *out = lightning_zsh_stdout();
    if (fputs(s ? s : "(null)", out) == EOF) return EOF;
    if (fputc('\n', out) == EOF) return EOF;
    return 0;
}

LIGHTNING_EXPORT void lightning_zsh_perror(const char *s) {
    FILE *err = lightning_zsh_stderr();
    if (s && *s) {
        fprintf(err, "%s: %s\n", s, strerror(errno));
    } else {
        fprintf(err, "%s\n", strerror(errno));
    }
}

/* =========================================================================
 * Filesystem & Directory Virtualization
 * ========================================================================= */
LIGHTNING_EXPORT int lightning_zsh_chdir(const char *path) {
    if (!path || !*path) { errno = ENOENT; return -1; }
    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(path, resolved, sizeof(resolved), 0);
    struct stat st;
    if (stat(rp, &st) != 0) return -1;
    if (!S_ISDIR(st.st_mode)) { errno = ENOTDIR; return -1; }
    char *real = realpath(rp, NULL);
    if (real) {
        snprintf(g_session_cwd, sizeof(g_session_cwd), "%s", real);
        free(real);
    } else {
        snprintf(g_session_cwd, sizeof(g_session_cwd), "%s", rp);
    }
    return 0;
}

LIGHTNING_EXPORT int lightning_zsh_fchdir(int vfd) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
#if defined(F_GETPATH)
    char pbuf[PATH_MAX];
    if (fcntl(ent.real_fd, F_GETPATH, pbuf) == 0) {
        snprintf(g_session_cwd, sizeof(g_session_cwd), "%s", pbuf);
        return 0;
    }
#elif defined(__linux__)
    char linkbuf[64], pbuf[PATH_MAX];
    snprintf(linkbuf, sizeof(linkbuf), "/proc/self/fd/%d", ent.real_fd);
    ssize_t n = readlink(linkbuf, pbuf, sizeof(pbuf) - 1);
    if (n > 0) {
        pbuf[n] = '\0';
        snprintf(g_session_cwd, sizeof(g_session_cwd), "%s", pbuf);
        return 0;
    }
#endif
    errno = ENOSYS;
    return -1;
}

LIGHTNING_EXPORT char *lightning_zsh_getcwd(char *buf, size_t size) {
    size_t len = strlen(g_session_cwd) + 1;
    if (!buf) {
        size_t alloc_sz = size > len ? size : len;
        char *out = (char *)lightning_zsh_malloc(alloc_sz);
        if (!out) { errno = ENOMEM; return NULL; }
        memcpy(out, g_session_cwd, len);
        return out;
    }
    if (size < len) { errno = ERANGE; return NULL; }
    memcpy(buf, g_session_cwd, len);
    return buf;
}

LIGHTNING_EXPORT int lightning_zsh_stat(const char *path, struct stat *st) {
    int dev_vfd = -1;
    if (parse_dev_fd(path, &dev_vfd)) return lightning_zsh_fstat(dev_vfd, st);
    if (is_virtual_tty_path(path)) {
        if (!g_is_tty) { errno = ENXIO; return -1; }
        if (st) {
            memset(st, 0, sizeof(*st));
            st->st_mode = S_IFCHR | 0666;
        }
        return 0;
    }
    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(path, resolved, sizeof(resolved), 1);
    int rc = stat(rp, st);
    if (rc == 0 && st && S_ISREG(st->st_mode) && is_executable_bin_path(rp)) {
        st->st_mode |= 0111;
    }
    return rc;
}

LIGHTNING_EXPORT int lightning_zsh_lstat(const char *path, struct stat *st) {
    int dev_vfd = -1;
    if (parse_dev_fd(path, &dev_vfd)) return lightning_zsh_fstat(dev_vfd, st);
    if (is_virtual_tty_path(path)) {
        if (!g_is_tty) { errno = ENXIO; return -1; }
        if (st) {
            memset(st, 0, sizeof(*st));
            st->st_mode = S_IFCHR | 0666;
        }
        return 0;
    }
    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(path, resolved, sizeof(resolved), 1);
    int rc = lstat(rp, st);
    if (rc == 0 && st && S_ISREG(st->st_mode) && is_executable_bin_path(rp)) {
        st->st_mode |= 0111;
    }
    return rc;
}

LIGHTNING_EXPORT int lightning_zsh_fstat(int vfd, struct stat *st) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    return fstat(ent.real_fd, st);
}

LIGHTNING_EXPORT int lightning_zsh_access(const char *path, int amode) {
    int dev_vfd = -1;
    if (parse_dev_fd(path, &dev_vfd)) {
        VfdEntry ent;
        return vfd_get_entry(dev_vfd, &ent);
    }
    if (is_virtual_tty_path(path)) {
        if (!g_is_tty) { errno = ENXIO; return -1; }
        return 0;
    }
    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(path, resolved, sizeof(resolved), 1);
    struct stat st;
    if (stat(rp, &st) != 0) return -1;
    if (amode == F_OK) return 0;
    if ((amode & R_OK) && (st.st_mode & 0444) == 0) { errno = EACCES; return -1; }
    if ((amode & W_OK) && (st.st_mode & 0222) == 0) { errno = EACCES; return -1; }
    if (amode & X_OK) {
        if (S_ISDIR(st.st_mode)) {
            if ((st.st_mode & 0111) == 0) { errno = EACCES; return -1; }
        } else if (S_ISREG(st.st_mode)) {
            if (!is_executable_bin_path(rp) && (st.st_mode & 0111) == 0) { errno = EACCES; return -1; }
        } else {
            errno = EACCES;
            return -1;
        }
    }
    return 0;
}

LIGHTNING_EXPORT DIR *lightning_zsh_opendir(const char *name) {
    char resolved[PATH_MAX];
    return opendir(resolve_vpath(name, resolved, sizeof(resolved), 0));
}

LIGHTNING_EXPORT int lightning_zsh_unlink(const char *path) {
    char resolved[PATH_MAX];
    return unlink(resolve_vpath(path, resolved, sizeof(resolved), 0));
}

LIGHTNING_EXPORT int lightning_zsh_mkdir(const char *path, mode_t mode) {
    char resolved[PATH_MAX];
    return mkdir(resolve_vpath(path, resolved, sizeof(resolved), 0), mode);
}

LIGHTNING_EXPORT int lightning_zsh_rmdir(const char *path) {
    char resolved[PATH_MAX];
    return rmdir(resolve_vpath(path, resolved, sizeof(resolved), 0));
}

LIGHTNING_EXPORT int lightning_zsh_rename(const char *oldpath, const char *newpath) {
    char r1[PATH_MAX], r2[PATH_MAX];
    return rename(
        resolve_vpath(oldpath, r1, sizeof(r1), 0),
        resolve_vpath(newpath, r2, sizeof(r2), 0)
    );
}

LIGHTNING_EXPORT int lightning_zsh_symlink(const char *target, const char *linkpath) {
    char r2[PATH_MAX];
    return symlink(target, resolve_vpath(linkpath, r2, sizeof(r2), 0));
}

LIGHTNING_EXPORT int lightning_zsh_link(const char *oldpath, const char *newpath) {
    char r1[PATH_MAX], r2[PATH_MAX];
    return link(
        resolve_vpath(oldpath, r1, sizeof(r1), 0),
        resolve_vpath(newpath, r2, sizeof(r2), 0)
    );
}

LIGHTNING_EXPORT ssize_t lightning_zsh_readlink(const char *path, char *buf, size_t bufsiz) {
    char resolved[PATH_MAX];
    return readlink(resolve_vpath(path, resolved, sizeof(resolved), 1), buf, bufsiz);
}

LIGHTNING_EXPORT int lightning_zsh_chmod(const char *path, mode_t mode) {
    char resolved[PATH_MAX];
    return chmod(resolve_vpath(path, resolved, sizeof(resolved), 0), mode);
}

LIGHTNING_EXPORT int lightning_zsh_fchmod(int vfd, mode_t mode) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    return fchmod(ent.real_fd, mode);
}

LIGHTNING_EXPORT int lightning_zsh_chown(const char *path, uid_t owner, gid_t group) {
    char resolved[PATH_MAX];
    return chown(resolve_vpath(path, resolved, sizeof(resolved), 0), owner, group);
}

LIGHTNING_EXPORT int lightning_zsh_lchown(const char *path, uid_t owner, gid_t group) {
    char resolved[PATH_MAX];
    return lchown(resolve_vpath(path, resolved, sizeof(resolved), 0), owner, group);
}

LIGHTNING_EXPORT int lightning_zsh_fchown(int vfd, uid_t owner, gid_t group) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    return fchown(ent.real_fd, owner, group);
}

LIGHTNING_EXPORT int lightning_zsh_utimes(const char *path, const struct timeval times[2]) {
    char resolved[PATH_MAX];
    return utimes(resolve_vpath(path, resolved, sizeof(resolved), 0), times);
}

LIGHTNING_EXPORT char *lightning_zsh_realpath(const char *path, char *resolved_path) {
    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(path, resolved, sizeof(resolved), 1);
    if (resolved_path) {
        return realpath(rp, resolved_path);
    }
    char *os_res = realpath(rp, NULL);
    if (!os_res) return NULL;
    char *tracked = lightning_zsh_strdup(os_res);
    free(os_res);
    return tracked;
}

LIGHTNING_EXPORT int lightning_zsh_mkstemp(char *tmpl) {
    if (!tmpl) { errno = EINVAL; return -1; }
    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(tmpl, resolved, sizeof(resolved), 0);
    char copy[PATH_MAX];
    snprintf(copy, sizeof(copy), "%s", rp);
    int rfd = mkstemp(copy);
    if (rfd < 0) return -1;
    fcntl(rfd, F_SETFD, FD_CLOEXEC);
    /* Write back randomized suffix when template stayed unprefixed */
    size_t tlen = strlen(tmpl);
    size_t clen = strlen(copy);
    if (tlen >= 6 && clen >= 6) {
        memcpy(tmpl + tlen - 6, copy + clen - 6, 6);
    }
    pthread_mutex_lock(&g_vfd_mu);
    int vfd = vfd_alloc_slot_locked(0, rfd, 0, 0, O_RDWR);
    pthread_mutex_unlock(&g_vfd_mu);
    if (vfd < 0) close(rfd);
    return vfd;
}

LIGHTNING_EXPORT long lightning_zsh_pathconf(const char *path, int name) {
    char resolved[PATH_MAX];
    return pathconf(resolve_vpath(path, resolved, sizeof(resolved), 0), name);
}

LIGHTNING_EXPORT long lightning_zsh_sysconf(int name) {
    if (name == _SC_OPEN_MAX) return LIGHTNING_MAX_VFDS;
    return sysconf(name);
}

LIGHTNING_EXPORT int lightning_zsh_truncate(const char *path, off_t length) {
    char resolved[PATH_MAX];
    return truncate(resolve_vpath(path, resolved, sizeof(resolved), 0), length);
}

LIGHTNING_EXPORT int lightning_zsh_ftruncate(int vfd, off_t length) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    return ftruncate(ent.real_fd, length);
}

LIGHTNING_EXPORT long lightning_zsh_getxattr(const char *path, const char *name, void *value, size_t size, ...) {
    char resolved[PATH_MAX];
    const char *rp = resolve_vpath(path, resolved, sizeof(resolved), 0);
#if defined(__APPLE__)
    va_list ap;
    va_start(ap, size);
    u_int32_t position = va_arg(ap, u_int32_t);
    int options = va_arg(ap, int);
    va_end(ap);
    return (long)getxattr(rp, name, value, size, position, options);
#else
    return (long)getxattr(rp, name, value, size);
#endif
}

/* =========================================================================
 * Virtual TTY State
 * ========================================================================= */
LIGHTNING_EXPORT int lightning_zsh_isatty(int vfd) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return 0;
    if (!ent.is_tty) errno = ENOTTY;
    return ent.is_tty ? 1 : 0;
}

LIGHTNING_EXPORT char *lightning_zsh_ttyname(int vfd) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return NULL;
    if (!ent.is_tty) { errno = ENOTTY; return NULL; }
    static char name_buf[] = "/dev/tty";
    return name_buf;
}

LIGHTNING_EXPORT int lightning_zsh_tcgetattr(int vfd, struct termios *t) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    if (!ent.is_tty) { errno = ENOTTY; return -1; }
    if (t) *t = g_termios;
    return 0;
}

LIGHTNING_EXPORT int lightning_zsh_tcsetattr(int vfd, int opt_actions, const struct termios *t) {
    (void)opt_actions;
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    if (!ent.is_tty) { errno = ENOTTY; return -1; }
    if (t) g_termios = *t;
    return 0;
}

LIGHTNING_EXPORT pid_t lightning_zsh_tcgetpgrp(int vfd) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    if (!ent.is_tty) { errno = ENOTTY; return -1; }
    return g_fg_pgrp;
}

LIGHTNING_EXPORT int lightning_zsh_tcsetpgrp(int vfd, pid_t pgrp) {
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) return -1;
    if (!ent.is_tty) { errno = ENOTTY; return -1; }
    g_fg_pgrp = pgrp;
    return 0;
}

/* =========================================================================
 * Virtual Process IDs, Wait, & Worker Launch Hooks
 * ========================================================================= */
LIGHTNING_EXPORT pid_t lightning_zsh_getpid(void) { return g_session_pid; }
LIGHTNING_EXPORT pid_t lightning_zsh_getppid(void) { return 1; }
LIGHTNING_EXPORT pid_t lightning_zsh_getpgrp(void) { return g_session_pid; }
LIGHTNING_EXPORT pid_t lightning_zsh_getpgid(pid_t pid) { return pid == 0 ? g_session_pid : pid; }
LIGHTNING_EXPORT int lightning_zsh_setpgid(pid_t pid, pid_t pgid) { (void)pid; (void)pgid; return 0; }
LIGHTNING_EXPORT pid_t lightning_zsh_setsid(void) { return g_session_pid; }
LIGHTNING_EXPORT pid_t lightning_zsh_getsid(pid_t pid) { (void)pid; return g_session_pid; }

LIGHTNING_EXPORT int lightning_zsh_kill(pid_t pid, int sig) {
    if (pid == g_session_pid || pid == 0 || pid == -g_session_pid) {
        if (sig != 0) raise_virtual_signal(sig);
        return 0;
    }
    pid_t target = pid < 0 ? -pid : pid;
    if (g_cb.send_signal) {
        return g_cb.send_signal(g_cb.ctx, (int)target, sig);
    }
    return 0;
}

LIGHTNING_EXPORT int lightning_zsh_killpg(pid_t pgrp, int sig) {
    return lightning_zsh_kill(-pgrp, sig);
}

LIGHTNING_EXPORT unsigned int lightning_zsh_alarm(unsigned int seconds) {
    (void)seconds;
    return 0;
}

LIGHTNING_EXPORT int lightning_zsh_getrusage(int who, struct rusage *r_usage) {
    if (!r_usage) { errno = EFAULT; return -1; }
    if (who == RUSAGE_SELF) return getrusage(RUSAGE_SELF, r_usage);
    memset(r_usage, 0, sizeof(*r_usage));
    return 0;
}

LIGHTNING_EXPORT int lightning_zsh_record_completed_proc(int exit_code) {
    pthread_mutex_lock(&g_wait_mu);
    int pid = g_next_synth_pid++;
    if (g_completed_count < MAX_COMPLETED_PROCS) {
        g_completed_procs[g_completed_count].pid = pid;
        g_completed_procs[g_completed_count].status = ((exit_code & 0xff) << 8);
        g_completed_count++;
    }
    g_pending_sigs |= (1ULL << SIGCHLD);
    pthread_cond_broadcast(&g_wait_cond);
    pthread_mutex_unlock(&g_wait_mu);
    return pid;
}

static pid_t pop_completed_proc(pid_t want_pid, int *status) {
    pthread_mutex_lock(&g_wait_mu);
    for (int i = 0; i < g_completed_count; i++) {
        if (want_pid <= 0 || g_completed_procs[i].pid == (int)want_pid) {
            pid_t pid = (pid_t)g_completed_procs[i].pid;
            if (status) *status = g_completed_procs[i].status;
            for (int j = i + 1; j < g_completed_count; j++) {
                g_completed_procs[j - 1] = g_completed_procs[j];
            }
            g_completed_count--;
            pthread_mutex_unlock(&g_wait_mu);
            return pid;
        }
    }
    pthread_mutex_unlock(&g_wait_mu);
    return 0;
}

LIGHTNING_EXPORT pid_t lightning_zsh_waitpid(pid_t pid, int *status, int options) {
    int local_st = 0;
    pid_t p = pop_completed_proc(pid, &local_st);
    if (p > 0) {
        if (status) *status = local_st;
        return p;
    }
    if (g_cb.wait_external) {
        int r = g_cb.wait_external(g_cb.ctx, (int)pid, &local_st, options);
        if (r > 0) {
            spawn_extra_fds_release_pid(r);
            if (r == g_last_fg_external_pid) g_last_fg_external_pid = -1;
            if (status) *status = local_st;
            return (pid_t)r;
        }
        if (r < 0) {
            errno = ECHILD;
            return -1;
        }
        return 0;
    }
    errno = ECHILD;
    return -1;
}

LIGHTNING_EXPORT pid_t lightning_zsh_wait(int *status) {
    return lightning_zsh_waitpid(-1, status, 0);
}

LIGHTNING_EXPORT pid_t lightning_zsh_wait3(int *status, int options, struct rusage *rusage) {
    if (rusage) memset(rusage, 0, sizeof(*rusage));
    return lightning_zsh_waitpid(-1, status, options);
}

LIGHTNING_EXPORT int lightning_zsh_open_temp_rw(void) {
    char tmpl[PATH_MAX];
    const char *dir = g_tmpdir[0] ? g_tmpdir : "/tmp";
    snprintf(tmpl, sizeof(tmpl), "%s/lzsh_sub_XXXXXX", dir);
    int rfd = mkstemp(tmpl);
    if (rfd < 0) return -1;
    unlink(tmpl);
    fcntl(rfd, F_SETFD, FD_CLOEXEC);
    pthread_mutex_lock(&g_vfd_mu);
    int vfd = vfd_alloc_slot_locked(0, rfd, 0, 0, O_RDWR);
    pthread_mutex_unlock(&g_vfd_mu);
    if (vfd < 0) close(rfd);
    return vfd;
}

LIGHTNING_EXPORT int lightning_zsh_dup_real_fd(int vfd, int is_write) {
    (void)is_write;
    VfdEntry ent;
    if (vfd_get_entry(vfd, &ent) < 0) {
        int devnull = open("/dev/null", (is_write ? O_WRONLY : O_RDONLY) | O_CLOEXEC);
        return devnull;
    }
    return dup_real_cloexec(ent.real_fd);
}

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
) {
    if (out_errno) *out_errno = 0;
    if (!g_cb.spawn_external || !prog) {
        if (out_errno) *out_errno = ENOENT;
        return -1;
    }

    int r_in = lightning_zsh_dup_real_fd(vfd_in, 0);
    int r_out = lightning_zsh_dup_real_fd(vfd_out, 1);
    int r_err = lightning_zsh_dup_real_fd(vfd_err, 1);

    char resolved_prog[PATH_MAX];
    const char *rp = resolve_vpath(prog, resolved_prog, sizeof(resolved_prog), 1);

    /* Rewrite /dev/fd/<vfd> argv entries using per-spawn duped real OS fds */
    int argc = 0;
    int extra_fds[8];
    int extra_count = 0;
    while (argv && argv[argc]) argc++;
    char **rewritten_argv = (char **)calloc((size_t)argc + 1, sizeof(char *));
    if (rewritten_argv) {
        for (int i = 0; i < argc; i++) {
            int dvfd = -1;
            if (parse_dev_fd(argv[i], &dvfd)) {
                VfdEntry vent;
                if (extra_count < 8 && vfd_get_entry(dvfd, &vent) == 0) {
                    int dup_fd = dup_real_cloexec(vent.real_fd);
                    if (dup_fd >= 0) {
                        char *nb = (char *)malloc(32);
                        if (nb) {
                            snprintf(nb, 32, "/dev/fd/%d", dup_fd);
                            rewritten_argv[i] = nb;
                            extra_fds[extra_count++] = dup_fd;
                            continue;
                        }
                        close(dup_fd);
                    }
                }
            }
            rewritten_argv[i] = strdup(argv[i]);
        }
    }

    int imm_err = 0;
    const char *use_cwd = (cwd && *cwd) ? cwd : g_session_cwd;
    char *const *use_envp = envp ? envp : lightning_zsh_environ;
    int pid = g_cb.spawn_external(
        g_cb.ctx,
        rp,
        rewritten_argv ? (char *const *)rewritten_argv : argv,
        use_envp,
        use_cwd,
        r_in,
        r_out,
        r_err,
        is_fg,
        &imm_err
    );

    if (rewritten_argv) {
        for (int i = 0; i < argc; i++) free(rewritten_argv[i]);
        free(rewritten_argv);
    }

    if (pid < 0) {
        for (int i = 0; i < extra_count; i++) close(extra_fds[i]);
        if (r_in >= 0) close(r_in);
        if (r_out >= 0) close(r_out);
        if (r_err >= 0) close(r_err);
        if (out_errno) *out_errno = imm_err ? imm_err : ENOENT;
        return -1;
    }

    if (extra_count > 0) spawn_extra_fds_attach(pid, extra_fds, extra_count);
    if (is_fg) g_last_fg_external_pid = pid;
    return pid;
}

typedef struct MultioWorkerArgs {
    int is_tee;
    int pipe_rfd;
    int *dest_rfds;
    int count;
} MultioWorkerArgs;

static int write_all_fd(int fd, const uint8_t *buf, size_t n) {
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(fd, buf + off, n - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)w;
    }
    return 0;
}

static void *multio_worker_thread(void *arg) {
    MultioWorkerArgs *m = (MultioWorkerArgs *)arg;
    uint8_t buf[8192];
    if (m->is_tee) {
        for (;;) {
            ssize_t r = read(m->pipe_rfd, buf, sizeof(buf));
            if (r < 0 && errno == EINTR) continue;
            if (r <= 0) break;
            for (int i = 0; i < m->count; i++) {
                if (m->dest_rfds[i] >= 0) {
                    if (write_all_fd(m->dest_rfds[i], buf, (size_t)r) < 0) {
                        close(m->dest_rfds[i]);
                        m->dest_rfds[i] = -1;
                    }
                }
            }
        }
    } else {
        for (int i = 0; i < m->count; i++) {
            int sfd = m->dest_rfds[i];
            if (sfd < 0) continue;
            for (;;) {
                ssize_t r = read(sfd, buf, sizeof(buf));
                if (r < 0 && errno == EINTR) continue;
                if (r <= 0) break;
                if (write_all_fd(m->pipe_rfd, buf, (size_t)r) < 0) break;
            }
        }
    }
    if (m->pipe_rfd >= 0) close(m->pipe_rfd);
    for (int i = 0; i < m->count; i++) {
        if (m->dest_rfds[i] >= 0) close(m->dest_rfds[i]);
    }
    free(m->dest_rfds);
    free(m);

    pthread_mutex_lock(&g_multio_mu);
    if (g_active_multio > 0) g_active_multio--;
    if (g_active_multio == 0) pthread_cond_broadcast(&g_multio_cond);
    pthread_mutex_unlock(&g_multio_mu);
    return NULL;
}

LIGHTNING_EXPORT void lightning_zsh_spawn_multio_worker(int is_tee, int pipe_vfd, int *fds, int count) {
    MultioWorkerArgs *m = (MultioWorkerArgs *)calloc(1, sizeof(MultioWorkerArgs));
    if (!m) return;
    m->is_tee = is_tee;
    m->pipe_rfd = lightning_zsh_dup_real_fd(pipe_vfd, is_tee ? 0 : 1);
    m->count = count;
    m->dest_rfds = count > 0 ? (int *)malloc((size_t)count * sizeof(int)) : NULL;
    for (int i = 0; i < count; i++) {
        m->dest_rfds[i] = lightning_zsh_dup_real_fd(fds[i], is_tee ? 1 : 0);
    }

    pthread_mutex_lock(&g_multio_mu);
    g_active_multio++;
    pthread_mutex_unlock(&g_multio_mu);

    pthread_t th;
    if (pthread_create(&th, NULL, multio_worker_thread, m) == 0) {
        pthread_detach(th);
    } else {
        multio_worker_thread(m);
    }
}

LIGHTNING_EXPORT void lightning_zsh_wait_multio_workers(void) {
    pthread_mutex_lock(&g_multio_mu);
    while (g_active_multio > 0) {
        pthread_cond_wait(&g_multio_cond, &g_multio_mu);
    }
    pthread_mutex_unlock(&g_multio_mu);
}

/* =========================================================================
 * Built-in xterm-256color Termcap Implementation
 * ========================================================================= */
typedef struct TermCapEntry {
    const char *id;
    const char *str;
} TermCapEntry;

static const TermCapEntry k_tcap_strs[] = {
    { "cl", "\x1b[H\x1b[2J" },
    { "le", "\b" },
    { "LE", "\x1b[%dD" },
    { "nd", "\x1b[C" },
    { "RI", "\x1b[%dC" },
    { "up", "\x1b[A" },
    { "UP", "\x1b[%dA" },
    { "do", "\n" },
    { "DO", "\x1b[%dB" },
    { "dc", "\x1b[P" },
    { "DC", "\x1b[%dP" },
    { "ic", "\x1b[@" },
    { "IC", "\x1b[%d@" },
    { "cd", "\x1b[J" },
    { "ce", "\x1b[K" },
    { "al", "\x1b[L" },
    { "dl", "\x1b[M" },
    { "ta", "\t" },
    { "md", "\x1b[1m" },
    { "so", "\x1b[7m" },
    { "us", "\x1b[4m" },
    { "me", "\x1b[m" },
    { "se", "\x1b[27m" },
    { "ue", "\x1b[24m" },
    { "ch", "\x1b[%i%dG" },
    { "ku", "\x1b[A" },
    { "kd", "\x1b[B" },
    { "kr", "\x1b[C" },
    { "kl", "\x1b[D" },
    { "sc", "\x1b[s" },
    { "rc", "\x1b[u" },
    { "bc", "\b" },
    { "AF", "\x1b[38;5;%dm" },
    { "AB", "\x1b[48;5;%dm" },
    { "cm", "\x1b[%i%d;%dH" },
    { "ho", "\x1b[H" },
    { "cr", "\r" },
    { "sf", "\n" },
    { "sr", "\x1bM" },
    { "ks", "" },
    { "ke", "" },
    { NULL, NULL }
};

LIGHTNING_EXPORT int lightning_zsh_tgetent(char *bp, char *name) {
    (void)bp;
    (void)name;
    return 1;
}

LIGHTNING_EXPORT int lightning_zsh_tgetnum(char *id) {
    if (!id) return -1;
    if (strcmp(id, "li") == 0) return g_rows;
    if (strcmp(id, "co") == 0) return g_cols;
    if (strcmp(id, "Co") == 0) return 256;
    if (strcmp(id, "pa") == 0) return 32767;
    if (strcmp(id, "sg") == 0 || strcmp(id, "ug") == 0) return 0;
    return -1;
}

LIGHTNING_EXPORT int lightning_zsh_tgetflag(char *id) {
    if (!id) return 0;
    if (strcmp(id, "am") == 0 || strcmp(id, "xn") == 0 ||
        strcmp(id, "mi") == 0 || strcmp(id, "ms") == 0 ||
        strcmp(id, "ut") == 0) {
        return 1;
    }
    return 0;
}

LIGHTNING_EXPORT char *lightning_zsh_tgetstr(char *id, char **area) {
    if (!id) return NULL;
    for (int i = 0; k_tcap_strs[i].id != NULL; i++) {
        if (strcmp(id, k_tcap_strs[i].id) == 0) {
            const char *val = k_tcap_strs[i].str;
            if (area && *area) {
                char *start = *area;
                size_t len = strlen(val) + 1;
                memcpy(start, val, len);
                *area += len;
                return start;
            }
            return (char *)(uintptr_t)val;
        }
    }
    return NULL;
}

LIGHTNING_EXPORT char *lightning_zsh_tgoto(const char *cap, int col, int row) {
    static char out[128];
    if (!cap) return (char *)"OOPS";
    int d_count = 0;
    for (const char *q = cap; *q; q++) {
        if (q[0] == '%' && q[1] == 'd') d_count++;
    }
    int inc = 0;
    int which = 0;
    size_t pos = 0;
    for (const char *p = cap; *p && pos + 16 < sizeof(out); p++) {
        if (*p != '%') {
            out[pos++] = *p;
            continue;
        }
        p++;
        if (*p == 'i') {
            inc = 1;
        } else if (*p == 'd') {
            int val;
            if (d_count >= 2) {
                val = (which == 0 ? row : col) + inc;
            } else {
                val = row + inc;
            }
            which++;
            pos += (size_t)snprintf(out + pos, sizeof(out) - pos, "%d", val);
        } else if (*p == '%') {
            out[pos++] = '%';
        } else if (*p) {
            out[pos++] = *p;
        } else {
            break;
        }
    }
    out[pos] = '\0';
    return out;
}

LIGHTNING_EXPORT int lightning_zsh_tputs(char *cp, int affcnt, int (*outc)(int)) {
    (void)affcnt;
    if (!cp || !outc) return 0;
    while (*cp) {
        outc((unsigned char)*cp++);
    }
    return 0;
}

/* =========================================================================
 * Session Entrypoint
 * ========================================================================= */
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
) {
    /* First call snapshots pristine __zsh_data; subsequent calls restore globals & clean heap. */
    heap_free_all();
    reset_or_snapshot_zsh_sections();

    vfd_reset_all();
    fp_map_clear_all();

    memset(&g_sig_actions, 0, sizeof(g_sig_actions));
    sigemptyset(&g_sig_mask);
    g_pending_sigs = 0;
    g_delivering_sigs = 0;
    g_cancel_requested = 0;
    g_subsh_depth = 0;
    g_completed_count = 0;
    g_active_multio = 0;
    g_last_fg_external_pid = -1;
    g_session_pid = 1000;
    g_fg_pgrp = g_session_pid;

    memset(&g_termios, 0, sizeof(g_termios));
    g_termios.c_iflag = ICRNL | IXON;
    g_termios.c_oflag = OPOST | ONLCR;
    g_termios.c_cflag = CS8 | CREAD;
    g_termios.c_lflag = ISIG | ICANON | ECHO | ECHOE | ECHOK;
    g_termios.c_cc[VINTR] = 3;
    g_termios.c_cc[VQUIT] = 28;
    g_termios.c_cc[VERASE] = 127;
    g_termios.c_cc[VKILL] = 21;
    g_termios.c_cc[VEOF] = 4;
    g_termios.c_cc[VMIN] = 1;
    g_termios.c_cc[VTIME] = 0;

    g_is_tty = is_tty ? 1 : 0;
    g_rows = rows > 0 ? rows : 24;
    g_cols = cols > 0 ? cols : 80;
    g_tty_base_fd = is_tty ? stdin_fd : -1;

    if (initial_cwd && *initial_cwd) {
        snprintf(g_session_cwd, sizeof(g_session_cwd), "%s", initial_cwd);
    } else if (!getcwd(g_session_cwd, sizeof(g_session_cwd))) {
        snprintf(g_session_cwd, sizeof(g_session_cwd), "/");
    }

    if (tmpdir && *tmpdir) {
        snprintf(g_tmpdir, sizeof(g_tmpdir), "%s", tmpdir);
    } else {
        snprintf(g_tmpdir, sizeof(g_tmpdir), "/tmp");
    }

    if (zsh_bin_dir && *zsh_bin_dir) {
        snprintf(g_zsh_bin_dir, sizeof(g_zsh_bin_dir), "%s", zsh_bin_dir);
    } else {
        g_zsh_bin_dir[0] = '\0';
    }

    if (callbacks) {
        g_cb = *callbacks;
    } else {
        memset(&g_cb, 0, sizeof(g_cb));
    }

    env_init_from(envp);
    wake_pipe_init();

    /* Duplicate caller's std FDs into virtual slots 0, 1, 2 */
    int r0 = dup_real_cloexec(stdin_fd);
    int r1 = dup_real_cloexec(stdout_fd);
    int r2 = dup_real_cloexec(stderr_fd);
    pthread_mutex_lock(&g_vfd_mu);
    g_vfds[0] = (VfdEntry){ 1, r0, g_is_tty, 0, g_is_tty ? O_RDWR : O_RDONLY };
    g_vfds[1] = (VfdEntry){ 1, r1, g_is_tty, 0, g_is_tty ? O_RDWR : O_WRONLY };
    g_vfds[2] = (VfdEntry){ 1, r2, g_is_tty, 0, g_is_tty ? O_RDWR : O_WRONLY };
    pthread_mutex_unlock(&g_vfd_mu);

    g_std_stdin = make_vfd_file(0, "r", 0);
    g_std_stdout = make_vfd_file(1, "w", 0);
    g_std_stderr = make_vfd_file(2, "w", 0);
    if (g_std_stdin) setvbuf(g_std_stdin, NULL, _IONBF, 0);
    if (g_std_stdout) setvbuf(g_std_stdout, NULL, is_tty ? _IOLBF : _IOFBF, 0);
    if (g_std_stderr) setvbuf(g_std_stderr, NULL, _IONBF, 0);
    fp_map_register(g_std_stdin, 0, 1);
    fp_map_register(g_std_stdout, 1, 1);
    fp_map_register(g_std_stderr, 2, 1);

    /* Ensure zsh reads args cleanly and returns via g_main_exit_jmp on exit(code) */
    g_main_exit_code = 0;
    g_in_session = 1;
    if (sigsetjmp(g_main_exit_jmp, 0) == 0) {
        g_main_exit_code = zsh_main(argc, argv);
    }
    g_in_session = 0;

    lightning_zsh_wait_multio_workers();
    fp_map_clear_all();
    vfd_reset_all();
    wake_pipe_close();
    env_clear_all();
    heap_free_all();

    return g_main_exit_code;
}
