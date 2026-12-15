// basalt 的运行时（接口在 basalt_rt.h）：panic、初始化、错误追踪、测试 / 基准 / 模糊测试的 main、分配、有栈协程的切栈、标准输入输出。
// 进程内的 clang 编好（按内容缓存）、和程序一起链。
// panic 时打出调用栈：Windows 用 DbgHelp 读 PDB、Linux 用 libbacktrace 读 DWARF。
#ifndef _WIN32
#define _GNU_SOURCE // 崩溃处理要 ucontext 的 REG_RSP（要在所有系统头文件之前）
#define _FILE_OFFSET_BITS 64 // 32 位的 glibc 上也是 64 位的 off_t、time_t（bs_stat_path 这些；64 位的系统、musl 上本来就是）
#define _TIME_BITS 64
#ifdef __APPLE__
#define _XOPEN_SOURCE 700 // macOS 只在定义了它时给 ucontext 的声明
#define _DARWIN_C_SOURCE  // 其余的 BSD / Darwin 接口照常有
#endif
#else
#define _CRT_RAND_S // rand_s：哈希的随机种子（要在 stdlib.h 之前）
#endif
#include "basalt_rt.h"
#include "third_party/rapidhash/rapidhash.h"

#include <errno.h>
#include <math.h>
#include <stdarg.h>
#include <stdatomic.h>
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

// ---------------------------------------------------------------- 输出（测试并行跑时按线程攒起来）
// 运行时往标准输出 / 标准错误写的都经下面这几个：这个线程在攒（bs_capture_begin，测试运行器给每个测试开）时写进它的缓冲，
// 跑完由运行器按测试的先后打出去（几个测试同时跑也不交错，标准输出和标准错误按写的先后在一起）；没在攒时照旧写 C 的 stdio。
// std 的 io.print 经 bs_write_stdout，一样攒；C 库自己直接写 stdout 的不经这里（不攒）
typedef struct BsOutBuf {
    char *buf;
    size_t len, cap;
} BsOutBuf;
static _Thread_local BsOutBuf *bs_out_buf;

static void bs_out_append(const void *p, size_t n) {
    BsOutBuf *b = bs_out_buf;
    if (b->len + n > b->cap) {
        size_t cap = b->cap ? b->cap * 2 : 4096;
        while (cap < b->len + n) cap *= 2;
        char *grown = realloc(b->buf, cap);
        if (!grown) return; // 攒不下就丢掉这段（是测试的输出，不影响结果）
        b->buf = grown, b->cap = cap;
    }
    memcpy(b->buf + b->len, p, n);
    b->len += n;
}

// 整个进程的输出口（std 的 io.redirect_output；常驻的编译器把一次请求的输出转给命令行那头）：装上以后，没在按线程攒的线程
// 写标准输出 / 标准错误都交给它（fd 是 1 / 2，不带缓冲），几个线程同时写时由它自己加锁；C 库自己直接写 stdout 的不经这里
typedef void (*BsOutSink)(void *ctx, int32_t fd, const uint8_t *p, size_t n);
static _Atomic(BsOutSink) bs_out_sink;
static void *_Atomic bs_out_sink_ctx;

void bs_set_output_sink(BsOutSink sink, void *ctx) {
    fflush(stdout); // 装上 / 拿掉以前的先写出去
    atomic_store(&bs_out_sink_ctx, ctx);
    atomic_store(&bs_out_sink, sink);
}

static void bs_fwrite(const void *p, size_t n, FILE *f) {
    BsOutSink sink;
    if (bs_out_buf) bs_out_append(p, n);
    else if ((sink = atomic_load(&bs_out_sink))) sink(atomic_load(&bs_out_sink_ctx), f == stderr ? 2 : 1, p, n);
    else fwrite(p, 1, n, f);
}

static int bs_vfprintf(FILE *f, const char *fmt, va_list ap) {
    if (!bs_out_buf && !atomic_load(&bs_out_sink)) return vfprintf(f, fmt, ap);
    char small[512];
    va_list again;
    va_copy(again, ap);
    int n = vsnprintf(small, sizeof small, fmt, ap);
    if (n >= 0 && (size_t)n < sizeof small) {
        bs_fwrite(small, (size_t)n, f);
    } else if (n >= 0) {
        char *big = malloc((size_t)n + 1);
        if (big) {
            vsnprintf(big, (size_t)n + 1, fmt, again);
            bs_fwrite(big, (size_t)n, f);
            free(big);
        }
    }
    va_end(again);
    return n;
}

[[gnu::format(printf, 2, 3)]] static int bs_fprintf(FILE *f, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int n = bs_vfprintf(f, fmt, ap);
    va_end(ap);
    return n;
}

[[gnu::format(printf, 1, 2)]] static int bs_printf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int n = bs_vfprintf(stdout, fmt, ap);
    va_end(ap);
    return n;
}

static void bs_fputs(const char *s, FILE *f) { bs_fwrite(s, strlen(s), f); }
static void bs_puts(const char *s) {
    bs_fputs(s, stdout);
    bs_fwrite("\n", 1, stdout);
}
static void bs_putchar(char c) { bs_fwrite(&c, 1, stdout); }
// 不内联：panic 的第一句就是它，调试器在 bs_panic 上停时第 0 帧要是 bs_panic（不是内联进来的这个；调试信息测试查这个）
[[gnu::noinline]] static void bs_fflush(FILE *f) {
    if (!bs_out_buf && !atomic_load(&bs_out_sink)) fflush(f);
}

// 攒着的直接写出去、不再攒（攒着的线程要结束进程了：崩溃、测试外的 panic）
static void bs_out_dump(void) {
    BsOutBuf *b = bs_out_buf;
    if (!b) return;
    bs_out_buf = nullptr;
    fflush(stdout);
    if (b->len) fwrite(b->buf, 1, b->len, stdout);
    fflush(stdout);
}

void bs_capture_begin(void) {
    bs_out_buf = calloc(1, sizeof(BsOutBuf)); // 要不到内存就不攒（照旧直接写）
}

uint8_t *bs_capture_end(size_t *len) {
    BsOutBuf *b = bs_out_buf;
    bs_out_buf = nullptr;
    *len = b ? b->len : 0;
    if (!b) return nullptr;
    uint8_t *p = (uint8_t *)b->buf;
    free(b);
    return p;
}

void bs_capture_free(uint8_t *p) { free(p); }

// 每个线程一块处理栈溢出用的备用栈（Linux 的 sigaltstack 按线程算；Windows 的崩溃过滤器是整个进程的，在别的线程上报，不用）。
// 开了消毒器时崩溃处理让给它，也不用
#if !defined(_WIN32) && (!defined(__has_feature) || !(__has_feature(address_sanitizer) || __has_feature(thread_sanitizer)))
#include <signal.h>
#define BS_ALT_STACK (1 << 18) // 256 KB：处理里要抓栈、按 DWARF 符号化（libbacktrace），64 KB 在 loongarch64 上不够（2026-12-14）；按线程 malloc，没碰到的页不占内存
static _Thread_local void *bs_alt_stack;
#endif

