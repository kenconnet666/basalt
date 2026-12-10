// basalt 的运行时：panic、初始化、最小的输出（basalt_rt.h）。和生成的 C 一起编、一起链。
// panic 时打出调用栈：Windows 用 DbgHelp 读 PDB、Linux 用 libbacktrace 读 DWARF。
#ifndef _WIN32
#define _GNU_SOURCE // 崩溃处理要 ucontext 的 REG_RSP（要在所有系统头文件之前）
#else
#define _CRT_RAND_S // rand_s：哈希的随机种子（要在 stdlib.h 之前）
#endif
#include "basalt_rt.h"
#include "third_party/rapidhash/rapidhash.h"

#include <errno.h>
#include <math.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifndef _WIN32
#include <sys/random.h>
#endif
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#endif

static void bs_install_crash_handler(void);

#define BS_FIXED_HASH_SEED 0x2d358dccaa6c78a5ull
uint64_t bs_hash_seed = BS_FIXED_HASH_SEED;

// 哈希的种子：从操作系统要随机数（拿不到就用时间和地址凑）
static uint64_t random_seed(void) {
    uint64_t s = 0;
#ifdef _WIN32
    unsigned lo = 0, hi = 0;
    if (rand_s(&lo) == 0 && rand_s(&hi) == 0) s = (uint64_t)hi << 32 | lo;
#else
    if (getrandom(&s, sizeof s, 0) != (ssize_t)sizeof s) s = 0;
#endif
    if (!s) s = (uint64_t)time(nullptr) * 0x9e3779b97f4a7c15ull ^ (uint64_t)(uintptr_t)&s;
    return s;
}

void bs_rt_init(int argc, char **argv) {
    (void)argc, (void)argv;
    bs_hash_seed = random_seed();
    bs_install_crash_handler(); // 访问违例、栈溢出时打出调用栈（下面）
#ifdef _WIN32
    // 输出按字节原样写（\n 不变成 \r\n，测试的输出两个平台一样）；控制台按 UTF-8 显示
    _setmode(_fileno(stdout), _O_BINARY);
    _setmode(_fileno(stderr), _O_BINARY);
    _setmode(0, _O_BINARY); // 标准输入按字节读（不把 \r\n 换成 \n）
    SetConsoleOutputCP(CP_UTF8);
#endif
}

// panic：打出消息和位置（带 #line 时是 .bsl 的行），退出码 101
// ---------------------------------------------------------------- 栈回溯（panic 时打出调用栈、分配器记分配处，std.md 第 7 节）
// 帧的位置带 #line，就是 .bsl 的文件和行；运行时自己的帧（bs_ 开头）不打，到 C 的 main 为止。
// Windows 用系统的 DbgHelp 读 PDB，Linux 用 libbacktrace（runtime/third_party/libbacktrace）读 DWARF

typedef struct BsFrameInfo {
    char func[256];
    char file[512];
    int line; // 0 = 没有行号
} BsFrameInfo;

#ifdef _WIN32
#include <dbghelp.h>

// 返回地址（skip：再跳过调用者往上的几层）
[[gnu::noinline]] static uint32_t bs_capture_stack(void **pcs, uint32_t max, uint32_t skip) {
    return CaptureStackBackTrace(skip + 1, max, pcs, nullptr);
}

static bool bs_symbols_ready(void) {
    static int state; // 0 没初始化、1 好了、2 不能用
    if (!state) {
        SymSetOptions(SYMOPT_LOAD_LINES | SYMOPT_UNDNAME | SYMOPT_DEFERRED_LOADS | SYMOPT_FAIL_CRITICAL_ERRORS);
        state = SymInitialize(GetCurrentProcess(), nullptr, TRUE) ? 1 : 2;
    }
    return state == 1;
}

// 一个返回地址 → 函数、文件、行（取返回地址的前一个字节：落在调用的那一行）
static void bs_symbolize(void *pc, BsFrameInfo *out) {
    *out = (BsFrameInfo){ .func = "?" };
    if (!bs_symbols_ready()) return;
    HANDLE proc = GetCurrentProcess();
    DWORD64 at = (DWORD64)(uintptr_t)pc - 1;
    union {
        SYMBOL_INFO info;
        char bytes[sizeof(SYMBOL_INFO) + 256];
    } sym;
    memset(&sym, 0, sizeof sym);
    sym.info.SizeOfStruct = sizeof(SYMBOL_INFO);
    sym.info.MaxNameLen = 255;
    DWORD64 disp = 0;
    if (SymFromAddr(proc, at, &disp, &sym.info)) snprintf(out->func, sizeof out->func, "%s", sym.info.Name);
    IMAGEHLP_LINE64 li = { .SizeOfStruct = sizeof li };
    DWORD col = 0;
    if (SymGetLineFromAddr64(proc, at, &col, &li)) {
        snprintf(out->file, sizeof out->file, "%s", li.FileName);
        for (char *c = out->file; *c; c++) // 斜杠统一成 /：两个平台打出来一样
            if (*c == '\\') *c = '/';
        out->line = (int)li.LineNumber;
    }
}
#else
#include "third_party/libbacktrace/backtrace.h"

static void bs_bt_error(void *data, const char *msg, int errnum) {
    (void)data, (void)msg, (void)errnum;
}

static struct backtrace_state *bs_bt_state(void) {
    static struct backtrace_state *state;
    if (!state) state = backtrace_create_state(nullptr, 1, bs_bt_error, nullptr);
    return state;
}

