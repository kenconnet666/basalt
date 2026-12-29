// 编到网页里的小程序撞上的（2026-12-28）
import std.core.mem;

fn say(s: fmt.Interp) void { // #error(S001): unknown name 'fmt': the module 'std.core.fmt' isn't imported here
    _ = s;
}

pub fn main() void {
    const n: u32 = #black_box(3 as u32);
    say($"{n} particles"); // 参数的类型没认出来（上面报过了）：不跟着说它不是常量
    _ = mem.align_forward(n as usize, 8);
}