void bs_thread_init(void) {
#ifdef _WIN32
    // 栈溢出时崩溃处理在出事的线程上起头（bs_crash_filter 要调几个系统函数、起报告的线程）：给它留出 64 KB，
    // 不然剩的栈不够时处理本身又出一次访问违例，报不出“stack overflow”（GitHub 的 Windows 机器上偶发过）
    ULONG guarantee = 64 * 1024;
    SetThreadStackGuarantee(&guarantee);
#endif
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

#ifdef _WIN32
static uint64_t bs_mix64(uint64_t x) { // splitmix64 的终结函数
    x += 0x9e3779b97f4a7c15ull;
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ull;
    x = (x ^ (x >> 27)) * 0x94d049bb133111ebull;
    return x ^ (x >> 31);
}
#endif

// 哈希的种子：从操作系统要随机数（拿不到就用时间和地址凑）；Windows 上不碰会加载 DLL 的 rand_s（下面）
static uint64_t random_seed(void) {
    uint64_t s = 0;
#ifdef _WIN32
    // 不用 rand_s：ucrt 第一次调它要动态加载 advapi32 和加密库，每个 DLL 都要过一遍杀毒软件的文件过滤，空程序的启动多 3～7 ms（2026-12-15 量的，占 main 之前多出时间的三分之一以上）。
    // 种子只用来防哈希碰撞攻击、让遍历顺序每次不同，不是密码学用途：把性能计数器、精确的系统时间、进程号 / 线程号、
    // ASLR 之后的栈地址和映像基址各过一遍 splitmix64 混在一起，攻击者要同时猜中进程起来时的微秒计数和这些地址
    LARGE_INTEGER q;
    FILETIME ft;
    QueryPerformanceCounter(&q);
    GetSystemTimePreciseAsFileTime(&ft);
    s = bs_mix64((uint64_t)q.QuadPart);
    s ^= bs_mix64((uint64_t)ft.dwHighDateTime << 32 | ft.dwLowDateTime);
    s ^= bs_mix64((uint64_t)GetCurrentProcessId() << 32 | GetCurrentThreadId());
    s ^= bs_mix64((uint64_t)(uintptr_t)&s);
    s ^= bs_mix64((uint64_t)(uintptr_t)GetModuleHandleW(nullptr));
#elif defined(__APPLE__)
    if (getentropy(&s, sizeof s) != 0) s = 0;
#elif defined(__ANDROID__)
    arc4random_buf(&s, sizeof s); // Bionic 一直都有（getrandom / getentropy 要 API 28）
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

// 符号化整个进程一把锁：DbgHelp 的函数都只能一个线程用（微软的文档：调用方要自己同步），libbacktrace 的状态、
// 当前目录也是第一次用时才建。测试并行跑时一个测试 panic 打调用栈、别的测试报泄漏会同时进来
#ifdef _WIN32
static SRWLOCK bs_sym_lock = SRWLOCK_INIT;
static void bs_sym_acquire(void) { AcquireSRWLockExclusive(&bs_sym_lock); }
static void bs_sym_release(void) { ReleaseSRWLockExclusive(&bs_sym_lock); }
#else
#include <pthread.h>
static pthread_mutex_t bs_sym_lock = PTHREAD_MUTEX_INITIALIZER;
static void bs_sym_acquire(void) { pthread_mutex_lock(&bs_sym_lock); }
static void bs_sym_release(void) { pthread_mutex_unlock(&bs_sym_lock); }
#endif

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
// 一个返回地址 → 函数、文件、行（文件在当前目录下的写成相对的）；拿着符号化的锁
#ifdef BS_SYM_BSL
// basalt 写的符号化（std.diag.sym.rt；编译器在 PE + PDB、ELF + DWARF 的目标上读进来并带 -DBS_SYM_BSL=1）：idx 是内联展开的第几层（0 最里面），
// 返回有几层、0 是没查到
extern uint32_t bs_sym_lookup(uintptr_t pc, uint32_t idx, char *func, size_t func_cap, char *file, size_t file_cap, int32_t *line);

static uint32_t bs_sym_bsl(void *pc, uint32_t idx, BsFrameInfo *out) {
    int32_t line = 0;
    uint32_t n = bs_sym_lookup((uintptr_t)pc, idx, out->func, sizeof out->func, out->file, sizeof out->file, &line);
    if (!n) return 0;
    out->line = line;
    for (char *c = out->file; *c; c++) // 斜杠统一成 /：两个平台打出来一样
        if (*c == '\\') *c = '/';
    return n;
}
#endif

static void bs_trim_cwd(BsFrameInfo *out);

static void bs_symbolize_locked(void *pc, BsFrameInfo *out) {
#ifdef BS_SYM_BSL
    *out = (BsFrameInfo){ .func = "?" };
    if (!bs_sym_bsl(pc, 0, out)) bs_symbolize_raw(pc, out); // 查不到（没有调试信息、格式不认）：退回自带的 DbgHelp / libbacktrace
#else
    bs_symbolize_raw(pc, out);
#endif
    bs_trim_cwd(out);
}

static void bs_trim_cwd(BsFrameInfo *out) {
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

static void bs_symbolize(void *pc, BsFrameInfo *out) {
    bs_sym_acquire();
    bs_symbolize_locked(pc, out);
    bs_sym_release();
}

// 一个返回地址展开成几层帧（内联进来的函数各一层，最里面的在前）；没有内联信息的是一层。返回层数（最多 max）
static uint32_t bs_symbolize_frames(void *pc, BsFrameInfo *out, uint32_t max) {
    bs_sym_acquire();
    bs_symbolize_locked(pc, &out[0]);
    uint32_t n = 1;
#ifdef BS_SYM_BSL
    uint32_t total = bs_sym_bsl(pc, 0, &(BsFrameInfo){ 0 });
    for (; n < total && n < max; n++) {
        out[n] = (BsFrameInfo){ .func = "?" };
        if (!bs_sym_bsl(pc, n, &out[n])) break;
        bs_trim_cwd(&out[n]);
    }
#endif
    bs_sym_release();
    return n;
}
#ifdef _WIN32
static uint32_t bs_walk_context(CONTEXT ctx, HANDLE thread, void **pcs, uint32_t max);
#endif

// 打调用栈的时候（符号化本身出了 panic）又进来：不再打（符号化的锁已经在手上，再拿会死锁）
static _Thread_local bool bs_in_stack_trace;

// 当前线程正在跑的协程的帧（编译器生成的恢复函数进来时记、回到调用方时清，codegen/coro.bsl 的 set_current）
_Thread_local void *bs_coro_current;

// 异步的调用栈：协程的帧头是 { 恢复函数, 销毁函数, 状态号 u32, 等待者在帧里的偏移 u32 }，任务（co.Task）的 promise 里有等它的协程的句柄（生成器的偏移是 0）。
// 从正在跑的协程沿等待者一路往上，每个协程的名字取它的恢复函数（做完了的恢复函数是 null，取销毁函数——同一个）。读的是活着的帧：只在出事的线程上、帧还没放掉时调
static void bs_print_async_stack(void *cur) {
    if (!cur) return;
    bool any = false;
    unsigned shown = 0;
    for (int depth = 0; cur && depth < 32; depth++) {
        void *const *head = cur;
        void *fn = head[0] ? head[0] : head[1];
        BsFrameInfo f;
        if (fn) bs_symbolize((void *)((uintptr_t)fn + 1), &f);
        else f = (BsFrameInfo){ .func = "?" };
        if (!any) bs_fprintf(stderr, "async stack (the tasks awaiting this one):\n"), any = true;
        const char *name = f.func;
        size_t n = strlen(name);
        if (n > 7 && strcmp(name + n - 7, ".resume") == 0) n -= 7; // 恢复函数叫 名字.resume
        if (f.line) bs_fprintf(stderr, "  #%u %.*s  %s:%d\n", shown, (int)n, name, f.file, f.line);
        else bs_fprintf(stderr, "  #%u %.*s\n", shown, (int)n, name);
        shown++;
        uint32_t off;
        memcpy(&off, (const char *)cur + 20, sizeof off);
        if (off == 0) break;
        void *w;
        memcpy(&w, (const char *)cur + off, sizeof w);
        cur = w;
    }
}

[[gnu::noinline]] static void bs_print_stack(void) {
    if (bs_in_stack_trace) return;
    bs_in_stack_trace = true;
    void *pcs[64];
#ifdef _WIN32
    // 同崩溃处理按上下文走（StackWalk64）：Windows ARM64 上 CaptureStackBackTrace 跨过了生成的函数的帧（2026-12-13 CI 的 run/index_oob，
    // 只剩运行时和 CRT 的帧；崩溃的那条路一直是对的）。从这里开始走，运行时自己的帧下面按名字去掉
    CONTEXT ctx;
    RtlCaptureContext(&ctx);
    bs_sym_acquire();
    uint32_t n = bs_walk_context(ctx, GetCurrentThread(), pcs, 64);
    bs_sym_release();
#else
    uint32_t n = bs_capture_stack(pcs, 64, 1);
#endif
    bs_fprintf(stderr, "stack trace:\n");
    unsigned shown = 0;
    bool done = false;
    for (uint32_t i = 0; i < n && !done; i++) {
        BsFrameInfo fs[16];
        uint32_t nf = bs_symbolize_frames(pcs[i], fs, 16);
        for (uint32_t k = 0; k < nf; k++) {
            BsFrameInfo *f = &fs[k];
            if (strncmp(f->func, "bs_", 3) == 0) continue;
            if (f->line) bs_fprintf(stderr, "  #%u %s  %s:%d\n", shown, f->func, f->file, f->line);
            else bs_fprintf(stderr, "  #%u %s\n", shown, f->func);
            shown++;
            if (strcmp(f->func, "main") == 0) {
                done = true;
                break;
            }
        }
    }
    bs_print_async_stack(bs_coro_current);
    bs_in_stack_trace = false;
}

// ---------------------------------------------------------------- 崩溃处理（std.md 第 0.1 节）：访问违例、栈溢出……
// 打出是什么、正在跑的测试（有的话）、调用栈，退出码 102（panic 是 101）。调试器挂着时不管（让调试器停在出事的地方）。

static _Thread_local const char *bs_current_test; // 这个线程上正在跑的测试的名字（bs_test_call 设）

static void bs_crash_header(const char *what, const char *test) {
    bs_fflush(stdout);
    bs_fprintf(stderr, "crash: %s\n", what);
    if (test) bs_fprintf(stderr, "    in test \"%s\"\n", test);
}

static void bs_print_frames(void *const *pcs, uint32_t n, bool first_is_fault, void *coro) {
    if (bs_in_stack_trace) return;
    bs_in_stack_trace = true;
    bs_fprintf(stderr, "stack trace:\n");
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
        if (repeats) bs_fprintf(stderr, "  … the same frame %u more times\n", repeats), repeats = 0;
        if (f.line) bs_fprintf(stderr, "  #%u %s  %s:%d\n", shown, f.func, f.file, f.line);
        else bs_fprintf(stderr, "  #%u %s\n", shown, f.func);
        shown++;
        prev = f;
        if (strcmp(f.func, "main") == 0) break;
    }
    if (repeats) bs_fprintf(stderr, "  … the same frame %u more times\n", repeats);
    bs_fflush(stderr);
    bs_print_async_stack(coro);
    bs_in_stack_trace = false;
}

#ifdef _WIN32
typedef struct BsCrash {
    EXCEPTION_POINTERS *info;
    HANDLE thread;
    const char *test; // 出事的线程上正在跑的测试（测试名是按线程的）
    void *coro; // 出事的线程上正在跑的协程（线程局部的，报告在别的线程里写，要先取出来）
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
    bs_crash_header(what, c->test);
    void *pcs[64];
    bs_sym_acquire();
    uint32_t n = bs_walk_context(*c->info->ContextRecord, c->thread, pcs, 64);
    bs_sym_release();
    bs_print_frames(pcs, n, true, c->coro);
    return 0;
}

// 按寄存器的上下文走栈（DbgHelp 的 StackWalk64，按机器类型）：崩溃时是出事时的、panic 时是当前的。拿着符号的锁调
#if defined(BS_SYM_UNWIND)
// basalt 写的 x64 栈展开（std.diag.sym.unwind：.pdata + UNWIND_INFO），代替 DbgHelp 的 StackWalk64；展开不了（返回 0）再退回 DbgHelp
extern uint32_t bs_sym_unwind(const void *ctx, uintptr_t *pcs, uint32_t max);
#endif

static uint32_t bs_walk_context(CONTEXT ctx, HANDLE thread, void **pcs, uint32_t max) {
#if defined(BS_SYM_UNWIND)
    uint32_t own = bs_sym_unwind(&ctx, (uintptr_t *)pcs, max);
    if (own) return own;
#endif
    if (!bs_symbols_ready()) return 0;
    STACKFRAME64 sf = {};
#if defined(_M_ARM64) || defined(__aarch64__)
    const DWORD machine = IMAGE_FILE_MACHINE_ARM64;
    sf.AddrPC.Offset = ctx.Pc, sf.AddrFrame.Offset = ctx.Fp, sf.AddrStack.Offset = ctx.Sp;
#else
    const DWORD machine = IMAGE_FILE_MACHINE_AMD64;
    sf.AddrPC.Offset = ctx.Rip, sf.AddrFrame.Offset = ctx.Rbp, sf.AddrStack.Offset = ctx.Rsp;
#endif
    sf.AddrPC.Mode = sf.AddrFrame.Mode = sf.AddrStack.Mode = AddrModeFlat;
    HANDLE proc = GetCurrentProcess();
    uint32_t n = 0;
    while (n < max && StackWalk64(machine, proc, thread, &sf, &ctx, nullptr, SymFunctionTableAccess64, SymGetModuleBase64, nullptr)) {
        if (!sf.AddrPC.Offset) break;
        pcs[n++] = (void *)(uintptr_t)sf.AddrPC.Offset;
    }
    return n;
}

static LONG WINAPI bs_crash_filter(EXCEPTION_POINTERS *info) {
    bs_out_dump(); // 这个测试到出事为止的输出
    BsCrash c = { info, nullptr, bs_current_test, bs_coro_current };
    DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &c.thread, 0, FALSE, DUPLICATE_SAME_ACCESS);
    HANDLE t = CreateThread(nullptr, 1 << 20, bs_crash_report, &c, 0, nullptr);
    if (t) WaitForSingleObject(t, 10000);
    TerminateProcess(GetCurrentProcess(), 102);
    return EXCEPTION_EXECUTE_HANDLER;
}

static void bs_install_crash_handler(void) {
    SetUnhandledExceptionFilter(bs_crash_filter);
    bs_thread_init(); // 主线程也留出处理栈溢出要的栈（别的线程起来时 std 调它）
}
#else
#include <signal.h>
#include <ucontext.h>
#include <unistd.h>

// 出事时的栈顶（判断是不是栈溢出）：各系统、各架构的信号上下文不一样
static uintptr_t bs_signal_sp(const ucontext_t *uc) {
#if defined(__APPLE__) && defined(__aarch64__)
    return (uintptr_t)uc->uc_mcontext->__ss.__sp;
#elif defined(__APPLE__)
    return (uintptr_t)uc->uc_mcontext->__ss.__rsp;
#elif defined(__aarch64__)
    return (uintptr_t)uc->uc_mcontext.sp;
#elif defined(__riscv)
    return (uintptr_t)uc->uc_mcontext.__gregs[2]; // x2 是 sp（glibc 的 REG_SP）
#elif defined(__loongarch__)
    return (uintptr_t)uc->uc_mcontext.__gregs[3]; // r3 是 sp
#elif defined(__powerpc64__)
    return (uintptr_t)uc->uc_mcontext.gp_regs[1]; // r1 是 sp
#elif defined(__s390x__)
    return (uintptr_t)uc->uc_mcontext.gregs[15]; // r15 是 sp
#elif defined(__mips__)
    return (uintptr_t)uc->uc_mcontext.gregs[29]; // $29 是 sp
#elif defined(__i386__)
    return (uintptr_t)uc->uc_mcontext.gregs[REG_ESP];
#elif defined(__arm__)
    return (uintptr_t)uc->uc_mcontext.arm_sp;
#else
    return (uintptr_t)uc->uc_mcontext.gregs[REG_RSP];
#endif
}

// 出事时的 PC 和帧指针，怎么往回走（kind）：
//   BS_FP_ABOVE：帧指针指着 { 上一个 fp, 返回地址 }（x86_64、AArch64、i386；32 位 ARM 的 ARM 状态下 LLVM 的 r11 也是：push {r11, lr}; mov r11, sp）
//   BS_FP_BELOW：帧指针指着保存区的上沿（RISC-V、LoongArch：ra 在 fp - 8、上一个 fp 在 fp - 16）
//   BS_BACKCHAIN：PPC64 的回链——fp 是栈顶，0(sp) 是上一帧的栈顶，函数的返回地址存在上一帧的 16(sp)；lr 是出事时的 LR
// 别的架构不走（返回 false）
enum { BS_FP_ABOVE, BS_FP_BELOW, BS_BACKCHAIN };
static bool bs_signal_pc_fp(const ucontext_t *uc, uintptr_t *pc, uintptr_t *fp, int *kind, uintptr_t *lr) {
    *kind = BS_FP_ABOVE;
    *lr = 0;
#if defined(__APPLE__) && defined(__aarch64__)
    *pc = (uintptr_t)uc->uc_mcontext->__ss.__pc, *fp = (uintptr_t)uc->uc_mcontext->__ss.__fp;
#elif defined(__APPLE__) && defined(__x86_64__)
    *pc = (uintptr_t)uc->uc_mcontext->__ss.__rip, *fp = (uintptr_t)uc->uc_mcontext->__ss.__rbp;
#elif defined(__aarch64__)
    *pc = (uintptr_t)uc->uc_mcontext.pc, *fp = (uintptr_t)uc->uc_mcontext.regs[29];
#elif defined(__x86_64__)
    *pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP], *fp = (uintptr_t)uc->uc_mcontext.gregs[REG_RBP];
#elif defined(__i386__)
    *pc = (uintptr_t)uc->uc_mcontext.gregs[REG_EIP], *fp = (uintptr_t)uc->uc_mcontext.gregs[REG_EBP];
#elif defined(__arm__)
    *pc = (uintptr_t)uc->uc_mcontext.arm_pc, *fp = (uintptr_t)uc->uc_mcontext.arm_fp;
    *lr = (uintptr_t)uc->uc_mcontext.arm_lr;
#elif defined(__riscv)
    *pc = (uintptr_t)uc->uc_mcontext.__gregs[0], *fp = (uintptr_t)uc->uc_mcontext.__gregs[8], *kind = BS_FP_BELOW; // s0
#elif defined(__loongarch__)
    *pc = (uintptr_t)uc->uc_mcontext.__pc, *fp = (uintptr_t)uc->uc_mcontext.__gregs[22], *kind = BS_FP_BELOW; // fp（r22）
#elif defined(__powerpc64__)
    *pc = (uintptr_t)uc->uc_mcontext.gp_regs[32], *fp = (uintptr_t)uc->uc_mcontext.gp_regs[1], *kind = BS_BACKCHAIN; // NIP、r1
    *lr = (uintptr_t)uc->uc_mcontext.gp_regs[36]; // LNK
#else
    (void)uc, (void)pc, (void)fp, (void)lr;
    return false;
#endif
    return true;
}

