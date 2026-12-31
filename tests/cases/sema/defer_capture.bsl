// errdefer |e| 拿到出去的是哪个错误：没用到的提醒，类型是 anyerror，不会出错的函数里没有
fn unused_one() !void {
    errdefer |unused| {} // #error(S103): 'unused' is never used
    return error.x;
}

fn f() !void {
    errdefer |e| { const n: u32 = e; _ = n; } // #error(S002): expected u32, found anyerror
    return error.x;
}

fn g() void {
    errdefer |e| _ = e; // #error(S002): 'errdefer' only runs when the function returns an error, and this one can't
}

pub fn main() void { unused_one() catch {}; f() catch {}; g(); }
