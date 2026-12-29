// #output: 77 9
// #output: done
// 同一个位置要用好几回的写法（|*x|、switch、for、解构、复合赋值……），里面的函数只调一次
import std.io;
import std.core.collections.{List};
import std.core.mem;
const V = union(enum) { a: i32, b: i32 };
const W = i32 | []const u8;
const N = struct {
    n: i32 = 0,
    o: ?i32 = 1,
    b: packed struct(u8) { lo: u4 = 1, hi: u4 = 2 } = .{},
    pub fn operator+(a: N, x: i32) N { var r = a; r.n += x; return r; }
    pub fn bump(self: *N, by: i32 = 1) void { self.n += by; }
};
const S = struct {
    calls: i32 = 0,
    n: i32 = 0,
    o: ?i32 = 1,
    u: V = .{ .a = 5 },
    w: W = 7 as i32,
    s: N = .{},
    xs: [4]i32 = .{ 1, 2, 3, 4 },
    p: ?*N = null,
    e: E = .red,
    box: Box = .{ .items = &.{ 1, 2, 3 } },
    fn bx(self: *S) *Box { self.calls += 1; return &self.box; }
    fn itp(self: *S) *It { self.calls += 1; self.box.it = .{}; return &self.box.it; }
    fn int(self: *S) *i32 { self.calls += 1; return &self.n; }
    fn opt(self: *S) *?i32 { self.calls += 1; return &self.o; }
    fn uni(self: *S) *V { self.calls += 1; return &self.u; }
    fn cho(self: *S) *W { self.calls += 1; return &self.w; }
    fn str(self: *S) *N { self.calls += 1; return &self.s; }
    fn arr(self: *S) *[4]i32 { self.calls += 1; return &self.xs; }
    fn sli(self: *S) []i32 { self.calls += 1; return &self.xs; }
    fn at(self: *S) usize { self.calls += 1; return 1; }
    fn ptr(self: *S) *?*N { self.calls += 1; return &self.p; }
    fn col(self: *S) *E { self.calls += 1; return &self.e; }
};
const It = struct {
    i: i32 = 0,
    pub fn next(self: *It) ?i32 { if (self.i >= 3) return null; self.i += 1; return self.i; }
};
const Box = struct { items: []const i32, it: It = .{} };
const E = enum { red, green };
fn show(s: *S, what: []const u8) void {
    if (s.calls != 1) io.println($"{what}: {s.calls}"); // 只有不是一次的才说
    s.calls = 0;
}
pub fn main() !void {
    var s = S{};
    s.p = &s.s;
    if (s.opt().*) |*v| v.* += 1;
    show(&s, "if |*v|");
    if (s.opt().*) |v| s.n = v;
    show(&s, "if |v|");
    while (s.opt().*) |*v| { v.* += 1; break; }
    show(&s, "while |*v|");
    if (s.uni().* is .a) |x| s.n = x;
    show(&s, "is |x|");
    if (s.uni().* is .a x) s.n = x;
    show(&s, "is x");
    if (s.uni().* is .a) |*x| s.n = x.*;
    show(&s, "is |*x|");
    if (s.cho().* is i32) |x| s.n = x;
    show(&s, "choice is |x|");
    if (s.cho().* is i32 x) s.n = x;
    show(&s, "choice is x");
    switch (s.uni().*) { .a => |*x| x.* += 1, else => {} }
    show(&s, "switch |*x|");
    switch (s.uni().*) { .a => |x| s.n = x, else => {} }
    show(&s, "switch |x|");
    switch (s.cho().*) { i32 => |x| s.n = x, else => {} }
    show(&s, "switch choice");
    switch (s.col().*) { .red => {}, else => {} }
    show(&s, "switch enum");
    s.xs[s.at()] += 1;
    show(&s, "xs[at()] +=");
    s.int().* += 1;
    show(&s, "int().* +=");
    s.int().* -= if (s.n > 0) 1 else 2;
    show(&s, "int().* -= if");
    s.int().* <<= 1;
    show(&s, "<<=");
    s.str().* += 2;
    show(&s, "operator +=");
    s.str().n += 2;
    show(&s, "field +=");
    s.str().b.lo += 2;
    show(&s, "bits +=");
    s.str().bump();
    show(&s, "method");
    s.arr()[2] += 1;
    show(&s, "arr[2] +=");
    s.sli()[^1] += 1;
    show(&s, "sli[^1] +=");
    s.arr()[^1] += 1;
    show(&s, "arr[^1] +=");
    for *x in s.arr() { x.* += 1; }
    show(&s, "for *x in arr()");
    for *x in s.arr().* { x.* += 1; }
    show(&s, "for *x in arr().*");
    for x, i in s.sli(), [0..) { s.n += x + i as i32; }
    show(&s, "for x in sli()");
    s.n = s.opt().*.!;
    show(&s, ".!");
    s.n = s.opt().* ?? 3;
    show(&s, "??");
    s.ptr().*.!.n += 1;
    show(&s, "ptr.!.n +=");
    if (s.ptr().*) |q| q.n += 1;
    show(&s, "ptr |q|");
    if (s.int().* in [0..99)) s.n = 1;
    show(&s, "in range");
    if (s.int().* in .{ 1, 2, 3 }) s.n = 1;
    show(&s, "in set");
    const .{ .n, .o } = s.str().*;
    s.n = n + (o ?? 0);
    show(&s, "destructure");
    s.n = (s.opt().* ?? return) + 1;
    show(&s, "?? return");
    if (s.opt().* == 1) s.n = 2;
    show(&s, "opt == 1");
    s.n = s.int().*.clamp(0, 3);
    show(&s, "clamp");
    s.n = #max(s.int().*, 0);
    show(&s, "#max");
    const part = s.arr()[1..3];
    s.n = part[0];
    show(&s, "arr()[1..3]");
    const tail = s.sli()[1..];
    s.n = tail[0];
    show(&s, "sli()[1..]");
    const u2 = s.uni().*.a;
    s.n = u2;
    show(&s, "uni().*.a");
    s.uni().*.a += 1;
    show(&s, "uni().*.a +=");
    s.opt().*.! += 1;
    show(&s, "opt.! +=");
    s.n = s.xs[s.at()];
    show(&s, "xs[at()]");
    var ys: [4]?i32 = .{ 1, 2, 3, 4 };
    if (ys[s.at()]) |*v| v.* = 9;
    show(&s, "ys[at()] |*v|");
    var l = List(i32).init(mem.c_allocator());
    defer l.deinit();
    l.append_slice(&.{ 1, 2, 3 });
    l.items[s.at()] *= 2;
    show(&s, "items[at()] *=");
    var m = [_][2]i32{ .{ 1, 2 }, .{ 3, 4 } };
    m[s.at()][0] += 1;
    show(&s, "m[at()][0] +=");
    .{ m[s.at()][1], m[0][0] } = .{ m[0][0], m[1][1] };
    show(&s, "swap");
    for x in s.bx().items { s.n += x; }
    show(&s, "for x in bx().items");
    for x in s.itp() { s.n += x; }
    show(&s, "for x in itp()");
    s.box.it = .{};
    for x in s.bx().it { s.n += x; }
    show(&s, "for x in bx().it");
    if (s.uni().* is .a) |*x| x.* = 77;
    show(&s, "is |*x| write");
    io.println($"{s.u.a} {ys[1].!}");
    io.println("done");
}