// 按帧指针往上走（debug 档的函数都留着帧指针）：第一个是出事的那条指令，往后是一层层的返回地址；栈往高处长、一帧不超过 16 MB，
// 对不上就停（读到坏地址时崩溃处理再进来一次，按 bs_in_crash 直接退出，打了的那些留着）
static uint32_t bs_walk_frames(const ucontext_t *uc, void **pcs, uint32_t max) {
    uintptr_t pc, fp, lr;
    int kind;
    if (!bs_signal_pc_fp(uc, &pc, &fp, &kind, &lr)) return 0;
    uint32_t n = 0;
    pcs[n++] = (void *)(pc + 1); // 同返回地址的写法（bs_symbolize 统一减一）
    if (kind == BS_BACKCHAIN) { // 出事时常在函数入口（栈溢出：stdu 还没建好自己的帧），返回地址在 LR 里；往后沿回链
        if (lr != 0 && n < max) pcs[n++] = (void *)lr;
        while (n < max && fp != 0 && (fp & 15) == 0) {
            uintptr_t next = *(const uintptr_t *)fp;
            if (next <= fp || next - fp > ((uintptr_t)1 << 24)) break;
            uintptr_t ra = ((const uintptr_t *)next)[2];
            if (ra == 0) break;
            pcs[n++] = (void *)ra;
            fp = next;
        }
        return n;
    }
    while (n < max && fp != 0 && (fp & (sizeof(uintptr_t) - 1)) == 0) {
        const uintptr_t *f = (const uintptr_t *)(kind == BS_FP_BELOW ? fp - 16 : fp);
        uintptr_t next = f[0], ra = f[1];
        if (ra == 0) break;
        pcs[n++] = (void *)ra;
        if (next <= fp || next - fp > ((uintptr_t)1 << 24)) break;
        fp = next;
    }
    return n;
}

static _Thread_local volatile sig_atomic_t bs_in_crash; // 这个线程正在报崩溃

static void bs_crash_signal(int sig, siginfo_t *si, void *uctx) {
    // 报的时候又出事（栈不够、读调试信息出错）：SA_NODEFER 让它再进来，直接按崩溃退出——打了的那部分留着，退出码还是 102（不然内核杀掉是 139）
    if (bs_in_crash) _exit(102);
    bs_in_crash = 1;
    ucontext_t *uc = uctx;
    uintptr_t sp = bs_signal_sp(uc), addr = (uintptr_t)si->si_addr;
    char what[160];
    // 不对齐的访存（MIPS 这些不容忍的架构；qemu-user 不像内核那样代为模拟）：地址常在栈上，别报成栈溢出。
    // 还要看地址真的不对齐：macOS 上线程碰到栈的保护页也报 SIGBUS / BUS_ADRALN（地址是对齐的）
    if (sig == SIGBUS && si->si_code == BUS_ADRALN && (addr & 7) != 0) snprintf(what, sizeof what, "misaligned memory access at address 0x%llx", (unsigned long long)addr);
    else if ((sig == SIGSEGV || sig == SIGBUS) && addr + 65536 > sp && addr < sp + 65536) snprintf(what, sizeof what, "stack overflow");
    else if (sig == SIGSEGV) snprintf(what, sizeof what, "access violation at address 0x%llx", (unsigned long long)addr);
    else if (sig == SIGBUS) snprintf(what, sizeof what, "bus error at address 0x%llx", (unsigned long long)addr);
    else if (sig == SIGILL) snprintf(what, sizeof what, "illegal instruction");
    else snprintf(what, sizeof what, "arithmetic exception (signal %d)", sig);
    bs_out_dump(); // 这个测试到出事为止的输出
    bs_crash_header(what, bs_current_test);
    void *pcs[64];
    uint32_t n = bs_capture_stack(pcs, 64, 0); // 经信号帧往上走到出事的函数
    // 展开器没跨过信号帧（静态链接的 musl：sigreturn 的跳板没有展开信息）：出事的 PC 不在里面，改按帧指针从出事时的上下文走
    uintptr_t fault_pc = 0, fault_fp = 0, fault_lr = 0;
    int kind;
    if (bs_signal_pc_fp(uc, &fault_pc, &fault_fp, &kind, &fault_lr)) {
        bool crossed = false;
        for (uint32_t i = 0; i < n; i++) crossed = crossed || (uintptr_t)pcs[i] - 1 == fault_pc;
        if (!crossed) {
            uint32_t m = bs_walk_frames(uc, pcs, 64);
            if (m != 0) n = m;
        }
    }
    bs_print_frames(pcs, n, false, bs_coro_current);
    _exit(102);
}