typedef struct BsCapture {
    void **pcs;
    uint32_t max, n;
} BsCapture;

static int bs_capture_one(void *data, uintptr_t pc) {
    BsCapture *c = data;
    if (c->n == c->max) return 1;
    c->pcs[c->n++] = (void *)(pc + 1); // libbacktrace 给的已经是调用那一处：加一跟 Windows 的返回地址对齐（bs_symbolize 统一减一）
    return 0;
}

[[gnu::noinline]] static uint32_t bs_capture_stack(void **pcs, uint32_t max, uint32_t skip) {
    struct backtrace_state *s = bs_bt_state();
    if (!s) return 0;
    BsCapture c = { pcs, max, 0 };
    backtrace_simple(s, (int)skip + 1, bs_capture_one, bs_bt_error, &c);
    return c.n;
}

static int bs_symbolize_one(void *data, uintptr_t pc, const char *file, int line, const char *func) {
    BsFrameInfo *out = data;
    (void)pc;
    if (func) snprintf(out->func, sizeof out->func, "%s", func);
    if (file) snprintf(out->file, sizeof out->file, "%s", file), out->line = line;
    return 1; // 只要最里面的一层（内联的函数也算一层）
}

static void bs_symname(void *data, uintptr_t pc, const char *name, uintptr_t value, uintptr_t size) {
    BsFrameInfo *out = data;
    (void)pc, (void)value, (void)size;
    if (name && out->func[0] == '?') snprintf(out->func, sizeof out->func, "%s", name);
}

static void bs_symbolize(void *pc, BsFrameInfo *out) {
    *out = (BsFrameInfo){ .func = "?" };
    struct backtrace_state *s = bs_bt_state();
    if (!s) return;
    uintptr_t at = (uintptr_t)pc - 1;
    backtrace_pcinfo(s, at, bs_symbolize_one, bs_bt_error, out);
    if (out->func[0] == '?') backtrace_syminfo(s, at, bs_symname, bs_bt_error, out); // 没有调试信息的：符号表里的名字
}
#endif

[[gnu::noinline]] static void bs_print_stack(void) {
    void *pcs[64];
    uint32_t n = bs_capture_stack(pcs, 64, 1);
    fprintf(stderr, "stack trace:\n");
    unsigned shown = 0;
    for (uint32_t i = 0; i < n; i++) {
        BsFrameInfo f;
        bs_symbolize(pcs[i], &f);
        if (strncmp(f.func, "bs_", 3) == 0) continue;
        if (f.line) fprintf(stderr, "  #%u %s  %s:%d\n", shown, f.func, f.file, f.line);
        else fprintf(stderr, "  #%u %s\n", shown, f.func);
        shown++;
        if (strcmp(f.func, "main") == 0) break;
    }
}

// ---------------------------------------------------------------- 崩溃处理（std.md 第 0.1 节）：访问违例、栈溢出……
// 打出是什么、正在跑的测试（有的话）、调用栈，退出码 102（panic 是 101）。调试器挂着时不管（让调试器停在出事的地方）。

static const char *bs_current_test; // 正在跑的测试的名字（bs_test_main 设）

static void bs_crash_header(const char *what) {
    fflush(stdout);
    fprintf(stderr, "crash: %s\n", what);
    if (bs_current_test) fprintf(stderr, "    in test \"%s\"\n", bs_current_test);
}

static void bs_print_frames(void *const *pcs, uint32_t n, bool first_is_fault) {
    fprintf(stderr, "stack trace:\n");
    unsigned shown = 0, repeats = 0;
    BsFrameInfo prev = {};
    for (uint32_t i = 0; i < n; i++) {
        BsFrameInfo f;
        bs_symbolize(first_is_fault && i == 0 ? (void *)((uintptr_t)pcs[i] + 1) : pcs[i], &f); // 出事的那条指令本身不是返回地址
        if (strncmp(f.func, "bs_", 3) == 0) continue;
        if (!shown && !f.line && f.func[0] == '?') continue; // 信号的跳板（Linux 的 __restore_rt，没有名字）
        if (shown && f.line == prev.line && strcmp(f.func, prev.func) == 0 && strcmp(f.file, prev.file) == 0) { // 递归：同一帧只打一次
            repeats++;
            continue;
        }
        if (repeats) fprintf(stderr, "  … the same frame %u more times\n", repeats), repeats = 0;
        if (f.line) fprintf(stderr, "  #%u %s  %s:%d\n", shown, f.func, f.file, f.line);
        else fprintf(stderr, "  #%u %s\n", shown, f.func);
        shown++;
        prev = f;
        if (strcmp(f.func, "main") == 0) break;
    }
    if (repeats) fprintf(stderr, "  … the same frame %u more times\n", repeats);
    fflush(stderr);
}

#ifdef _WIN32
typedef struct BsCrash {
    EXCEPTION_POINTERS *info;
    HANDLE thread;
} BsCrash;

