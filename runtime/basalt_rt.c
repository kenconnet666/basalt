// basalt 的运行时里还是 C 的部分（接口在 basalt_rt.h；别的都在 std 里，docs/toolchain.md 第 3 节的清单）：
// 认不得映像格式的目标（macOS、s390x）上 libbacktrace 的符号化、aarch64 的 CPU 特性、
// x86_64 以外的有栈协程切换、热重载（BS_HOT）。进程内的 clang 编好（按内容缓存）、和程序一起链。
#ifndef _WIN32
#define _GNU_SOURCE // dladdr、getauxval 这些（要在所有系统头文件之前）
#define _FILE_OFFSET_BITS 64 // 32 位的 glibc 上也是 64 位的 off_t、time_t（64 位系统和 musl 默认如此）
#define _TIME_BITS 64
#endif
#include "basalt_rt.h"

#include <errno.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef _WIN32
#include <sys/mman.h>
#include <unistd.h>
#endif
#ifdef _WIN32
#include <direct.h>
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#endif

#if BS_HOT
static void bs_hot_start(void);
#endif

// std.sys.startup 准备好参数、哈希种子、标准流，装好崩溃处理（std.diag.runtime.crash）以后调。这里只剩热重载
void bs_platform_init(void) {
#if BS_HOT
    setvbuf(stdout, nullptr, _IONBF, 0); // 一边跑一边看：输出重定向到文件时也马上写出去
    bs_hot_start();                      // basalt run --hot 编的：起等补丁的线程（文件末尾）
#endif
}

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

// ---------------------------------------------------------------- CPU 特性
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


// ---------------------------------------------------------------- 有栈协程的栈和切换（std.co.Coroutine，std.md 第 3.2 节）
// 自己写，参考 minicoro、boost.context：切换把被调用方保存的寄存器压在当前的栈上、只换 rsp（Win64 另外存 xmm6～15、
// TEB 里的栈范围和 FiberData——C++ 异常、SEH 展开看它们）；MXCSR 和 x87 控制字也存（是被调用方保存的）。
// 第一次切进去时弹出来的是 bs_ctx_make 排好的样子：ret 到跳板 bs_ctx_start，它调 fn(arg)（fn 不返回）。
// 跳板带展开信息：Linux 的 .cfi_undefined rip、Windows 的 SEH（它的“返回地址”是 0），调试器、panic 的回溯到这里停。

void bs_ctx_start(void);

#if defined(__aarch64__)
// AArch64（AAPCS64）：被调用方保存的是 x19～x28、x29（帧指针）、x30（返回地址）、d8～d15 和 FPCR；Windows 另外存 TEB（x18 指着）里的
// 栈范围、FiberData 和栈的保证量（同 x64 那份）。切换的帧从低到高：x19～x30、d8～d15、FPCR（+ 一格空的）、[Windows：StackBase、StackLimit、
// DeallocationStack、FiberData、GuaranteedStackBytes，+ 一格空的]。第一次切进去 ret 到跳板 bs_ctx_start（x19 = fn，x20 = arg，x29 = 0：回溯到这里停）。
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
#define BS_CTX_FRAME "224"
#define BS_CTX_WORDS 28
#define BS_TEB_SAVE(base) \
    "  ldr x9, [x18, #0x08]\n  ldr x10, [x18, #0x10]\n  stp x9, x10, [" base ", #176]\n" \
    "  ldr x9, [x18, #0x1478]\n  ldr x10, [x18, #0x20]\n  stp x9, x10, [" base ", #192]\n" \
    "  ldr x9, [x18, #0x1748]\n  str x9, [" base ", #208]\n"
#define BS_TEB_LOAD(base) \
    "  ldp x9, x10, [" base ", #176]\n  str x9, [x18, #0x08]\n  str x10, [x18, #0x10]\n" \
    "  ldp x9, x10, [" base ", #192]\n  str x9, [x18, #0x1478]\n  str x10, [x18, #0x20]\n" \
    "  ldr x9, [" base ", #208]\n  str x9, [x18, #0x1748]\n"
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
// 176～215 TEB 的五格（Windows：StackBase、StackLimit、DeallocationStack、FiberData、GuaranteedStackBytes），再一格垫成 16 的倍数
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
        BS_ASM_END("bs_ctx_start"));

