// basalt 的运行时（接口在 basalt_rt.h）：panic、初始化、错误追踪、测试 / 基准 / 模糊测试的 main、分配、有栈协程的切栈、标准输入输出。
// 进程内的 clang 编好（按内容缓存）、和程序一起链。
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
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifndef _WIN32
#include <dirent.h>
#include <sched.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <unistd.h>
#endif
#ifdef _WIN32
#include <direct.h>
#include <fcntl.h>
#include <io.h>
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#endif

static void bs_install_crash_handler(void);

// 每个线程一块处理栈溢出用的备用栈（Linux 的 sigaltstack 按线程算；Windows 的崩溃过滤器是整个进程的，在别的线程上报，不用）。
// 开了消毒器时崩溃处理让给它，也不用
#if !defined(_WIN32) && (!defined(__has_feature) || !(__has_feature(address_sanitizer) || __has_feature(thread_sanitizer)))
#include <signal.h>
#define BS_ALT_STACK (1 << 16)
static _Thread_local void *bs_alt_stack;
#endif

void bs_thread_init(void) {
#ifdef BS_ALT_STACK
    if (bs_alt_stack) return;
    bs_alt_stack = malloc(BS_ALT_STACK);
    if (!bs_alt_stack) return;
    stack_t ss = { .ss_sp = bs_alt_stack, .ss_size = BS_ALT_STACK };
    sigaltstack(&ss, nullptr);
#endif
}

void bs_thread_exit(void) {
#ifdef BS_ALT_STACK
    if (!bs_alt_stack) return;
    stack_t ss = { .ss_flags = SS_DISABLE };
    sigaltstack(&ss, nullptr);
    free(bs_alt_stack);
    bs_alt_stack = nullptr;
#endif
}
#if BS_HOT
static void bs_hot_start(void);
#endif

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

// main 拿到的命令行参数（std 的 process.args 在 Linux 上读它；Windows 的是 ANSI 代码页，std 自己分 GetCommandLineW）
static int bs_argc;
static char **bs_argv;

char **bs_rt_args(int *argc) {
    *argc = bs_argc;
    return bs_argv;
}

void bs_rt_init(int argc, char **argv) {
    bs_argc = argc;
    bs_argv = argv;
    bs_hash_seed = random_seed();
#if !defined(__has_feature) || !(__has_feature(address_sanitizer) || __has_feature(thread_sanitizer))
    bs_install_crash_handler(); // 访问违例、栈溢出时打出调用栈（下面）；开了消毒器时让给它的处理（报告更全）
#else
    setvbuf(stdout, nullptr, _IONBF, 0); // 消毒器报了错直接中止进程，不刷 stdio 的缓冲：不缓冲，中止前写的都在
#endif
#ifdef _WIN32
    // 输出按字节原样写（\n 不变成 \r\n，测试的输出两个平台一样）；控制台按 UTF-8 显示
    _setmode(_fileno(stdout), _O_BINARY);
    _setmode(_fileno(stderr), _O_BINARY);
    _setmode(0, _O_BINARY); // 标准输入按字节读（不把 \r\n 换成 \n）
    SetConsoleOutputCP(CP_UTF8);
#endif
#if BS_HOT
    setvbuf(stdout, nullptr, _IONBF, 0); // 一边跑一边看：输出重定向到文件时也马上写出去
    bs_hot_start();                      // basalt run --hot 编的：起等补丁的线程（文件末尾）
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
static void bs_symbolize_raw(void *pc, BsFrameInfo *out) {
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

static void bs_symbolize_raw(void *pc, BsFrameInfo *out) {
    *out = (BsFrameInfo){ .func = "?" };
    struct backtrace_state *s = bs_bt_state();
    if (!s) return;
    uintptr_t at = (uintptr_t)pc - 1;
    backtrace_pcinfo(s, at, bs_symbolize_one, bs_bt_error, out);
    if (out->func[0] == '?') backtrace_syminfo(s, at, bs_symname, bs_bt_error, out); // 没有调试信息的：符号表里的名字
}
#endif

// 调试信息里的路径是绝对的（CodeView 拼上了目录）：在当前目录下面的显示成相对的，同 panic 报的位置（编译时怎么写就怎么显示）
static void bs_symbolize(void *pc, BsFrameInfo *out) {
    bs_symbolize_raw(pc, out);
    static char cwd[512];
    static size_t cwd_len;
    if (!cwd_len) {
#ifdef _WIN32
        if (!_getcwd(cwd, sizeof cwd - 1)) return;
#else
        if (!getcwd(cwd, sizeof cwd - 1)) return;
#endif
        for (char *c = cwd; *c; c++)
            if (*c == '\\') *c = '/';
        cwd_len = strlen(cwd);
    }
#ifdef _WIN32
    bool same = _strnicmp(out->file, cwd, cwd_len) == 0;
#else
    bool same = strncmp(out->file, cwd, cwd_len) == 0;
#endif
    if (same && out->file[cwd_len] == '/') memmove(out->file, out->file + cwd_len + 1, strlen(out->file + cwd_len + 1) + 1);
}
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
    bs_thread_init(); // 主线程的备用栈：栈溢出时在另一块栈上处理
    struct sigaction sa = {};
    sa.sa_sigaction = bs_crash_signal;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE };
    for (unsigned i = 0; i < sizeof sigs / sizeof sigs[0]; i++) sigaction(sigs[i], &sa, nullptr);
}
#endif

// ---------------------------------------------------------------- 系统分配
// std.mem 的 c_allocator、mem.Gpa 的页和大块调的（参数都是标量，basalt 那边不用按 C 的规矩传结构体）。
// 给 C / C++ 库的分配器钩子在 std.hooks（basalt_std.h 的 bs_alloc / bs_c_malloc……，std.md 第 9 节）

// 对齐不超过 16 的走 malloc（x64 上本来就按 16 对齐；ASan 也只拦 malloc 这一族，Windows 的 _aligned_malloc 不拦），
// 更大的走对齐的版本；free 按同样的 align 分得清是哪一种
uint8_t *bs_sys_alloc(size_t size, size_t align) {
    if (align <= 16) return malloc(size ? size : 1);
    size = (size + align - 1) / align * align;
#ifdef _WIN32
    return _aligned_malloc(size ? size : align, align);
#else
    return aligned_alloc(align, size ? size : align);
#endif
}

void bs_sys_free(uint8_t *p, size_t size, size_t align) {
    (void)size;
#ifdef _WIN32
    if (align > 16) {
        _aligned_free(p);
        return;
    }
#else
    (void)align;
#endif
    free(p);
}

// ---------------------------------------------------------------- 有栈协程的栈和切换（std.co.Coroutine，std.md 第 3.2 节）
// 自己写，参考 minicoro、boost.context：切换把被调用方保存的寄存器压在当前的栈上、只换 rsp（Win64 另外存 xmm6～15、
// TEB 里的栈范围和 FiberData——C++ 异常、SEH 展开看它们）；MXCSR 和 x87 控制字也存（是被调用方保存的）。
// 第一次切进去时弹出来的是 bs_ctx_make 排好的样子：ret 到跳板 bs_ctx_start，它调 fn(arg)（fn 不返回）。
// 跳板带展开信息：Linux 的 .cfi_undefined rip、Windows 的 SEH（它的“返回地址”是 0），调试器、panic 的回溯到这里停。

