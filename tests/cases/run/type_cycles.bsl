// 类型互相指着：函数指针、指针、切片的别名写在用到它的结构体前面也行（C 的头文件里到处是），只有按值包含才算依赖自己
// #output: ok
import std.io;

pub const F = ?*fn (?*S, u32) u32;
pub const S = struct { f: F, n: u32 };
pub const P = *Q;
pub const Q = struct { p: ?P, n: u32 };
pub const L = []const R;
pub const R = struct { kids: L, n: u32 };
pub const Visit = Fn(*const Tree) bool;
pub const Tree = struct { each: ?Visit = null, left: ?*Tree = null };

fn get(s: ?*S, k: u32) u32 { return s.!.n + k; }
pub fn main() void {
    var s = S{ .f = get, .n = 2 };
    var q = Q{ .p = null, .n = 3 };
    q.p = &q;
    const r = R{ .kids = &.{}, .n = 1 };
    const t = Tree{ .each = |x| => x.left == null };
    if (!t.each.!(&t)) #panic("closure");
    if (s.f.!(&s, 1) != 3 or q.p.!.n != 3 or r.kids.len != 0) #panic("cyc");
    io.println("ok");
}