static void bs_install_crash_handler(void) {
    bs_thread_init(); // 主线程的备用栈：栈溢出时在另一块栈上处理
    struct sigaction sa = {};
    sa.sa_sigaction = bs_crash_signal;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_NODEFER;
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
// aarch64 的 CPU 特性（#cpu_supports、simd.has、@target 的版本挑选）：编号是 selfhost/sema/builtins.bsl 的 arm_features 的下标，次序要一样
#if defined(__aarch64__) && defined(__APPLE__)
#include <sys/sysctl.h>
static const char *const bs_arm_sysctl[] = {
    "hw.optional.floatingpoint", "hw.optional.AdvSIMD", "hw.optional.arm.FEAT_AES", "hw.optional.arm.FEAT_PMULL", "hw.optional.arm.FEAT_SHA1",
    "hw.optional.arm.FEAT_SHA256", "hw.optional.armv8_crc32", "hw.optional.arm.FEAT_LSE", "hw.optional.arm.FEAT_FP16", "hw.optional.arm.FEAT_RDM",
    "hw.optional.arm.FEAT_JSCVT", "hw.optional.arm.FEAT_FCMA", "hw.optional.arm.FEAT_LRCPC", "hw.optional.arm.FEAT_SHA3", "",
    "hw.optional.arm.FEAT_DotProd", "", "hw.optional.arm.FEAT_DIT", "hw.optional.arm.FEAT_SB", "", "hw.optional.arm.FEAT_I8MM",
    "hw.optional.arm.FEAT_BF16", "", "hw.optional.arm.FEAT_BTI", "", "hw.optional.arm.FEAT_SME",
};
int32_t bs_cpu_has_arm(int32_t id) {
    if (id < 0 || id >= (int32_t)(sizeof bs_arm_sysctl / sizeof *bs_arm_sysctl) || !bs_arm_sysctl[id][0]) return 0;
    int v = 0;
    size_t len = sizeof v;
    return sysctlbyname(bs_arm_sysctl[id], &v, &len, nullptr, 0) == 0 && v;
}
#elif defined(__aarch64__) && defined(_WIN32)
// Windows 的 IsProcessorFeaturePresent（winnt.h 的 PF_ARM_*）；0 是 Windows 不报的特性（rdm、fcma、sm4、dit、sb、rng、bti、mte），当没有
static const uint8_t bs_arm_pf[] = {29, 19, 30, 30, 30, 30, 31, 34, 67, 0, 44, 0, 45, 64, 0, 43, 46, 0, 0, 47, 66, 68, 0, 0, 0, 70};
int32_t bs_cpu_has_arm(int32_t id) {
    if (id < 0 || id >= (int32_t)sizeof bs_arm_pf || !bs_arm_pf[id]) return 0;
    return IsProcessorFeaturePresent(bs_arm_pf[id]) ? 1 : 0;
}
#elif defined(__aarch64__) && defined(__linux__)
#include <sys/auxv.h>
// 内核的 arch/arm64/include/uapi/asm/hwcap.h（安卓同）：{ 1 是 AT_HWCAP、2 是 AT_HWCAP2，第几位 }
static const uint8_t bs_arm_hwcap[][2] = {
    {1, 0}, {1, 1}, {1, 3}, {1, 4}, {1, 5}, {1, 6}, {1, 7}, {1, 8}, {1, 9}, {1, 12}, {1, 13}, {1, 14}, {1, 15}, {1, 17}, {1, 19},
    {1, 20}, {1, 22}, {1, 24}, {1, 29}, {2, 1}, {2, 13}, {2, 14}, {2, 16}, {2, 17}, {2, 18}, {2, 23},
};
int32_t bs_cpu_has_arm(int32_t id) {
    if (id < 0 || id >= (int32_t)(sizeof bs_arm_hwcap / sizeof *bs_arm_hwcap)) return 0;
    const unsigned long w = getauxval(bs_arm_hwcap[id][0] == 2 ? AT_HWCAP2 : AT_HWCAP);
    return (int32_t)((w >> bs_arm_hwcap[id][1]) & 1);
}
#elif defined(__aarch64__)
// 别的系统（FreeBSD……）还没接：都当没有，走默认的版本
int32_t bs_cpu_has_arm(int32_t id) {
    (void)id;
    return 0;
}
#endif

uint8_t *bs_sys_alloc(size_t size, size_t align) {
    if (align <= 16) return malloc(size ? size : 1);
    size = (size + align - 1) / align * align;
#ifdef _WIN32
    return _aligned_malloc(size ? size : align, align);
#elif defined(__ANDROID__)
    void *p = nullptr; // Bionic 的 aligned_alloc 要 API 28；posix_memalign 一直都有（同样用 free 放）
    return posix_memalign(&p, align, size ? size : align) == 0 ? (uint8_t *)p : nullptr;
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

#if defined(__aarch64__)
// AArch64（AAPCS64）：被调用方保存的是 x19～x28、x29（帧指针）、x30（返回地址）、d8～d15 和 FPCR；Windows 另外存 TEB（x18 指着）里的
// 栈范围和 FiberData（同 x64 那份）。切换的帧从低到高：x19～x30、d8～d15、FPCR（+ 一格空的）、[Windows：StackBase、StackLimit、
// DeallocationStack、FiberData]。第一次切进去 ret 到跳板 bs_ctx_start（x19 = fn，x20 = arg，x29 = 0：回溯到这里停）。
// 自己定的（2026-12-12，GitHub CI 的 arm64 机器上先只编，跑起来的验证等自举版的后端出 aarch64）
#if defined(__APPLE__)
#define BS_ASM_FN(n) ".globl _" n "\n.p2align 2\n_" n ":\n"
#define BS_ASM_END(n) ""
#elif defined(_WIN32)
#define BS_ASM_FN(n) ".globl " n "\n.def " n "; .scl 2; .type 32; .endef\n.p2align 2\n" n ":\n"
#define BS_ASM_END(n) ""
#else
#define BS_ASM_FN(n) ".globl " n "\n.type " n ", %function\n.p2align 2\n" n ":\n"
#define BS_ASM_END(n) ".size " n ", .-" n "\n"
#endif
#ifdef _WIN32
#define BS_CTX_FRAME "208"
#define BS_CTX_WORDS 26
#define BS_TEB_SAVE(base) \
    "  ldr x9, [x18, #0x08]\n  ldr x10, [x18, #0x10]\n  stp x9, x10, [" base ", #176]\n" \
    "  ldr x9, [x18, #0x1478]\n  ldr x10, [x18, #0x20]\n  stp x9, x10, [" base ", #192]\n"
#define BS_TEB_LOAD(base) \
    "  ldp x9, x10, [" base ", #176]\n  str x9, [x18, #0x08]\n  str x10, [x18, #0x10]\n" \
    "  ldp x9, x10, [" base ", #192]\n  str x9, [x18, #0x1478]\n  str x10, [x18, #0x20]\n"
#else
#define BS_CTX_FRAME "176"
#define BS_CTX_WORDS 22
#define BS_TEB_SAVE(base) ""
#define BS_TEB_LOAD(base) ""
#endif
#define BS_SAVE_REGS(base) \
    "  stp x19, x20, [" base ", #0]\n  stp x21, x22, [" base ", #16]\n  stp x23, x24, [" base ", #32]\n" \
    "  stp x25, x26, [" base ", #48]\n  stp x27, x28, [" base ", #64]\n" \
    "  stp d8, d9, [" base ", #104]\n  stp d10, d11, [" base ", #120]\n  stp d12, d13, [" base ", #136]\n  stp d14, d15, [" base ", #152]\n" \
    "  mrs x9, fpcr\n  str x9, [" base ", #168]\n"
#define BS_LOAD_REGS(base) \
    "  ldr x9, [" base ", #168]\n  msr fpcr, x9\n" \
    "  ldp d8, d9, [" base ", #104]\n  ldp d10, d11, [" base ", #120]\n  ldp d12, d13, [" base ", #136]\n  ldp d14, d15, [" base ", #152]\n" \
    "  ldp x19, x20, [" base ", #0]\n  ldp x21, x22, [" base ", #16]\n  ldp x23, x24, [" base ", #32]\n" \
    "  ldp x25, x26, [" base ", #48]\n  ldp x27, x28, [" base ", #64]\n"
// 切换的帧和 bs_jmp_save 的缓冲用同一个布局：0～79 x19～x28，80 x29、88 x30，96 sp（只有缓冲用），104～167 d8～d15，168 FPCR，
// 176～207 TEB 的四格（Windows）
__asm__(".text\n"
        BS_ASM_FN("bs_ctx_switch") // x0 = void **from（存自己的栈顶），x1 = void *to
        "  sub sp, sp, #" BS_CTX_FRAME "\n"
        BS_SAVE_REGS("sp")
        "  stp x29, x30, [sp, #80]\n"
        BS_TEB_SAVE("sp")
        "  mov x9, sp\n"
        "  str x9, [x0]\n"
        "  mov sp, x1\n"
        BS_TEB_LOAD("sp")
        BS_LOAD_REGS("sp")
        "  ldp x29, x30, [sp, #80]\n"
        "  add sp, sp, #" BS_CTX_FRAME "\n"
        "  ret\n"
        BS_ASM_END("bs_ctx_switch")
        BS_ASM_FN("bs_ctx_start") // x19 = fn，x20 = arg
        "  mov x0, x20\n"
        "  blr x19\n"
        "  brk #0\n"
        BS_ASM_END("bs_ctx_start")
        // bs_jmp_save(buf)：存被调用方保存的寄存器、sp、返回地址、FPCR（和 TEB 的栈范围），返回 0；bs_jmp_restore(buf) 全部恢复、
        // 让 bs_jmp_save 再返回一次（返回 1）
        BS_ASM_FN("bs_jmp_save") // x0 = uint64_t buf[35]
        BS_SAVE_REGS("x0")
        "  stp x29, x30, [x0, #80]\n"
        "  mov x9, sp\n"
        "  str x9, [x0, #96]\n"
        BS_TEB_SAVE("x0")
        "  mov x0, #0\n"
        "  ret\n"
        BS_ASM_END("bs_jmp_save")
        BS_ASM_FN("bs_jmp_restore") // x0 = buf
        BS_TEB_LOAD("x0")
        BS_LOAD_REGS("x0")
        "  ldp x29, x30, [x0, #80]\n"
        "  ldr x9, [x0, #96]\n"
        "  mov sp, x9\n"
        "  mov x0, #1\n"
        "  ret\n"
        BS_ASM_END("bs_jmp_restore"));

void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    uint64_t *s = (uint64_t *)top - BS_CTX_WORDS;
    memset(s, 0, BS_CTX_WORDS * sizeof *s);
    s[0] = (uint64_t)(uintptr_t)fn; // x19
    s[1] = (uint64_t)(uintptr_t)arg; // x20
    s[11] = (uint64_t)(uintptr_t)bs_ctx_start; // x30：第一次切进来 ret 到跳板；x29（s[10]）是 0
#ifdef _WIN32
    NT_TIB *tib = (NT_TIB *)NtCurrentTeb();
    s[22] = (uint64_t)top; // StackBase
    s[23] = (uint64_t)(uintptr_t)lo; // StackLimit
    s[24] = (uint64_t)(uintptr_t)lo; // DeallocationStack：展开只拿它划范围，给能用的最低地址
    s[25] = (uint64_t)(uintptr_t)tib->FiberData;
#endif
    return s;
}
#elif defined(__riscv) && __riscv_xlen == 64
// RISC-V 的 LP64D（Linux）：被调用方保存的是 s0～s11、ra、sp 和 fs0～fs11（fcsr 的舍入方式不存：同 minicoro、boost.context）。
// 切换的帧和 bs_jmp_save 的缓冲同一个布局，从低到高：0～95 s0～s11，96 ra，104 sp（只有缓冲用），112～207 fs0～fs11（26 个字）。
// 第一次切进去 ret 到跳板 bs_ctx_start（s1 = fn，s2 = arg，s0 = 0：帧指针的回溯到这里停）。自己定的（2026-12-13，移植中：qemu 里跑）
#define BS_RV_SAVE(b) \
    "  sd s0, 0(" b ")\n  sd s1, 8(" b ")\n  sd s2, 16(" b ")\n  sd s3, 24(" b ")\n  sd s4, 32(" b ")\n  sd s5, 40(" b ")\n" \
    "  sd s6, 48(" b ")\n  sd s7, 56(" b ")\n  sd s8, 64(" b ")\n  sd s9, 72(" b ")\n  sd s10, 80(" b ")\n  sd s11, 88(" b ")\n" \
    "  sd ra, 96(" b ")\n" \
    "  fsd fs0, 112(" b ")\n  fsd fs1, 120(" b ")\n  fsd fs2, 128(" b ")\n  fsd fs3, 136(" b ")\n  fsd fs4, 144(" b ")\n  fsd fs5, 152(" b ")\n" \
    "  fsd fs6, 160(" b ")\n  fsd fs7, 168(" b ")\n  fsd fs8, 176(" b ")\n  fsd fs9, 184(" b ")\n  fsd fs10, 192(" b ")\n  fsd fs11, 200(" b ")\n"
#define BS_RV_LOAD(b) \
    "  ld s0, 0(" b ")\n  ld s1, 8(" b ")\n  ld s2, 16(" b ")\n  ld s3, 24(" b ")\n  ld s4, 32(" b ")\n  ld s5, 40(" b ")\n" \
    "  ld s6, 48(" b ")\n  ld s7, 56(" b ")\n  ld s8, 64(" b ")\n  ld s9, 72(" b ")\n  ld s10, 80(" b ")\n  ld s11, 88(" b ")\n" \
    "  ld ra, 96(" b ")\n" \
    "  fld fs0, 112(" b ")\n  fld fs1, 120(" b ")\n  fld fs2, 128(" b ")\n  fld fs3, 136(" b ")\n  fld fs4, 144(" b ")\n  fld fs5, 152(" b ")\n" \
    "  fld fs6, 160(" b ")\n  fld fs7, 168(" b ")\n  fld fs8, 176(" b ")\n  fld fs9, 184(" b ")\n  fld fs10, 192(" b ")\n  fld fs11, 200(" b ")\n"
__asm__(".text\n"
        ".globl bs_ctx_switch\n.type bs_ctx_switch, @function\n.p2align 2\nbs_ctx_switch:\n" // a0 = void **from（存自己的栈顶），a1 = void *to
        "  addi sp, sp, -208\n"
        BS_RV_SAVE("sp")
        "  sd sp, 0(a0)\n"
        "  mv sp, a1\n"
        BS_RV_LOAD("sp")
        "  addi sp, sp, 208\n"
        "  ret\n"
        ".size bs_ctx_switch, .-bs_ctx_switch\n"
        ".globl bs_ctx_start\n.type bs_ctx_start, @function\n.p2align 2\nbs_ctx_start:\n" // s1 = fn，s2 = arg
        "  .cfi_startproc\n"
        "  .cfi_undefined ra\n" // 回溯到这里停
        "  mv a0, s2\n"
        "  jalr s1\n"
        "  unimp\n"
        "  .cfi_endproc\n"
        ".size bs_ctx_start, .-bs_ctx_start\n"
        // bs_jmp_save(buf)：存被调用方保存的寄存器、sp、返回地址，返回 0；bs_jmp_restore(buf) 全部恢复、让 bs_jmp_save 再返回一次（返回 1）
        ".globl bs_jmp_save\n.type bs_jmp_save, @function\n.p2align 2\nbs_jmp_save:\n" // a0 = uint64_t buf[35]
        BS_RV_SAVE("a0")
        "  sd sp, 104(a0)\n"
        "  li a0, 0\n"
        "  ret\n"
        ".size bs_jmp_save, .-bs_jmp_save\n"
        ".globl bs_jmp_restore\n.type bs_jmp_restore, @function\n.p2align 2\nbs_jmp_restore:\n" // a0 = buf
        BS_RV_LOAD("a0")
        "  ld sp, 104(a0)\n"
        "  li a0, 1\n"
        "  ret\n"
        ".size bs_jmp_restore, .-bs_jmp_restore\n");

void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    uint64_t *s = (uint64_t *)top - 26;
    memset(s, 0, 26 * sizeof *s);
    s[1] = (uint64_t)(uintptr_t)fn; // s1
    s[2] = (uint64_t)(uintptr_t)arg; // s2
    s[12] = (uint64_t)(uintptr_t)bs_ctx_start; // ra：第一次切进来 ret 到跳板；s0（s[0]）是 0
    return s;
}
#elif defined(__loongarch__) && __loongarch_grlen == 64
// LoongArch 的 LP64D（Linux）：被调用方保存的是 s0～s8（r23～r31）、fp（r22）、ra、sp 和 fs0～fs7（f24～f31）。
// 切换的帧和 bs_jmp_save 的缓冲同一个布局，从低到高：0～71 s0～s8，72 fp，80 ra，88 sp（只有缓冲用），96～159 fs0～fs7（20 个字）。
// 第一次切进去 ret 到跳板 bs_ctx_start（s1 = fn，s2 = arg，fp = 0：帧指针的回溯到这里停）。自己定的（2026-12-14，移植中：qemu 里跑）
#define BS_LA_SAVE(b) \
    "  st.d $s0, " b ", 0\n  st.d $s1, " b ", 8\n  st.d $s2, " b ", 16\n  st.d $s3, " b ", 24\n  st.d $s4, " b ", 32\n" \
    "  st.d $s5, " b ", 40\n  st.d $s6, " b ", 48\n  st.d $s7, " b ", 56\n  st.d $s8, " b ", 64\n  st.d $fp, " b ", 72\n" \
    "  st.d $ra, " b ", 80\n" \
    "  fst.d $fs0, " b ", 96\n  fst.d $fs1, " b ", 104\n  fst.d $fs2, " b ", 112\n  fst.d $fs3, " b ", 120\n" \
    "  fst.d $fs4, " b ", 128\n  fst.d $fs5, " b ", 136\n  fst.d $fs6, " b ", 144\n  fst.d $fs7, " b ", 152\n"
