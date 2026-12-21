// Benchmark-only adapter for Fire Code's Darwin ABI, Linux x86-64.
// Only link the wrappers into the agent, not its tools or child processes.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <openssl/sha.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

int *__error(void) { return &errno; }
uint64_t clock_gettime_nsec_np(int clock) {
    struct timespec t;
    if (clock != 6 || clock_gettime(CLOCK_MONOTONIC, &t)) abort();
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

int __real_openat(int, const char *, int, ...);
int __wrap_openat(int dir, const char *name, int flags) {
    int mode;
    switch (flags) {
    case 0: mode = O_RDONLY; break;
    case 260: mode = O_RDONLY | O_NOFOLLOW | O_NONBLOCK; break;
    case 1048832: mode = O_RDONLY | O_DIRECTORY | O_NOFOLLOW; break;
    case 16777476: mode = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK; break;
    case 17826048: mode = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW; break;
    default: errno = EINVAL; return -1;
    }
    return __real_openat(dir == -2 ? AT_FDCWD : dir, name, mode);
}
int __wrap_open(const char *name, int flags) { return __wrap_openat(-2, name, flags); }

// Only the fields used by context.fire and workspace.fire.
int __real_fstat(int, struct stat *);
int __wrap_fstat(int fd, char *out) {
    struct stat st;
    if (__real_fstat(fd, &st)) return -1;
    if (st.st_nlink > UINT16_MAX) { errno = EOVERFLOW; return -1; }
    uint16_t mode = st.st_mode, links = st.st_nlink;
    memcpy(out + 4, &mode, 2);
    memcpy(out + 6, &links, 2);
    memcpy(out + 16, &st.st_uid, 4);
    memcpy(out + 96, &st.st_size, 8);
    return 0;
}
int mkostempsat_np(int dir, char *name, int suffix, int flags) {
    if (suffix || flags != 16777216 || strcmp(name, ".fire-XXXXXXXX")) return -1;
    uint32_t id;
    if (getrandom(&id, sizeof id, 0) != sizeof id) return -1;
    snprintf(name + 6, 9, "%08x", id);
    return __real_openat(dir == -2 ? AT_FDCWD : dir, name,
                         O_CREAT | O_RDWR | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
}
int renameatx_np(int from, const char *a, int to, const char *b, unsigned flags) {
    if (flags && flags != 4) return -1;
    return renameat2(from == -2 ? AT_FDCWD : from, a, to == -2 ? AT_FDCWD : to,
                     b, flags ? RENAME_NOREPLACE : 0);
}

// process.fire closes this snapshot after fork and before execve.
int proc_pidinfo(int pid, int flavor, uint64_t arg, uint64_t *dest, unsigned bytes) {
    if (pid != getpid() || flavor != 1 || arg) return 0;
    DIR *dir = opendir("/proc/self/fd");
    if (!dir) return 0;
    unsigned n = 0;
    struct dirent *e;
    errno = 0;
    while ((e = readdir(dir))) {
        if (e->d_name[0] == '.') continue;
        int fd = atoi(e->d_name);
        if (fd == dirfd(dir)) continue;
        if (n == bytes / 8) { closedir(dir); return 0; }
        dest[n++] = fd;
    }
    int failed = errno;
    if (closedir(dir) || failed) return 0;
    return n * 8;
}

unsigned char *CC_SHA256(const void *p, unsigned n, unsigned char *out) { return SHA256(p,n,out); }
// The benchmark only uses streamed HTTP via loopback, no keychain or WS.
void fire_ws_reset(void) {}
void fire_ws_open(void) { abort(); }
void fire_ws_next(void) { abort(); }
void fire_ws_send(void) { abort(); }
void fire_chatgpt_start(void) { abort(); }
void fire_prompt_cache_key(void) { abort(); } // FIRE_PROMPT_CACHE_KEY is explicitly set.
