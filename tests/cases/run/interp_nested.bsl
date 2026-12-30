// #output: x is 3!
// #output: [x is 3]
// #output: [warn] 2 files: a, b
// #output: [warn] plain text
// #output: called 1 time(s)!
// #output: loud: hi 7 / hi 7
// #output: none
// fmt.Interp 参数拼进另一段插值：就地摊开，洞还在最初的调用处算
import std.core.fmt;
import std.core.mem;
import std.heap;
import std.io;

fn shout(m: fmt.Interp) void { io.println($"{m}!"); }
fn boxed(a: mem.Allocator, m: fmt.Interp) []u8 { return fmt.alloc_print(a, $"[{m}]"); }
fn log(level: []const u8, m: fmt.Interp) void { io.println($"[{level}] {m}"); }
fn warn(m: fmt.Interp) void { log("warn", m); }
fn maybe(on: bool, m: fmt.Interp) void { io.println($"{if (on) $"loud: {m}" else "none"}" ++ (if (on) $" / {m}" else "")); }

var calls: u32 = 0;

fn next() u32 {
    calls += 1;
    return calls;
}

pub fn main() void {
    const x = 3;
    shout($"x is {x}");
    const a = heap.gpa();
    const s = boxed(a, $"x is {x}");
    defer mem.free(a, s);
    io.println(s);
    const names = [_][]const u8{ "a", "b" };
    warn($"{names.len} file{if (names.len == 1) "" else "s"}: {names[0]}, {names[1]}");
    const plain: []const u8 = "plain text";
    warn(plain);
    shout($"called {next()} time(s)");
    maybe(true, $"hi {x + 4}");
    maybe(false, $"hi {next()}");
}
