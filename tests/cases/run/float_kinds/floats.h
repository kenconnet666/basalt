#pragma once

typedef struct { _Float16 x, y, z, w; } fk_half4;
typedef struct { _Float16 h; float f; } fk_half_float;
typedef struct { long double v; } fk_ld_box;
typedef struct { __float128 v; } fk_q_box;
typedef struct { __bf16 a, b; } fk_bf_pair;

_Float16 fk_half_add(_Float16 a, _Float16 b);
__bf16 fk_bf_twice(__bf16 a);
long double fk_ld_mul(long double a, long double b);
__float128 fk_q_div(__float128 a, __float128 b);
fk_half4 fk_half4_scale(fk_half4 v, _Float16 k);
fk_half_float fk_hf_swap(fk_half_float v);
fk_ld_box fk_ld_box_neg(fk_ld_box b);
fk_q_box fk_q_box_add(fk_q_box a, fk_q_box b);
fk_bf_pair fk_bf_pair_sum(fk_bf_pair p);
long double fk_ld_sum(long double a, double b, long double c, float d, long double e, int f, __float128 g);
long double fk_ld_apply(long double (*f)(long double, int), long double x);
__float128 fk_q_apply(__float128 (*f)(__float128), __float128 x);
fk_half4 fk_half4_apply(fk_half4 (*f)(fk_half4), fk_half4 v);
fk_ld_box fk_box_apply(fk_ld_box (*f)(fk_ld_box), fk_ld_box b);
