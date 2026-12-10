// basalt 的运行时（docs/syntax.md 第 21 节）：生成的 C 都 include 它；实现在 basalt_rt.c，和程序一起编、一起链。
// 检查（越界、移位位数、as 装不下）在开发档开、release 档 -DBS_CHECKS=0 关；除以 0 所有档都查（第 2.2 节）。
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifndef BS_CHECKS
#define BS_CHECKS 1
#endif

// 运行时报错的位置：带 #line 时 __FILE__ / __LINE__ 就是 .bsl 的
#define BS_HERE __FILE__, __LINE__
// 检查、除法这些小函数：没有调试信息、-O0 也内联进调用的地方——单步时直接跨过去，调用栈里没有它们这一层，
// 出事时停在 .bsl 的那一行（syntax.md 第 21.1 节）
#define BS_HELPER static inline __attribute__((nodebug, always_inline))

// 错误码（syntax.md 第 10 节）：0 是没错；程序里的错误按名字编号，生成在 bs_errors.h
typedef uint16_t bs_err;

// ---------------------------------------------------------------- 基本类型的切片、可选、错误联合（[]T、[]const T、?T、E!T）

#define BS_BASIC_TYPES(X) X(u8, uint8_t) X(u16, uint16_t) X(u32, uint32_t) X(u64, uint64_t) X(i8, int8_t) X(i16, int16_t) X(i32, int32_t) \
    X(i64, int64_t) X(usize, size_t) X(isize, ptrdiff_t) X(f32, float) X(f64, double) X(bool, bool)
#define BS_DEF_SLICES_(tag, T)                                                                                                         \
    typedef struct { T *ptr; size_t len; } bs_slice_##tag;                                                                           \
    typedef struct { const T *ptr; size_t len; } bs_slice_const_##tag;                                                               \
    typedef struct { bool has; T value; } bs_opt_##tag;                                                                              \
    typedef struct { T value; bs_err err; } bs_res_##tag;
BS_BASIC_TYPES(BS_DEF_SLICES_)
#undef BS_DEF_SLICES_

// 分配器（std.md 第 9 节）：std.mem.Allocator 接口在 C 里就是它（syntax.md 第 12.1、17.7 节，编译器认）：接口值 { ctx, vt }，
// 函数表的槽按接口里写的顺序（free 是 C 库的名字，生成的 C 里叫 free_）；释放时给回大小和对齐
typedef struct bs_Allocator_VTable {
    uint8_t *(*alloc)(void *ctx, size_t size, size_t align);
    bool (*resize)(void *ctx, uint8_t *p, size_t old_size, size_t new_size, size_t align);
    void (*free_)(void *ctx, uint8_t *p, size_t size, size_t align);
} bs_Allocator_VTable;
typedef struct bs_Allocator {
    void *ctx;
    const bs_Allocator_VTable *vt;
} bs_Allocator;
uint8_t *bs_alloc(bs_Allocator a, size_t size, size_t align); // 失败返回 nullptr
void bs_free(bs_Allocator a, uint8_t *p, size_t size, size_t align);
bs_Allocator bs_c_allocator(void);    // 系统的 malloc（以后换 mimalloc）
bs_Allocator bs_test_allocator(void); // 调试分配器：测试之间查泄漏（打出分配处的 .bsl 行）、重复释放、大小对不上
// #fn_box 的上下文（syntax.md 第 13.3 节）：前面放 16 个字节的头（大小、对齐），#fn_free 只拿到 ctx 也知道放多少；要不到是 nullptr
void *bs_fn_box(bs_Allocator a, size_t size, size_t align);
void bs_fn_free(bs_Allocator a, void *ctx);

// []const u8 的 ==：比内容（syntax.md 第 8 节）
static inline bool bs_str_eq(bs_slice_const_u8 a, bs_slice_const_u8 b) {
    return a.len == b.len && (a.len == 0 || memcmp(a.ptr, b.ptr, a.len) == 0);
}

