/*
 * QXCrashSignal.c
 * Pure-C async-signal-safe POSIX crash capture, LiveContainer-safe Mach-O UUID/slide
 * cache, monotonic raw clock, boot session UUID, and memory footprint helpers.
 *
 * NOTE: Deliberately does NOT define _POSIX_C_SOURCE or _XOPEN_SOURCE so Apple Clang
 * retains default _DARWIN_C_SOURCE (exposing Darwin <sys/ucontext.h> __ss and PAC macros).
 */

#include "QXCrashSignal.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/task_info.h>
#include <sys/sysctl.h>
#include <sys/ucontext.h>
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
#include <os/proc.h>
#endif
#endif

#if defined(SIGSTKSZ) && (SIGSTKSZ > 131072)
#define QX_ALTSTACK_BYTES SIGSTKSZ
#else
#define QX_ALTSTACK_BYTES 131072
#endif

#define QX_HANDLED_SIGNAL_COUNT 6

static const int g_handled_signals[QX_HANDLED_SIGNAL_COUNT] = {
    SIGABRT,
    SIGSEGV,
    SIGBUS,
    SIGILL,
    SIGFPE,
    SIGTRAP
};

static struct sigaction g_prev_actions[QX_HANDLED_SIGNAL_COUNT];
static unsigned char g_altstack_storage[QX_ALTSTACK_BYTES];

static _Atomic int g_crash_in_progress = 0;
static _Atomic bool g_exception_already_captured = false;
static _Atomic bool g_installed = false;

static char g_log_dir[PATH_MAX];
static size_t g_log_dir_len = 0;

static char g_cached_uuid[40] = "UNKNOWN";
static int64_t g_cached_slide = 0;
static uint64_t g_cached_base_addr = 0;

/* MARK: - Pure-C Async-Signal-Safe Formatting Helpers */

static size_t qx_cstr_len(const char *s) {
    size_t n = 0;
    if (!s) return 0;
    while (s[n] != '\0') {
        n++;
    }
    return n;
}

static size_t qx_append_str(char *dst, size_t cap, size_t pos, const char *src) {
    if (!src) return pos;
    while (*src != '\0' && pos + 1 < cap) {
        dst[pos++] = *src++;
    }
    dst[pos] = '\0';
    return pos;
}

static size_t qx_append_u64_dec(char *dst, size_t cap, size_t pos, uint64_t val) {
    char tmp[32];
    size_t i = 0;
    if (val == 0) {
        tmp[i++] = '0';
    } else {
        while (val > 0 && i < sizeof(tmp)) {
            tmp[i++] = (char)('0' + (val % 10));
            val /= 10;
        }
    }
    while (i > 0 && pos + 1 < cap) {
        dst[pos++] = tmp[--i];
    }
    dst[pos] = '\0';
    return pos;
}

static size_t qx_append_i64_dec(char *dst, size_t cap, size_t pos, int64_t val) {
    if (val < 0) {
        pos = qx_append_str(dst, cap, pos, "-");
        uint64_t mag = (uint64_t)(-(val + 1)) + 1ULL;
        return qx_append_u64_dec(dst, cap, pos, mag);
    }
    return qx_append_u64_dec(dst, cap, pos, (uint64_t)val);
}

static size_t qx_append_u64_hex(char *dst, size_t cap, size_t pos, uint64_t val) {
    static const char hex_chars[] = "0123456789abcdef";
    pos = qx_append_str(dst, cap, pos, "0x");
    char tmp[16];
    for (int i = 15; i >= 0; --i) {
        tmp[i] = hex_chars[val & 0xFULL];
        val >>= 4;
    }
    for (int i = 0; i < 16 && pos + 1 < cap; ++i) {
        dst[pos++] = tmp[i];
    }
    dst[pos] = '\0';
    return pos;
}

