// Fatal-signal, exit(), and uncaught NSException journal for in-process Dolphin sessions.
#import "DolphinCrashJournal.h"

#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/ucontext.h>
#include <unistd.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

static int g_fd = -1;
static atomic_int g_installed = 0;
static atomic_int g_handlersInstalled = 0;
static atomic_int g_sessionActive = 0;
static atomic_int g_inHandler = 0;
static const int kSignals[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGSYS };
static struct sigaction g_previous[NSIG];
static NSUncaughtExceptionHandler *g_previousExceptionHandler = NULL;

// Keep the journal bounded: truncate on install if it exceeds 2 MiB.
static const off_t kMaximumBytes = 2 * 1024 * 1024;
static uintptr_t g_frames[96];

static void put_bytes(const char *text, size_t length) {
    if (g_fd < 0 || text == NULL) return;
    while (length > 0) {
        ssize_t written = write(g_fd, text, length);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return;
        text += written;
        length -= (size_t)written;
    }
}

static void put(const char *text) {
    if (text != NULL) put_bytes(text, strlen(text));
}

static void put_hex(uintptr_t value) {
    char digits[18] = { '0', 'x' };
    for (int i = 0; i < 16; i++) {
        unsigned nibble = (unsigned)((value >> ((15 - i) * 4)) & 0xf);
        digits[2 + i] = (char)(nibble < 10 ? '0' + nibble : 'a' + nibble - 10);
    }
    put_bytes(digits, sizeof digits);
}

static void put_decimal(long long value) {
    char digits[24];
    int index = (int)sizeof digits;
    unsigned long long magnitude = value < 0 ? (unsigned long long)(-(value + 1)) + 1 : (unsigned long long)value;
    do {
        digits[--index] = (char)('0' + magnitude % 10);
        magnitude /= 10;
    } while (magnitude != 0 && index > 1);
    if (value < 0) digits[--index] = '-';
    put_bytes(digits + index, sizeof digits - (size_t)index);
}

static uintptr_t strip_pointer(uintptr_t value) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip((void *)value, ptrauth_key_return_address);
#else
    return value & 0x00007fffffffffffULL;
#endif
}

static void put_frame(int index, uintptr_t address) {
    put("  #");
    put_decimal(index);
    put(" ");
    put_hex(address);
    Dl_info info;
    if (address != 0 && dladdr((const void *)address, &info) != 0 && info.dli_fname != NULL) {
        const char *name = strrchr(info.dli_fname, '/');
        put(" ");
        put(name != NULL ? name + 1 : info.dli_fname);
        put("+");
        put_hex(address - (uintptr_t)info.dli_fbase);
        if (info.dli_sname != NULL) {
            put(" ");
            put(info.dli_sname);
        }
    }
    put("\n");
}

static void put_thread(void) {
    char name[64] = { 0 };
    pthread_getname_np(pthread_self(), name, sizeof name);
    uint64_t identifier = 0;
    pthread_threadid_np(NULL, &identifier);
    put(" thread ");
    put(name[0] != '\0' ? name : "(unnamed)");
    put(" tid ");
    put_decimal((long long)identifier);
}

static void put_header(const char *what) {
    struct timeval now;
    gettimeofday(&now, NULL);
    put("[Dolphin:crash] ");
    put(what);
    put(" pid ");
    put_decimal(getpid());
    put_thread();
    put(" unix ");
    put_decimal((long long)now.tv_sec);
    put(".");
    put_decimal((long long)(now.tv_usec / 1000));
}

static void put_frames(int first, uintptr_t frame) {
    pthread_t self = pthread_self();
    uintptr_t high = (uintptr_t)pthread_get_stackaddr_np(self);
    uintptr_t low = high - (uintptr_t)pthread_get_stacksize_np(self);
    int count = 0;
    while (count < (int)(sizeof g_frames / sizeof g_frames[0])) {
        if (frame < low || frame + 2 * sizeof(uintptr_t) > high || (frame & (sizeof(uintptr_t) - 1)) != 0) break;
        const uintptr_t *record = (const uintptr_t *)frame;
        uintptr_t next = record[0];
        uintptr_t ret = strip_pointer(record[1]);
        if (ret == 0) break;
        g_frames[count++] = ret;
        if (next <= frame) break;
        frame = next;
    }
    put("[Dolphin:crash] frames");
    for (int i = 0; i < count; i++) {
        put(" ");
        put_hex(g_frames[i]);
    }
    put("\n");
    for (int i = 0; i < count; i++) put_frame(first + i, g_frames[i]);
}

static void chain_previous_signal(int signal_number, siginfo_t *info, void *context, int fatal_active) {
    if (signal_number > 0 && signal_number < NSIG) {
        struct sigaction prev = g_previous[signal_number];
        const int is_siginfo = (prev.sa_flags & SA_SIGINFO) != 0;
        const int has_custom = is_siginfo ? (prev.sa_sigaction != NULL)
                                          : (prev.sa_handler != SIG_DFL && prev.sa_handler != SIG_IGN && prev.sa_handler != NULL);
        // Preserve Dolphin's handler when forwarding an inactive signal to another engine's custom handler
        // (e.g. recoverable signals in MeloNX/NativeAOT). Always restore on active crashes or default actions.
        if (fatal_active != 0 || !has_custom) {
            sigaction(signal_number, &prev, NULL);
        }
        if (is_siginfo) {
            if (prev.sa_sigaction != NULL) {
                prev.sa_sigaction(signal_number, info, context);
                return;
            }
        } else if (has_custom) {
            prev.sa_handler(signal_number);
            return;
        }
    }
    int hardware = (signal_number == SIGSEGV || signal_number == SIGBUS || signal_number == SIGILL ||
                    signal_number == SIGFPE || signal_number == SIGTRAP) &&
                   info != NULL && info->si_code > 0 && info->si_code != SI_USER && info->si_code != SI_QUEUE;
    if (!hardware) raise(signal_number);
}

