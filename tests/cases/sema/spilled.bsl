// 出错的那条路上漏放（spilled.bsl，S110）：手里有东西、没有 errdefer 管着，try / return error 走掉
import std.core.collections.{HashMap, List};
import std.core.mem;
import std.io;
import std.thread;

fn may(n: u32) !u32 { return if (n == 7) error.seven else n; }
fn fill(xs: *List(u32), n: u32) !void { xs.push(try may(n)); }
fn work() !void { _ = try may(1); }
const Two = struct { xs: List(u32), ys: List(u32), pub fn deinit(self: *Self) void { self.xs.deinit(); self.ys.deinit(); } };
const Box = struct {
    a: mem.Allocator, buf: []u8,
    pub fn make(a: mem.Allocator, buf: []u8) Self { return .{ .a, .buf }; }
    pub fn deinit(self: *Self) void { mem.free(self.a, self.buf); }
};

fn in_loop(a: mem.Allocator, n: u32) !List(u32) {
    var xs = List(u32).init(a);
    for i in [0 as u32 .. n) { xs.push(try may(i)); } // #error(S110): when this fails, 'xs' is left behind
    return xs;
}
fn two_pushes(a: mem.Allocator, n: u32) ![]u32 { // 头一句失败时还是空的
    var xs = List(u32).init(a);
    xs.push(try may(n));
    xs.push(try may(n + 1)); // #error(S110): when this fails, 'xs' is left behind
    return xs.to_owned_slice();
}
fn second_fails(a: mem.Allocator, n: u32) !Two { // ys 还是空的
    var xs = List(u32).init(a);
    xs.push(1);
    var ys = List(u32).init(a);
    ys.push(try may(n)); // #error(S110): when this fails, 'xs' is left behind
    return .{ .xs, .ys };
}
fn return_error(a: mem.Allocator, n: u32) !List(u32) {
    var xs = List(u32).init(a);
    xs.push(n);
    if (n > 3) return error.too_big; // #error(S110): when this fails, 'xs' is left behind
    return xs;
}
fn caught(a: mem.Allocator, n: u32) !List(u32) {
    var xs = List(u32).init(a);
    xs.push(n);
    _ = may(n) catch |e| return e; // #error(S110): when this fails, 'xs' is left behind
    return xs;
}
fn into_map(a: mem.Allocator, m: *HashMap(u32, List(u32)), n: u32) !void {
    var xs = List(u32).init(a);
    xs.push(n);
    _ = try may(n); // #error(S110): when this fails, 'xs' is left behind
    m.put(a, n, xs);
}
fn threads(a: mem.Allocator) !void {
    var t1 = try thread.spawn(a, .{}, work, .{});
    var t2 = try thread.spawn(a, .{}, work, .{}); // #error(S110): when this fails, 't1' is left behind
    t1.join() catch {};
    t2.join() catch {};
}

