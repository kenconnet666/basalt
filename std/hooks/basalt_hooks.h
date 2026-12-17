// 钩子的宏（docs/std.md 第 9.1 节）：生成的 basalt_std.h 末尾 include 它，包里的 C / C++ 源文件不用自己 include。
// 断言、错误返回追踪、Tracy 区段；背后是运行时（std.diag.runtime 这些导出的）函数和 Tracy 的 C 接口
#ifndef BASALT_HOOKS_H
#define BASALT_HOOKS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// 运行时里的（每个 basalt 程序都链着）
__attribute__((noreturn)) void bs_panic(const char *msg, const char *file, int line);
void bs_err_trace(bool begin, const char *file, int line, const char *func);

// 断言：不成立时 panic（和 basalt 的 #panic 一样：打调用栈，测试里算这个测试失败）。release 档也查
#define BS_C_ASSERT(cond) ((cond) ? (void)0 : bs_panic("assertion failed: " #cond, __FILE__, __LINE__))

// 错误返回追踪（debug 档 main 返回错误时打出整条路径）：库里出错的起点 / 往上交的地方
#define BS_ERR_TRACE_BEGIN() bs_err_trace(true, __FILE__, __LINE__, __func__)
#define BS_ERR_TRACE() bs_err_trace(false, __FILE__, __LINE__, __func__)

// Tracy 的区段（basalt build --profile 时包里的 C / C++ 源文件带着 BS_PROFILE 编）：写在块里，块结束时自己关
// （C 用 clang 的 cleanup 属性，C++ 用析构）；不开 --profile 时什么都不做
#define BS_CAT2(a, b) a##b
#define BS_CAT(a, b) BS_CAT2(a, b)
#ifdef BS_PROFILE
typedef struct bs_zone_ctx { uint32_t id; int32_t active; } bs_zone_ctx; // 同 TracyC.h 的 ___tracy_c_zone_context
uint64_t ___tracy_alloc_srcloc_name(uint32_t line, const char *source, size_t source_len, const char *function, size_t function_len,
                                    const char *name, size_t name_len, uint32_t color);
bs_zone_ctx ___tracy_emit_zone_begin_alloc(uint64_t srcloc, int32_t active);
void ___tracy_emit_zone_end(bs_zone_ctx ctx);
static inline size_t bs_zone_len_(const char *s) {
    size_t n = 0;
    while (s[n]) n++;
    return n;
}
static inline bs_zone_ctx bs_zone_begin_(const char *name, const char *file, const char *func, int line) {
    uint64_t loc = ___tracy_alloc_srcloc_name((uint32_t)line, file, bs_zone_len_(file), func, bs_zone_len_(func), name, bs_zone_len_(name), 0);
    return ___tracy_emit_zone_begin_alloc(loc, 1);
}
static inline void bs_zone_end_(bs_zone_ctx *z) { ___tracy_emit_zone_end(*z); }
#ifdef __cplusplus
}
struct bs_zone_scope {
    bs_zone_ctx z;
    bs_zone_scope(const char *name, const char *file, const char *func, int line) : z(bs_zone_begin_(name, file, func, line)) {}
    ~bs_zone_scope() { bs_zone_end_(&z); }
};
#define BS_ZONE(name) bs_zone_scope BS_CAT(bs_zone_, __LINE__)(name, __FILE__, __func__, __LINE__)
extern "C" {
#else
#define BS_ZONE(name) __attribute__((cleanup(bs_zone_end_))) bs_zone_ctx BS_CAT(bs_zone_, __LINE__) = bs_zone_begin_(name, __FILE__, __func__, __LINE__)
#endif
#else
#define BS_ZONE(name) ((void)0)
#endif

#ifdef __cplusplus
}
#endif
#endif
