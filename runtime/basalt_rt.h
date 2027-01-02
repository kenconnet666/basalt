// 宿主运行时的 C ABI（docs/syntax.md 第 21 节）。都由 std 提供（std.diag.runtime、std.sys、std.core……；2026-12-17 起没有 C 的实现）。
// 编译器生成的 IR 按这里的签名调用（selfhost/llvm/emit.bsl 的 runtime），
// std 经 extern fn 调分配、有栈协程的切栈、标准输入输出（标量参数，不按 C 的规矩传结构体）。
// 下标、移位、as 装不下这些检查和整数运算直接生成在 IR 里，不经运行时。
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// 错误码（syntax.md 第 10 节）：0 是没错；程序里的错误按名字编号，名字表由编译器生成
typedef uint16_t bs_err;

// ---------------------------------------------------------------- 分配、有栈协程

// 系统分配由 std.core.mem 实现，供 std.heap 和测试分配器共用。测试分配器检查泄漏、重复释放、大小与对齐。
// 参数都是标量（std 里用接口包起来）。给 C / C++ 库的分配器钩子在 std.core.hooks 生成的 basalt_std.h 里（std.md 第 9 节）
uint8_t *bs_sys_alloc(size_t size, size_t align);
void bs_sys_free(uint8_t *p, size_t size, size_t align);
// 测试分配器：state 是 bs_test_alloc_state() 拿的（这个线程上正在跑的测试的那份；不在测试里是全局的那份）
void *bs_test_alloc_state(void);
uint8_t *bs_test_alloc(void *state, size_t size, size_t align);
bool bs_test_resize(void *state, uint8_t *p, size_t old_size, size_t new_size, size_t align);
void bs_test_free(void *state, uint8_t *p, size_t size, size_t align);

// 有栈协程（std.core.co）的一块栈，std.sys.pages 给、还（同线程缓存几种大小）。能用的是 [lo, lo + size)（取整到页），再往下是保护页。
// Windows 上按需提交（同系统的线程栈、CreateFiberEx）：[limit, lo + size) 已经提交，limit 下面是 PAGE_GUARD 的软保护区，用到时内核往下挪、
// 改 TEB 的 StackLimit；base 是保留的起点（TEB 的 DeallocationStack，最下面一页只保留不提交）；guarantee 是栈溢出时留给处理的字节
// （TEB 的 GuaranteedStackBytes，每个协程自己的）。别的系统整段映射（物理页用到才给），limit = lo、guarantee = 0
typedef struct BsStack {
    uint8_t *lo;
    size_t size;
    uint8_t *limit;
    uint8_t *base;
    size_t guarantee;
} BsStack;
// 要一块：size 是能用的字节，top 是最上面先要能写的字节（交接的一块、第一次切进去的帧）；要不到给 false，*s 不动
bool bs_stack_alloc(BsStack *s, size_t size, size_t top);
void bs_stack_free(const BsStack *s);
// 切换本身在 std.core.context（各架构的裸函数），不是 C 的入口

// ---------------------------------------------------------------- panic、初始化、错误返回追踪

[[noreturn]] void bs_panic(const char *msg, const char *file, int line); // std.diag.runtime：头、调用栈、测试里切回运行器，不然退出码 101
[[noreturn]] void bs_exit_now(int code); // 写出 C 的流和覆盖率的数据，不跑 atexit、析构就结束进程
void bs_panic_stack(void); // panic 打调用栈（std.diag.runtime.crash：同崩溃处理按平台走栈）
[[noreturn]] void bs_panic_bytes(const uint8_t *ptr, size_t len, const char *file, int line); // #panic(msg)
[[noreturn]] void bs_panic_unwrap(const uint8_t *name, size_t len, const char *file, int line); // x.! 出错：错误名
[[noreturn]] void bs_panic_index(size_t i, size_t len, const char *file, int line);
[[noreturn]] void bs_panic_from_end(size_t n, size_t len, const char *file, int line); // xs[^n]：n 比长度大
[[noreturn]] void bs_panic_slice(size_t lo, size_t hi, size_t len, const char *file, int line);
[[noreturn]] void bs_panic_same_len(size_t a, size_t b, const char *file, int line);
void bs_rt_init(int argc, char **argv); // std.sys.startup 保存参数、设置哈希种子
void bs_crash_install(void); // std.diag.runtime.crash：装崩溃处理（开了消毒器时只把标准输出改成不缓冲）
// std.diag.runtime.crash：装 / 放回一个信号的处理函数（std.sys.signals 用；old 是 48 个机器字，放得下哪个 C 库的 struct sigaction）
bool bs_signal_set(int sig, void (*handler)(int, void *, void *), unsigned flags, void *old);
void bs_signal_put(int sig, const void *old);
void bs_hot_start(void); // std.diag.hot：basalt run --hot 编的起等补丁的线程（builtin.hot 时 std.sys.startup 调）
char **bs_rt_args(int *argc); // main 拿到的命令行参数（std 的 process.args 在 Linux 上读它）
// 每个线程开头 / 结束前调（std.thread 起的线程；C 库自己开的线程经钩子 bs_thread_attach / bs_thread_leave）：
// POSIX 上安装 / 释放备用栈；Windows 上预留栈溢出处理空间
void bs_thread_init(void);
void bs_thread_exit(void);

