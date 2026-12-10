// 和 main.bsl 一起编的 C：调 basalt export 的函数（结构体按值进出：SysV 拆成两个 SSE 寄存器、Win64 传地址 + sret）
typedef struct { double x, y; } Vec2;

extern Vec2 cpkg_scale(Vec2 v, float k);
extern int cpkg_sum3(int a, int b, int c);
extern unsigned char cpkg_small(unsigned char a);

Vec2 shim_twice(Vec2 v) { return cpkg_scale(v, (float)SHIM_FACTOR); }
int shim_sum(void) { return cpkg_sum3(1, 2, 3) + cpkg_small(250); }
