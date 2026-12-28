// 编译期的参数是函数（comptime f: Fn(…) R、*fn）：直接调、在 lambda 里调、存起来调都行；方法、lambda 也交得进去
// #output: false 3 true 10
// #output: 5 10 7
// #output: 12
// #output: 3 log 9
// #output: plain 11 -1 twice 20 2 p 11 2 t 20 -1
// #output: 4 16
import std.core.collections.{RawList};
import std.core.mem;
import std.io;

const Log = struct {
    n: i32 = 0,
    fn seen(self: *Log, x: i32) bool { self.n += x; return x > 5; }
};

fn plain(x: i32) i32 { return x + 1; }

fn direct(p: *$U, comptime method: Fn(*U, i32) bool, x: i32) bool { return method(p, x); }

fn stored(comptime f: Fn(i32) i32) *fn (i32) i32 { return |x| => f(x); }

fn copied(comptime f: Fn(i32) i32, x: i32) i32 {
    const g = f;
    return g(x);
}

fn by_pointer(comptime f: *fn (i32) i32, x: i32) i32 { return f(x) * 2; }

// 什么类型的方法都挂得上：存的是擦掉类型的指针和一个转接的函数
fn Signal(Args: type) type {
    return struct {
        const Slot = struct { ctx: *anyopaque, call: *fn (*anyopaque, Args) bool };
        slots: RawList(Slot) = .{},

        fn connect(self: *Self, a: mem.Allocator, ctx: *$U, comptime method: Fn(*U, Args) bool) void {
            self.slots.push(a, .{ .ctx, .call = |p, args| => method(p as *U, args) });
        }

        fn emit(self: *const Self, args: Args) i32 {
            var n: i32 = 0;
            for s in self.slots.items { if (!s.call(s.ctx, args)) n += 1; }
            return n;
        }
    };
}

// 常量表里的 Fn、?Fn：编译期算出来的也一样
const Op = struct { name: []const u8, f: Fn(i32) i32, g: ?Fn(i32) i32 = null };
fn twice(x: i32) i32 { return x * 2; }
const ops = [_]Op{ .{ .name = "plain", .f = plain }, .{ .name = "twice", .f = twice, .g = plain } };
fn table() [2]Op { return .{ .{ .name = "p", .f = plain, .g = twice }, .{ .name = "t", .f = twice } }; }
const made = comptime table();

fn pick(comptime o: Op, x: i32) i32 { return o.f(x) + (if (o.g) |g| g(x) else 0); }

pub fn main() void {
    var l = Log{};
    io.print($"{direct(&l, Log.seen, 3)} {l.n} ");
    io.println($"{direct(&l, Log.seen, 7)} {l.n}");
    io.println($"{stored(plain)(4)} {stored(|x| => x * 2)(5)} {copied(plain, 6)}");
    io.println($"{by_pointer(plain, 5)}");
    const a = mem.c_allocator();
    var s = Signal(i32){};
    defer s.slots.deinit(a);
    var many: [3]Log = .{ .{}, .{}, .{} };
    for *x in &many { s.connect(a, x, Log.seen); }
    io.print($"{s.emit(3)} log ");
    io.println($"{many[0].n + many[1].n + many[2].n}");
    for *o in &ops { io.print($"{o.name} {o.f(10)} {if (o.g) |g| g(1) else -1} "); }
    for *o, i in &made, [0..) { io.print($"{o.name} {o.f(10)} {if (o.g) |g| g(1) else -1}{if (i == 0) " " else "\n"}"); }
    const here = comptime table();
    io.println($"{here[0].f(3)} {pick(.{ .name = "x", .f = twice, .g = plain }, 5)}");
}