// 在另一个线程里报（栈溢出时出事的线程没有栈可用了）：按出事时的寄存器走栈
static DWORD WINAPI bs_crash_report(void *arg) {
    BsCrash *c = arg;
    EXCEPTION_RECORD *rec = c->info->ExceptionRecord;
    char what[160];
    switch (rec->ExceptionCode) {
    case EXCEPTION_STACK_OVERFLOW: snprintf(what, sizeof what, "stack overflow"); break;
    case EXCEPTION_ACCESS_VIOLATION:
        snprintf(what, sizeof what, "access violation %s address 0x%llx", rec->ExceptionInformation[0] == 1 ? "writing" : rec->ExceptionInformation[0] == 8 ? "executing" : "reading",
                 (unsigned long long)rec->ExceptionInformation[1]);
        break;
    case EXCEPTION_ILLEGAL_INSTRUCTION: snprintf(what, sizeof what, "illegal instruction"); break;
    default: snprintf(what, sizeof what, "exception 0x%lx", (unsigned long)rec->ExceptionCode); break;
    }
    bs_crash_header(what);
    void *pcs[64];
    uint32_t n = 0;
    if (bs_symbols_ready()) {
        CONTEXT ctx = *c->info->ContextRecord;
        STACKFRAME64 sf = {};
        sf.AddrPC.Offset = ctx.Rip, sf.AddrPC.Mode = AddrModeFlat;
        sf.AddrFrame.Offset = ctx.Rbp, sf.AddrFrame.Mode = AddrModeFlat;
        sf.AddrStack.Offset = ctx.Rsp, sf.AddrStack.Mode = AddrModeFlat;
        HANDLE proc = GetCurrentProcess();
        while (n < 64 && StackWalk64(IMAGE_FILE_MACHINE_AMD64, proc, c->thread, &sf, &ctx, nullptr, SymFunctionTableAccess64, SymGetModuleBase64, nullptr)) {
            if (!sf.AddrPC.Offset) break;
            pcs[n++] = (void *)(uintptr_t)sf.AddrPC.Offset;
        }
    }
    bs_print_frames(pcs, n, true);
    return 0;
}

static LONG WINAPI bs_crash_filter(EXCEPTION_POINTERS *info) {
    BsCrash c = { info, nullptr };
    DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &c.thread, 0, FALSE, DUPLICATE_SAME_ACCESS);
    HANDLE t = CreateThread(nullptr, 1 << 20, bs_crash_report, &c, 0, nullptr);
    if (t) WaitForSingleObject(t, 10000);
    TerminateProcess(GetCurrentProcess(), 102);
    return EXCEPTION_EXECUTE_HANDLER;
}

static void bs_install_crash_handler(void) {
    SetUnhandledExceptionFilter(bs_crash_filter);
}
#else
#include <signal.h>
#include <ucontext.h>
#include <unistd.h>

static void bs_crash_signal(int sig, siginfo_t *si, void *uctx) {
    ucontext_t *uc = uctx;
    uintptr_t sp = (uintptr_t)uc->uc_mcontext.gregs[REG_RSP], addr = (uintptr_t)si->si_addr;
    char what[160];
    if ((sig == SIGSEGV || sig == SIGBUS) && addr + 65536 > sp && addr < sp + 65536) snprintf(what, sizeof what, "stack overflow");
    else if (sig == SIGSEGV) snprintf(what, sizeof what, "access violation at address 0x%llx", (unsigned long long)addr);
    else if (sig == SIGBUS) snprintf(what, sizeof what, "bus error at address 0x%llx", (unsigned long long)addr);
    else if (sig == SIGILL) snprintf(what, sizeof what, "illegal instruction");
    else snprintf(what, sizeof what, "arithmetic exception (signal %d)", sig);
    bs_crash_header(what);
    void *pcs[64];
    uint32_t n = bs_capture_stack(pcs, 64, 0); // 经信号帧往上走到出事的函数
    bs_print_frames(pcs, n, false);
    _exit(102);
}

static void bs_install_crash_handler(void) {
    static uint8_t alt[1 << 16];
    stack_t ss = { .ss_sp = alt, .ss_size = sizeof alt };
    sigaltstack(&ss, nullptr); // 栈溢出时在另一块栈上处理
    struct sigaction sa = {};
    sa.sa_sigaction = bs_crash_signal;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE };
    for (unsigned i = 0; i < sizeof sigs / sizeof sigs[0]; i++) sigaction(sigs[i], &sa, nullptr);
}
#endif

// ---------------------------------------------------------------- 分配器（std.mem.Allocator 就是 bs_Allocator，syntax.md 第 17.7 节）

uint8_t *bs_alloc(bs_Allocator a, size_t size, size_t align) {
    return a.vt->alloc(a.ctx, size, align);
}

void bs_free(bs_Allocator a, uint8_t *p, size_t size, size_t align) {
    if (p) a.vt->free_(a.ctx, p, size, align);
}

void *bs_fn_box(bs_Allocator a, size_t size, size_t align) {
    if (align < 16) align = 16;
    uint8_t *p = a.vt->alloc(a.ctx, size + align, align);
    if (!p) return nullptr;
    size_t *head = (size_t *)(p + align - 16);
    head[0] = size, head[1] = align;
    return p + align;
}

void bs_fn_free(bs_Allocator a, void *ctx) {
    if (!ctx) return;
    size_t *head = (size_t *)((uint8_t *)ctx - 16);
    size_t size = head[0], align = head[1];
    a.vt->free_(a.ctx, (uint8_t *)ctx - align, size + align, align);
}

// C 的分配器：系统的 malloc（以后换成 mimalloc，std.md 第 5 节）
static uint8_t *bs_c_alloc(void *ctx, size_t size, size_t align) {
    (void)ctx;
    if (align < 16) align = 16;
    size = (size + align - 1) / align * align;
#ifdef _WIN32
    return _aligned_malloc(size ? size : align, align);
#else
    return aligned_alloc(align, size ? size : align);
#endif
}

