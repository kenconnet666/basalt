// 数字三位一组隔开（同 Python 的 ','）；开头、末尾是不是运行时排出来的字：不用先拼成一个字符串
// #output: [1,234,567] [-1,234,567.89] [   1,234.50] [12] [123] [1,000]
// #output: [0001,234] [+12,345] [1,234*****] [nan] [-9,223,372,036,854,775,808]
// #output: 99.50 1,234,567.899 [340,282,366,920,938,463,463,374,607,431,768,211,455]
// #output: true false max=9 null | true docs/ null 1
// #output: true true
import std.core.math;
import std.core.num;
import std.io;

var asked: u32 = 0;

fn key() []const u8 {
    asked += 1;
    return "max";
}

pub fn main() void {
    const n: i32 = 1234567;
    const money: d64 = 1234.5;
    io.println($"[{n:,}] [{-1234567.891:,.2}] [{money:>11,.2}] [{12:,}] [{123 as u8:,}] [{1000 as u16:,}]");
    io.println($"[{1234:08,}] [{12345:+,}] [{1234 as u32:*<10,}] [{math.nan:,}] [{num.min_of(i64):,}]");
    io.println($"{99.5 as d64:,.2} {1234567.899 as d64:,} [{num.max_of(u128):,}]");
    const line: []const u8 = "max=9";
    const path: []const u8 = "docs/a.md";
    const file: []const u8 = "a.md";
    const other: []const u8 = "b.md";
    io.println($"{line.starts_with($"{key()}=")} {line.starts_with($"{other}=")} {line.strip_prefix($"{file[0..0]}") ?? "?"} {line.strip_prefix($"{file}="):?} | {path.ends_with($"/{file}")} {path.strip_suffix($"{file}") ?? "?"} {path.strip_suffix($"{other}"):?} {asked}");
    var long: [600]u8 = undefined;
    long.fill('x');
    const s: []const u8 = &long;
    io.println($"{s.ends_with($"{s[0..300]}{s[0..290]}")} {!s.ends_with($"{s}{s}")}");
}