// 字符串字面量："abc" → []const u8
#define BS_STR(lit) ((bs_slice_const_u8){ (const uint8_t *)(lit), sizeof(lit) - 1 })
// 以 0 结尾的 C 字符串 → []const u8（#error_name、C 库给的字符串）
static inline bs_slice_const_u8 bs_cstr(const char *s) {
    return (bs_slice_const_u8){ (const uint8_t *)s, strlen(s) };
}

// ---------------------------------------------------------------- panic 和初始化（basalt_rt.c）

[[noreturn]] void bs_panic(const char *msg, const char *file, int line);
[[noreturn]] void bs_panic_bytes(const uint8_t *ptr, size_t len, const char *file, int line); // #panic(msg)
[[noreturn]] void bs_panic_index(size_t i, size_t len, const char *file, int line);
[[noreturn]] void bs_panic_slice(size_t lo, size_t hi, size_t len, const char *file, int line);
[[noreturn]] void bs_panic_same_len(size_t a, size_t b, const char *file, int line);
void bs_rt_init(int argc, char **argv);

// 错误返回追踪（第 10.2 节）：出错离开时记下位置（begin：error.x 的起点，重新记）；main 返回了错误时打出错误名和整条路径，返回退出码 1
void bs_err_trace(bool begin, const char *file, int line, const char *func);
int bs_report_error(bs_err e, const char *const *names);

// basalt test（build.md 第 3 节）：生成的 main 把测试表交给 bs_test_main；测试里 panic 时跳回来，这个测试算失败、后面的照跑
typedef struct BsTest {
    const char *name;
    bs_err (*fn)(void);
    const char *file;
    int line;
    bs_err (*each)(size_t); /* 表测试 test "…" for (cases)：fn 是空的，按组跑 each(0..cases)，每组单独报（名字后面带 [第几组]） */
    uint32_t cases;
} BsTest;
int bs_test_main(const BsTest *tests, uint32_t count, int argc, char **argv, const char *const *error_names);
// basalt bench：每个先跑一遍预热，再重复到约 0.5 秒（BASALT_BENCH_TIME 改，单位秒），打每次的平均时间
int bs_bench_main(const BsTest *benches, uint32_t count, int argc, char **argv, const char *const *error_names);
// #expect：失败时打出原文（和两边的值），返回 code（error.expect_failed）。编译器直接调：切片拆成指针和长度（不按 C 的结构体传），
// 错误按名字表打名字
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
#if BS_CHECKS
#define BS_ERR_TRACE(begin, func) bs_err_trace((begin), BS_HERE, (func))
#define BS_UNREACHABLE() bs_panic("reached unreachable code", BS_HERE)
#else
#define BS_ERR_TRACE(begin, func) ((void)0)
#define BS_UNREACHABLE() __builtin_unreachable()
#endif

// std.io 的标准输出、标准错误（不带缓冲）、标准输入，std.fmt 的浮点
void bs_write_stdout(const uint8_t *ptr, size_t len);
void bs_write_stderr(const uint8_t *ptr, size_t len);
ptrdiff_t bs_read_stdin(uint8_t *ptr, size_t len);
size_t bs_format_float(uint8_t *buf, size_t cap, double v, uint32_t bits, int32_t precision);
bool bs_parse_f64(const uint8_t *s, size_t len, double *out);
// io.print / println 的临时做法（第一批；第四批换成 std.fmt）
void bs_print_bytes(int fd, const uint8_t *ptr, size_t len);
void bs_print_i64(int fd, int64_t v);
void bs_print_u64(int fd, uint64_t v);
void bs_print_f64(int fd, double v, uint32_t bits);
void bs_print_bool(int fd, uint8_t v);
// 插值里写了格式的洞（{n:>8}、{n:08}、{n:x}、{avg:.2}、{s:.3}，syntax.md 第 15 节）：编译器把格式拆成常量的 BsSpec 传指针
typedef struct BsSpec {
    uint32_t fill;     // 填充的字符（码点），没写是空格
    int32_t width;     // 最少宽度（按字节计）
    int32_t precision; // 浮点的小数位、字符串最多写几个字节；-1 是没写
    uint8_t align;     // '<' '>' '^'，0 是没写（数靠右、字符串靠左）
    uint8_t plus;      // 正数也写 +
    uint8_t zero;      // 宽度不够时在符号后面补 0
    uint8_t radix;     // 'x' 'X' 'b' 'o'，0 是十进制
} BsSpec;
void bs_print_fmt_int(int fd, uint64_t v, uint8_t is_signed, const BsSpec *spec);
void bs_print_fmt_f64(int fd, double v, uint32_t bits, const BsSpec *spec);
void bs_print_fmt_str(int fd, const uint8_t *ptr, size_t len, const BsSpec *spec);

