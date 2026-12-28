// 一个留言板服务：原子计数、命令行、倒着遍历、方法名大写
import std.core.collections.{List};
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