static void qx_write_all(int fd, const char *buf, size_t len) {
    size_t offset = 0;
    while (offset < len) {
        ssize_t written = write(fd, buf + offset, len - offset);
        if (written > 0) {
            offset += (size_t)written;
        } else if (written < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

static const char *qx_signal_name(int sig) {
    switch (sig) {
        case SIGABRT: return "SIGABRT";
        case SIGSEGV: return "SIGSEGV";
        case SIGBUS:  return "SIGBUS";
        case SIGILL:  return "SIGILL";
        case SIGFPE:  return "SIGFPE";
        case SIGTRAP: return "SIGTRAP";
        default:      return "SIGUNKNOWN";
    }
}

static int qx_signal_index(int sig) {
    for (int i = 0; i < QX_HANDLED_SIGNAL_COUNT; ++i) {
        if (g_handled_signals[i] == sig) {
            return i;
        }
    }
    return -1;
}

/* MARK: - LiveContainer-Safe Mach-O Image UUID & ASLR Slide Cache */

static void qx_cache_binary_image_info(void) {
#if defined(__APPLE__)
    Dl_info dl_info;
    memset(&dl_info, 0, sizeof(dl_info));
    if (dladdr((const void *)&qx_crash_install, &dl_info) == 0 || dl_info.dli_fbase == NULL) {
        return;
    }

    const void *target_base = dl_info.dli_fbase;
    g_cached_base_addr = (uint64_t)(uintptr_t)target_base;

    uint32_t image_count = _dyld_image_count();
    for (uint32_t idx = 0; idx < image_count; ++idx) {
        const struct mach_header *hdr = _dyld_get_image_header(idx);
        if ((const void *)hdr != target_base) {
            continue;
        }

        g_cached_slide = (int64_t)_dyld_get_image_vmaddr_slide(idx);

        const uint8_t *cmd_ptr = NULL;
        uint32_t ncmds = 0;
        if (hdr->magic == MH_MAGIC_64 || hdr->magic == MH_CIGAM_64) {
            const struct mach_header_64 *hdr64 = (const struct mach_header_64 *)hdr;
            ncmds = hdr64->ncmds;
            cmd_ptr = (const uint8_t *)(hdr64 + 1);
        } else {
            ncmds = hdr->ncmds;
            cmd_ptr = (const uint8_t *)(hdr + 1);
        }

        for (uint32_t c = 0; c < ncmds; ++c) {
            const struct load_command *lc = (const struct load_command *)cmd_ptr;
            if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
                const struct uuid_command *uc = (const struct uuid_command *)lc;
                static const char hex[] = "0123456789ABCDEF";
                size_t p = 0;
                for (int b = 0; b < 16; ++b) {
                    if (b == 4 || b == 6 || b == 8 || b == 10) {
                        g_cached_uuid[p++] = '-';
                    }
                    g_cached_uuid[p++] = hex[(uc->uuid[b] >> 4) & 0x0F];
                    g_cached_uuid[p++] = hex[uc->uuid[b] & 0x0F];
                }
                g_cached_uuid[p] = '\0';
                break;
            }
            if (lc->cmdsize == 0) {
                break;
            }
            cmd_ptr += lc->cmdsize;
        }
        break;
    }
#endif
}

/* MARK: - POSIX Signal Handler */

static void qx_signal_handler(int sig, siginfo_t *info, void *ucontext_ptr) {
    /* If NSException handler already wrote crash_exception_*.json, avoid duplicate file */
    if (sig == SIGABRT && atomic_load_explicit(&g_exception_already_captured, memory_order_acquire)) {
        int idx = qx_signal_index(sig);
        if (idx >= 0) {
            sigaction(sig, &g_prev_actions[idx], NULL);
        } else {
            signal(sig, SIG_DFL);
        }
        sigset_t unblock_set;
        sigemptyset(&unblock_set);
        sigaddset(&unblock_set, sig);
        pthread_sigmask(SIG_UNBLOCK, &unblock_set, NULL);
        raise(sig);
        _exit(128 + sig);
    }

    /* Single-thread serialization: secondary faulting threads wait until Thread 1 finishes */
    if (atomic_exchange_explicit(&g_crash_in_progress, 1, memory_order_acq_rel) != 0) {
        for (;;) {
            pause();
        }
    }

    struct timespec real_ts = {0, 0};
    struct timespec mono_ts = {0, 0};
    clock_gettime(CLOCK_REALTIME, &real_ts);
    clock_gettime(CLOCK_MONOTONIC_RAW, &mono_ts);

    uint64_t pc = 0;
    uint64_t lr = 0;
    uint64_t fp = 0;
    uint64_t sp = 0;

#if defined(__APPLE__) && (defined(__arm64__) || defined(__aarch64__))
    if (ucontext_ptr != NULL) {
        ucontext_t *uctx = (ucontext_t *)ucontext_ptr;
        if (uctx->uc_mcontext != NULL) {
            pc = (uint64_t)__darwin_arm_thread_state64_get_pc(uctx->uc_mcontext->__ss);
            lr = (uint64_t)__darwin_arm_thread_state64_get_lr(uctx->uc_mcontext->__ss);
            fp = (uint64_t)__darwin_arm_thread_state64_get_fp(uctx->uc_mcontext->__ss);
            sp = (uint64_t)__darwin_arm_thread_state64_get_sp(uctx->uc_mcontext->__ss);
        }
    }
#elif defined(__APPLE__) && defined(__x86_64__)
    if (ucontext_ptr != NULL) {
        ucontext_t *uctx = (ucontext_t *)ucontext_ptr;
        if (uctx->uc_mcontext != NULL) {
            pc = (uint64_t)uctx->uc_mcontext->__ss.__rip;
            fp = (uint64_t)uctx->uc_mcontext->__ss.__rbp;
            sp = (uint64_t)uctx->uc_mcontext->__ss.__rsp;
            lr = 0;
        }
    }
#else
    (void)ucontext_ptr;
#endif

    if (g_log_dir_len > 0) {
        char path[PATH_MAX];
        size_t p = 0;
        p = qx_append_str(path, sizeof(path), p, g_log_dir);
        if (p > 0 && path[p - 1] != '/') {
            p = qx_append_str(path, sizeof(path), p, "/");
        }
        p = qx_append_str(path, sizeof(path), p, "crash_signal_");
        p = qx_append_u64_dec(path, sizeof(path), p, (uint64_t)real_ts.tv_sec);
        p = qx_append_str(path, sizeof(path), p, "_");
        p = qx_append_u64_dec(path, sizeof(path), p, (uint64_t)real_ts.tv_nsec);
        p = qx_append_str(path, sizeof(path), p, "_");
        p = qx_append_u64_dec(path, sizeof(path), p, (uint64_t)sig);
        p = qx_append_str(path, sizeof(path), p, ".raw");

        int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (fd >= 0) {
            char body[2048];
            size_t b = 0;
            b = qx_append_str(body, sizeof(body), b, "format=qx_crash_signal_v1\n");
            b = qx_append_str(body, sizeof(body), b, "signal=");
            b = qx_append_u64_dec(body, sizeof(body), b, (uint64_t)sig);
            b = qx_append_str(body, sizeof(body), b, "\nsignal_name=");
            b = qx_append_str(body, sizeof(body), b, qx_signal_name(sig));
            b = qx_append_str(body, sizeof(body), b, "\nsi_code=");
            b = qx_append_i64_dec(body, sizeof(body), b, info ? (int64_t)info->si_code : 0);
            b = qx_append_str(body, sizeof(body), b, "\nsi_addr=");
            b = qx_append_u64_hex(body, sizeof(body), b, info ? (uint64_t)(uintptr_t)info->si_addr : 0ULL);
            b = qx_append_str(body, sizeof(body), b, "\nrealtime_sec=");
            b = qx_append_u64_dec(body, sizeof(body), b, (uint64_t)real_ts.tv_sec);
            b = qx_append_str(body, sizeof(body), b, "\nrealtime_nsec=");
            b = qx_append_u64_dec(body, sizeof(body), b, (uint64_t)real_ts.tv_nsec);
            b = qx_append_str(body, sizeof(body), b, "\nmonotonic_raw_sec=");
            b = qx_append_u64_dec(body, sizeof(body), b, (uint64_t)mono_ts.tv_sec);
            b = qx_append_str(body, sizeof(body), b, "\nmonotonic_raw_nsec=");
            b = qx_append_u64_dec(body, sizeof(body), b, (uint64_t)mono_ts.tv_nsec);
            b = qx_append_str(body, sizeof(body), b, "\nimage_uuid=");
            b = qx_append_str(body, sizeof(body), b, g_cached_uuid);
            b = qx_append_str(body, sizeof(body), b, "\nimage_slide=");
            b = qx_append_i64_dec(body, sizeof(body), b, g_cached_slide);
            b = qx_append_str(body, sizeof(body), b, "\nimage_base=");
            b = qx_append_u64_hex(body, sizeof(body), b, g_cached_base_addr);
            b = qx_append_str(body, sizeof(body), b, "\nreg_pc=");
            b = qx_append_u64_hex(body, sizeof(body), b, pc);
            b = qx_append_str(body, sizeof(body), b, "\nreg_lr=");
            b = qx_append_u64_hex(body, sizeof(body), b, lr);
            b = qx_append_str(body, sizeof(body), b, "\nreg_fp=");
            b = qx_append_u64_hex(body, sizeof(body), b, fp);
            b = qx_append_str(body, sizeof(body), b, "\nreg_sp=");
            b = qx_append_u64_hex(body, sizeof(body), b, sp);
            b = qx_append_str(body, sizeof(body), b, "\n");

            qx_write_all(fd, body, b);
            close(fd);
        }
    }

    /* Restore previous action AFTER close(fd) */
    int idx = qx_signal_index(sig);
    if (idx >= 0) {
        sigaction(sig, &g_prev_actions[idx], NULL);
    } else {
        signal(sig, SIG_DFL);
    }

    if (sig == SIGABRT) {
        sigset_t unblock_set;
        sigemptyset(&unblock_set);
        sigaddset(&unblock_set, sig);
        pthread_sigmask(SIG_UNBLOCK, &unblock_set, NULL);
        raise(sig);
        _exit(128 + sig);
    }
    /* For synchronous hardware faults, return so faulting instruction re-executes cleanly */
}

/* MARK: - Public API */

int qx_crash_install(const char *log_dir_path) {
    if (log_dir_path == NULL || log_dir_path[0] == '\0') {
        return -1;
    }

    size_t len = qx_cstr_len(log_dir_path);
    if (len >= sizeof(g_log_dir)) {
        return -2;
    }

    memcpy(g_log_dir, log_dir_path, len + 1);
    g_log_dir_len = len;

    qx_cache_binary_image_info();

    if (atomic_exchange_explicit(&g_installed, true, memory_order_acq_rel)) {
        return 0;
    }

    stack_t alt;
    memset(&alt, 0, sizeof(alt));
    alt.ss_sp = g_altstack_storage;
    alt.ss_size = sizeof(g_altstack_storage);
    alt.ss_flags = 0;
    (void)sigaltstack(&alt, NULL);

    bool debugger_attached = qx_crash_is_debugger_attached();

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = qx_signal_handler;
    sigemptyset(&sa.sa_mask);
    /* Block all handled signals while inside handler; NO SA_RESETHAND */
    for (int i = 0; i < QX_HANDLED_SIGNAL_COUNT; ++i) {
        sigaddset(&sa.sa_mask, g_handled_signals[i]);
    }
    sa.sa_flags = SA_ONSTACK | SA_SIGINFO;

    for (int i = 0; i < QX_HANDLED_SIGNAL_COUNT; ++i) {
        int sig = g_handled_signals[i];
        if (sig == SIGTRAP && debugger_attached) {
            continue;
        }
        if (sigaction(sig, &sa, &g_prev_actions[i]) != 0) {
            return -3;
        }
    }

    return 0;
}

void qx_crash_mark_exception_captured(void) {
    atomic_store_explicit(&g_exception_already_captured, true, memory_order_release);
}

bool qx_crash_is_debugger_attached(void) {
#if defined(__APPLE__)
    struct kinfo_proc info;
    memset(&info, 0, sizeof(info));
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    size_t size = sizeof(info);
    if (sysctl(mib, 4, &info, &size, NULL, 0) == 0) {
        return (info.kp_proc.p_flag & P_TRACED) != 0;
    }
#endif
    return false;
}

void qx_crash_get_binary_image_info(
    char *uuid_out,
    size_t uuid_out_size,
    int64_t *slide_out,
    uint64_t *base_addr_out
) {
    if (g_cached_base_addr == 0) {
        qx_cache_binary_image_info();
    }
    if (uuid_out && uuid_out_size > 0) {
        size_t len = qx_cstr_len(g_cached_uuid);
        if (len >= uuid_out_size) {
            len = uuid_out_size - 1;
        }
        memcpy(uuid_out, g_cached_uuid, len);
        uuid_out[len] = '\0';
    }
    if (slide_out) {
        *slide_out = g_cached_slide;
    }
    if (base_addr_out) {
        *base_addr_out = g_cached_base_addr;
    }
}

uint64_t qx_crash_monotonic_raw_ns(void) {
    struct timespec ts = {0, 0};
    if (clock_gettime(CLOCK_MONOTONIC_RAW, &ts) != 0) {
        return 0;
    }
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

bool qx_crash_get_boot_session_uuid(char *out_buf, size_t out_size) {
    if (!out_buf || out_size == 0) {
        return false;
    }
    out_buf[0] = '\0';
#if defined(__APPLE__)
    size_t len = out_size;
    if (sysctlbyname("kern.bootsessionuuid", out_buf, &len, NULL, 0) == 0 && len > 0) {
        out_buf[out_size - 1] = '\0';
        return true;
    }
#endif
    return false;
}

bool qx_crash_get_memory_footprint(
    uint64_t *phys_footprint_out,
    uint64_t *available_memory_out
) {
    if (phys_footprint_out) *phys_footprint_out = 0;
    if (available_memory_out) *available_memory_out = 0;
#if defined(__APPLE__)
    task_vm_info_data_t vm_info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm_info, &count);
    if (kr != KERN_SUCCESS) {
        return false;
    }
    if (phys_footprint_out) {
        *phys_footprint_out = (uint64_t)vm_info.phys_footprint;
    }
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
    if (available_memory_out) {
        *available_memory_out = (uint64_t)os_proc_available_memory();
    }
#endif
    return true;
#else
    return false;
#endif
}