void *bs_ctx_make(const BsStack *st, uint8_t *at, void (*fn)(void *), void *arg) {
    uintptr_t top = (uintptr_t)at & ~(uintptr_t)15;
    (void)st; // 只有 Windows 的两份用（TEB 里的栈范围）
    uint64_t *s = (uint64_t *)top - BS_CTX_WORDS;
    memset(s, 0, BS_CTX_WORDS * sizeof *s);
    s[0] = (uint64_t)(uintptr_t)fn; // x19
    s[1] = (uint64_t)(uintptr_t)arg; // x20
    s[11] = (uint64_t)(uintptr_t)bs_ctx_start; // x30：第一次切进来 ret 到跳板；x29（s[10]）是 0
#ifdef _WIN32
    NT_TIB *tib = (NT_TIB *)NtCurrentTeb();
    s[22] = (uint64_t)((uintptr_t)st->lo + st->size); // StackBase
    s[23] = (uint64_t)(uintptr_t)st->limit; // StackLimit：提交到哪（按需提交，内核往下挪保护页时改它）
    s[24] = (uint64_t)(uintptr_t)st->base; // DeallocationStack：保留的起点
    s[25] = (uint64_t)(uintptr_t)tib->FiberData;
    s[26] = (uint64_t)st->guarantee; // GuaranteedStackBytes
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
        ".size bs_ctx_start, .-bs_ctx_start\n");

void *bs_ctx_make(const BsStack *st, uint8_t *at, void (*fn)(void *), void *arg) {
    uintptr_t top = (uintptr_t)at & ~(uintptr_t)15;
    (void)st; // 只有 Windows 的两份用（TEB 里的栈范围）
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
        ".size bs_ctx_start, .-bs_ctx_start\n");

void *bs_ctx_make(const BsStack *st, uint8_t *at, void (*fn)(void *), void *arg) {
    uintptr_t top = (uintptr_t)at & ~(uintptr_t)15;
    (void)st; // 只有 Windows 的两份用（TEB 里的栈范围）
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
        ".size bs_ctx_start, .-bs_ctx_start\n");

void *bs_ctx_make(const BsStack *st, uint8_t *at, void (*fn)(void *), void *arg) {
    uintptr_t top = (uintptr_t)at & ~(uintptr_t)15;
    (void)st; // 只有 Windows 的两份用（TEB 里的栈范围）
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
        ".size bs_ctx_start, .-bs_ctx_start\n");

void *bs_ctx_make(const BsStack *st, uint8_t *at, void (*fn)(void *), void *arg) {
    uintptr_t top = (uintptr_t)at & ~(uintptr_t)15;
    (void)st; // 只有 Windows 的两份用（TEB 里的栈范围）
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
        ".set pop\n");

void *bs_ctx_make(const BsStack *st, uint8_t *at, void (*fn)(void *), void *arg) {
    uintptr_t top = (uintptr_t)at & ~(uintptr_t)15;
    (void)st; // 只有 Windows 的两份用（TEB 里的栈范围）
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
        ".size bs_ctx_start, .-bs_ctx_start\n");

void *bs_ctx_make(const BsStack *st, uint8_t *at, void (*fn)(void *), void *arg) {
    uintptr_t top = (uintptr_t)at & ~(uintptr_t)15;
    (void)st; // 只有 Windows 的两份用（TEB 里的栈范围）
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
        ".size bs_ctx_start, .-bs_ctx_start\n");

void *bs_ctx_make(const BsStack *st, uint8_t *at, void (*fn)(void *), void *arg) {
    uintptr_t top = (uintptr_t)at & ~(uintptr_t)15;
    (void)st; // 只有 Windows 的两份用（TEB 里的栈范围）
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
// x86_64 的切换在 std/core/context*.bsl（basalt 的裸函数）
#endif

#if !defined(__x86_64__) // x86_64 的在 std/core/context*.bsl
uint8_t *bs_ctx_stack_limit(void *sp) {
#if defined(_WIN32) && defined(__aarch64__)
    return (uint8_t *)(uintptr_t)((uint64_t *)sp)[23];
#else
    (void)sp;
    return nullptr;
#endif
}
#endif

// ASan 在 macOS 上默认报完 abort（退出码 134）；同别的平台退出码是 1（用例照它查）。不开 ASan 时没人读它
#if defined(__APPLE__)
[[gnu::used, gnu::visibility("default")]] const char *__asan_default_options(void) { return "abort_on_error=0"; }
#endif

// 覆盖率的数据：profile 运行时（-fprofile-instr-generate）的强定义盖掉这个空的。它平时在 atexit 里写，panic 不跑 atexit，
// std.diag.runtime 的 bs_exit_now 自己写
[[gnu::weak]] int __llvm_profile_write_file(void) { return 0; }

#if BS_HOT
// 整个文件读进来（malloc 的，至少 1 字节）；读不了是空指针（热重载读补丁的请求）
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
#endif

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
    fputs(text, f); // 补丁应答写到文件，不经过控制台重定向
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
