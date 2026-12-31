// 指着指针的指针不自动解引用：说先写 .*（原来在指针上猜一个像的名字）；指着的那个也没有的照旧。一层的都行：见 run/through_pointer
import std.io;

const P = struct {
    x: i32,

    pub fn area(self: *const P) i32 { return self.x * 2; }
};

pub fn main() void {
    const names = [_][]const u8{ "ann", "bob" };
    for *n in &names {
        const m = &n;
        _ = m.len; // #error(S012): *const *const []const u8 is a pointer: write '.*.len' to use what it points to
        _ = m.trim(); // #error(S012): *const *const []const u8 is a pointer: write '.*.trim(…)' to use what it points to
        _ = n.*.len + n.*.trim().len;
        _ = n.zzzzzz; // #error(S012): *const []const u8 has no field 'zzzzzz'
    }
    var p = P{ .x = 1 };
    var q: *P = &p;
    const r = &q;
    _ = r.x; // #error(S012): **P is a pointer: write '.*.x' to use what it points to
    _ = r.area(); // #error(S012): **P is a pointer: write '.*.area(…)' to use what it points to
    _ = r.zzzzzz; // #error(S012): **P has no field 'zzzzzz'
    q = r.*;
    io.println($"{r.*.x} {r.*.area()}");
}
