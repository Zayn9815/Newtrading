#ifndef QX_CRASH_SIGNAL_H
#define QX_CRASH_SIGNAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Installs async-signal-safe POSIX crash handlers (SIGABRT, SIGSEGV, SIGBUS,
/// SIGILL, SIGFPE, plus SIGTRAP when no debugger is attached) on a dedicated
/// >= 128 KB alternate stack, and caches the host binary Mach-O LC_UUID and
/// ASLR slide via dladdr() + _dyld_get_image_header().
/// Returns 0 on success, non-zero on failure.
int qx_crash_install(const char *log_dir_path);

/// Marks that an uncaught NSException has already been serialized so that the
/// trailing SIGABRT does not emit a duplicate crash_signal_*.raw file.
void qx_crash_mark_exception_captured(void);

/// Returns true if the current process is being traced by a debugger (P_TRACED).
bool qx_crash_is_debugger_attached(void);

/// Lock-free getter returning the cached Mach-O LC_UUID hex string, ASLR slide,
/// and base load address for the binary containing QXCrashSignal.
void qx_crash_get_binary_image_info(
    char *uuid_out,
    size_t uuid_out_size,
    int64_t *slide_out,
    uint64_t *base_addr_out
);

/// Returns CLOCK_MONOTONIC_RAW elapsed nanoseconds (never pauses on sleep).
uint64_t qx_crash_monotonic_raw_ns(void);

/// Copies sysctl kern.bootsessionuuid (immune to NTP wall-clock drift) into out_buf.
bool qx_crash_get_boot_session_uuid(char *out_buf, size_t out_size);

/// Queries current physical memory footprint and (on real iOS devices) available memory.
bool qx_crash_get_memory_footprint(
    uint64_t *phys_footprint_out,
    uint64_t *available_memory_out
);

#ifdef __cplusplus
}
#endif

#endif /* QX_CRASH_SIGNAL_H */