#define BS_LA_LOAD(b) \
    "  ld.d $s0, " b ", 0\n  ld.d $s1, " b ", 8\n  ld.d $s2, " b ", 16\n  ld.d $s3, " b ", 24\n  ld.d $s4, " b ", 32\n" \
    "  ld.d $s5, " b ", 40\n  ld.d $s6, " b ", 48\n  ld.d $s7, " b ", 56\n  ld.d $s8, " b ", 64\n  ld.d $fp, " b ", 72\n" \
    "  ld.d $ra, " b ", 80\n" \
    "  fld.d $fs0, " b ", 96\n  fld.d $fs1, " b ", 104\n  fld.d $fs2, " b ", 112\n  fld.d $fs3, " b ", 120\n" \
    "  fld.d $fs4, " b ", 128\n  fld.d $fs5, " b ", 136\n  fld.d $fs6, " b ", 144\n  fld.d $fs7, " b ", 152\n"
__asm__(".text\n"
        ".globl bs_ctx_switch\n.type bs_ctx_switch, @function\n.p2align 2\nbs_ctx_switch:\n" // a0 = void **from（存自己的栈顶），a1 = void *to
        "  addi.d $sp, $sp, -160\n"
        BS_LA_SAVE("$sp")
        "  st.d $sp, $a0, 0\n"
        "  move $sp, $a1\n"
        BS_LA_LOAD("$sp")
        "  addi.d $sp, $sp, 160\n"
        "  jr $ra\n"
        ".size bs_ctx_switch, .-bs_ctx_switch\n"
        ".globl bs_ctx_start\n.type bs_ctx_start, @function\n.p2align 2\nbs_ctx_start:\n" // s1 = fn，s2 = arg
        "  .cfi_startproc\n"
        "  .cfi_undefined 1\n" // ra（r1）：回溯到这里停
        "  move $a0, $s2\n"
        "  jirl $ra, $s1, 0\n"
        "  break 0\n"
        "  .cfi_endproc\n"
        ".size bs_ctx_start, .-bs_ctx_start\n"
        // bs_jmp_save(buf)：存被调用方保存的寄存器、sp、返回地址，返回 0；bs_jmp_restore(buf) 全部恢复、让 bs_jmp_save 再返回一次（返回 1）
        ".globl bs_jmp_save\n.type bs_jmp_save, @function\n.p2align 2\nbs_jmp_save:\n" // a0 = uint64_t buf[35]
        BS_LA_SAVE("$a0")
        "  st.d $sp, $a0, 88\n"
        "  move $a0, $zero\n"
        "  jr $ra\n"
        ".size bs_jmp_save, .-bs_jmp_save\n"
        ".globl bs_jmp_restore\n.type bs_jmp_restore, @function\n.p2align 2\nbs_jmp_restore:\n" // a0 = buf
        BS_LA_LOAD("$a0")
        "  ld.d $sp, $a0, 88\n"
        "  addi.w $a0, $zero, 1\n"
        "  jr $ra\n"
        ".size bs_jmp_restore, .-bs_jmp_restore\n");

void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    uint64_t *s = (uint64_t *)top - 20;
    memset(s, 0, 20 * sizeof *s);
    s[1] = (uint64_t)(uintptr_t)fn; // s1
    s[2] = (uint64_t)(uintptr_t)arg; // s2
    s[10] = (uint64_t)(uintptr_t)bs_ctx_start; // ra：第一次切进来 ret 到跳板；fp（s[9]）是 0
    return s;
}
#elif defined(__powerpc64__) && defined(_CALL_ELF) && _CALL_ELF == 2
// PPC64 的 ELFv2（Linux 的 ppc64le）：被调用方保存的是 r14～r31、f14～f31、v20～v31、cr2～cr4、LR 和 r2（TOC）。
// 切换的帧和 bs_jmp_save 的缓冲同一个布局（544 字节，16 对齐：stvx / lvx 按 16 字节截地址），从低到高：
// 0～31 ELFv2 的帧头（0 是回链），32～175 r14～r31，176～319 f14～f31，320 LR，328 CR，336 TOC，344 sp（只有缓冲用），352～543 v20～v31。
// 第一次切进去 blr 到跳板 bs_ctx_start（r14 = fn，r15 = arg；ELFv2 间接调用时 r12 要是被调的地址）。自己定的（2026-12-14，移植中：qemu 里跑）
#define BS_PPC_SAVE(b) \
    "  mflr 0\n  std 0, 320(" b ")\n  mfcr 0\n  std 0, 328(" b ")\n  std 2, 336(" b ")\n" \
    "  std 14, 32(" b ")\n  std 15, 40(" b ")\n  std 16, 48(" b ")\n  std 17, 56(" b ")\n  std 18, 64(" b ")\n  std 19, 72(" b ")\n" \
    "  std 20, 80(" b ")\n  std 21, 88(" b ")\n  std 22, 96(" b ")\n  std 23, 104(" b ")\n  std 24, 112(" b ")\n  std 25, 120(" b ")\n" \
    "  std 26, 128(" b ")\n  std 27, 136(" b ")\n  std 28, 144(" b ")\n  std 29, 152(" b ")\n  std 30, 160(" b ")\n  std 31, 168(" b ")\n" \
    "  stfd 14, 176(" b ")\n  stfd 15, 184(" b ")\n  stfd 16, 192(" b ")\n  stfd 17, 200(" b ")\n  stfd 18, 208(" b ")\n  stfd 19, 216(" b ")\n" \
    "  stfd 20, 224(" b ")\n  stfd 21, 232(" b ")\n  stfd 22, 240(" b ")\n  stfd 23, 248(" b ")\n  stfd 24, 256(" b ")\n  stfd 25, 264(" b ")\n" \
    "  stfd 26, 272(" b ")\n  stfd 27, 280(" b ")\n  stfd 28, 288(" b ")\n  stfd 29, 296(" b ")\n  stfd 30, 304(" b ")\n  stfd 31, 312(" b ")\n" \
    "  li 0, 352\n  stvx 20, " b ", 0\n  li 0, 368\n  stvx 21, " b ", 0\n  li 0, 384\n  stvx 22, " b ", 0\n  li 0, 400\n  stvx 23, " b ", 0\n" \
    "  li 0, 416\n  stvx 24, " b ", 0\n  li 0, 432\n  stvx 25, " b ", 0\n  li 0, 448\n  stvx 26, " b ", 0\n  li 0, 464\n  stvx 27, " b ", 0\n" \
    "  li 0, 480\n  stvx 28, " b ", 0\n  li 0, 496\n  stvx 29, " b ", 0\n  li 0, 512\n  stvx 30, " b ", 0\n  li 0, 528\n  stvx 31, " b ", 0\n"
#define BS_PPC_LOAD(b) \
    "  ld 0, 320(" b ")\n  mtlr 0\n  ld 0, 328(" b ")\n  mtcrf 0x38, 0\n  ld 2, 336(" b ")\n" \
    "  ld 14, 32(" b ")\n  ld 15, 40(" b ")\n  ld 16, 48(" b ")\n  ld 17, 56(" b ")\n  ld 18, 64(" b ")\n  ld 19, 72(" b ")\n" \
    "  ld 20, 80(" b ")\n  ld 21, 88(" b ")\n  ld 22, 96(" b ")\n  ld 23, 104(" b ")\n  ld 24, 112(" b ")\n  ld 25, 120(" b ")\n" \
    "  ld 26, 128(" b ")\n  ld 27, 136(" b ")\n  ld 28, 144(" b ")\n  ld 29, 152(" b ")\n  ld 30, 160(" b ")\n  ld 31, 168(" b ")\n" \
    "  lfd 14, 176(" b ")\n  lfd 15, 184(" b ")\n  lfd 16, 192(" b ")\n  lfd 17, 200(" b ")\n  lfd 18, 208(" b ")\n  lfd 19, 216(" b ")\n" \
    "  lfd 20, 224(" b ")\n  lfd 21, 232(" b ")\n  lfd 22, 240(" b ")\n  lfd 23, 248(" b ")\n  lfd 24, 256(" b ")\n  lfd 25, 264(" b ")\n" \
    "  lfd 26, 272(" b ")\n  lfd 27, 280(" b ")\n  lfd 28, 288(" b ")\n  lfd 29, 296(" b ")\n  lfd 30, 304(" b ")\n  lfd 31, 312(" b ")\n" \
    "  li 0, 352\n  lvx 20, " b ", 0\n  li 0, 368\n  lvx 21, " b ", 0\n  li 0, 384\n  lvx 22, " b ", 0\n  li 0, 400\n  lvx 23, " b ", 0\n" \
    "  li 0, 416\n  lvx 24, " b ", 0\n  li 0, 432\n  lvx 25, " b ", 0\n  li 0, 448\n  lvx 26, " b ", 0\n  li 0, 464\n  lvx 27, " b ", 0\n" \
    "  li 0, 480\n  lvx 28, " b ", 0\n  li 0, 496\n  lvx 29, " b ", 0\n  li 0, 512\n  lvx 30, " b ", 0\n  li 0, 528\n  lvx 31, " b ", 0\n"
