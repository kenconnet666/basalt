// 和 main.bsl 一起编的 C：调 basalt export 的函数（结构体按值进出：SysV 拆成两个 SSE 寄存器、Win64 传地址 + sret）；
// 原型和 Vec2 的定义在 basalt 生成的头文件里（syntax.md 第 17.6 节）
#include "cpkg.h"

cpkg_main_Vec2 shim_twice(cpkg_main_Vec2 v) { return cpkg_scale(v, (float)SHIM_FACTOR); } // 结构体的 C 名字照 basalt 的符号名
int shim_sum(void) { return cpkg_sum3(1, 2, 3) + cpkg_small(250); }
