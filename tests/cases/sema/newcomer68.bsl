// 照新手的写法写一个小 Redis 撞出来的提示（2026-12-29）：说清这里怎么写
import std.core.fmt;
import std.core.io;
import std.core.math;
import std.core.math.rand.{Random}; // #error(S004): 'std.core.math' doesn't export a module 'rand' (other packages only see what its index.bsl exports): it's 'import std.core.random'
import std.core.mem;
import std.core.text;
import std.io as sys;

fn command(a: mem.Allocator, r: io.Reader) !void {
    const line = try r.read_line(a); // #error(S012): a line, or a byte at a time, is read through a buffer of your own
    _ = line;
}

fn put(w: *io.Writer) !void { // Zig 的写法
    try w.write("x");
}

fn send(out: io.Writer) !void {
    try put(out); // #error(S002): Writer is a pointer and a method table already: take it as it is, 'Writer' and not '*Writer'
}

fn total(a: i64, b: i64) !i64 {
    return math.add(a, b); // #error(S012): '#checked_add(a, b)' ('#checked_sub', '#checked_mul') is null when it doesn't fit
}

fn words(a: mem.Allocator, line: []const u8) []const []const u8 {
    return line.split(" ").to_slice(a); // #error(S012): a chain starts from 'seq.of(it)'
}

pub fn main() void {
    var loop = sys.Loop.init(); // #error(S012): 'try io.run(|fs| => …)' starts an event loop and runs this in it
    _ = &loop;
    send(sys.stdout()) catch {};
    command(mem.c_allocator(), sys.stdin()) catch {};
    _ = total(1, 2) catch 0;
    _ = words(mem.c_allocator(), "a b");
}

const Shape = union(enum) { dot: i32, none };

const wide = 595.0;

fn more(s: *Shape, id: u32) void {
    if (s.* is .dot *d) d.* += 1; // #error(P001): a pointer to it goes after the condition, in bars: 'if (x is .variant) |*d| …'
    more(s, .{ .timeout = .from_ms(5) }); // #error(S002): it's one number, there's no 'timeout' in it
    var y = wide - 30 * id as f64; // 有类型的
    var z = wide - 30; // #error(S006): this constant has no type to land on; write it: 'var z: f64 = …'
    _ = .{ &y, &z };
}

// 读数的在 fmt 里；字符串比先后叫 compare；一层层贴进来的报错只留自己写的那个名字
const Point = struct {
    x: i32,

    pub fn format(self: Point, w: *io.Writer) !void { try w.print($"{self.x}"); }
};

fn numbers(a: mem.Allocator, s: []const u8) !void {
    const n = try text.parse_int(i32, s); // #error(S012): module 'text' has no 'parse_int': text is read into a whole number by 'fmt.parse_int(T, s, 10)' (import std.core.fmt)
    const f = try text.parseFloat(f64, s); // #error(S012): text is read into a float by 'fmt.parse_float(T, s)' (import std.core.fmt)
    if (s.order("b") < 0) return; // #error(S012): []const u8 has no method 'order'; did you mean 'compare'?
    _ = fmt.alloc_print(a, $"{Point{ .x = 1 }}"); // #error(S002): 'alloc_print' can't be pasted here: expected *Writer, found Writer
    _ = .{ n, f };
}

fn each(n: usize, f: Fn(usize) void) void { for i in [0..n) { f(i); } }

fn ranges(n: usize) void {
    each([0..n), |i| => { _ = i; }); // #error(P001): a range isn't a value: '[0..n)' goes after 'in' only ('for i in [0..n)', 'x in [0..n)'); a function takes a count, or the two ends as two arguments
}