static void bs_c_free(void *ctx, uint8_t *p, size_t size, size_t align) {
    (void)ctx, (void)size, (void)align;
#ifdef _WIN32
    _aligned_free(p);
#else
    free(p);
#endif
}

// 原地改大小：系统的分配器做不到（_aligned_realloc 会挪地方），调用方自己拷
static bool bs_no_resize(void *ctx, uint8_t *p, size_t old_size, size_t new_size, size_t align) {
    (void)ctx, (void)p, (void)old_size, (void)new_size, (void)align;
    return false;
}

static const bs_Allocator_VTable bs_c_vtable = { bs_c_alloc, bs_no_resize, bs_c_free };

bs_Allocator bs_c_allocator(void) {
    return (bs_Allocator){ nullptr, &bs_c_vtable };
}

// 调试分配器（测试里用）：记下每块的大小和分配处（几层返回地址），查泄漏、重复释放、大小对不上
#define BS_DEBUG_PCS 8

typedef struct BsDebugBlock {
    uint8_t *ptr;
    size_t size;
    void *pcs[BS_DEBUG_PCS];
    uint32_t pc_count;
} BsDebugBlock;

typedef struct BsDebugAlloc {
    BsDebugBlock *blocks;
    uint32_t count, cap;
    size_t bytes; // 现在还没放的字节数
} BsDebugAlloc;

static uint8_t *bs_debug_alloc_fn(void *ctx, size_t size, size_t align) {
    BsDebugAlloc *d = ctx;
    uint8_t *p = bs_c_alloc(nullptr, size, align);
    if (!p) return nullptr;
    if (d->count == d->cap) {
        uint32_t cap = d->cap ? d->cap * 2 : 64;
        BsDebugBlock *grown = realloc(d->blocks, cap * sizeof *grown);
        if (!grown) return p; // 记不下也照样给（只是查不了这一块）
        d->blocks = grown, d->cap = cap;
    }
    BsDebugBlock *b = &d->blocks[d->count++];
    b->ptr = p, b->size = size;
    b->pc_count = bs_capture_stack(b->pcs, BS_DEBUG_PCS, 1);
    d->bytes += size;
    return p;
}

static void bs_debug_free_fn(void *ctx, uint8_t *p, size_t size, size_t align) {
    BsDebugAlloc *d = ctx;
    for (uint32_t i = d->count; i > 0; i--) {
        BsDebugBlock *b = &d->blocks[i - 1];
        if (b->ptr != p) continue;
        if (b->size != size) {
            char msg[128];
            snprintf(msg, sizeof msg, "freeing %zu bytes, but the block has %zu (free with the size it was allocated with)", size, b->size);
            bs_panic(msg, "?", 0);
        }
        d->bytes -= b->size;
        *b = d->blocks[--d->count];
        bs_c_free(nullptr, p, size, align);
        return;
    }
    bs_panic("freeing memory this allocator doesn't own (freed twice, or allocated by another allocator)", "?", 0);
}

static const bs_Allocator_VTable bs_debug_vtable = { bs_debug_alloc_fn, bs_no_resize, bs_debug_free_fn };

// 一块的分配处：跳过运行时和 std 的帧，第一个用户的帧
static void bs_debug_where(const BsDebugBlock *b, BsFrameInfo *out) {
    *out = (BsFrameInfo){ .func = "?" };
    for (uint32_t i = 0; i < b->pc_count; i++) {
        bs_symbolize(b->pcs[i], out);
        if (strncmp(out->func, "bs_", 3) != 0 && strncmp(out->func, "std_", 4) != 0) return;
    }
}

// 打出没放的块（最多 10 块），都放掉；返回有没有泄漏。quiet：panic 跳出来的测试（defer 没跑，没放的是当然的）只放掉不打
static bool bs_debug_report_leaks(BsDebugAlloc *d, bool quiet) {
    if (!d->count) return false;
    if (quiet) {
        for (uint32_t i = 0; i < d->count; i++) bs_c_free(nullptr, d->blocks[i].ptr, d->blocks[i].size, 16);
        d->count = 0, d->bytes = 0;
        return false;
    }
    fflush(stdout);
    printf("leak: %u block%s (%zu bytes) not freed\n", d->count, d->count == 1 ? "" : "s", d->bytes);
    for (uint32_t i = 0; i < d->count; i++) {
        if (i < 10) {
            BsFrameInfo f;
            bs_debug_where(&d->blocks[i], &f);
            if (f.line) printf("  %zu bytes allocated at %s:%d (%s)\n", d->blocks[i].size, f.file, f.line, f.func);
            else printf("  %zu bytes allocated in %s\n", d->blocks[i].size, f.func);
        }
        bs_c_free(nullptr, d->blocks[i].ptr, d->blocks[i].size, 16);
    }
    if (d->count > 10) printf("  … and %u more\n", d->count - 10);
    fflush(stdout);
    d->count = 0, d->bytes = 0;
    return true;
}

static BsDebugAlloc bs_test_alloc_state; // 每个测试一份（bs_test_main 在测试之间查泄漏、清空）

bs_Allocator bs_test_allocator(void) {
    return (bs_Allocator){ &bs_test_alloc_state, &bs_debug_vtable };
}

static jmp_buf bs_test_jmp;
static bool bs_test_active; // 正在跑一个测试：panic 时跳回 bs_test_main，这个测试算失败、后面的照跑

