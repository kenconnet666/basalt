// #hole(s, i) 的错误：第 i 段是文字、没有第 i 段、下标编译期不知道（贴进来时查，报在调用处）
import std.core.fmt;

inline fn first_text(s: fmt.Interp) u32 {
    _ = #hole(s, 0);
    return 0;
}

inline fn past_end(s: fmt.Interp) u32 {
    _ = #hole(s, 5);
    return 0;
}

inline fn runtime_index(s: fmt.Interp, i: usize) u32 {
    _ = #hole(s, i);
    return 0;
}

inline fn not_interp(x: u32) usize {
    return #parts(x).len; // #error(S002): #parts takes this inline fn's fmt.Interp parameter
}

pub fn main() void {
    const v: u32 = 1;
    _ = first_text($"a {v}"); // #error(S002): part 0 is text, not a hole
    _ = past_end($"a {v}"); // #error(S010): the interpolated string has 2 parts; there is no part 5
    _ = runtime_index($"a {v}", 1); // #error(S019): the part's index must be known at compile time
    _ = not_interp(2);
}
