// 照生成的 lay.h 量：大小、对齐、每个字段的位置；再按值传、读句柄、用枚举的值
#include "lay.h"

#define SIZE(T) {#T " size", sizeof(lay_main_##T)}, {#T " align", _Alignof(lay_main_##T)}
#define AT(T, f) {#T "." #f, offsetof(lay_main_##T, f)}

// 第 i 样：名字，多大 / 在哪写进 at；没有了是 NULL
const char *measured(size_t i, size_t *at) {
    static const struct { const char *what; size_t at; } all[] = {
        SIZE(Node), AT(Node, next), AT(Node, prev), AT(Node, v),
        SIZE(Ping), AT(Ping, other), AT(Ping, n),
        SIZE(Pong), AT(Pong, other), AT(Pong, by), AT(Pong, tail),
        SIZE(Plain), AT(Plain, a), AT(Plain, b), AT(Plain, c), AT(Plain, d),
        SIZE(Packed), AT(Packed, a), AT(Packed, b), AT(Packed, c),
        SIZE(Lined), AT(Lined, a), AT(Lined, b), AT(Lined, c),
        SIZE(Cache), AT(Cache, a), AT(Cache, b),
        SIZE(Grid), AT(Grid, m), AT(Grid, n), AT(Grid, p),
        SIZE(Maybe), AT(Maybe, a), AT(Maybe, b), AT(Maybe, c), AT(Maybe, d), AT(Maybe, e),
        SIZE(Views), AT(Views, s), AT(Views, t), AT(Views, u), AT(Views, v), AT(Views, w),
        SIZE(Uses), AT(Uses, k), AT(Uses, s), AT(Uses, f), AT(Uses, i), AT(Uses, z),
        SIZE(Calls), AT(Calls, f), AT(Calls, g), AT(Calls, x),
        SIZE(Pair), AT(Pair, t), AT(Pair, k),
        SIZE(Mixed), AT(Mixed, a), AT(Mixed, b), AT(Mixed, v), AT(Mixed, c),
        SIZE(Words), AT(Words, new_), AT(Words, class_), AT(Words, int_),
    };
    if (i >= sizeof all / sizeof *all) return NULL;
    *at = all[i].at;
    return all[i].what;
}

// 按值传、读句柄、用枚举的值
uint64_t used(size_t i) {
    lay_main_Plain p = {.b = 1};
    lay_main_Shape s = {.tag = 2, .payload.rect = {.b = 2}};
    bs_opt_u32 three = {3, true}, none = {0};
    lay_main_Plain zero = {0};
    lay_main_Shape dot = {0};
    switch (i) {
    case 0: return sum(p, s, three).value;
    case 1: return lay_main_Kind_large;
    case 2: return (uint64_t)(int64_t)lay_main_Signed_down;
    case 3: return lay_main_Far_high;
    case 4: return hidden_count(hidden());
    default: return sum(p, dot, none).has + !sum(zero, dot, none).has;
    }
}
