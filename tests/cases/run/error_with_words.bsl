// 错误带一句话一步写完：return diag.fail(error.x, $"…")。收 fmt.Interp 的泛型函数（以前 $"…" 交不进去，说它不是编译期的常量）；
// 贴进来的函数交出的错误种类推得出，switch 不用写 else
// #output: header: line 3: how many variables?
// #output: number: line 4: 'x' is not a number
// #output: other
// #output: fine 6
// #output: 5 a5b 1.5 a1.5b
import std.io;
import std.core.fmt;
import std.diag;

fn parse(line: u32) !u32 {
    if (line == 3) return diag.fail(error.bad_header, $"line {line}: how many variables?");
    const n = number(line) catch return diag.fail(error.bad_number, $"line {line}: 'x' is not a number");
    return if (line == 5) error.other else n;
}

fn number(line: u32) !u32 { return if (line == 4) error.bad_digit else line; }

fn twice(x: $T, said: fmt.Interp, after: []const u8 = "") T {
    io.print($"{x} ");
    io.print(said);
    io.print(after);
    return x;
}

pub fn main() void {
    var room: [200]u8 = undefined;
    for n in [3 as u32..7) {
        const got = parse(n) catch |e| switch (e) {
            error.bad_header => { io.println($"header: {diag.error_said(&room)}"); continue; },
            error.bad_number => { io.println($"number: {diag.error_said(&room)}"); continue; },
            error.other => { io.println("other"); continue; },
        };
        io.println($"fine {got}");
    }
    const n = twice(5 as u32, $"a{5}b", " ");
    _ = twice(n as f64 * 0.3, $"a{n as f64 * 0.3}b\n");
}