// ---------------------------------------------------------------- 下标和切片的检查

BS_HELPER size_t bs_check_index(size_t i, size_t len, const char *file, int line) {
#if BS_CHECKS
    if (i >= len) bs_panic_index(i, len, file, line);
#endif
    (void)file, (void)line, (void)len;
    return i;
}
#define BS_CHECK_INDEX(i, len) bs_check_index((i), (len), BS_HERE)

// for (xs, ys) |x, y|：几个序列要一样长（syntax.md 第 11 节）
BS_HELPER void bs_check_same_len(size_t a, size_t b, const char *file, int line) {
#if BS_CHECKS
    if (a != b) bs_panic_same_len(a, b, file, line);
#endif
    (void)a, (void)b, (void)file, (void)line;
}
#define BS_CHECK_SAME_LEN(a, b) bs_check_same_len((a), (b), BS_HERE)

// a[lo..hi]：查 lo <= hi <= len，返回 lo（lo、hi 已经是没有副作用的，生成的 C 保证）
BS_HELPER size_t bs_check_slice(size_t lo, size_t hi, size_t len, const char *file, int line) {
#if BS_CHECKS
    if (lo > hi || hi > len) bs_panic_slice(lo, hi, len, file, line);
#endif
    (void)file, (void)line, (void)len, (void)hi;
    return lo;
}
// x.?（第 9 节）：没有值时 debug 档停
BS_HELPER void bs_check_has(bool has, const char *file, int line) {
#if BS_CHECKS
    if (!has) bs_panic("unwrapped an empty optional ('.?')", file, line);
#endif
    (void)has, (void)file, (void)line;
}

BS_HELPER void *bs_check_ptr(const void *p, const char *file, int line) {
#if BS_CHECKS
    if (!p) bs_panic("unwrapped a null pointer ('.?')", file, line);
#endif
    (void)file, (void)line;
    return (void *)p;
}

// 读联合的变体（第 7 节）：不是当前的变体时 debug 档停
BS_HELPER void bs_check_tag(bool ok, const char *file, int line) {
#if BS_CHECKS
    if (!ok) bs_panic("read a union variant that isn't the active one", file, line);
#endif
    (void)ok, (void)file, (void)line;
}
#define BS_CHECK_TAG(tag, want) bs_check_tag((tag) == (want), BS_HERE)

#define BS_SLICE(T, base, len, lo, hi) ((T){ (base) + bs_check_slice((lo), (hi), (len), BS_HERE), (size_t)(hi) - (size_t)(lo) })

// ---------------------------------------------------------------- 整数运算（syntax.md 第 2.2 节）
// 除以 0 所有档都查；INT_MIN / -1 按回绕（商是 INT_MIN、余数是 0）；移位的位数 ≥ 位宽 debug 档停、release 档取模；
// 有符号数左移按无符号算再转回来（避开 C 的未定义行为）；窄整数的结果转回原来的类型

