// 照别的语言的习惯写，提示要说到点子上（2026-12-31，写“用 SQL 查 CSV”的工具时撞出来的）
import std.core.math;
import std.core.seq;
import std.io.process.cli;

fn rest(x: f64, y: f64) f64 {
    return math.fmod(x, y); // #error(S012): 'a.wrap(b)' is in [0, b), for floats too
}

fn show() void {
    _ = cli.Table; // #error(S012): columns that line up are a 'text.Table'
}

fn some(xs: []const u32) usize {
    return seq.items(xs).filter(|*x| => x > 1).count(); // #error(S005): a lambda parameter is a name or a pattern
}

pub fn main() void {
    _ = rest(1, 2);
    show();
    _ = some(&.{ 1, 2 });
}