void bs_ctx_start(void);

#ifdef _WIN32
__asm__(".text\n"
        ".globl bs_ctx_switch\n"
        ".def bs_ctx_switch; .scl 2; .type 32; .endef\n"
        "bs_ctx_switch:\n" // rcx = void **from（存自己的栈顶），rdx = void *to
        "  pushq %rbp\n"
        "  pushq %rbx\n"
        "  pushq %rdi\n"
        "  pushq %rsi\n"
        "  pushq %r12\n"
        "  pushq %r13\n"
        "  pushq %r14\n"
        "  pushq %r15\n"
        "  subq $168, %rsp\n" // xmm6..15（160）+ MXCSR、x87 控制字
        "  movups %xmm6, 0(%rsp)\n"
        "  movups %xmm7, 16(%rsp)\n"
        "  movups %xmm8, 32(%rsp)\n"
        "  movups %xmm9, 48(%rsp)\n"
        "  movups %xmm10, 64(%rsp)\n"
        "  movups %xmm11, 80(%rsp)\n"
        "  movups %xmm12, 96(%rsp)\n"
        "  movups %xmm13, 112(%rsp)\n"
        "  movups %xmm14, 128(%rsp)\n"
        "  movups %xmm15, 144(%rsp)\n"
        "  stmxcsr 160(%rsp)\n"
        "  fnstcw 164(%rsp)\n"
        "  movq %gs:0x30, %r10\n" // TEB
        "  pushq 0x08(%r10)\n" // StackBase
        "  pushq 0x10(%r10)\n" // StackLimit
        "  pushq 0x1478(%r10)\n" // DeallocationStack
        "  pushq 0x20(%r10)\n" // FiberData
        "  movq %rsp, (%rcx)\n"
        "  movq %rdx, %rsp\n"
        "  movq %gs:0x30, %r10\n"
        "  popq 0x20(%r10)\n"
        "  popq 0x1478(%r10)\n"
        "  popq 0x10(%r10)\n"
        "  popq 0x08(%r10)\n"
        "  movups 0(%rsp), %xmm6\n"
        "  movups 16(%rsp), %xmm7\n"
        "  movups 32(%rsp), %xmm8\n"
        "  movups 48(%rsp), %xmm9\n"
        "  movups 64(%rsp), %xmm10\n"
        "  movups 80(%rsp), %xmm11\n"
        "  movups 96(%rsp), %xmm12\n"
        "  movups 112(%rsp), %xmm13\n"
        "  movups 128(%rsp), %xmm14\n"
        "  movups 144(%rsp), %xmm15\n"
        "  ldmxcsr 160(%rsp)\n"
        "  fldcw 164(%rsp)\n"
        "  addq $168, %rsp\n"
        "  popq %r15\n"
        "  popq %r14\n"
        "  popq %r13\n"
        "  popq %r12\n"
        "  popq %rsi\n"
        "  popq %rdi\n"
        "  popq %rbx\n"
        "  popq %rbp\n"
        "  ret\n"
        ".globl bs_ctx_start\n"
        ".def bs_ctx_start; .scl 2; .type 32; .endef\n"
        ".seh_proc bs_ctx_start\n"
        "bs_ctx_start:\n" // 进来时 [rsp] = 0（展开到这里停），r12 = fn，r13 = arg
        "  subq $40, %rsp\n"
        "  .seh_stackalloc 40\n"
        "  .seh_endprologue\n"
        "  movq %r13, %rcx\n"
        "  callq *%r12\n"
        "  ud2\n"
        ".seh_endproc\n"
        // bs_jmp_save(buf)：存被调用方保存的寄存器、rsp、返回地址、xmm6..15、MXCSR 和 x87 控制字、TEB 里的栈范围，返回 0；
        // bs_jmp_restore(buf) 全部恢复、让 bs_jmp_save 再返回一次（返回 1）。不做 SEH 展开：能从协程的栈跳回主栈
        ".globl bs_jmp_save\n"
        ".def bs_jmp_save; .scl 2; .type 32; .endef\n"
        "bs_jmp_save:\n" // rcx = uint64_t buf[35]
        "  movq %rbx, 0(%rcx)\n"
        "  movq %rbp, 8(%rcx)\n"
        "  movq %rdi, 16(%rcx)\n"
        "  movq %rsi, 24(%rcx)\n"
        "  movq %r12, 32(%rcx)\n"
        "  movq %r13, 40(%rcx)\n"
        "  movq %r14, 48(%rcx)\n"
        "  movq %r15, 56(%rcx)\n"
        "  leaq 8(%rsp), %rax\n"
        "  movq %rax, 64(%rcx)\n"
        "  movq (%rsp), %rax\n"
        "  movq %rax, 72(%rcx)\n"
        "  movups %xmm6, 80(%rcx)\n"
        "  movups %xmm7, 96(%rcx)\n"
        "  movups %xmm8, 112(%rcx)\n"
        "  movups %xmm9, 128(%rcx)\n"
        "  movups %xmm10, 144(%rcx)\n"
        "  movups %xmm11, 160(%rcx)\n"
        "  movups %xmm12, 176(%rcx)\n"
        "  movups %xmm13, 192(%rcx)\n"
        "  movups %xmm14, 208(%rcx)\n"
        "  movups %xmm15, 224(%rcx)\n"
        "  stmxcsr 240(%rcx)\n"
        "  fnstcw 244(%rcx)\n"
        "  movq %gs:0x30, %r10\n" // TEB
        "  movq 0x08(%r10), %rax\n" // StackBase
        "  movq %rax, 248(%rcx)\n"
        "  movq 0x10(%r10), %rax\n" // StackLimit
        "  movq %rax, 256(%rcx)\n"
        "  movq 0x1478(%r10), %rax\n" // DeallocationStack
        "  movq %rax, 264(%rcx)\n"
        "  movq 0x20(%r10), %rax\n" // FiberData
        "  movq %rax, 272(%rcx)\n"
        "  xorl %eax, %eax\n"
        "  ret\n"
        ".globl bs_jmp_restore\n"
        ".def bs_jmp_restore; .scl 2; .type 32; .endef\n"
        "bs_jmp_restore:\n" // rcx = buf
        "  movq %gs:0x30, %r10\n"
        "  movq 248(%rcx), %rax\n"
        "  movq %rax, 0x08(%r10)\n"
        "  movq 256(%rcx), %rax\n"
        "  movq %rax, 0x10(%r10)\n"
        "  movq 264(%rcx), %rax\n"
        "  movq %rax, 0x1478(%r10)\n"
        "  movq 272(%rcx), %rax\n"
        "  movq %rax, 0x20(%r10)\n"
        "  movups 80(%rcx), %xmm6\n"
        "  movups 96(%rcx), %xmm7\n"
        "  movups 112(%rcx), %xmm8\n"
        "  movups 128(%rcx), %xmm9\n"
        "  movups 144(%rcx), %xmm10\n"
        "  movups 160(%rcx), %xmm11\n"
        "  movups 176(%rcx), %xmm12\n"
        "  movups 192(%rcx), %xmm13\n"
        "  movups 208(%rcx), %xmm14\n"
        "  movups 224(%rcx), %xmm15\n"
        "  ldmxcsr 240(%rcx)\n"
        "  fldcw 244(%rcx)\n"
        "  movq 0(%rcx), %rbx\n"
        "  movq 8(%rcx), %rbp\n"
        "  movq 16(%rcx), %rdi\n"
        "  movq 24(%rcx), %rsi\n"
        "  movq 32(%rcx), %r12\n"
        "  movq 40(%rcx), %r13\n"
        "  movq 48(%rcx), %r14\n"
        "  movq 56(%rcx), %r15\n"
        "  movq 64(%rcx), %rsp\n"
        "  movl $1, %eax\n"
        "  jmpq *72(%rcx)\n");

