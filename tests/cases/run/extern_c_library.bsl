// #output: 7 2.50 basalt 5
// #not: wasm32（没有 C 库）
// 程序自己声明的 C 函数不在标准库带着的那几样里（printf、abs、qsort……）：自动链系统的 C 库，不用建包写 "libc": true
extern fn printf(format: [*:0]const u8, ...) i32;
extern fn fflush(file: ?*anyopaque) i32;
extern fn labs(n: isize) isize;

pub fn main() void {
    _ = printf("%d %.2f %s %d\n", 7 as i32, 2.5 as f64, "basalt" as [*:0]const u8, labs(-5) as i32);
    _ = fflush(null);
}
