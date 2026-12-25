// 指着切片的指针、指着指针的指针不自动解引用：说先写 .*（原来在指针上猜一个像的名字）；指着的那个也没有的照旧
import std.io;

const P = struct {
    x: i32,

    pub fn area(self: *const P) i32 { return self.x * 2; }
};

pub fn main() void {
    const names = [_][]const u8{ "ann", "bob" };
    for *n in &names {
        _ = n.len; // #error(S012): *const []const u8 is a pointer: write '.*.len' to use what it points to
        _ = n.trim(); // #error(S012): *const []const u8 is a pointer: write '.*.trim(…)' to use what it points to
        _ = n.*.len + n.*.trim().len;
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