__asm__(".text\n"
        ".globl bs_ctx_switch\n.type bs_ctx_switch, @function\n.p2align 4\nbs_ctx_switch:\n" // r3 = void **from（存自己的栈顶），r4 = void *to
        "  stdu 1, -544(1)\n"
        BS_PPC_SAVE("1")
        "  std 1, 0(3)\n"
        "  mr 1, 4\n"
        BS_PPC_LOAD("1")
        "  addi 1, 1, 544\n"
        "  blr\n"
        ".size bs_ctx_switch, .-bs_ctx_switch\n"
        ".globl bs_ctx_start\n.type bs_ctx_start, @function\n.p2align 4\nbs_ctx_start:\n" // r14 = fn，r15 = arg
        "  .cfi_startproc\n"
        "  .cfi_undefined 65\n" // LR：回溯到这里停
        "  mr 3, 15\n"
        "  mr 12, 14\n"
        "  mtctr 12\n"
        "  bctrl\n"
        "  trap\n"
        "  .cfi_endproc\n"
        ".size bs_ctx_start, .-bs_ctx_start\n"
        // bs_jmp_save(buf)：存被调用方保存的寄存器、sp、返回地址，返回 0；bs_jmp_restore(buf) 全部恢复、让 bs_jmp_save 再返回一次（返回 1）
        ".globl bs_jmp_save\n.type bs_jmp_save, @function\n.p2align 4\nbs_jmp_save:\n" // r3 = 16 对齐的 uint64_t buf[BS_JMP_WORDS]
        BS_PPC_SAVE("3")
        "  std 1, 344(3)\n"
        "  li 3, 0\n"
        "  blr\n"
        ".size bs_jmp_save, .-bs_jmp_save\n"
        ".globl bs_jmp_restore\n.type bs_jmp_restore, @function\n.p2align 4\nbs_jmp_restore:\n" // r3 = buf
        BS_PPC_LOAD("3")
        "  ld 1, 344(3)\n"
        "  li 3, 1\n"
        "  blr\n"
        ".size bs_jmp_restore, .-bs_jmp_restore\n");

void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    // 切进去以后 r1 = top - 64：跳板的帧头（被调的往里存 LR）在它上面；回链是 0（回溯到这里停）
    uint64_t *s = (uint64_t *)(top - 64 - 544);
    memset(s, 0, 64 + 544);
    s[32 / 8] = (uint64_t)(uintptr_t)fn; // r14
    s[40 / 8] = (uint64_t)(uintptr_t)arg; // r15
    s[320 / 8] = (uint64_t)(uintptr_t)bs_ctx_start; // LR：第一次切进来 blr 到跳板
    uint64_t toc;
    __asm__("mr %0, 2" : "=r"(toc));
    s[336 / 8] = toc;
    return s;
}
#elif defined(__s390x__)
// s390x 的 ELF ABI：被调用方保存的是 r6～r15（r14 是返回地址、r15 是 sp）、f8～f15；访问寄存器 a0 / a1 是线程指针，不换（协程换线程时跟着线程走）。
// 切换的帧和 bs_jmp_save 的缓冲同一个布局（144 字节）：0～71 r6～r14，72～135 f8～f15，136 sp（只有缓冲用）。
// 调用方要在 sp 上给被调的留 160 字节的寄存器保存区：第一次切进去时 sp = 栈顶 - 160，br 到跳板 bs_ctx_start（r6 = fn，r7 = arg）。
// 自己定的（2026-12-14，移植中：qemu 里跑）
#define BS_Z_SAVE(b) \
    "  stmg %r6, %r14, 0(" b ")\n" \
    "  std %f8, 72(" b ")\n  std %f9, 80(" b ")\n  std %f10, 88(" b ")\n  std %f11, 96(" b ")\n" \
    "  std %f12, 104(" b ")\n  std %f13, 112(" b ")\n  std %f14, 120(" b ")\n  std %f15, 128(" b ")\n"
#define BS_Z_LOAD(b) \
    "  lmg %r6, %r14, 0(" b ")\n" \
    "  ld %f8, 72(" b ")\n  ld %f9, 80(" b ")\n  ld %f10, 88(" b ")\n  ld %f11, 96(" b ")\n" \
    "  ld %f12, 104(" b ")\n  ld %f13, 112(" b ")\n  ld %f14, 120(" b ")\n  ld %f15, 128(" b ")\n"
__asm__(".text\n"
        ".globl bs_ctx_switch\n.type bs_ctx_switch, @function\n.p2align 4\nbs_ctx_switch:\n" // r2 = void **from（存自己的栈顶），r3 = void *to
        "  aghi %r15, -144\n"
        BS_Z_SAVE("%r15")
        "  stg %r15, 0(%r2)\n"
        "  lgr %r15, %r3\n"
        BS_Z_LOAD("%r15")
        "  aghi %r15, 144\n"
        "  br %r14\n"
        ".size bs_ctx_switch, .-bs_ctx_switch\n"
        ".globl bs_ctx_start\n.type bs_ctx_start, @function\n.p2align 4\nbs_ctx_start:\n" // r6 = fn，r7 = arg
        "  .cfi_startproc\n"
        "  .cfi_undefined %r14\n" // 返回地址：回溯到这里停
        "  lgr %r2, %r7\n"
        "  basr %r14, %r6\n"
        "  .word 0\n" // fn 不返回：0 是非法指令
        "  .cfi_endproc\n"
        ".size bs_ctx_start, .-bs_ctx_start\n"
        // bs_jmp_save(buf)：存被调用方保存的寄存器、sp，返回 0；bs_jmp_restore(buf) 全部恢复、让 bs_jmp_save 再返回一次（返回 1）
        ".globl bs_jmp_save\n.type bs_jmp_save, @function\n.p2align 4\nbs_jmp_save:\n" // r2 = uint64_t buf[BS_JMP_WORDS]
        BS_Z_SAVE("%r2")
        "  stg %r15, 136(%r2)\n"
        "  lghi %r2, 0\n"
        "  br %r14\n"
        ".size bs_jmp_save, .-bs_jmp_save\n"
        ".globl bs_jmp_restore\n.type bs_jmp_restore, @function\n.p2align 4\nbs_jmp_restore:\n" // r2 = buf
        BS_Z_LOAD("%r2")
        "  lg %r15, 136(%r2)\n"
        "  lghi %r2, 1\n"
        "  br %r14\n"
        ".size bs_jmp_restore, .-bs_jmp_restore\n");

void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    // 切进去以后 sp = top - 160：给跳板调的 fn 留的寄存器保存区（回链是 0：回溯到这里停）
    uint64_t *s = (uint64_t *)(top - 160 - 144);
    memset(s, 0, 160 + 144);
    s[0] = (uint64_t)(uintptr_t)fn; // r6
    s[1] = (uint64_t)(uintptr_t)arg; // r7
    s[8] = (uint64_t)(uintptr_t)bs_ctx_start; // r14：第一次切进来 br 到跳板
    return s;
}
#elif defined(__mips__) && defined(__mips64) && _MIPS_SIM == _ABI64
// MIPS 的 N64：被调用方保存的是 $16～$23（s0～s7）、$28（gp）、$30（fp）、$31（ra）、$f24～$f31（FR=1，64 位的浮点寄存器）。
// 切换的帧和 bs_jmp_save 的缓冲同一个布局（160 字节，栈按 16 对齐）：0～63 s0～s7，64 gp，72 fp，80 ra，88～151 $f24～$f31，152 sp（只有缓冲用）。
// 第一次切进去 jr 到跳板 bs_ctx_start（s0 = fn，s1 = arg；PIC 的调用约定要 $25 = 被调的地址）。延迟槽自己填（.set noreorder）。
// 自己定的（2026-12-14，移植中：qemu 里跑）
#define BS_MIPS_SAVE(b) \
    "  sd $16, 0(" b ")\n  sd $17, 8(" b ")\n  sd $18, 16(" b ")\n  sd $19, 24(" b ")\n" \
    "  sd $20, 32(" b ")\n  sd $21, 40(" b ")\n  sd $22, 48(" b ")\n  sd $23, 56(" b ")\n" \
    "  sd $28, 64(" b ")\n  sd $30, 72(" b ")\n  sd $31, 80(" b ")\n" \
    "  sdc1 $f24, 88(" b ")\n  sdc1 $f25, 96(" b ")\n  sdc1 $f26, 104(" b ")\n  sdc1 $f27, 112(" b ")\n" \
    "  sdc1 $f28, 120(" b ")\n  sdc1 $f29, 128(" b ")\n  sdc1 $f30, 136(" b ")\n  sdc1 $f31, 144(" b ")\n"
#define BS_MIPS_LOAD(b) \
    "  ld $16, 0(" b ")\n  ld $17, 8(" b ")\n  ld $18, 16(" b ")\n  ld $19, 24(" b ")\n" \
    "  ld $20, 32(" b ")\n  ld $21, 40(" b ")\n  ld $22, 48(" b ")\n  ld $23, 56(" b ")\n" \
    "  ld $28, 64(" b ")\n  ld $30, 72(" b ")\n  ld $31, 80(" b ")\n" \
    "  ldc1 $f24, 88(" b ")\n  ldc1 $f25, 96(" b ")\n  ldc1 $f26, 104(" b ")\n  ldc1 $f27, 112(" b ")\n" \
    "  ldc1 $f28, 120(" b ")\n  ldc1 $f29, 128(" b ")\n  ldc1 $f30, 136(" b ")\n  ldc1 $f31, 144(" b ")\n"
__asm__(".text\n"
        ".set push\n.set noreorder\n.set nomacro\n"
        ".globl bs_ctx_switch\n.type bs_ctx_switch, @function\n.p2align 3\nbs_ctx_switch:\n" // $4 = void **from（存自己的栈顶），$5 = void *to
        "  daddiu $sp, $sp, -160\n"
        BS_MIPS_SAVE("$sp")
        "  sd $sp, 0($4)\n"
        "  move $sp, $5\n"
        BS_MIPS_LOAD("$sp")
        "  jr $31\n"
        "  daddiu $sp, $sp, 160\n" // 延迟槽
        ".size bs_ctx_switch, .-bs_ctx_switch\n"
        ".globl bs_ctx_start\n.type bs_ctx_start, @function\n.p2align 3\nbs_ctx_start:\n" // s0 = fn，s1 = arg
        "  .cfi_startproc\n"
        "  .cfi_undefined $31\n" // ra：回溯到这里停
        "  move $25, $16\n"
        "  jalr $25\n"
        "  move $4, $17\n" // 延迟槽：参数
        "  break\n" // fn 不返回
        "  .cfi_endproc\n"
        ".size bs_ctx_start, .-bs_ctx_start\n"
        // bs_jmp_save(buf)：存被调用方保存的寄存器、sp，返回 0；bs_jmp_restore(buf) 全部恢复、让 bs_jmp_save 再返回一次（返回 1）
        ".globl bs_jmp_save\n.type bs_jmp_save, @function\n.p2align 3\nbs_jmp_save:\n" // $4 = uint64_t buf[BS_JMP_WORDS]
        BS_MIPS_SAVE("$4")
        "  sd $sp, 152($4)\n"
        "  jr $31\n"
        "  move $2, $0\n" // 延迟槽
        ".size bs_jmp_save, .-bs_jmp_save\n"
        ".globl bs_jmp_restore\n.type bs_jmp_restore, @function\n.p2align 3\nbs_jmp_restore:\n" // $4 = buf
        BS_MIPS_LOAD("$4")
        "  ld $sp, 152($4)\n"
        "  jr $31\n"
        "  li $2, 1\n" // 延迟槽
        ".size bs_jmp_restore, .-bs_jmp_restore\n"
        ".set pop\n");

