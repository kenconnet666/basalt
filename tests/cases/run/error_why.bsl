// 刚接住的错误连同附着的那句话，直接写进文字里：diag.why(e)（2027-01-01；光写 {e} 只有错误名，不说是哪个文件）
// WebAssembly 上也跑
// #output: can't load it: not_found: no/such/notes.txt
// #output: bad_header: line 3: expected 'p cnf' | line 3: expected 'p cnf'
// #output: plain | plain
// #output: still not_found: no/such/notes.txt
import std.diag;
import std.io;

fn header(n: u32) !u32 {
    if (n == 3) return diag.fail(error.bad_header, $"line {n}: expected 'p cnf'");
    return if (n == 4) error.plain else n;
}

pub fn main() void {
    const fs = io.blocking();
    var kept: ?diag.Why = null;
    if (fs.stat("no/such/notes.txt")) |_| {} else |e| {
        io.println($"can't load it: {diag.why(e)}");
        kept = diag.why(e);
    }
    for n in [3 as u32 .. 5) {
        _ = header(n) catch |e| { const w = diag.why(e); io.println($"{w} | {w.words()}"); continue; };
    }
    if (kept) |w| io.println($"still {w}"); // 后来又出过别的错，留着的那份不变
}