// 有调试器挂着（basalt test --debug、编辑器里调试）：panic 和 #expect 失败时停在那里，调用栈就是出事的地方
static bool bs_debugger_attached(void) {
#ifdef _WIN32
    return IsDebuggerPresent();
#else
    FILE *f = fopen("/proc/self/status", "r");
    if (!f) return false;
    char line[256];
    int tracer = 0;
    while (fgets(line, sizeof line, f))
        if (sscanf(line, "TracerPid: %d", &tracer) == 1) break;
    fclose(f);
    return tracer != 0;
#endif
}

// 不内联：停下时第 0 帧就是它（一看就知道是 basalt 停的），往上一帧是 panic / #expect，再往上是出事的 .bsl 行
[[gnu::noinline]] static void bs_stop_in_debugger(void) {
    if (bs_debugger_attached()) __builtin_debugtrap();
    __asm__ volatile("");
}

void bs_panic(const char *msg, const char *file, int line) {
    fflush(stdout);
    fprintf(stderr, "panic: %s\n    at %s:%d\n", msg, file, line);
    bs_print_stack();
    fflush(stderr);
    bs_stop_in_debugger();
    if (bs_test_active) longjmp(bs_test_jmp, 1);
    exit(101);
}

void bs_panic_index(size_t i, size_t len, const char *file, int line) {
    char msg[96];
    snprintf(msg, sizeof msg, "index %zu is out of bounds for length %zu", i, len);
    bs_panic(msg, file, line);
}

void bs_panic_slice(size_t lo, size_t hi, size_t len, const char *file, int line) {
    char msg[128];
    snprintf(msg, sizeof msg, "slice [%zu..%zu] is out of bounds for length %zu", lo, hi, len);
    bs_panic(msg, file, line);
}

void bs_panic_bytes(const uint8_t *ptr, size_t len, const char *file, int line) {
    char buf[512];
    snprintf(buf, sizeof buf, "%.*s", (int)(len < sizeof buf ? len : sizeof buf - 1), (const char *)ptr);
    bs_panic(buf, file, line);
}

void bs_panic_same_len(size_t a, size_t b, const char *file, int line) {
    char msg[128];
    snprintf(msg, sizeof msg, "the sequences of the loop have different lengths (%zu and %zu)", a, b);
    bs_panic(msg, file, line);
}

// ---------------------------------------------------------------- 哈希（basalt_rt.h）

// 按内容：rapidhash（third_party/rapidhash，种子同 bs_hash_u64 现在是固定的）
uint64_t bs_hash_bytes(const void *p, size_t n) {
    return rapidhash_withSeed(p, n, bs_hash_seed);
}

// std.hash.rapidhash
uint64_t bs_rapidhash(const uint8_t *p, size_t n, uint64_t seed) {
    return rapidhash_withSeed(p, n, seed);
}

// ---------------------------------------------------------------- 错误返回追踪（每个线程一个环形缓冲，记最近 32 处）

#define BS_TRACE_MAX 32

typedef struct BsTraceEntry {
    const char *file;
    int line;
    const char *func;
} BsTraceEntry;

static _Thread_local BsTraceEntry bs_trace[BS_TRACE_MAX];
static _Thread_local uint32_t bs_trace_len;

void bs_err_trace(bool begin, const char *file, int line, const char *func) {
    if (begin) bs_trace_len = 0;
    bs_trace[bs_trace_len % BS_TRACE_MAX] = (BsTraceEntry){ file, line, func };
    bs_trace_len++;
}

int bs_report_error(bs_err e, const char *const *names) {
    fflush(stdout);
    if (names) fprintf(stderr, "error.%s\n", names[e]);
    else fprintf(stderr, "error #%u\n", (unsigned)e);
    uint32_t n = bs_trace_len < BS_TRACE_MAX ? bs_trace_len : BS_TRACE_MAX;
    if (bs_trace_len > BS_TRACE_MAX) fprintf(stderr, "  … (%u earlier)\n", (unsigned)(bs_trace_len - BS_TRACE_MAX));
    for (uint32_t i = bs_trace_len - n; i < bs_trace_len; i++) {
        const BsTraceEntry *t = &bs_trace[i % BS_TRACE_MAX];
        fprintf(stderr, "  %s:%d  %s\n", t->file, t->line, t->func);
    }
    fflush(stderr);
    return 1;
}

// ---------------------------------------------------------------- basalt test（build.md 第 3 节）

static void bs_trace_reset(void) {
    bs_trace_len = 0;
}

// 名字里含任一个片段才跑（没有片段时全跑）
static bool bs_test_selected(const char *name, int argc, char **argv) {
    bool any = false;
    for (int i = 1; i < argc; i++) {
        if (strncmp(argv[i], "--", 2) == 0) continue; // 选项（--time=）不是名字片段
        any = true;
        if (strstr(name, argv[i])) return true;
    }
    return !any;
}

// 跑一个测试（表测试的一组）：panic 时跳回来，返回过没过
static bool bs_test_run(const BsTest *t, const char *name, size_t which, const char *const *error_names) {
    bs_trace_reset();
    bs_err e = 0;
    bool panicked = false;
    bs_test_active = true;
    bs_current_test = name; // 真崩溃不接：崩溃处理打出是哪个测试，然后结束
    if (setjmp(bs_test_jmp) == 0) e = t->each ? t->each(which) : t->fn();
    else panicked = true;
    bs_test_active = false;
    bs_current_test = nullptr;
    bool leaked = bs_debug_report_leaks(&bs_test_alloc_state, panicked); // 测试分配器里没放的：这个测试算失败
    if (!panicked && !e && !leaked) {
        printf("ok   %s\n", name);
        return true;
    }
    printf("FAIL %s  (%s:%d)\n", name, t->file, t->line);
    fflush(stdout);
    if (!panicked && e && error_names && strcmp(error_names[e], "expect_failed") != 0) bs_report_error(e, error_names); // #expect 已经打过了
    return false;
}