void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    uint64_t *s = (uint64_t *)(top - 160);
    memset(s, 0, 160);
    s[0] = (uint64_t)(uintptr_t)fn; // s0
    s[1] = (uint64_t)(uintptr_t)arg; // s1
    uint64_t gp;
    __asm__("move %0, $28" : "=r"(gp));
    s[8] = gp; // gp：同一个程序里都一样
    s[10] = (uint64_t)(uintptr_t)bs_ctx_start; // ra：第一次切进来 jr 到跳板
    return s;
}
#elif defined(__i386__) && !defined(_WIN32)
// i386 的 SysV（Linux）：参数在栈上；被调用方保存的是 ebx、esi、edi、ebp，还有 MXCSR、x87 控制字。
// 切换时自己的栈上从下往上：MXCSR、x87 控制字、edi、esi、ebx、ebp、返回地址；bs_jmp_save 的缓冲：ebx esi edi ebp、sp、返回地址、MXCSR、x87 控制字。
// 第一次切进去 ret 到跳板 bs_ctx_start（esi = fn，edi = arg），压了参数以后 call 时栈按 16 对齐。自己定的（2026-12-14）
__asm__(".text\n"
        ".globl bs_ctx_switch\n.type bs_ctx_switch, @function\n.p2align 4\nbs_ctx_switch:\n" // [esp+4] = void **from，[esp+8] = void *to
        "  movl 4(%esp), %eax\n"
        "  movl 8(%esp), %edx\n"
        "  pushl %ebp\n"
        "  pushl %ebx\n"
        "  pushl %esi\n"
        "  pushl %edi\n"
        "  subl $8, %esp\n"
        "  stmxcsr (%esp)\n"
        "  fnstcw 4(%esp)\n"
        "  movl %esp, (%eax)\n"
        "  movl %edx, %esp\n"
        "  ldmxcsr (%esp)\n"
        "  fldcw 4(%esp)\n"
        "  addl $8, %esp\n"
        "  popl %edi\n"
        "  popl %esi\n"
        "  popl %ebx\n"
        "  popl %ebp\n"
        "  ret\n"
        ".size bs_ctx_switch, .-bs_ctx_switch\n"
        ".globl bs_ctx_start\n.type bs_ctx_start, @function\n.p2align 4\nbs_ctx_start:\n" // esi = fn，edi = arg
        "  .cfi_startproc\n"
        "  .cfi_undefined eip\n"
        "  pushl %edi\n"
        "  call *%esi\n"
        "  ud2\n"
        "  .cfi_endproc\n"
        ".size bs_ctx_start, .-bs_ctx_start\n"
        ".globl bs_jmp_save\n.type bs_jmp_save, @function\n.p2align 4\nbs_jmp_save:\n" // [esp+4] = uint64_t buf[BS_JMP_WORDS]
        "  movl 4(%esp), %eax\n"
        "  movl %ebx, 0(%eax)\n"
        "  movl %esi, 4(%eax)\n"
        "  movl %edi, 8(%eax)\n"
        "  movl %ebp, 12(%eax)\n"
        "  leal 4(%esp), %ecx\n"
        "  movl %ecx, 16(%eax)\n"
        "  movl (%esp), %ecx\n"
        "  movl %ecx, 20(%eax)\n"
        "  stmxcsr 24(%eax)\n"
        "  fnstcw 28(%eax)\n"
        "  xorl %eax, %eax\n"
        "  ret\n"
        ".size bs_jmp_save, .-bs_jmp_save\n"
        ".globl bs_jmp_restore\n.type bs_jmp_restore, @function\n.p2align 4\nbs_jmp_restore:\n" // [esp+4] = buf
        "  movl 4(%esp), %eax\n"
        "  ldmxcsr 24(%eax)\n"
        "  fldcw 28(%eax)\n"
        "  movl 0(%eax), %ebx\n"
        "  movl 4(%eax), %esi\n"
        "  movl 8(%eax), %edi\n"
        "  movl 12(%eax), %ebp\n"
        "  movl 16(%eax), %esp\n"
        "  movl 20(%eax), %ecx\n"
        "  movl $1, %eax\n"
        "  jmp *%ecx\n"
        ".size bs_jmp_restore, .-bs_jmp_restore\n");

void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    // 切进去以后：弹掉 24 字节、ret 弹掉返回地址，跳板压参数后 esp = top - 16（call 时 16 对齐）
    uint32_t *w = (uint32_t *)(top - 40);
    memset(w, 0, 40);
    w[0] = 0x1F80; // MXCSR 的默认值
    w[1] = 0x037F; // x87 控制字的默认值（Linux）
    w[2] = (uint32_t)(uintptr_t)arg; // edi
    w[3] = (uint32_t)(uintptr_t)fn; // esi
    w[6] = (uint32_t)(uintptr_t)bs_ctx_start; // 返回地址：第一次切进来 ret 到跳板
    return w;
}
#elif defined(__arm__) && defined(__linux__)
// 32 位 ARM 的 AAPCS（Linux 的 armhf，ARM 状态）：被调用方保存的是 r4～r11、sp，还有 VFP 的 d8～d15（同 Boost.Context 的
// jump_arm_aapcs_elf_gas.S：FPSCR 不存）。切换时自己的栈上从下往上：d8～d15（64 字节）、4 字节的垫子（栈按 8 对齐）、r4～r11、返回地址；
// bs_jmp_save 的缓冲：r4～r11、sp、返回地址、d8～d15。第一次切进去 pop 到跳板 bs_ctx_start（r4 = fn，r5 = arg）。自己定的（2026-12-14）
__asm__(".text\n"
        ".syntax unified\n.arm\n"
        ".globl bs_ctx_switch\n.type bs_ctx_switch, %function\n.p2align 2\nbs_ctx_switch:\n" // r0 = void **from，r1 = void *to
        "  push {r4-r11, lr}\n"
        "  sub sp, sp, #4\n"
        "  vpush {d8-d15}\n"
        "  str sp, [r0]\n"
        "  mov sp, r1\n"
        "  vpop {d8-d15}\n"
        "  add sp, sp, #4\n"
        "  pop {r4-r11, pc}\n"
        ".size bs_ctx_switch, .-bs_ctx_switch\n"
        ".globl bs_ctx_start\n.type bs_ctx_start, %function\n.p2align 2\nbs_ctx_start:\n" // r4 = fn，r5 = arg
        "  .fnstart\n"
        "  .cantunwind\n" // 栈回溯到这里停
        "  mov r0, r5\n"
        "  blx r4\n"
        "  udf #0\n"
        "  .fnend\n"
        ".size bs_ctx_start, .-bs_ctx_start\n"
        ".globl bs_jmp_save\n.type bs_jmp_save, %function\n.p2align 2\nbs_jmp_save:\n" // r0 = uint64_t buf[BS_JMP_WORDS]
        "  stm r0, {r4-r11}\n"
        "  str sp, [r0, #32]\n"
        "  str lr, [r0, #36]\n"
        "  add r1, r0, #40\n"
        "  vstmia r1, {d8-d15}\n"
        "  mov r0, #0\n"
        "  bx lr\n"
        ".size bs_jmp_save, .-bs_jmp_save\n"
        ".globl bs_jmp_restore\n.type bs_jmp_restore, %function\n.p2align 2\nbs_jmp_restore:\n" // r0 = buf
        "  ldm r0, {r4-r11}\n"
        "  ldr sp, [r0, #32]\n"
        "  ldr lr, [r0, #36]\n"
        "  add r1, r0, #40\n"
        "  vldmia r1, {d8-d15}\n"
        "  mov r0, #1\n"
        "  bx lr\n"
        ".size bs_jmp_restore, .-bs_jmp_restore\n");

void *bs_ctx_make(uint8_t *lo, size_t size, void (*fn)(void *), void *arg) {
    uintptr_t top = ((uintptr_t)lo + size) & ~(uintptr_t)15;
    // 切进去以后弹掉 d8～d15、垫子、r4～r11 和返回地址：sp = top（8 对齐，跳板照 AAPCS 调 fn）
    uint32_t *w = (uint32_t *)(top - 104);
    memset(w, 0, 104);
    w[17] = (uint32_t)(uintptr_t)fn; // r4
    w[18] = (uint32_t)(uintptr_t)arg; // r5
    w[25] = (uint32_t)(uintptr_t)bs_ctx_start; // 返回地址：第一次切进来 pop 到跳板
    return w;
}
#elif defined(__i386__)
#error "32-bit Windows isn't a target (docs/plan.md: user decision 2026-12-14)"
#elif defined(_WIN32)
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

// 自旋等的时候提示 CPU（省电、让同一个核上的另一个线程先跑）：按架构选指令
static inline void bs_spin_hint(void) {
#if defined(__x86_64__) || defined(__i386__)
    __builtin_ia32_pause();
#elif defined(__aarch64__) || defined(__arm__)
    __asm__ __volatile__("yield");
#endif
}