// 异步帧和测试分配器共用的符号化结果，固定容量，调试信息不全时返回已有字段。
typedef struct BsFrameInfo {
    char func[256];
    char file[512];
    int line; // 0 = 没有行号
} BsFrameInfo;
uint32_t bs_capture_stack(void **pcs, uint32_t max, uint32_t skip); // std.diag.runtime.frames 实现，skip 从调用者算起
void bs_symbolize(void *pc, BsFrameInfo *out);
#ifdef BS_SYM_BSL
uint32_t bs_sym_lookup_frames(uintptr_t pc, BsFrameInfo *out, uint32_t max); // 调用者持有符号锁
#endif
uint32_t bs_symbolize_frames(void *pc, BsFrameInfo *out, uint32_t max); // 最多 max 层，最内层在前
void bs_panic_header(const char *msg, const char *file, int line);
void bs_crash_header(const char *what, const char *test);
void bs_print_frames(void *const *pcs, uint32_t n, bool expand_inline);
// 错误返回追踪（第 10.2 节）：出错离开时记下位置（begin：error.x 的起点，重新记）；main 返回了错误时打出错误名和整条路径，返回退出码 1
void bs_trace_reset(void); // std.diag.runtime.trace：复用测试线程前清掉上个测试的记录
void bs_err_trace(bool begin, const char *file, int line, const char *func);
// 出错以后跑清理的前后各叫一次：清理里处理掉的错误不混进这次的来路
uint64_t bs_trace_hold(void);
void bs_trace_release(uint64_t was);
int bs_report_error(bs_err e, const char *const *names);

// ---------------------------------------------------------------- basalt test / bench / fuzz（build.md 第 3 节）

// 生成的 main 把测试表交给 bs_test_main（basalt 写的运行器，在 std.core.diag.runner）；它按线程调 bs_test_call 跑一个，
// 测试里 panic 时跳回来，这个测试算失败、别的照跑
typedef struct BsTest {
    const char *name;
    bs_err (*fn)(void);
    const char *file;
    int line;
    bs_err (*each)(size_t); /* 表测试 test "…" for (cases)：fn 是空的，按组跑 each(0..cases)，每组单独报（名字后面带 [第几组]） */
    uint32_t cases;
    /* 模糊测试块 fuzz "…" |data|：fn 是空的，语料文件夹里的每个文件跑一遍（名字后面带 [文件名]），还没有语料时拿空的输入跑一遍 */
    bs_err (*fuzz)(const uint8_t *, size_t);
    const char *corpus;
    const char *tags; /* 逗号分开的标签（@tag(.ci, .net)）：运行器按 --tags= 选（std.core.test_tags）；slow 默认不跑，serial 等并行的跑完一个个跑 */
} BsTest;
#define BS_TEST_PANICKED 1u
#define BS_TEST_LEAKED 2u
void bs_test_init(void); // 测试里哈希的种子固定
bool bs_test_invoke(const BsTest *t, const char *name, size_t which, const uint8_t *data, size_t size, bs_err *err); // 测试跑在自己的栈上
const char *bs_current_test(void); // 这个线程上正在跑的测试（运行器登记给 std.diag.runtime 的；不在测试里是 null）
uint32_t bs_test_call(const BsTest *t, const char *name, size_t which, const uint8_t *data, size_t size, bs_err *err);