#define BS_INT_OPS_(tag, T, UT, BITS, SIGNED, MINV, MAXV)                                                                              \
    BS_HELPER T bs_div_##tag(T a, T b, const char *file, int line) {                                                              \
        if (b == 0) bs_panic("division by zero", file, line);                                                                         \
        if (SIGNED && b == (T)-1) return (T)((UT)0 - (UT)a);                                                                          \
        return (T)(a / b);                                                                                                            \
    }                                                                                                                                 \
    BS_HELPER T bs_rem_##tag(T a, T b, const char *file, int line) {                                                              \
        if (b == 0) bs_panic("division by zero", file, line);                                                                         \
        if (SIGNED && b == (T)-1) return 0;                                                                                           \
        return (T)(a % b);                                                                                                            \
    }                                                                                                                                 \
    BS_HELPER T bs_shl_##tag(T a, uint64_t n, const char *file, int line) {                                                       \
        if (BS_CHECKS && n >= BITS) bs_panic("shift amount is not smaller than the bit width", file, line);                           \
        return (T)((UT)a << (n & (BITS - 1)));                                                                                        \
    }                                                                                                                                 \
    BS_HELPER T bs_shr_##tag(T a, uint64_t n, const char *file, int line) {                                                       \
        if (BS_CHECKS && n >= BITS) bs_panic("shift amount is not smaller than the bit width", file, line);                           \
        return (T)(a >> (n & (BITS - 1))); /* 有符号的是算术右移（clang 在两个平台上都是） */                                            \
    }                                                                                                                                 \
    /* 饱和：a *| b、a <<| n（+| -| 用 clang 的 __builtin_elementwise_add_sat / sub_sat） */                                         \
    BS_HELPER T bs_mul_sat_##tag(T a, T b) {                                                                                          \
        T r;                                                                                                                          \
        if (!__builtin_mul_overflow(a, b, &r)) return r;                                                                              \
        return SIGNED && ((a < 0) != (b < 0)) ? (T)(MINV) : (T)(MAXV);                                                                \
    }                                                                                                                                 \
    BS_HELPER T bs_shl_sat_##tag(T a, uint64_t n) {                                                                                   \
        if (a == 0) return 0;                                                                                                         \
        T r = n < BITS ? (T)((UT)a << n) : 0;                                                                                         \
        if (n >= BITS || (T)(r >> n) != a) return SIGNED && a < 0 ? (T)(MINV) : (T)(MAXV);                                           \
        return r;                                                                                                                     \
    }
BS_INT_OPS_(i8, int8_t, uint8_t, 8, 1, INT8_MIN, INT8_MAX)
BS_INT_OPS_(i16, int16_t, uint16_t, 16, 1, INT16_MIN, INT16_MAX)
BS_INT_OPS_(i32, int32_t, uint32_t, 32, 1, INT32_MIN, INT32_MAX)
BS_INT_OPS_(i64, int64_t, uint64_t, 64, 1, INT64_MIN, INT64_MAX)
BS_INT_OPS_(isize, ptrdiff_t, size_t, 64, 1, PTRDIFF_MIN, PTRDIFF_MAX)
BS_INT_OPS_(u8, uint8_t, uint8_t, 8, 0, 0, UINT8_MAX)
BS_INT_OPS_(u16, uint16_t, uint16_t, 16, 0, 0, UINT16_MAX)
BS_INT_OPS_(u32, uint32_t, uint32_t, 32, 0, 0, UINT32_MAX)
BS_INT_OPS_(u64, uint64_t, uint64_t, 64, 0, 0, UINT64_MAX)
BS_INT_OPS_(usize, size_t, size_t, 64, 0, 0, SIZE_MAX)
#undef BS_INT_OPS_

// x as T 可能装不下时（第 2.1 节）：debug 档查，release 档直接截
BS_HELPER int64_t bs_fit_s(int64_t v, int64_t lo, int64_t hi, const char *file, int line) {
#if BS_CHECKS
    if (v < lo || v > hi) bs_panic("the value doesn't fit the target type of 'as'", file, line);
#endif
    (void)lo, (void)hi, (void)file, (void)line;
    return v;
}