int bs_test_main(const BsTest *tests, uint32_t count, int argc, char **argv, const char *const *error_names) {
    bs_hash_seed = BS_FIXED_HASH_SEED; // 测试里哈希表的顺序每次一样
    uint32_t passed = 0, failed = 0;
    for (uint32_t i = 0; i < count; i++) {
        const BsTest *t = &tests[i];
        uint32_t runs = t->each ? t->cases : 1;
        for (uint32_t k = 0; k < runs; k++) {
            char name[512];
            if (t->each) snprintf(name, sizeof name, "%s[%u]", t->name, (unsigned)k);
            else snprintf(name, sizeof name, "%s", t->name);
            if (!bs_test_selected(name, argc, argv)) continue;
            if (bs_test_run(t, name, k, error_names)) passed++;
            else failed++;
        }
    }
    printf("%u passed, %u failed\n", (unsigned)passed, (unsigned)failed);
    fflush(stdout);
    return failed ? 1 : 0;
}

// ---------------------------------------------------------------- basalt bench（build.md 第 3 节）

static uint64_t bs_now_ns(void) {
#ifdef _WIN32
    static LARGE_INTEGER freq;
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return (uint64_t)((double)t.QuadPart * 1e9 / (double)freq.QuadPart);
#else
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
#endif
}

// 时间写成合适的单位
static void bs_print_duration(double ns) {
    if (ns < 1e3) printf("%.1f ns", ns);
    else if (ns < 1e6) printf("%.2f us", ns / 1e3);
    else if (ns < 1e9) printf("%.2f ms", ns / 1e6);
    else printf("%.3f s", ns / 1e9);
}

int bs_bench_main(const BsTest *benches, uint32_t count, int argc, char **argv, const char *const *error_names) {
    const char *env = getenv("BASALT_BENCH_TIME");
    double target = env ? atof(env) : 0.5;
    for (int i = 1; i < argc; i++) // --time=秒：每个跑多久（也能用 BASALT_BENCH_TIME）
        if (strncmp(argv[i], "--time=", 7) == 0) target = atof(argv[i] + 7);
    if (target <= 0) target = 0.5;
    uint64_t budget = (uint64_t)(target * 1e9);
    int failed = 0;
    for (uint32_t i = 0; i < count; i++) {
        const BsTest *b = &benches[i];
        if (!bs_test_selected(b->name, argc, argv)) continue;
        bs_err e = b->fn(); // 预热
        if (e) {
            printf("FAIL %s  (%s:%d)\n", b->name, b->file, b->line);
            fflush(stdout);
            if (error_names) bs_report_error(e, error_names);
            failed = 1;
            continue;
        }
        // 一轮轮加倍，凑满预算；平均 = 总时间 / 总次数
        uint64_t runs = 0, spent = 0;
        for (uint64_t batch = 1; spent < budget; batch *= 2) {
            uint64_t t0 = bs_now_ns();
            for (uint64_t k = 0; k < batch; k++) (void)b->fn();
            spent += bs_now_ns() - t0;
            runs += batch;
            if (batch > ((uint64_t)1 << 40)) break;
        }
        printf("%s: ", b->name);
        bs_print_duration((double)spent / (double)runs);
        printf(" per run (%llu runs)\n", (unsigned long long)runs);
        fflush(stdout);
    }
    return failed;
}

static bs_err bs_expect_failed(bs_err code, const char *file, int line, const char *text, const char *left, const char *op, const char *right) {
    if (left) printf("%s:%d: #expect(%s) failed: left %s, right %s (%s)\n", file, line, text, left, right, op);
    else printf("%s:%d: #expect(%s) failed\n", file, line, text);
    fflush(stdout);
    bs_stop_in_debugger();
    bs_err_trace(true, file, line, "#expect");
    return code;
}

bs_err bs_expect(bool ok, bs_err code, const char *text, const char *file, int line) {
    return ok ? 0 : bs_expect_failed(code, file, line, text, nullptr, nullptr, nullptr);
}

#define BS_EXPECT_FMT_(name, T, fmt, conv)                                                                                             \
    bs_err bs_expect_##name(bool ok, bs_err code, const char *text, T l, const char *op, T r, const char *file, int line) {           \
        if (ok) return 0;                                                                                                             \
        char a[64], b[64];                                                                                                            \
        snprintf(a, sizeof a, fmt, conv(l));                                                                                          \
        snprintf(b, sizeof b, fmt, conv(r));                                                                                          \
        return bs_expect_failed(code, file, line, text, a, op, b);                                                                    \
    }
#define BS_SAME_(x) (x)
#define BS_BOOL_TEXT_(x) ((x) ? "true" : "false")
BS_EXPECT_FMT_(i64, int64_t, "%lld", (long long))
BS_EXPECT_FMT_(u64, uint64_t, "%llu", (unsigned long long))
BS_EXPECT_FMT_(f64, double, "%.17g", BS_SAME_)
BS_EXPECT_FMT_(bool, bool, "%s", BS_BOOL_TEXT_)
BS_EXPECT_FMT_(ptr, const void *, "%p", BS_SAME_)
#undef BS_EXPECT_FMT_