// aarch64：这台机器有没有第 id 个特性（std.sys.cpu；#cpu_supports，编号同 selfhost/front/sema/builtins.bsl 的 arm_features）
int32_t bs_cpu_has_arm(int32_t id);
bool bs_debugger_present(void); // 有调试器挂着：运行器一个个在主线程上跑
// 这个线程后面写的输出攒起来（bs_capture_end 交出 malloc 的缓冲和长度，bs_capture_free 放）：测试并行跑时按先后打
void bs_capture_begin(void);
uint8_t *bs_capture_end(size_t *len);
void bs_capture_dump(void); // 要结束进程了（崩溃）：这个线程攒着的直接写出去
void bs_capture_free(uint8_t *p);
// 整个进程的输出口（std 的 io.redirect_output）：没在攒的线程写标准输出 / 标准错误都交给 sink（fd 1 / 2）；sink 是 null 时恢复写 C 的 stdio
void bs_set_output_sink(void (*sink)(void *ctx, int32_t fd, const uint8_t *p, size_t n), void *ctx);
// basalt fuzz：生成的 LLVMFuzzerInitialize / LLVMFuzzerTestOneInput 转过来。返回了错误、测试分配器里漏了块按崩溃算（abort，
// libFuzzer 存下这个输入）；panic 照常退出，libFuzzer 也当崩溃
int bs_fuzz_init(int *argc, char ***argv);
int bs_fuzz_one(bs_err (*fn)(const uint8_t *, size_t), const uint8_t *data, size_t size, const char *const *error_names);
void bs_stop_in_debugger(void); // panic 和断言失败共用的调试器停点
// std.diag.expect 的 #expect：失败时打出原文（和两边的值），返回 code（error.expect_failed）。编译器直接调：切片拆成指针和长度，错误按名字表打名字
bs_err bs_expect(bool ok, bs_err code, const char *text, const char *file, int line);
bs_err bs_expect_i64(bool ok, bs_err code, const char *text, int64_t l, const char *op, int64_t r, const char *file, int line);
bs_err bs_expect_u64(bool ok, bs_err code, const char *text, uint64_t l, const char *op, uint64_t r, const char *file, int line);
bs_err bs_expect_f64(bool ok, bs_err code, const char *text, double l, const char *op, double r, const char *file, int line);
bs_err bs_expect_bool(bool ok, bs_err code, const char *text, bool l, const char *op, bool r, const char *file, int line);
bs_err bs_expect_str(bool ok, bs_err code, const char *text, const uint8_t *lp, size_t ll, const char *op, const uint8_t *rp, size_t rl, const char *file, int line);
bs_err bs_expect_ptr(bool ok, bs_err code, const char *text, const void *l, const char *op, const void *r, const char *file, int line);
bs_err bs_expect_error_cmp(bool ok, bs_err code, const char *text, bs_err l, const char *op, bs_err r, const char *const *names, const char *file, int line);
// #expect_error(error.x, e)：got 是 e 的错误编号（0 是没出错），want 是 x 的
bs_err bs_expect_error(bool ok, bs_err code, const char *text, bs_err got, bs_err want, const char *const *names, const char *file, int line);

// ---------------------------------------------------------------- 标准输入输出（std.io 和 std.diag.runtime.streams）

bool bs_output_redirected(void); // 测试捕获或进程回调生效，C 的格式化输出也要走标准库

void bs_write_stdout(const uint8_t *ptr, size_t len); // 经 C 的 stdio：接到管道、文件时整块缓冲，要马上出去 bs_flush_stdout
void bs_flush_stdout(void);
void bs_flush_stderr(void);
void bs_write_stderr(const uint8_t *ptr, size_t len); // 先 flush 标准输出（交替着写保持先后）
// 标准输入由 std.io 提供，环境表入口由 std.sys.startup 提供。
ptrdiff_t bs_read_stdin(uint8_t *ptr, size_t len);
#ifndef _WIN32
char **bs_environ(void); // std.core.io.process：给 posix_spawnp 的环境变量表
#else
void *bs_environ(void);
#endif

// ---------------------------------------------------------------- 系统接口里和 C 库的布局有关的（std.core.io、math.time、concurrent.thread、mem.gpa）
// stat、目录、touch、偏移读写和映射的兼容入口由 std.sys.posix 导出。Windows 上走 Win32。
#ifndef _WIN32
typedef struct BsStat {
    uint64_t size;
    int64_t mtime_ns; // 最后改的时间（1970 年起的纳秒）
    uint32_t mode; // st_mode
    uint32_t reserved;
} BsStat;
int bs_stat_path(const char *path, BsStat *out); // 0 成功，失败 -1（看 errno）
int bs_touch_path(const char *path, const int64_t *at); // at 是 Unix 时间（纳秒），NULL 是现在
void *bs_dir_open(const char *path); // 失败 null
const char *bs_dir_next(void *dir, int32_t *is_dir); // 下一项的名字（含 . 和 ..），null 时 errno 为 0 表示读完，否则出错
void bs_dir_close(void *dir);
// std.core.time 的 POSIX 实现保留原来的时钟入口。
uint64_t bs_monotonic_ns(void); // CLOCK_MONOTONIC
int64_t bs_unix_time(void); // time()
int32_t bs_local_offset(int64_t t); // 本地时区在时刻 t 比 UTC 早几秒
// std.sys.posix 提供的兼容入口，按目标选择系统符号。
void bs_sleep_ns(uint64_t ns); // 被信号打断时接着睡剩下的
void *bs_mmap(void *addr, size_t len, int32_t prot, int32_t flags, int32_t fd, int64_t off); // 失败是 MAP_FAILED（-1）
ptrdiff_t bs_pread(int32_t fd, void *buf, size_t n, int64_t off);
ptrdiff_t bs_pwrite(int32_t fd, const void *buf, size_t n, int64_t off);
#endif

// ---------------------------------------------------------------- 哈希（#hash、@derive(.hash)、std 的容器；syntax.md 第 5.2 节）
// 定长的值的哈希直接生成在 IR 里（乘法折叠，codegen/emit_ir.cpp 的 hash）；这里是种子和按内容的那个。
// 种子每个进程随机（防碰撞攻击，std.md 第 5 节），测试里固定（bs_test_init）
extern uint64_t bs_hash_seed;
uint64_t bs_hash_bytes(const void *p, size_t n); // []const u8 的 #hash：std/core/hash/rapid.bsl 导出