BS_HELPER uint64_t bs_fit_u(uint64_t v, uint64_t hi, const char *file, int line) {
#if BS_CHECKS
    if (v > hi) bs_panic("the value doesn't fit the target type of 'as'", file, line);
#endif
    (void)hi, (void)file, (void)line;
    return v;
}

// 浮点 as 整数：NaN 变 0，越界饱和到最大 / 最小值（debug 档越界就停）——C 里直接转越界是未定义行为
#define BS_F2I_(tag, T, MINV, MAXV, LO, HI)                                                                                           \
    BS_HELPER T bs_f2i_##tag(double x, const char *file, int line) {                                                              \
        if (x != x) return 0;                                                                                                         \
        if (x < (LO) || x >= (HI)) {                                                                                                  \
            if (BS_CHECKS) bs_panic("the float is out of range for the target type of 'as'", file, line);                              \
            return x < (LO) ? (MINV) : (MAXV);                                                                                        \
        }                                                                                                                             \
        return (T)x;                                                                                                                  \
    }
BS_F2I_(i8, int8_t, INT8_MIN, INT8_MAX, -128.0, 128.0)
BS_F2I_(i16, int16_t, INT16_MIN, INT16_MAX, -32768.0, 32768.0)
BS_F2I_(i32, int32_t, INT32_MIN, INT32_MAX, -2147483648.0, 2147483648.0)
BS_F2I_(i64, int64_t, INT64_MIN, INT64_MAX, -9223372036854775808.0, 9223372036854775808.0)
BS_F2I_(isize, ptrdiff_t, PTRDIFF_MIN, PTRDIFF_MAX, -9223372036854775808.0, 9223372036854775808.0)
BS_F2I_(u8, uint8_t, 0, UINT8_MAX, -0.99999999999999989, 256.0)
BS_F2I_(u16, uint16_t, 0, UINT16_MAX, -0.99999999999999989, 65536.0)
BS_F2I_(u32, uint32_t, 0, UINT32_MAX, -0.99999999999999989, 4294967296.0)
BS_F2I_(u64, uint64_t, 0, UINT64_MAX, -0.99999999999999989, 18446744073709551616.0)
BS_F2I_(usize, size_t, 0, SIZE_MAX, -0.99999999999999989, 18446744073709551616.0)
#undef BS_F2I_

// ---------------------------------------------------------------- 哈希（#hash、@derive(.hash)、std 的容器；syntax.md 第 5.2 节）
// 乘法折叠（128 位的积高低两半异或，同 wyhash / rapidhash 的思路）。种子每个进程随机（防碰撞攻击，std.md 第 5 节），测试里固定（bs_test_main）
extern uint64_t bs_hash_seed;

BS_HELPER uint64_t bs_mix64(uint64_t a, uint64_t b) {
    unsigned __int128 r = (unsigned __int128)a * b;
    return (uint64_t)r ^ (uint64_t)(r >> 64);
}

BS_HELPER uint64_t bs_hash_u64(uint64_t x) {
    return bs_mix64(x ^ bs_hash_seed, 0x8bb84b93962eacc9ull);
}

BS_HELPER uint64_t bs_hash_f64(double x) {
    if (x == 0) x = 0; /* -0.0 和 0.0 相等，哈希也要一样 */
    uint64_t u;
    __builtin_memcpy(&u, &x, sizeof u);
    return bs_hash_u64(u);
}

BS_HELPER uint64_t bs_hash_mix(uint64_t h, uint64_t x) {
    return bs_mix64(h ^ x, 0x4b33a62ed433d4a3ull);
}

uint64_t bs_hash_bytes(const void *p, size_t n); /* 按内容：[]const u8 的 #hash（basalt_rt.c） */