static void bs_spin_lock(BsSpinLock *l) {
    unsigned spins = 0;
    while (__atomic_exchange_n(&l->held, 1, __ATOMIC_ACQUIRE)) {
        while (__atomic_load_n(&l->held, __ATOMIC_RELAXED)) {
            if (++spins < 64) {
                bs_spin_hint();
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
    bs_fflush(stdout);
    bs_printf("leak: %u block%s (%zu bytes) not freed\n", d->count, d->count == 1 ? "" : "s", d->bytes);
    for (uint32_t i = 0; i < d->count; i++) {
        if (i < 10) {
            BsFrameInfo f;
            bs_debug_where(&d->blocks[i], &f);
            if (f.line) bs_printf("  %zu bytes allocated at %s:%d (%s)\n", d->blocks[i].size, f.file, f.line, f.func);
            else bs_printf("  %zu bytes allocated in %s\n", d->blocks[i].size, f.func);
        }
        bs_sys_free(d->blocks[i].ptr, d->blocks[i].size, 16);
    }
    if (d->count > 10) bs_printf("  … and %u more\n", d->count - 10);
    bs_fflush(stdout);
    d->count = 0, d->bytes = 0;
    return true;
}

// 测试分配器的状态：每个测试一份（bs_test_call 开、跑完查泄漏）；不在测试里时（模糊测试、测试外起的线程）用全局的那份。
// std 的 testing.allocator() 拿的时候记下当时的那份：测试里起的线程拿着它分配，也算在这个测试上（几个测试并行时各算各的）
static BsDebugAlloc bs_test_alloc_global;
static _Thread_local BsDebugAlloc *bs_test_alloc_cur;

void *bs_test_alloc_state(void) { return bs_test_alloc_cur ? bs_test_alloc_cur : &bs_test_alloc_global; }

// std.testing.allocator 调的（同上：标量的参数）；原地改大小做不到（_aligned_realloc 会挪地方），调用方自己拷
uint8_t *bs_test_alloc(void *state, size_t size, size_t align) { return bs_debug_alloc(state, size, align); }
bool bs_test_resize(void *state, uint8_t *p, size_t old_size, size_t new_size, size_t align) {
    (void)state, (void)p, (void)old_size, (void)new_size, (void)align;
    return false;
}
void bs_test_free(void *state, uint8_t *p, size_t size, size_t align) { bs_debug_free(state, p, size, align); }

// panic 时跳回 bs_test_call：用上面汇编的 bs_jmp_save / restore（恢复全部被调用方保存的寄存器、不做 SEH 展开）——
// panic 可能发生在有栈协程的栈上：mingw 的 longjmp 会从协程的栈往主栈展开、查出栈不对（0xC0000028），
// __builtin_longjmp 又不恢复 rbx / rsi 这些；Windows 上连 TEB 里的栈范围一起换回主栈的（切进协程时换过）
#if defined(__powerpc64__)
#define BS_JMP_WORDS 68 // 544 字节：带 v20～v31
#else
#define BS_JMP_WORDS 35
#endif
[[gnu::returns_twice]] int bs_jmp_save(uint64_t buf[BS_JMP_WORDS]);
[[noreturn]] void bs_jmp_restore(uint64_t buf[BS_JMP_WORDS]);
static _Thread_local _Alignas(16) uint64_t bs_test_jmp[BS_JMP_WORDS];
static _Thread_local bool bs_test_active; // 这个线程正在跑一个测试：panic 时跳回 bs_test_call，这个测试算失败、别的照跑

// ASan 在 macOS 上默认报完 abort（退出码 134）；同别的平台退出码是 1（用例照它查）。不开 ASan 时没人读它
#if defined(__APPLE__)
[[gnu::used, gnu::visibility("default")]] const char *__asan_default_options(void) { return "abort_on_error=0"; }
#endif

// 跳回来以后清掉“当前协程”（那个协程没跑完、它的 defer 也没跑）：std.co 链进来时它的定义盖掉这个空的。
// 弱定义而不是弱引用：Mach-O 的链接器不收没定义的弱引用（ELF、COFF 也都认弱定义）
[[gnu::weak]] void bs_co_after_panic(void) {}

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

// 覆盖率的数据：profile 运行时（-fprofile-instr-generate）的强定义盖掉这个空的。它平时在 atexit 里写，panic 不跑 atexit，自己写
[[gnu::weak]] int __llvm_profile_write_file(void) { return 0; }

// panic 以后退出（退出码 101）：写出 C 的流、覆盖率的数据，再 _exit——不跑 atexit 和 C++ 的静态析构：别的线程这时还在跑，
// 析构它们正用着的东西会卡住或者崩（2026-12-13：用例运行器里编运行时的线程 panic，exit 析构 LLVM 的线程池、join 它的工作线程，
// 另一个线程正在进程内的 lld 里等这个池，整个进程卡了五个多小时）。同 Zig 的 panic（abort）、Rust 的 panic=abort 不跑析构；
// 用 _exit 不用 _Exit：TSan 拦 _exit（报过竞争时退出码改成 66）。Windows 同崩溃处理用 TerminateProcess（DLL 的卸载也不跑）
[[noreturn]] static void bs_exit_after_panic(int code) {
    fflush(nullptr);
    __llvm_profile_write_file();
#ifdef _WIN32
    TerminateProcess(GetCurrentProcess(), (UINT)code);
#endif
    _exit(code);
}

void bs_panic(const char *msg, const char *file, int line) {
    bs_fflush(stdout);
    bs_fprintf(stderr, "panic: %s\n    at %s:%d\n", msg, file, line);
    bs_print_stack();
    bs_fflush(stderr);
    bs_stop_in_debugger();
    if (bs_test_active) bs_jmp_restore(bs_test_jmp);
    bs_out_dump();
    bs_exit_after_panic(101);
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
    bs_fflush(stdout);
    bs_print_trace();
    bs_panic(buf, file, line);
}

void bs_panic_same_len(size_t a, size_t b, const char *file, int line) {
    char msg[128];
    snprintf(msg, sizeof msg, "the sequences of the loop have different lengths (%zu and %zu)", a, b);
    bs_panic(msg, file, line);
}

// ---------------------------------------------------------------- 系统接口里和 C 库的布局有关的（basalt_rt.h）
#ifndef _WIN32
#include <fcntl.h> // AT_FDCWD

int bs_stat_path(const char *path, BsStat *out) {
    struct stat st;
    if (fstatat(AT_FDCWD, path, &st, 0) != 0) return -1;
#ifdef __APPLE__
    int64_t sec = (int64_t)st.st_mtimespec.tv_sec, nsec = (int64_t)st.st_mtimespec.tv_nsec;
#else
    int64_t sec = (int64_t)st.st_mtim.tv_sec, nsec = (int64_t)st.st_mtim.tv_nsec;
#endif
    *out = (BsStat){ .size = (uint64_t)st.st_size, .mtime_ns = sec * 1000000000 + nsec, .mode = (uint32_t)st.st_mode };
    return 0;
}

int bs_touch_path(const char *path) {
    return utimensat(AT_FDCWD, path, nullptr, 0); // 时间给空是现在
}

void *bs_dir_open(const char *path) {
    return opendir(path);
}

const char *bs_dir_next(void *dir, int32_t *is_dir) {
    struct dirent *e = readdir((DIR *)dir);
    if (!e) return nullptr;
    *is_dir = e->d_type == DT_DIR;
    return e->d_name;
}

void bs_dir_close(void *dir) {
    closedir((DIR *)dir);
}

uint64_t bs_monotonic_ns(void) {
    struct timespec ts = {};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000 + (uint64_t)ts.tv_nsec;
}

int64_t bs_unix_time(void) {
    return (int64_t)time(nullptr);
}

// localtime 拆成本地的年月日时分秒，再当 UTC 拼回去，差就是偏移（不用 glibc 才有的 tm_gmtoff）
int32_t bs_local_offset(int64_t t) {
    time_t tt = (time_t)t;
    struct tm tm;
    if (!localtime_r(&tt, &tm)) return 0;
    return (int32_t)((int64_t)timegm(&tm) - t);
}

void bs_sleep_ns(uint64_t ns) {
    struct timespec ts = { .tv_sec = (time_t)(ns / 1000000000), .tv_nsec = (long)(ns % 1000000000) };
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
}

void *bs_mmap(void *addr, size_t len, int32_t prot, int32_t flags, int32_t fd, int64_t off) {
    return mmap(addr, len, prot, flags, fd, (off_t)off);
}

ptrdiff_t bs_pread(int32_t fd, void *buf, size_t n, int64_t off) {
    return pread(fd, buf, n, (off_t)off);
}

ptrdiff_t bs_pwrite(int32_t fd, const void *buf, size_t n, int64_t off) {
    return pwrite(fd, buf, n, (off_t)off);
}
#endif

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
    if (bs_trace_len > BS_TRACE_MAX) bs_fprintf(stderr, "  … (%u earlier)\n", (unsigned)(bs_trace_len - BS_TRACE_MAX));
    for (uint32_t i = bs_trace_len - n; i < bs_trace_len; i++) {
        const BsTraceEntry *t = &bs_trace[i % BS_TRACE_MAX];
        bs_fprintf(stderr, "  %s:%d  %s\n", t->file, t->line, t->func);
    }
    bs_fflush(stderr);
}

int bs_report_error(bs_err e, const char *const *names) {
    bs_fflush(stdout);
    if (names) bs_fprintf(stderr, "error.%s\n", names[e]);
    else bs_fprintf(stderr, "error #%u\n", (unsigned)e);
    uint32_t n = bs_trace_len < BS_TRACE_MAX ? bs_trace_len : BS_TRACE_MAX;
    if (bs_trace_len > BS_TRACE_MAX) bs_fprintf(stderr, "  … (%u earlier)\n", (unsigned)(bs_trace_len - BS_TRACE_MAX));
    for (uint32_t i = bs_trace_len - n; i < bs_trace_len; i++) {
        const BsTraceEntry *t = &bs_trace[i % BS_TRACE_MAX];
        bs_fprintf(stderr, "  %s:%d  %s\n", t->file, t->line, t->func);
    }
    bs_fflush(stderr);
    return 1;
}

// ---------------------------------------------------------------- basalt test（build.md 第 3 节）
// 运行器用 basalt 写在 std.core.diag.runner（导出 bs_test_main：筛选、几个线程并行跑、按先后打结果、JSON 事件、语料）；
// 这里只留它调的：在这个线程上跑一个测试并接住 panic、每个测试一份的测试分配器、攒输出（上面）

static void bs_trace_reset(void) {
    bs_trace_len = 0;
}

void bs_test_init(void) {
    bs_hash_seed = BS_FIXED_HASH_SEED; // 测试里哈希表的顺序每次一样
}

bool bs_debugger_present(void) { return bs_debugger_attached(); }

// 在这个线程上跑一个测试（表测试的一组、语料里的一个输入）：panic 时跳回来，跑完查测试分配器的泄漏（报告写进输出）。
// 返回 BS_TEST_PANICKED / BS_TEST_LEAKED 位，*err 是测试返回的错误（0 是没有）
uint32_t bs_test_call(const BsTest *t, const char *name, size_t which, const uint8_t *data, size_t size, bs_err *err) {
    BsDebugAlloc *state = calloc(1, sizeof(BsDebugAlloc)); // 不放：测试起的线程可能在测试结束后还拿着它
    if (!state) state = &bs_test_alloc_global;
    bs_test_alloc_cur = state;
    bs_trace_reset();
    volatile bs_err e = 0;
    volatile bool panicked = false;
    bs_test_active = true;
    bs_current_test = name; // 真崩溃不接：崩溃处理打出是哪个测试，然后结束
    if (bs_jmp_save(bs_test_jmp) == 0) {
        e = t->fuzz ? t->fuzz(data, size) : t->each ? t->each(which) : t->fn();
    } else {
        panicked = true;
        bs_co_after_panic();
    }
    bs_test_active = false;
    bs_current_test = nullptr;
    bs_test_alloc_cur = nullptr;
    bool leaked = bs_debug_report_leaks(state, panicked); // 测试分配器里没放的：这个测试算失败
    *err = e;
    return (panicked ? BS_TEST_PANICKED : 0u) | (leaked ? BS_TEST_LEAKED : 0u);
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

// ---------------------------------------------------------------- basalt fuzz（syntax.md 第 18 节）

int bs_fuzz_init(int *argc, char **argv[]) {
    bs_rt_init(*argc, *argv);
    bs_hash_seed = BS_FIXED_HASH_SEED; // 同一个输入每次走一样的路（哈希表的顺序不随机）
    return 0;
}

int bs_fuzz_one(bs_err (*fn)(const uint8_t *, size_t), const uint8_t *data, size_t size, const char *const *error_names) {
    bs_trace_reset();
    bs_err e = fn(data, size);
    bool leaked = bs_debug_report_leaks(&bs_test_alloc_global, false);
    if (e && error_names && strcmp(error_names[e], "expect_failed") != 0) bs_report_error(e, error_names); // #expect 已经打过了
    if (e || leaked) {
        bs_fflush(stdout);
        bs_fflush(stderr);
        abort();
    }
    return 0;
}

// ---------------------------------------------------------------- 计时（测试和基准的运行器用：std.core.diag.runner / bench）

uint64_t bs_now_ns(void) {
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

static bs_err bs_expect_failed(bs_err code, const char *file, int line, const char *text, const char *left, const char *op, const char *right) {
    if (left) bs_printf("%s:%d: #expect(%s) failed: left %s, right %s (%s)\n", file, line, text, left, right, op);
    else bs_printf("%s:%d: #expect(%s) failed\n", file, line, text);
    bs_fflush(stdout);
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
    if (ll > 120 || rl > 120 || from > 0) bs_printf("  (lengths %zu and %zu, first difference at byte %zu)\n", ll, rl, diff);
    bs_fflush(stdout);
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
    if (got) bs_printf("%s:%d: #expect_error(%s) failed: got error.%s, want error.%s\n", file, line, text, names[got], names[want]);
    else bs_printf("%s:%d: #expect_error(%s) failed: got no error, want error.%s\n", file, line, text, names[want]);
    bs_fflush(stdout);
    bs_stop_in_debugger();
    bs_err_trace(true, file, line, "#expect_error");
    return code;
}

void bs_write_stdout(const uint8_t *ptr, size_t len) {
    bs_fwrite(ptr, len, stdout);
}

void bs_flush_stdout(void) { bs_fflush(stdout); }

void bs_write_stderr(const uint8_t *ptr, size_t len) {
    bs_fflush(stdout); // 和标准输出交替着写时保持先后（标准输出带缓冲）
    bs_fwrite(ptr, len, stderr);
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
    bs_fputs(text, f);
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