// 从下往上：FiberData、DeallocationStack、StackLimit、StackBase、168 字节的 xmm / MXCSR / 控制字、r15 r14 r13 r12 rsi rdi rbx rbp、
// ret 到 bs_ctx_start、它的返回地址 0（在 top - 8，进跳板时 rsp ≡ 8 mod 16，同普通的函数入口）
void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    uint64_t *s = (uint64_t *)(top - 8) - 34;
    memset(s, 0, 35 * sizeof *s);
    NT_TIB *tib = (NT_TIB *)NtCurrentTeb();
    s[0] = (uint64_t)(uintptr_t)tib->FiberData;
    s[1] = (uint64_t)(uintptr_t)lo; // DeallocationStack：展开只拿它划范围，给能用的最低地址
    s[2] = (uint64_t)(uintptr_t)lo; // StackLimit
    s[3] = (uint64_t)top; // StackBase
    s[24] = 0x1F80 | ((uint64_t)0x027F << 32); // MXCSR、x87 控制字（Win64 的默认值）
    s[27] = (uint64_t)(uintptr_t)arg; // r13
    s[28] = (uint64_t)(uintptr_t)fn; // r12
    s[33] = (uint64_t)(uintptr_t)bs_ctx_start;
    return s;
}
#else
__asm__(".text\n"
        ".globl bs_ctx_switch\n"
        ".type bs_ctx_switch, @function\n"
        "bs_ctx_switch:\n" // rdi = void **from，rsi = void *to
        "  pushq %rbp\n"
        "  pushq %rbx\n"
        "  pushq %r12\n"
        "  pushq %r13\n"
        "  pushq %r14\n"
        "  pushq %r15\n"
        "  subq $8, %rsp\n"
        "  stmxcsr (%rsp)\n"
        "  fnstcw 4(%rsp)\n"
        "  movq %rsp, (%rdi)\n"
        "  movq %rsi, %rsp\n"
        "  ldmxcsr (%rsp)\n"
        "  fldcw 4(%rsp)\n"
        "  addq $8, %rsp\n"
        "  popq %r15\n"
        "  popq %r14\n"
        "  popq %r13\n"
        "  popq %r12\n"
        "  popq %rbx\n"
        "  popq %rbp\n"
        "  ret\n"
        ".size bs_ctx_switch, .-bs_ctx_switch\n"
        ".globl bs_ctx_start\n"
        ".type bs_ctx_start, @function\n"
        "bs_ctx_start:\n" // r12 = fn，r13 = arg
        "  .cfi_startproc\n"
        "  .cfi_undefined rip\n"
        "  movq %r13, %rdi\n"
        "  subq $8, %rsp\n"
        "  callq *%r12\n"
        "  ud2\n"
        "  .cfi_endproc\n"
        ".size bs_ctx_start, .-bs_ctx_start\n"
        // bs_jmp_save / bs_jmp_restore：同 Windows 那份（SysV 没有要保存的 xmm、没有 TEB）；布局一样，用到的格子少
        ".globl bs_jmp_save\n"
        ".type bs_jmp_save, @function\n"
        "bs_jmp_save:\n" // rdi = uint64_t buf[35]
        "  movq %rbx, 0(%rdi)\n"
        "  movq %rbp, 8(%rdi)\n"
        "  movq %r12, 32(%rdi)\n"
        "  movq %r13, 40(%rdi)\n"
        "  movq %r14, 48(%rdi)\n"
        "  movq %r15, 56(%rdi)\n"
        "  leaq 8(%rsp), %rax\n"
        "  movq %rax, 64(%rdi)\n"
        "  movq (%rsp), %rax\n"
        "  movq %rax, 72(%rdi)\n"
        "  stmxcsr 240(%rdi)\n"
        "  fnstcw 244(%rdi)\n"
        "  xorl %eax, %eax\n"
        "  ret\n"
        ".size bs_jmp_save, .-bs_jmp_save\n"
        ".globl bs_jmp_restore\n"
        ".type bs_jmp_restore, @function\n"
        "bs_jmp_restore:\n" // rdi = buf
        "  ldmxcsr 240(%rdi)\n"
        "  fldcw 244(%rdi)\n"
        "  movq 0(%rdi), %rbx\n"
        "  movq 8(%rdi), %rbp\n"
        "  movq 32(%rdi), %r12\n"
        "  movq 40(%rdi), %r13\n"
        "  movq 48(%rdi), %r14\n"
        "  movq 56(%rdi), %r15\n"
        "  movq 64(%rdi), %rsp\n"
        "  movl $1, %eax\n"
        "  jmpq *72(%rdi)\n"
        ".size bs_jmp_restore, .-bs_jmp_restore\n");

// 从下往上：MXCSR 和 x87 控制字、r15 r14 r13 r12 rbx rbp、ret 到 bs_ctx_start、它的返回地址 0（在 top - 8）
void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    uint64_t *s = (uint64_t *)(top - 8) - 8;
    memset(s, 0, 9 * sizeof *s);
    s[0] = 0x1F80 | ((uint64_t)0x037F << 32); // MXCSR、x87 控制字（SysV 的默认值）
    s[3] = (uint64_t)(uintptr_t)arg; // r13
    s[4] = (uint64_t)(uintptr_t)fn; // r12
    s[7] = (uint64_t)(uintptr_t)bs_ctx_start;
    return s;
}
#endif

static size_t bs_page_size(void) {
    static size_t page;
    if (!page) {
#ifdef _WIN32
        SYSTEM_INFO si;
        GetSystemInfo(&si);
        page = si.dwPageSize;
#else
        page = (size_t)sysconf(_SC_PAGESIZE);
#endif
    }
    return page;
}