static void on_fatal_signal(int signal_number, siginfo_t *info, void *context) {
    int fatal_active = 0;
    if (g_fd >= 0 && atomic_load(&g_sessionActive) != 0 && atomic_exchange(&g_inHandler, 1) == 0) {
        fatal_active = 1;
        put_header("fatal signal");
        put(" signal ");
        put_decimal(signal_number);
        put(" code ");
        put_decimal(info != NULL ? info->si_code : 0);
        put(" address ");
        put_hex(info != NULL ? (uintptr_t)info->si_addr : 0);
        put("\n");
#if defined(__arm64__)
        ucontext_t *ucontext = (ucontext_t *)context;
        if (ucontext != NULL && ucontext->uc_mcontext != NULL) {
#if defined(__darwin_arm_thread_state64_get_pc)
            uintptr_t pc = strip_pointer((uintptr_t)__darwin_arm_thread_state64_get_pc(ucontext->uc_mcontext->__ss));
            uintptr_t lr = strip_pointer((uintptr_t)__darwin_arm_thread_state64_get_lr(ucontext->uc_mcontext->__ss));
            uintptr_t fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(ucontext->uc_mcontext->__ss);
            uintptr_t sp = (uintptr_t)__darwin_arm_thread_state64_get_sp(ucontext->uc_mcontext->__ss);
#else
            uintptr_t pc = strip_pointer((uintptr_t)ucontext->uc_mcontext->__ss.__pc);
            uintptr_t lr = strip_pointer((uintptr_t)ucontext->uc_mcontext->__ss.__lr);
            uintptr_t fp = (uintptr_t)ucontext->uc_mcontext->__ss.__fp;
            uintptr_t sp = (uintptr_t)ucontext->uc_mcontext->__ss.__sp;
#endif
            put("[Dolphin:crash] pc ");
            put_hex(pc);
            put(" lr ");
            put_hex(lr);
            put(" fp ");
            put_hex(fp);
            put(" sp ");
            put_hex(sp);
            put("\n");
            // Raw addresses first (lock-free), then dladdr symbolization.
            put_frames(2, fp);
            put_frame(0, pc);
            put_frame(1, lr);
        }
#endif
        put("[Dolphin:crash] end\n");
    }
    chain_previous_signal(signal_number, info, context, fatal_active);
}

static void on_exit_call(void) {
    if (g_fd < 0 || atomic_load(&g_sessionActive) == 0 || atomic_exchange(&g_inHandler, 1) != 0) return;
    put_header("exit() called");
    put("\n");
    put_frames(0, (uintptr_t)__builtin_frame_address(0));
    put("[Dolphin:crash] end\n");
    atomic_store(&g_inHandler, 0);
}

static void on_uncaught_exception(NSException *exception) {
    if (g_fd >= 0 && atomic_load(&g_sessionActive) != 0 && atomic_exchange(&g_inHandler, 1) == 0) {
        put_header("uncaught exception");
        put(" name ");
        put(exception.name.UTF8String ?: "(null)");
        put(" reason ");
        put(exception.reason.UTF8String ?: "(null)");
        put("\n");
        NSArray<NSNumber *> *addrs = exception.callStackReturnAddresses;
        int idx = 0;
        for (NSNumber *num in addrs) {
            if (idx >= 96) break;
            put_frame(idx++, strip_pointer((uintptr_t)num.unsignedLongLongValue));
        }
        put("[Dolphin:crash] end\n");
    }
    if (g_previousExceptionHandler != NULL) {
        g_previousExceptionHandler(exception);
    }
}

static void install_handlers_once(void) {
    if (atomic_exchange(&g_handlersInstalled, 1) != 0) return;
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_sigaction = on_fatal_signal;
    action.sa_flags = SA_SIGINFO;
    sigemptyset(&action.sa_mask);
    for (size_t i = 0; i < sizeof kSignals / sizeof kSignals[0]; i++) {
        sigaction(kSignals[i], &action, &g_previous[kSignals[i]]);
    }
    atexit(on_exit_call);
    g_previousExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(on_uncaught_exception);
}

void DolphinCrashJournalInstall(const char *path) {
    if (path == NULL || atomic_exchange(&g_installed, 1) != 0) return;
    int descriptor = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (descriptor < 0) {
        atomic_store(&g_installed, 0);
        return;
    }
    struct stat status;
    if (fstat(descriptor, &status) == 0 && status.st_size > kMaximumBytes) {
        ftruncate(descriptor, 0);
    }
    g_fd = descriptor;
    install_handlers_once();
    put_header("journal armed");
    put(atomic_load(&g_handlersInstalled) ? " handlers installed\n" : " handlers missing\n");
}

void DolphinCrashJournalSetSessionActive(int active) {
    atomic_store(&g_sessionActive, active ? 1 : 0);
}

void DolphinCrashJournalNote(const char *text) {
    if (text == NULL || g_fd < 0 || atomic_load(&g_sessionActive) == 0) return;
    put_header("note");
    put(" ");
    put(text);
    put("\n");
}
