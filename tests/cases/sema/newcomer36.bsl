// 一个留言板服务：原子计数、命令行、倒着遍历、方法名大写
import std.core.collections.{List};
import std.core.mem;
import std.io;
import std.io.process;
import std.thread.sync;

const Args = struct { port: u16 = 8080 };
var served: sync.Atomic(u64) = .{}; // #error(S012): a number several threads change is an 'atomic.Atomic(u64)' of 'std.core.atomic'

pub fn main() void {
    const args = process.parse_args(Args); // #error(S012): the command line is read into a struct by 'std.io.process.cli'
    _ = args;
    const xs = [_]i32{ 1, 2, 3 };
    for x in xs.reversed() { io.println($"{x}"); }
    for x in xs.rev() { io.println($"{x}"); } // #error(S012): did you mean 'reversed'?
}

fn text() ![]u8 { return error.empty; }
fn count() !u32 { return 3; }
fn shown(s: []const u8) void { io.println(s); }

fn forgot(most: ?i32) !void {
    shown(text()); // #error(S002): expected []const u8, found ![]u8 (it may be an error: handle it with 'try', 'catch' or '.!')
    const n: u64 = count(); // #error(S002): expected u64, found !u32 (it may be an error: handle it with 'try', 'catch' or '.!')
    if (count() > 3) shown("many"); // #error(S002): it may be an error, take the value out first, '(try count())'
    if (n > 3 or most > 5) shown("more"); // #error(S002): it may be null, say what to use then, '(most ?? 0)'
}

fn picks(a: mem.Allocator, xs: []const i32) bool {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const own = arena.list(i32);
    fill(&own); // #error(S002): a list made by 'arena.list(T)' goes with its arena
    if (xs.none(|x| => x > 3)) return false; // #error(S012): it's '!xs.any(|x| => …)' here
    return xs.any(|x| => x > 3) and xs.all(|x| => x < 9) and xs.count_where(|x| => x == 5) == 1;
}

fn fill(xs: *const List(i32)) void { _ = xs; }

fn far(arena: *mem.Arena) f32 {
    const p = arena.create(Args); // #error(S012): here it's written 'mem.new(arena.allocator(), value)' ('mem.create(arena.allocator(), T)' leaves it unset)
    _ = p;
    return std.math.inf(f32); // #error(S001): it's 'math.inf' here, an f64: for an f32 write 'math.inf as f32'
}