// 按页向系统要栈：*size 向上取整到页（写回去），最下面另外一页是保护页（溢出就是访问违例）；返回能用的最低地址，要不到是空。
// Windows 一次提交全部（不靠系统的保护页慢慢长）；Linux 的匿名映射用到才占物理内存
uint8_t *bs_stack_alloc(size_t *size) {
    size_t page = bs_page_size(), n = (*size + page - 1) / page * page;
    *size = n;
#ifdef _WIN32
    uint8_t *base = VirtualAlloc(nullptr, n + page, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (!base) return nullptr;
    DWORD old;
    VirtualProtect(base, page, PAGE_NOACCESS, &old);
#else
    uint8_t *base = mmap(nullptr, n + page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (base == MAP_FAILED) return nullptr;
    mprotect(base, page, PROT_NONE);
#endif
    return base + page;
}

// size 是 bs_stack_alloc 写回来的
void bs_stack_free(uint8_t *lo, size_t size) {
    size_t page = bs_page_size();
#ifdef _WIN32
    (void)size;
    VirtualFree(lo - page, 0, MEM_RELEASE);
#else
    munmap(lo - page, size + page);
#endif
}

// 调试分配器（测试里用）：记下每块的大小和分配处（几层返回地址），查泄漏、重复释放、大小对不上
#define BS_DEBUG_PCS 8

typedef struct BsDebugBlock {
    uint8_t *ptr;
    size_t size;
    void *pcs[BS_DEBUG_PCS];
    uint32_t pc_count;
} BsDebugBlock;

// 调试分配器的锁：测试里起的线程（阻塞版的任务组、std.tasks）也从它分配。临界区只是记一块 / 找一块，自旋一会儿再让出线程
typedef struct BsSpinLock {
    uint32_t held;
} BsSpinLock;

static void bs_spin_lock(BsSpinLock *l) {
    unsigned spins = 0;
    while (__atomic_exchange_n(&l->held, 1, __ATOMIC_ACQUIRE)) {
        while (__atomic_load_n(&l->held, __ATOMIC_RELAXED)) {
            if (++spins < 64) {
                __builtin_ia32_pause();
            } else {
#ifdef _WIN32
                SwitchToThread();
#else
                sched_yield();
#endif
            }
        }
    }
}

static void bs_spin_unlock(BsSpinLock *l) { __atomic_store_n(&l->held, 0, __ATOMIC_RELEASE); }

typedef struct BsDebugAlloc {
    BsSpinLock lock;
    BsDebugBlock *blocks;
    uint32_t count, cap;
    size_t bytes; // 现在还没放的字节数
} BsDebugAlloc;

static uint8_t *bs_debug_alloc(BsDebugAlloc *d, size_t size, size_t align) {
    uint8_t *p = bs_sys_alloc(size, align);
    if (!p) return nullptr;
    void *pcs[BS_DEBUG_PCS];
    uint32_t pc_count = bs_capture_stack(pcs, BS_DEBUG_PCS, 1); // 在锁外面抓调用栈
    bs_spin_lock(&d->lock);
    if (d->count == d->cap) {
        uint32_t cap = d->cap ? d->cap * 2 : 64;
        BsDebugBlock *grown = realloc(d->blocks, cap * sizeof *grown);
        if (!grown) { // 记不下也照样给（只是查不了这一块）
            bs_spin_unlock(&d->lock);
            return p;
        }
        d->blocks = grown, d->cap = cap;
    }
    BsDebugBlock *b = &d->blocks[d->count++];
    b->ptr = p, b->size = size;
    memcpy(b->pcs, pcs, sizeof pcs);
    b->pc_count = pc_count;
    d->bytes += size;
    bs_spin_unlock(&d->lock);
    return p;
}

static void bs_debug_free(BsDebugAlloc *d, uint8_t *p, size_t size, size_t align) {
    bs_spin_lock(&d->lock);
    for (uint32_t i = d->count; i > 0; i--) {
        BsDebugBlock *b = &d->blocks[i - 1];
        if (b->ptr != p) continue;
        if (b->size != size) {
            size_t had = b->size;
            bs_spin_unlock(&d->lock);
            char msg[128];
            snprintf(msg, sizeof msg, "freeing %zu bytes, but the block has %zu (free with the size it was allocated with)", size, had);
            bs_panic(msg, "?", 0);
        }
        d->bytes -= b->size;
        *b = d->blocks[--d->count];
        bs_spin_unlock(&d->lock);
        bs_sys_free(p, size, align);
        return;
    }
    bs_spin_unlock(&d->lock);
    bs_panic("freeing memory this allocator doesn't own (freed twice, or allocated by another allocator)", "?", 0);
}

// 一块的分配处：跳过运行时和 std 的帧，第一个用户的帧
static void bs_debug_where(const BsDebugBlock *b, BsFrameInfo *out) {
    *out = (BsFrameInfo){ .func = "?" };
    for (uint32_t i = 0; i < b->pc_count; i++) {
        bs_symbolize(b->pcs[i], out);
        if (strncmp(out->func, "bs_", 3) != 0 && strncmp(out->func, "std.", 4) != 0) return; // std 的符号名是 std.模块.名字
    }
}

// 打出没放的块（最多 10 块），都放掉；返回有没有泄漏。quiet：panic 跳出来的测试（defer 没跑，没放的是当然的）只放掉不打
static bool bs_debug_report_leaks(BsDebugAlloc *d, bool quiet) {
    if (!d->count) return false;
    if (quiet) {
        for (uint32_t i = 0; i < d->count; i++) bs_sys_free(d->blocks[i].ptr, d->blocks[i].size, 16);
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
        bs_sys_free(d->blocks[i].ptr, d->blocks[i].size, 16);
    }
    if (d->count > 10) printf("  … and %u more\n", d->count - 10);
    fflush(stdout);
    d->count = 0, d->bytes = 0;
    return true;
}

static BsDebugAlloc bs_test_alloc_state; // 每个测试一份（bs_test_main 在测试之间查泄漏、清空）

// std.testing.allocator 调的（同上：标量的参数）；原地改大小做不到（_aligned_realloc 会挪地方），调用方自己拷
uint8_t *bs_test_alloc(size_t size, size_t align) { return bs_debug_alloc(&bs_test_alloc_state, size, align); }
bool bs_test_resize(uint8_t *p, size_t old_size, size_t new_size, size_t align) {
    (void)p, (void)old_size, (void)new_size, (void)align;
    return false;
}
void bs_test_free(uint8_t *p, size_t size, size_t align) { bs_debug_free(&bs_test_alloc_state, p, size, align); }

// panic 时跳回 bs_test_run：用上面汇编的 bs_jmp_save / restore（恢复全部被调用方保存的寄存器、不做 SEH 展开）——
// panic 可能发生在有栈协程的栈上：mingw 的 longjmp 会从协程的栈往主栈展开、查出栈不对（0xC0000028），
// __builtin_longjmp 又不恢复 rbx / rsi 这些；Windows 上连 TEB 里的栈范围一起换回主栈的（切进协程时换过）
[[gnu::returns_twice]] int bs_jmp_save(uint64_t buf[35]);
[[noreturn]] void bs_jmp_restore(uint64_t buf[35]);
static uint64_t bs_test_jmp[35];
static bool bs_test_active; // 正在跑一个测试：panic 时跳回 bs_test_main，这个测试算失败、后面的照跑

// std.co 链进来时有：跳回来以后清掉“当前协程”（那个协程没跑完、它的 defer 也没跑）
[[gnu::weak]] void bs_co_after_panic(void);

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
    if (bs_test_active) bs_jmp_restore(bs_test_jmp);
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

static void bs_print_trace(void);

// x.! 出错：先打错误返回追踪（错误是从哪里一路交上来的），再照 panic 打消息和调用栈
void bs_panic_unwrap(const uint8_t *name, size_t len, const char *file, int line) {
    char buf[256];
    snprintf(buf, sizeof buf, "'.!' got error.%.*s", (int)(len < 200 ? len : 200), (const char *)name);
    fflush(stdout);
    bs_print_trace();
    bs_panic(buf, file, line);
}

void bs_panic_same_len(size_t a, size_t b, const char *file, int line) {
    char msg[128];
    snprintf(msg, sizeof msg, "the sequences of the loop have different lengths (%zu and %zu)", a, b);
    bs_panic(msg, file, line);
}

// ---------------------------------------------------------------- 哈希（basalt_rt.h）

// 按内容：rapidhash（third_party/rapidhash）；定长的值的哈希生成在 IR 里，和这里共用 bs_hash_seed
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

// 错误返回追踪：最近记下的几处，一行一处
static void bs_print_trace(void) {
    uint32_t n = bs_trace_len < BS_TRACE_MAX ? bs_trace_len : BS_TRACE_MAX;
    if (bs_trace_len > BS_TRACE_MAX) fprintf(stderr, "  … (%u earlier)\n", (unsigned)(bs_trace_len - BS_TRACE_MAX));
    for (uint32_t i = bs_trace_len - n; i < bs_trace_len; i++) {
        const BsTraceEntry *t = &bs_trace[i % BS_TRACE_MAX];
        fprintf(stderr, "  %s:%d  %s\n", t->file, t->line, t->func);
    }
    fflush(stderr);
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

static uint64_t bs_now_ns(void);

// 测试程序的参数里有 --format=json（basalt test --format=json 转过来）：每个测试前后各打一行 JSON 事件，编辑器的测试视图读
// （照 Rust 的 libtest --format json）：
//   {"type":"test","event":"started","name":…,"file":…,"line":…}
//   {"type":"test","event":"ok","name":…,"ms":…} / {"type":"test","event":"failed","name":…,"file":…,"line":…,"ms":…}
//   {"type":"suite","event":"finished","passed":…,"failed":…}
// 测试自己的输出、#expect 和 panic 的说明照旧是文字，夹在 started 和 ok / failed 之间（算这个测试的；标准错误要和标准输出进同一个管道才不乱）
static bool bs_test_json;

// JSON 的字符串：引号、反斜杠、控制字符转义，别的字节原样（名字和路径是 UTF-8）
static void bs_json_str(const char *s) {
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (*p == '"' || *p == '\\') printf("\\%c", *p);
        else if (*p == '\n') fputs("\\n", stdout);
        else if (*p == '\r') fputs("\\r", stdout);
        else if (*p == '\t') fputs("\\t", stdout);
        else if (*p < 0x20) printf("\\u%04x", *p);
        else putchar(*p);
    }
    putchar('"');
}

// 一个测试事件；t 不空时带位置，ms 不小于 0 时带用时
static void bs_test_event(const char *event, const char *name, const BsTest *t, double ms) {
    fflush(stderr); // 前面的说明先出去
    printf("{\"type\":\"test\",\"event\":\"%s\",\"name\":", event);
    bs_json_str(name);
    if (t) {
        fputs(",\"file\":", stdout);
        bs_json_str(t->file);
        printf(",\"line\":%d", t->line);
    }
    if (ms >= 0) printf(",\"ms\":%.3f", ms);
    puts("}");
    fflush(stdout);
}

// 跑一个测试（表测试的一组、模糊测试块的一个输入）：panic 时跳回来，返回过没过
static bool bs_test_run(const BsTest *t, const char *name, size_t which, const uint8_t *data, size_t size, const char *const *error_names) {
    if (bs_test_json) bs_test_event("started", name, t, -1);
    uint64_t start = bs_now_ns();
    bs_trace_reset();
    bs_err e = 0;
    bool panicked = false;
    bs_test_active = true;
    bs_current_test = name; // 真崩溃不接：崩溃处理打出是哪个测试，然后结束
    if (bs_jmp_save(bs_test_jmp) == 0) {
        e = t->fuzz ? t->fuzz(data, size) : t->each ? t->each(which) : t->fn();
    } else {
        panicked = true;
        if (bs_co_after_panic) bs_co_after_panic();
    }
    bs_test_active = false;
    bs_current_test = nullptr;
    bool leaked = bs_debug_report_leaks(&bs_test_alloc_state, panicked); // 测试分配器里没放的：这个测试算失败
    double ms = (double)(bs_now_ns() - start) / 1e6;
    bool report = !panicked && e && error_names && strcmp(error_names[e], "expect_failed") != 0; // #expect 已经打过了
    if (!panicked && !e && !leaked) {
        if (bs_test_json) bs_test_event("ok", name, nullptr, ms);
        else printf("ok   %s\n", name);
        return true;
    }
    if (bs_test_json) { // 返回的错误先打（算这个测试的输出），再报失败
        if (report) bs_report_error(e, error_names);
        bs_test_event("failed", name, t, ms);
        return false;
    }
    printf("FAIL %s  (%s:%d)\n", name, t->file, t->line);
    fflush(stdout);
    if (report) bs_report_error(e, error_names);
    return false;
}

// 模糊测试块的语料：文件夹里的文件（不进子文件夹、不要 . 开头的），按名字排好；路径是 UTF-8（Windows 转成宽字符调系统）
typedef struct BsFiles {
    char **paths;
    size_t count, cap;
} BsFiles;

static void bs_files_add(BsFiles *f, const char *dir, const char *name) {
    if (f->count == f->cap) {
        f->cap = f->cap ? f->cap * 2 : 16;
        f->paths = realloc(f->paths, f->cap * sizeof *f->paths);
    }
    size_t len = strlen(dir) + strlen(name) + 2;
    char *p = malloc(len);
    snprintf(p, len, "%s/%s", dir, name);
    f->paths[f->count++] = p;
}

static int bs_path_cmp(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static BsFiles bs_dir_files(const char *dir) {
    BsFiles f = {0};
#ifdef _WIN32
    wchar_t pattern[1024];
    int n = MultiByteToWideChar(CP_UTF8, 0, dir, -1, pattern, 1020);
    if (n <= 0) return f;
    wcscat(pattern, L"\\*");
    WIN32_FIND_DATAW d;
    HANDLE h = FindFirstFileW(pattern, &d);
    if (h == INVALID_HANDLE_VALUE) return f;
    do {
        if ((d.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || d.cFileName[0] == L'.') continue;
        char name[1024];
        if (WideCharToMultiByte(CP_UTF8, 0, d.cFileName, -1, name, sizeof name, nullptr, nullptr) > 0) bs_files_add(&f, dir, name);
    } while (FindNextFileW(h, &d));
    FindClose(h);
#else
    DIR *d = opendir(dir);
    if (!d) return f;
    for (struct dirent *e; (e = readdir(d));) {
        if (e->d_name[0] == '.') continue;
        char path[4096];
        struct stat st;
        snprintf(path, sizeof path, "%s/%s", dir, e->d_name);
        if (stat(path, &st) == 0 && S_ISREG(st.st_mode)) bs_files_add(&f, dir, e->d_name);
    }
    closedir(d);
#endif
    if (f.count) qsort(f.paths, f.count, sizeof *f.paths, bs_path_cmp);
    return f;
}

// 整个文件读进来（malloc 的，至少 1 字节）；读不了是空指针
static uint8_t *bs_read_file(const char *path, size_t *size) {
#ifdef _WIN32
    wchar_t w[1024];
    if (MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 1024) <= 0) return nullptr;
    FILE *fp = _wfopen(w, L"rb");
#else
    FILE *fp = fopen(path, "rb");
#endif
    if (!fp) return nullptr;
    fseek(fp, 0, SEEK_END);
    long n = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    uint8_t *buf = n >= 0 ? malloc((size_t)n + 1) : nullptr;
    if (buf && fread(buf, 1, (size_t)n, fp) != (size_t)n) {
        free(buf);
        buf = nullptr;
    }
    if (buf) buf[n] = 0; // 当文字读的（热重载的请求）也能直接用
    fclose(fp);
    *size = buf ? (size_t)n : 0;
    return buf;
}

// 模糊测试块在 basalt test 里：语料里的每个文件跑一遍；还没有语料时拿空的输入跑一遍
static void bs_test_fuzz(const BsTest *t, int argc, char **argv, const char *const *error_names, uint32_t *passed, uint32_t *failed) {
    BsFiles files = bs_dir_files(t->corpus);
    if (!files.count && bs_test_selected(t->name, argc, argv)) {
        if (bs_test_run(t, t->name, 0, (const uint8_t *)"", 0, error_names)) (*passed)++;
        else (*failed)++;
    }
    for (size_t i = 0; i < files.count; i++) {
        const char *base = strrchr(files.paths[i], '/') + 1;
        char name[512];
        snprintf(name, sizeof name, "%s[%s]", t->name, base);
        if (bs_test_selected(name, argc, argv)) {
            size_t size = 0;
            uint8_t *data = bs_read_file(files.paths[i], &size);
            if (!data) {
                printf("FAIL %s  (can't read %s)\n", name, files.paths[i]);
                (*failed)++;
            } else if (bs_test_run(t, name, 0, data, size, error_names)) {
                (*passed)++;
            } else {
                (*failed)++;
            }
            free(data);
        }
        free(files.paths[i]);
    }
    free(files.paths);
}

int bs_test_main(const BsTest *tests, uint32_t count, int argc, char **argv, const char *const *error_names) {
    bs_hash_seed = BS_FIXED_HASH_SEED; // 测试里哈希表的顺序每次一样
    bool slow = false; // --slow：@slow 的也跑
    for (int i = 1; i < argc; i++) { // 选项以 -- 开头，bs_test_selected 不当名字片段
        if (strcmp(argv[i], "--format=json") == 0) bs_test_json = true;
        if (strcmp(argv[i], "--slow") == 0) slow = true;
    }
    uint32_t passed = 0, failed = 0, skipped = 0;
    for (uint32_t i = 0; i < count; i++) {
        const BsTest *t = &tests[i];
        if (t->slow && !slow) {
            if (bs_test_selected(t->name, argc, argv)) skipped++;
            continue;
        }
        if (t->fuzz) {
            bs_test_fuzz(t, argc, argv, error_names, &passed, &failed);
            continue;
        }
        uint32_t runs = t->each ? t->cases : 1;
        for (uint32_t k = 0; k < runs; k++) {
            char name[512];
            if (t->each) snprintf(name, sizeof name, "%s[%u]", t->name, (unsigned)k);
            else snprintf(name, sizeof name, "%s", t->name);
            if (!bs_test_selected(name, argc, argv)) continue;
            if (bs_test_run(t, name, k, nullptr, 0, error_names)) passed++;
            else failed++;
        }
    }
    if (bs_test_json) printf("{\"type\":\"suite\",\"event\":\"finished\",\"passed\":%u,\"failed\":%u,\"skipped\":%u}\n", (unsigned)passed, (unsigned)failed, (unsigned)skipped);
    else if (skipped) printf("%u passed, %u failed, %u slow skipped (basalt test --slow runs them)\n", (unsigned)passed, (unsigned)failed, (unsigned)skipped);
    else printf("%u passed, %u failed\n", (unsigned)passed, (unsigned)failed);
    fflush(stdout);
    return failed ? 1 : 0;
}

// ---------------------------------------------------------------- basalt fuzz（syntax.md 第 18 节）

int bs_fuzz_init(int *argc, char **argv[]) {
    bs_rt_init(*argc, *argv);
    bs_hash_seed = BS_FIXED_HASH_SEED; // 同一个输入每次走一样的路（哈希表的顺序不随机）
    return 0;
}

int bs_fuzz_one(bs_err (*fn)(const uint8_t *, size_t), const uint8_t *data, size_t size, const char *const *error_names) {
    bs_trace_reset();
    bs_err e = fn(data, size);
    bool leaked = bs_debug_report_leaks(&bs_test_alloc_state, false);
    if (e && error_names && strcmp(error_names[e], "expect_failed") != 0) bs_report_error(e, error_names); // #expect 已经打过了
    if (e || leaked) {
        fflush(stdout);
        fflush(stderr);
        abort();
    }
    return 0;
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

// p[from..from+width) 加引号写进 out：控制字符写成 \r \n \t \xNN（HTTP 这类带 CRLF 的看得清），前后截掉的写 …
static void bs_quote_window(char *out, size_t cap, const uint8_t *p, size_t n, size_t from, size_t width) {
    size_t o = 0;
    size_t to = from + width < n ? from + width : n;
#define BS_PUT(...) (o += (size_t)snprintf(out + o, o < cap ? cap - o : 0, __VA_ARGS__))
    BS_PUT("%s\"", from > 0 ? "…" : "");
    for (size_t i = from; i < to && o + 8 < cap; i++) {
        uint8_t c = p[i];
        if (c == '\r') BS_PUT("\\r");
        else if (c == '\n') BS_PUT("\\n");
        else if (c == '\t') BS_PUT("\\t");
        else if (c == '"' || c == '\\') BS_PUT("\\%c", c);
        else if (c < 0x20 || c == 0x7f) BS_PUT("\\x%02x", c);
        else BS_PUT("%c", c);
    }
    BS_PUT("\"%s", to < n ? "…" : "");
#undef BS_PUT
}

bs_err bs_expect_str(bool ok, bs_err code, const char *text, const uint8_t *lp, size_t ll, const char *op, const uint8_t *rp, size_t rl, const char *file, int line) {
    if (ok) return 0;
    // 从第一个不一样的字节前面一点开始显示（长的字符串只看开头常常看不出差在哪）
    size_t diff = 0;
    while (diff < ll && diff < rl && lp[diff] == rp[diff]) diff++;
    size_t from = diff > 40 ? diff - 40 : 0;
    char a[1200], b[1200];
    bs_quote_window(a, sizeof a, lp, ll, from, 120);
    bs_quote_window(b, sizeof b, rp, rl, from, 120);
    bs_err e = bs_expect_failed(code, file, line, text, a, op, b);
    if (ll > 120 || rl > 120 || from > 0) printf("  (lengths %zu and %zu, first difference at byte %zu)\n", ll, rl, diff);
    fflush(stdout);
    return e;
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

void bs_flush_stdout(void) { fflush(stdout); }

void bs_write_stderr(const uint8_t *ptr, size_t len) {
    fflush(stdout); // 和标准输出交替着写时保持先后（标准输出带缓冲）
    fwrite(ptr, 1, len, stderr);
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

// std.io.process（Linux）：posix_spawnp 要的环境变量表（子进程跟着父进程的）
#ifndef _WIN32
extern char **environ;
char **bs_environ(void) { return environ; }
#else
void *bs_environ(void) { return nullptr; }
#endif

// std.fmt 的 parse_f64 / parse_f32 的慢路：有效数字超过 19 位、截断以后 Eisel-Lemire 拿不准时（极少）来这，
// 写法 std 里查过了（[+-]数字[.数字][e[+-]数字]）；strtod / strtof 是精确的（最近的那个，一样近取偶数），bits 是 32 时直接舍入到 float
double bs_parse_float_slow(const uint8_t *s, size_t len, uint32_t bits) {
    char small[512];
    char *buf = len < sizeof small ? small : (char *)malloc(len + 1);
    if (!buf) bs_panic("out of memory parsing a float", "?", 0);
    memcpy(buf, s, len);
    buf[len] = 0;
    double v = bits == 32 ? (double)strtof(buf, nullptr) : strtod(buf, nullptr);
    if (buf != small) free(buf);
    return v;
}

// std.fmt 的 {v:.N}：定点小数，按精确的二进制值舍入（glibc 和 UCRT 的 printf 都是精确的）；v 是有限的、不是负的（符号、nan、inf 在 std.fmt 里处理）。
// 没写精度的最短写法在 std/fmt/ryu.bsl。不看区域设置：运行时不调 setlocale，C 的区域设置一直是 "C"
size_t bs_format_fixed(uint8_t *buf, size_t cap, double v, int32_t precision) {
    int n = snprintf((char *)buf, cap, "%.*f", (int)precision, v);
    return n < 0 ? 0 : (size_t)n < cap ? (size_t)n : cap - 1;
}

// ---------------------------------------------------------------- 热重载（basalt run --hot，syntax.md 第 20 节；BS_HOT 时才编进来）
// 程序里一个线程等编译器送来的补丁（自己定的：不从外面注入——Windows 的远程线程、Linux 的 ptrace 都不要，两个平台一样）。
// 环境变量 BASALT_HOT 是放补丁的文件夹；编译器链好 patch-N.dll / .so 以后写 patch-N.txt（先写临时文件再改名，看得见就是写完了）：
//   dll <补丁的路径>
//   fn <名字>        换成补丁里的这个函数：exe 里的入口、以前各补丁里它的入口都改成跳到新的
//   revert <名字>    改回 exe 里原来的那版（以前补过、这次又和原来一样了）
//   reload <名字>    装完调它（on_reload；在这个线程上调，和别的线程一样要自己同步）
// 做完写 patch-N.done：ok，或者 error: 原因（编译器打出来）。
// 改入口同 Windows 的热补丁：开发档的函数入口前留 16 字节、入口留 2 字节的空指令（patchable-function-prefix / entry，emit_ir）；
// 前面 16 字节写 jmp [rip+2] 和 8 字节的目标地址（地址 8 字节对齐，再换目标是一次原子写），入口的 2 字节原子地换成跳到前面的短跳转。
// 别的线程照跑：正在跑旧函数的跑完旧的，下次调进来就是新的；改回原来的把入口的 2 字节换回空指令。旧补丁不卸载（存着的函数指针照样能用）。
#if BS_HOT
#ifndef _WIN32
#include <dlfcn.h>
#include <pthread.h>
#endif

typedef struct BsHotEntry {
    char *name;
    uint8_t *addr;
    bool base; // exe 里原来的那版
} BsHotEntry;

static char bs_hot_dir[1024];
static BsHotEntry *bs_hot_entries;
static size_t bs_hot_count, bs_hot_cap;

static void bs_hot_add(const char *name, uint8_t *addr, bool base) {
    if (bs_hot_count == bs_hot_cap) {
        bs_hot_cap = bs_hot_cap ? bs_hot_cap * 2 : 64;
        bs_hot_entries = realloc(bs_hot_entries, bs_hot_cap * sizeof *bs_hot_entries);
    }
    bs_hot_entries[bs_hot_count++] = (BsHotEntry){ strdup(name), addr, base };
}

// [p, p + n) 能写（on）/ 改回只读可执行
static bool bs_hot_protect(uint8_t *p, size_t n, bool on) {
#ifdef _WIN32
    DWORD old;
    return VirtualProtect(p, n, on ? PAGE_EXECUTE_READWRITE : PAGE_EXECUTE_READ, &old) != 0;
#else
    uintptr_t page = (uintptr_t)sysconf(_SC_PAGESIZE), lo = (uintptr_t)p & ~(page - 1), hi = ((uintptr_t)p + n + page - 1) & ~(page - 1);
    return mprotect((void *)lo, hi - lo, on ? PROT_READ | PROT_WRITE | PROT_EXEC : PROT_READ | PROT_EXEC) == 0;
#endif
}

static void bs_hot_flush(uint8_t *p, size_t n) {
#ifdef _WIN32
    FlushInstructionCache(GetCurrentProcess(), p, n);
#else
    __builtin___clear_cache((char *)p, (char *)p + n);
#endif
}

#define BS_HOT_NOP 0x9066u   // 66 90：两字节的空指令（小端读成 0x9066）
#define BS_HOT_JMP 0xEEEBu   // EB EE：跳到前面 16 字节

// 入口改成跳到 to；入口不是留的空指令（也不是以前改过的跳转）时不动、返回 false
static bool bs_hot_jump(uint8_t *entry, const void *to) {
    uint8_t *pre = entry - 16;
    if (!bs_hot_protect(pre, 18, true)) return false;
    uint16_t cur = __atomic_load_n((uint16_t *)entry, __ATOMIC_ACQUIRE);
    bool ok = cur == BS_HOT_NOP || cur == BS_HOT_JMP;
    if (ok) {
        if (cur == BS_HOT_NOP) {
            static const uint8_t jmp[8] = { 0xFF, 0x25, 0x02, 0x00, 0x00, 0x00, 0xCC, 0xCC }; // jmp [rip+2]：读 pre + 8 的地址
            memcpy(pre, jmp, sizeof jmp);
        }
        __atomic_store_n((uint64_t *)(pre + 8), (uint64_t)(uintptr_t)to, __ATOMIC_SEQ_CST);
        if (cur == BS_HOT_NOP) __atomic_store_n((uint16_t *)entry, (uint16_t)BS_HOT_JMP, __ATOMIC_SEQ_CST);
    }
    bs_hot_protect(pre, 18, false);
    bs_hot_flush(pre, 18);
    return ok;
}

// 入口换回空指令（跑回原来的代码）
static void bs_hot_unjump(uint8_t *entry) {
    if (!bs_hot_protect(entry, 2, true)) return;
    if (__atomic_load_n((uint16_t *)entry, __ATOMIC_ACQUIRE) == BS_HOT_JMP) __atomic_store_n((uint16_t *)entry, (uint16_t)BS_HOT_NOP, __ATOMIC_SEQ_CST);
    bs_hot_protect(entry, 2, false);
    bs_hot_flush(entry, 2);
}

// 按名字找函数：lib 为空是程序本身（exe 链接时导出了全部符号）
static uint8_t *bs_hot_sym(void *lib, const char *name) {
#ifdef _WIN32
    return (uint8_t *)(uintptr_t)GetProcAddress(lib ? (HMODULE)lib : GetModuleHandleW(nullptr), name);
#else
    return (uint8_t *)dlsym(lib ? lib : RTLD_DEFAULT, name);
#endif
}

static void *bs_hot_load(const char *path, char *err, size_t cap) {
#ifdef _WIN32
    wchar_t w[1024];
    HMODULE h = MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 1024) > 0 ? LoadLibraryW(w) : nullptr;
    if (!h) snprintf(err, cap, "can't load %s (error %lu)", path, (unsigned long)GetLastError());
    return h;
#else
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) snprintf(err, cap, "can't load %s: %s", path, dlerror());
    return h;
#endif
}

static void bs_hot_write(const char *path, const char *text) {
    char tmp[1200];
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
#ifdef _WIN32
    wchar_t wt[1200], wp[1200];
    MultiByteToWideChar(CP_UTF8, 0, tmp, -1, wt, 1200);
    MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, 1200);
    FILE *f = _wfopen(wt, L"wb");
#else
    FILE *f = fopen(tmp, "wb");
#endif
    if (!f) return;
    fputs(text, f);
    fclose(f);
#ifdef _WIN32
    MoveFileExW(wt, wp, MOVEFILE_REPLACE_EXISTING);
#else
    rename(tmp, path);
#endif
}

// 这个名字在 exe 里原来的那版（第一次碰到时记下；新加的函数 exe 里没有，是空）
static uint8_t *bs_hot_base(const char *name) {
    for (size_t i = 0; i < bs_hot_count; i++)
        if (bs_hot_entries[i].base && strcmp(bs_hot_entries[i].name, name) == 0) return bs_hot_entries[i].addr;
    uint8_t *b = bs_hot_sym(nullptr, name);
    if (b) bs_hot_add(name, b, true);
    return b;
}

// 入口留了补丁位（空指令，或者以前改过的跳转）
static bool bs_hot_patchable(const uint8_t *entry) {
    uint16_t cur = __atomic_load_n((const uint16_t *)entry, __ATOMIC_ACQUIRE);
    return cur == BS_HOT_NOP || cur == BS_HOT_JMP;
}

// 照一个请求打补丁，回复写进 done。先装补丁、找好每个新入口、查每个要改的旧入口都留了补丁位：有一处不行就整个不动、回错误；
// 都行就先回 ok 再改入口、调 on_reload（程序可能一跑到新代码就结束了，回复要在那之前写好）
static void bs_hot_apply(char *req, const char *done) {
    size_t lines = 1;
    for (const char *c = req; *c; c++) lines += *c == '\n';
    char **fns = calloc(lines, sizeof *fns), **reverts = calloc(lines, sizeof *reverts);
    uint8_t **fresh = calloc(lines, sizeof *fresh);
    size_t nf = 0, nr = 0;
    void *lib = nullptr;
    void (*reload)(void) = nullptr;
    char err[1200] = "";
    for (char *line = strtok(req, "\n"); line && !err[0]; line = strtok(nullptr, "\n")) {
        size_t len = strlen(line);
        if (len && line[len - 1] == '\r') line[--len] = 0;
        if (strncmp(line, "dll ", 4) == 0) {
            lib = bs_hot_load(line + 4, err, sizeof err);
        } else if (strncmp(line, "fn ", 3) == 0) {
            const char *name = line + 3;
            uint8_t *f = lib ? bs_hot_sym(lib, name) : nullptr;
            if (!f) {
                snprintf(err, sizeof err, "the patch has no function '%s'", name);
                break;
            }
            bs_hot_base(name);
            for (size_t i = 0; i < bs_hot_count; i++)
                if (strcmp(bs_hot_entries[i].name, name) == 0 && !bs_hot_patchable(bs_hot_entries[i].addr))
                    snprintf(err, sizeof err, "'%s' has no room for a patch at its entry (built without --hot?)", name);
            fns[nf] = line + 3, fresh[nf++] = f;
        } else if (strncmp(line, "revert ", 7) == 0) {
            reverts[nr++] = line + 7;
        } else if (strncmp(line, "reload ", 7) == 0) {
            uint8_t *f = lib ? bs_hot_sym(lib, line + 7) : nullptr;
            if (!f) f = bs_hot_sym(nullptr, line + 7);
            reload = (void (*)(void))(uintptr_t)f;
        }
    }
    char reply[1300];
    snprintf(reply, sizeof reply, err[0] ? "error: %s\n" : "ok\n", err);
    bs_hot_write(done, reply);
    if (!err[0]) {
        for (size_t k = 0; k < nf; k++) {
            size_t count = bs_hot_count; // 这次加的新入口不用改
            for (size_t i = 0; i < count; i++)
                if (strcmp(bs_hot_entries[i].name, fns[k]) == 0) bs_hot_jump(bs_hot_entries[i].addr, fresh[k]);
            bs_hot_add(fns[k], fresh[k], false);
        }
        for (size_t k = 0; k < nr; k++) {
            uint8_t *base = bs_hot_base(reverts[k]);
            if (!base) continue;
            for (size_t i = 0; i < bs_hot_count; i++)
                if (!bs_hot_entries[i].base && strcmp(bs_hot_entries[i].name, reverts[k]) == 0) bs_hot_jump(bs_hot_entries[i].addr, base);
            bs_hot_unjump(base);
        }
        if (reload) reload();
    }
    free(fns);
    free(reverts);
    free(fresh);
}

#ifdef _WIN32
static DWORD WINAPI bs_hot_thread(void *arg) {
#else
static void *bs_hot_thread(void *arg) {
#endif
    (void)arg;
    for (unsigned n = 1;; n++) {
        char path[1100], done[1100];
        snprintf(path, sizeof path, "%s/patch-%u.txt", bs_hot_dir, n);
        snprintf(done, sizeof done, "%s/patch-%u.done", bs_hot_dir, n);
        size_t size;
        char *req;
        while (!(req = (char *)bs_read_file(path, &size))) {
#ifdef _WIN32
            Sleep(50);
#else
            usleep(50 * 1000);
#endif
        }
        bs_hot_apply(req, done);
        free(req);
    }
#ifdef _WIN32
    return 0;
#else
    return nullptr;
#endif
}

static void bs_hot_start(void) {
#ifdef _WIN32
    const wchar_t *w = _wgetenv(L"BASALT_HOT");
    if (!w || WideCharToMultiByte(CP_UTF8, 0, w, -1, bs_hot_dir, sizeof bs_hot_dir, nullptr, nullptr) <= 0) return;
    HANDLE t = CreateThread(nullptr, 0, bs_hot_thread, nullptr, 0, nullptr);
    if (t) CloseHandle(t);
#else
    const char *d = getenv("BASALT_HOT");
    if (!d) return;
    snprintf(bs_hot_dir, sizeof bs_hot_dir, "%s", d);
    pthread_t t;
    if (pthread_create(&t, nullptr, bs_hot_thread, nullptr) == 0) pthread_detach(t);
#endif
}
#endif
