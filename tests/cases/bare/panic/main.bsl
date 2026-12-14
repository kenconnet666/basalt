// 裸机的 panic：消息和位置经 semihosting 打到标准错误，退出码同宿主上的 101
// #targets: thumbv6m-none, thumbv7em-none
// #exit: 101
// #output: panic: index 7 is out of bounds for length 4
// #output: main.bsl:12
import std.cortex_m;

pub fn main() void {
    const xs = [_]u32{ 1, 2, 3, 4 };
    const i: usize = #black_box(7 as usize);
    cortex_m.semihosting.println("before");
    cortex_m.semihosting.println(if (xs[i] == 0) "zero" else "nonzero");
}
