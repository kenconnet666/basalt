// 和 main.bsl 一起编的 C：调 basalt export 的函数（结构体按值进出：SysV 拆成两个 SSE 寄存器、Win64 传地址 + sret）；
// 原型和 Vec2 的定义在 basalt 生成的头文件里（syntax.md 第 17.6 节）
#include "cpkg.h"

cpkg_main_Vec2 shim_twice(cpkg_main_Vec2 v) { return cpkg_scale(v, (float)SHIM_FACTOR); } // 结构体的 C 名字照 basalt 的符号名
int shim_sum(void) { return cpkg_sum3(1, 2, 3) + cpkg_small(250); }

// 向量按值进出（ext_vector_type，同 basalt 的 #Vector）：C 调 basalt、basalt 调 C
typedef float shim_v4 __attribute__((ext_vector_type(4)));
typedef int shim_i8 __attribute__((ext_vector_type(8)));
shim_v4 shim_vmix(shim_v4 a, shim_v4 b, float t) { return a + (b - a) * t; }
int shim_vdot8(shim_i8 a, shim_i8 b) {
    shim_i8 p = a * b;
    int s = 0;
    for (int i = 0; i < 8; i++) s += p[i];
    return s;
}
float shim_vcall(void) {
    bs_vec4_f32 v = cpkg_vscale((bs_vec4_f32){ 1, 2, 3, 4 }, 0.5f);
    return v.x + v.y + v.z + v.w;
}