bs_err bs_expect_str(bool ok, bs_err code, const char *text, const uint8_t *lp, size_t ll, const char *op, const uint8_t *rp, size_t rl, const char *file, int line) {
    if (ok) return 0;
    char a[160], b[160];
    snprintf(a, sizeof a, "\"%.*s\"", (int)(ll > 120 ? 120 : ll), (const char *)lp);
    snprintf(b, sizeof b, "\"%.*s\"", (int)(rl > 120 ? 120 : rl), (const char *)rp);
    return bs_expect_failed(code, file, line, text, a, op, b);
}

bs_err bs_expect_error_cmp(bool ok, bs_err code, const char *text, bs_err l, const char *op, bs_err r, const char *const *names, const char *file, int line) {
    if (ok) return 0;
    char a[96], b[96];
    snprintf(a, sizeof a, "error.%s", names[l]);
    snprintf(b, sizeof b, "error.%s", names[r]);
    return bs_expect_failed(code, file, line, text, a, op, b);
}

bs_err bs_expect_error(bool ok, bs_err code, const char *text, bs_err got, bs_err want, const char *const *names, const char *file, int line) {
    if (ok) return 0;
    if (got) printf("%s:%d: #expect_error(%s) failed: got error.%s, want error.%s\n", file, line, text, names[got], names[want]);
    else printf("%s:%d: #expect_error(%s) failed: got no error, want error.%s\n", file, line, text, names[want]);
    fflush(stdout);
    bs_stop_in_debugger();
    bs_err_trace(true, file, line, "#expect_error");
    return code;
}

void bs_write_stdout(const uint8_t *ptr, size_t len) {
    fwrite(ptr, 1, len, stdout);
}

void bs_write_stderr(const uint8_t *ptr, size_t len) {
    fwrite(ptr, 1, len, stderr);
}

// io.print / println 的临时做法（第一批，编译器把插值字符串的每一段按类型调一个；第四批换成 std.fmt）：fd 1 是标准输出、2 是标准错误
void bs_print_bytes(int fd, const uint8_t *ptr, size_t len) {
    if (fd == 2) {
        fflush(stdout); // 和标准输出交替着写时保持先后
        bs_write_stderr(ptr, len);
    } else {
        bs_write_stdout(ptr, len);
    }
}

void bs_print_i64(int fd, int64_t v) {
    char buf[24];
    int n = snprintf(buf, sizeof buf, "%lld", (long long)v);
    bs_print_bytes(fd, (const uint8_t *)buf, (size_t)n);
}

void bs_print_u64(int fd, uint64_t v) {
    char buf[24];
    int n = snprintf(buf, sizeof buf, "%llu", (unsigned long long)v);
    bs_print_bytes(fd, (const uint8_t *)buf, (size_t)n);
}

void bs_print_f64(int fd, double v, uint32_t bits) {
    uint8_t buf[64];
    size_t n = bs_format_float(buf, sizeof buf, v, bits, -1);
    bs_print_bytes(fd, buf, n);
}

void bs_print_bool(int fd, uint8_t v) {
    if (v) bs_print_bytes(fd, (const uint8_t *)"true", 4);
    else bs_print_bytes(fd, (const uint8_t *)"false", 5);
}

// 写了格式的洞：按宽度、对齐补填充的字符（sign 是符号邨分的长度：补 0 时 0 补在它后面）
static void bs_print_padded(int fd, const uint8_t *s, size_t n, size_t sign, const BsSpec *spec, uint8_t default_align) {
    size_t width = spec->width > 0 ? (size_t)spec->width : 0;
    if (n >= width) {
        bs_print_bytes(fd, s, n);
        return;
    }
    size_t pad = width - n;
    if (spec->zero && !spec->align) { // {n:08}：符号、补 0、数字
        bs_print_bytes(fd, s, sign);
        for (size_t i = 0; i < pad; i++) bs_print_bytes(fd, (const uint8_t *)"0", 1);
        bs_print_bytes(fd, s + sign, n - sign);
        return;
    }
    uint8_t fill[4];
    size_t fn = 0;
    uint32_t c = spec->fill ? spec->fill : ' ';
    if (c < 0x80) fill[fn++] = (uint8_t)c;
    else if (c < 0x800) fill[fn++] = (uint8_t)(0xc0 | c >> 6), fill[fn++] = (uint8_t)(0x80 | (c & 0x3f));
    else if (c < 0x10000) fill[fn++] = (uint8_t)(0xe0 | c >> 12), fill[fn++] = (uint8_t)(0x80 | (c >> 6 & 0x3f)), fill[fn++] = (uint8_t)(0x80 | (c & 0x3f));
    else fill[fn++] = (uint8_t)(0xf0 | c >> 18), fill[fn++] = (uint8_t)(0x80 | (c >> 12 & 0x3f)), fill[fn++] = (uint8_t)(0x80 | (c >> 6 & 0x3f)), fill[fn++] = (uint8_t)(0x80 | (c & 0x3f));
    uint8_t align = spec->align ? spec->align : default_align;
    size_t before = align == '<' ? 0 : align == '^' ? pad / 2 : pad;
    for (size_t i = 0; i < before; i++) bs_print_bytes(fd, fill, fn);
    bs_print_bytes(fd, s, n);
    for (size_t i = before; i < pad; i++) bs_print_bytes(fd, fill, fn);
}

