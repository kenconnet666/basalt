// 插值字符串的编译期检查（syntax.md 第 15 节）：格式写错、洞的类型写不了报在洞上；fmt.Interp 由参数类型识别
import std.io;
import std.core.fmt;

const P = struct { x: i32 };

fn takes(s: fmt.Interp) void {
    _ = s;
}

fn uses() void {
    const p = P{ .x = 1 };
    const f: f32 = 1.5;
    io.print($"{p}"); // #error(S002): can't format P in a string
    io.print($"{f:x}"); // #error(S002): 'x' formats integers and bytes ([]const u8, [N]u8), this is f32
    io.print($"{f:zz}"); // #error(S002): bad format 'zz'
    io.print($"{f:.}"); // #error(S002): bad format '.'
    io.print($"{f:>8?}"); // #error(S002): bad format '>8?'
    io.print($"{f:c}"); // #error(S002): 'c' writes a byte (u8) or a code point (u21, u32) as a character, this is f32
    io.print($"{'x'}"); // #error(S002): a character is a number here, so this prints the number: for text write it with double quotes, "x"
    io.print($"{if (f > 1) 'x' else '\''}"); // #error(S002): for text write it with double quotes, if (f > 1) "x" else "'"
    const n: u32 = 1;
    io.print(n); // #error(S002): this takes a string or an interpolated string, found u32
    var m: u32 = 1; // 运行时才知道的
    m += 1;
    io.print(if (m == 1) "one" else "many"); // 分支是字符串：行
    io.print(if (m == 1) $"one {n}" else "many"); // 洞是常量：就是一个字符串，行
    io.print(if (m == 1) $"one {m}" else "many"); // 分支是插值字符串：走到哪支写哪支
    io.print($"{if (m == 1) $"one {m}" else "many":>8}"); // #error(S019): put the format on the holes inside it
    const s: []const u8 = $"m = {m}"; // #error(S019): an interpolated string used as a value
    _ = s;
    _ = #write(n, $"x"); // #error(S002): #write writes into an interface value or a pointer
}

pub fn main() void {
    uses();
}
