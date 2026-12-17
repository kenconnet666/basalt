// basalt 的运行时里还是 C 的部分（接口在 basalt_rt.h；别的都在 std 里，docs/toolchain.md 第 3 节的清单）：
// 认不得映像格式的目标（macOS、s390x）上 libbacktrace 的符号化，覆盖率数据的空定义、macOS 上 ASan 的选项。进程内的 clang 编好（按内容缓存）、和程序一起链。
#include "basalt_rt.h"

#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <unistd.h>
#endif

// ---------------------------------------------------------------- 符号化（panic 的调用栈、崩溃报告、分配器记分配处，std.md 第 7 节）
// 能认映像格式的目标上是 std.diag.sym.rt（basalt 写的 PDB / DWARF 读取，BS_SYM_BSL）；认不得的（macOS、s390x）和 JIT 用这里的 libbacktrace。

static_assert(offsetof(BsFrameInfo, file) == 256 && offsetof(BsFrameInfo, line) == 768 && sizeof(BsFrameInfo) == 772, "BsFrameInfo must match std.diag.runtime.frames");

#ifndef BS_SYM_BSL
#include "third_party/libbacktrace/backtrace.h"

static atomic_flag bs_bt_lock = ATOMIC_FLAG_INIT; // libbacktrace 的状态第一次用时才建：一次一个线程（自旋，符号化不常用）

static void bs_bt_error(void *data, const char *msg, int errnum) {
    (void)data, (void)msg, (void)errnum;
}

static struct backtrace_state *bs_bt_state(void) {
    static struct backtrace_state *state;
    if (!state) state = backtrace_create_state(nullptr, 1, bs_bt_error, nullptr);
    return state;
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

// 调试信息里的路径是绝对的：在当前目录下面的显示成相对的，同 panic 报的位置
static void bs_trim_cwd(BsFrameInfo *out) {
    static char cwd[512];
    static size_t cwd_len;
    if (!cwd_len) {
#ifdef _WIN32
        DWORD n = GetCurrentDirectoryA(sizeof cwd, cwd); // 不用 CRT 的 getcwd：JIT 里它是解析不了的别名（_getcwd）
        if (!n || n >= sizeof cwd) return;
#else
        if (!getcwd(cwd, sizeof cwd - 1)) return;
#endif
        cwd_len = strlen(cwd);
    }
    if (strncmp(out->file, cwd, cwd_len) != 0) return;
    char sep = out->file[cwd_len]; // 前缀相同，这一个字节至少是结尾的 0
    if (sep == '/' || sep == '\\') memmove(out->file, out->file + cwd_len + 1, strlen(out->file + cwd_len + 1) + 1);
}

// 一个返回地址 → 函数、文件、行（取返回地址的前一个字节：落在调用的那一行）；只给最里面的一层
uint32_t bs_symbolize_frames(void *pc, BsFrameInfo *out, uint32_t max) {
    if (!max) return 0;
    while (atomic_flag_test_and_set_explicit(&bs_bt_lock, memory_order_acquire)) {}
    *out = (BsFrameInfo){ .func = "?" };
    struct backtrace_state *s = bs_bt_state();
    if (s) {
        uintptr_t at = (uintptr_t)pc - 1;
        backtrace_pcinfo(s, at, bs_symbolize_one, bs_bt_error, out);
        if (out->func[0] == '?') backtrace_syminfo(s, at, bs_symname, bs_bt_error, out); // 没有调试信息的：符号表里的名字
    }
    bs_trim_cwd(out);
    atomic_flag_clear_explicit(&bs_bt_lock, memory_order_release);
    return 1;
}
#endif

// ASan 在 macOS 上默认报完 abort（退出码 134）；同别的平台退出码是 1（用例照它查）。不开 ASan 时没人读它
#if defined(__APPLE__)
[[gnu::used, gnu::visibility("default")]] const char *__asan_default_options(void) { return "abort_on_error=0"; }
#endif

// 覆盖率的数据：profile 运行时（-fprofile-instr-generate）的强定义盖掉这个空的。它平时在 atexit 里写，panic 不跑 atexit，
// std.diag.runtime 的 bs_exit_now 自己写
[[gnu::weak]] int __llvm_profile_write_file(void) { return 0; }