void bs_print_fmt_int(int fd, uint64_t v, uint8_t is_signed, const BsSpec *spec) {
    char buf[80];
    size_t n = 0;
    bool neg = is_signed && (int64_t)v < 0;
    uint64_t mag = neg ? 0 - v : v;
    if (neg) buf[n++] = '-';
    else if (spec->plus) buf[n++] = '+';
    size_t sign = n;
    unsigned base = spec->radix == 'x' || spec->radix == 'X' ? 16 : spec->radix == 'b' ? 2 : spec->radix == 'o' ? 8 : 10;
    const char *digits = spec->radix == 'X' ? "0123456789ABCDEF" : "0123456789abcdef";
    char rev[72];
    size_t k = 0;
    do {
        rev[k++] = digits[mag % base];
        mag /= base;
    } while (mag);
    while (k) buf[n++] = rev[--k];
    bs_print_padded(fd, (const uint8_t *)buf, n, sign, spec, '>');
}

void bs_print_fmt_f64(int fd, double v, uint32_t bits, const BsSpec *spec) {
    uint8_t buf[400];
    size_t n = 0;
    if (spec->plus && !signbit(v) && !isnan(v)) buf[n++] = '+';
    n += bs_format_float(buf + n, sizeof buf - n, v, bits, spec->precision > 300 ? 300 : spec->precision);
    bs_print_padded(fd, buf, n, buf[0] == '-' || buf[0] == '+' ? 1 : 0, spec, '>');
}

void bs_print_fmt_str(int fd, const uint8_t *ptr, size_t len, const BsSpec *spec) {
    if (spec->precision >= 0 && (size_t)spec->precision < len) len = (size_t)spec->precision; // {s:.3}：最多写几个字节
    bs_print_padded(fd, ptr, len, 0, spec, '<');
}

// std.io 的标准输入：有多少给多少（终端是一行），0 是读完了，-1 是出错；不经 C 的 stdio（不多一层缓冲）
ptrdiff_t bs_read_stdin(uint8_t *ptr, size_t len) {
#ifdef _WIN32
    return _read(0, ptr, len > 0x40000000u ? 0x40000000u : (unsigned)len);
#else
    ssize_t n;
    do n = read(0, ptr, len);
    while (n < 0 && errno == EINTR);
    return n;
#endif
}

// std.fmt 的 parse_f64（第五批换成自己按 Eisel-Lemire 写的）：先按 [+-]数字[.数字][e[+-]数字]、inf、nan 查写法（strtod 认的更多：
// 前导空白、十六进制……），再交给 strtod；太大是 ±inf、太小是 0（同 Rust 的 parse）
bool bs_parse_f64(const uint8_t *s, size_t len, double *out) {
    char buf[512];
    if (!len || len >= sizeof buf) return false;
    size_t i = s[0] == '+' || s[0] == '-' ? 1 : 0;
    size_t rest = len - i;
    if ((rest == 3 && !memcmp(s + i, "inf", 3)) || (rest == 3 && !memcmp(s + i, "nan", 3))) {
        *out = s[i] == 'n' ? NAN : s[0] == '-' ? -INFINITY : INFINITY;
        return true;
    }
    size_t digits = 0;
    while (i < len && s[i] >= '0' && s[i] <= '9') i++, digits++;
    if (i < len && s[i] == '.')
        for (i++; i < len && s[i] >= '0' && s[i] <= '9'; i++) digits++;
    if (!digits) return false;
    if (i < len && (s[i] == 'e' || s[i] == 'E')) {
        i++;
        if (i < len && (s[i] == '+' || s[i] == '-')) i++;
        size_t exp_digits = 0;
        while (i < len && s[i] >= '0' && s[i] <= '9') i++, exp_digits++;
        if (!exp_digits) return false;
    }
    if (i != len) return false;
    memcpy(buf, s, len);
    buf[len] = 0;
    *out = strtod(buf, nullptr);
    return true;
}

// std.fmt 的浮点（第五批换成 Ryu）：precision >= 0 时定点小数；不然找最短的、读回来一样的写法（有效数字从 1 位起一个个试，
// f32（bits = 32）读回来按 f32 比，最多 9 位；f64 最多 17 位）；nan / inf / -inf；不看区域设置（运行时不调 setlocale，C 的区域设置一直是 "C"）
size_t bs_format_float(uint8_t *buf, size_t cap, double v, uint32_t bits, int32_t precision) {
    int n;
    if (isnan(v)) n = snprintf((char *)buf, cap, "nan");
    else if (isinf(v)) n = snprintf((char *)buf, cap, v < 0 ? "-inf" : "inf");
    else if (precision >= 0) n = snprintf((char *)buf, cap, "%.*f", (int)precision, v);
    else {
        int p = 1;
        for (; p < (bits == 32 ? 9 : 17); p++) { // 最少几位有效数字读回来一样
            snprintf((char *)buf, cap, "%.*e", p - 1, v);
            double back = strtod((char *)buf, nullptr);
            if (bits == 32 ? (float)back == (float)v : back == v) break;
        }
        snprintf((char *)buf, cap, "%.*e", p - 1, v);
        const char *e = strchr((char *)buf, 'e');
        int exp10 = e ? atoi(e + 1) : 0;
        // 1e-6 到 1e21 之间写成小数（同 JavaScript），别的写成 1e-07 这样
        if (exp10 >= -6 && exp10 < 21) n = snprintf((char *)buf, cap, "%.*f", p - 1 - exp10 > 0 ? p - 1 - exp10 : 0, v);
        else n = snprintf((char *)buf, cap, "%.*g", p, v);
    }
    return n < 0 ? 0 : (size_t)n < cap ? (size_t)n : cap - 1;
}