fn still_empty(a: mem.Allocator, n: u32) !List(u32) { // 从这里起都没事：还是空的
    var xs = List(u32).init(a);
    const x = try may(n);
    xs.push(x);
    return xs;
}
fn own_call(a: mem.Allocator, n: u32) !List(u32) {
    var xs = List(u32).init(a);
    try fill(&xs, n);
    return xs;
}
fn guarded(a: mem.Allocator, n: u32) !List(u32) {
    var xs = List(u32).init(a);
    errdefer xs.deinit();
    for i in [0 as u32 .. n) { xs.push(try may(i)); }
    return xs;
}
fn of_pieces(a: mem.Allocator, n: u32) !Box {
    const buf = mem.alloc(a, u8, 8);
    errdefer mem.free(a, buf);
    var b = Box{ .a, .buf };
    b.buf[0] = (try may(n)) as u8;
    return b;
}
fn of_pieces_made(a: mem.Allocator, n: u32) !Box {
    const buf = mem.alloc(a, u8, 8);
    errdefer mem.free(a, buf);
    var b = Box.make(a, buf);
    b.buf[0] = (try may(n)) as u8;
    return b;
}
fn handed(a: mem.Allocator, out: *List(List(u32)), n: u32) !void {
    for i in [0 as u32 .. n) {
        var xs = List(u32).init(a);
        xs.push(i);
        out.push(xs);
        _ = try may(i);
    }
}
fn in_arena(n: u32) !usize {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    var xs = List(u32).init(arena.allocator());
    xs.push(n);
    xs.push(try may(n));
    return xs.to_owned_slice().len;
}
fn no_error(a: mem.Allocator, n: u32) !?List(u32) {
    var xs = List(u32).init(a);
    xs.push(n);
    _ = may(n) catch { xs.deinit(); return error.other; };
    return xs;
}
// 分配器是参数收来的：看得出给的是一份份放的才说
fn by_habit(a: mem.Allocator, n: u32) !List(u32) { // 只有人拿区的调它
    var xs = List(u32).init(a);
    for i in [0 as u32 .. n) { xs.push(try may(i)); }
    return xs;
}
fn unknown(a: mem.Allocator, n: u32) !List(u32) { // 没有人调它
    var xs = List(u32).init(a);
    for i in [0 as u32 .. n) { xs.push(try may(i)); }
    return xs;
}
fn through(a: mem.Allocator, n: u32) !List(u32) { return inner(a, n); } // 经一手传进去的也跟得到
fn inner(a: mem.Allocator, n: u32) !List(u32) {
    var xs = List(u32).init(a);
    for i in [0 as u32 .. n) { xs.push(try may(i)); } // #error(S110): when this fails, 'xs' is left behind
    return xs;
}
fn own_allocator(n: u32) !List(u32) { // 自己拿的
    const a = mem.c_allocator();
    var xs = List(u32).init(a);
    for i in [0 as u32 .. n) { xs.push(try may(i)); } // #error(S110): when this fails, 'xs' is left behind
    return xs;
}

fn released_here(a: mem.Allocator, n: u32) !List(u32) { // 别的路上自己放过：它是要放的；成功时交出去，所以还是 errdefer
    var xs = List(u32).init(a);
    xs.push(n);
    if (n == 3) { xs.deinit(); return error.three; }
    _ = try may(n); // #error(S110): when this fails, 'xs' is left behind: it's made above, and on this way out nothing releases it; write 'errdefer xs.deinit(…);'
    return xs;
}

// 测试里的不说：测试块、test fn、test const 的方法
test const Kit = struct {
    xs: List(u32),
    fn init(n: u32) !Self {
        var xs = List(u32).init(mem.c_allocator());
        xs.push(n);
        _ = try may(n);
        return .{ .xs };
    }
};
test "起得来" {
    var k = try Kit.init(1);
    k.xs.deinit();
}

fn drop(xs: List(u32)) void { var own = xs; own.deinit(); }

pub fn main() !void {
    const a = mem.c_allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const sa = arena.allocator();
    drop(try by_habit(sa, 1));
    drop(try through(a, 1)); // #note: its memory comes from 'a', and here that is 'mem.c_allocator()', which gives nothing back by itself
    drop(try own_allocator(1));
    drop(try in_loop(a, 1));
    mem.free(a, try two_pushes(a, 1));
    var two = try second_fails(a, 1);
    two.deinit();
    drop(try return_error(a, 1));
    drop(try caught(a, 1));
    var m = HashMap(u32, List(u32)){};
    defer m.deinit(a);
    try into_map(a, &m, 1);
    try threads(a);
    drop(try still_empty(a, 1));
    drop(try own_call(a, 1));
    drop(try guarded(a, 1));
    var b = try of_pieces(a, 1);
    b.deinit();
    var c = try of_pieces_made(a, 1);
    c.deinit();
    var all = List(List(u32)).init(sa);
    try handed(sa, &all, 1);
    _ = try in_arena(1);
    if (try no_error(a, 1)) |xs| drop(xs);
    _ = .{ unknown, released_here, io.stdout };
}
