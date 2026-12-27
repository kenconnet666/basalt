// 参数写了类型的 lambda，体里有 try、return error.名字：结果是 !T（2026-12-26；以前报“不能返回错误”，返回类型又没处写）
// #not: wasm32（wasm 不能切栈、没有线程）
// #output: 2 3 5 7 11
// #output: 12 error.bad_number
// #output: 3 error.empty
// #output: 7
import std.core.co;
import std.core.fmt;
import std.heap;
import std.io;
import std.thread;

fn primes(limit: u32) co.Generator(u32) {
    return co.generator(u32, .{}, |y: *co.Yielder(u32), n: u32| => {
        for k in [2 as u32..n) {
            var d: u32 = 2;
            while (d * d <= k and k % d != 0) d += 1;
            if (d * d > k) try y.put(k);
        }
    }, .{limit});
}

fn number(s: []const u8) !i32 {
    return fmt.parse_int(i32, s, 10) catch return error.bad_number;
}

pub fn main() !void {
    var first = true;
    for p in primes(12) {
        io.print($"{if (first) "" else " "}{p}");
        first = false;
    }
    io.println("");
    const twice = |s: []const u8| => { return try number(s) * 2; };
    io.print($"{try twice("6")}");
    if (twice("x")) |_| io.println(" ?") else |e| io.println($" {e:?}");
    const size = |s: []const u8| => {
        if (s.len == 0) return error.empty;
        return s.len;
    };
    io.print($"{try size("abc")}");
    if (size("")) |_| io.println(" ?") else |e| io.println($" {e:?}");
    var t = try thread.spawn(heap.gpa(), .{}, |s: []const u8| => {
        const n = number(s) catch |e| return e;
        return n + 1;
    }, .{"6"});
    io.println($"{try t.join()}");
}
