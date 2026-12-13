#include "floats.h"

_Float16 fk_half_add(_Float16 a, _Float16 b) { return a + b; }
__bf16 fk_bf_twice(__bf16 a) { return (__bf16)((float)a * 2.0f); }
long double fk_ld_mul(long double a, long double b) { return a * b; }
__float128 fk_q_div(__float128 a, __float128 b) { return a / b; }

fk_half4 fk_half4_scale(fk_half4 v, _Float16 k) {
    fk_half4 r = { v.x * k, v.y * k, v.z * k, v.w * k };
    return r;
}

fk_half_float fk_hf_swap(fk_half_float v) {
    fk_half_float r = { (_Float16)v.f, (float)v.h };
    return r;
}

fk_ld_box fk_ld_box_neg(fk_ld_box b) {
    fk_ld_box r = { -b.v };
    return r;
}

fk_q_box fk_q_box_add(fk_q_box a, fk_q_box b) {
    fk_q_box r = { a.v + b.v };
    return r;
}

fk_bf_pair fk_bf_pair_sum(fk_bf_pair p) {
    fk_bf_pair r = { (__bf16)((float)p.a + (float)p.b), p.b };
    return r;
}

long double fk_ld_sum(long double a, double b, long double c, float d, long double e, int f, __float128 g) {
    return a + b + c + d + e + f + (long double)g;
}

long double fk_ld_apply(long double (*f)(long double, int), long double x) { return f(x, 3) + 1; }
__float128 fk_q_apply(__float128 (*f)(__float128), __float128 x) { return f(x) * 2; }
fk_half4 fk_half4_apply(fk_half4 (*f)(fk_half4), fk_half4 v) { return f(v); }
fk_ld_box fk_box_apply(fk_ld_box (*f)(fk_ld_box), fk_ld_box b) { return f(b); }
