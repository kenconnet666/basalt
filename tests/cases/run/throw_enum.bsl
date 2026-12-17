// throw 抛普通枚举的值；catch 里用 e is 枚举 名 取回来
// #output: not_found
// #output: denied
// #output: other
// #output: ok 3
// #output: name ok
import std.io;

const FsError = enum { not_found, denied };
const NetError = enum { timeout };

fn load(n: i32) !i32 {
    if (n == 0) throw FsError.not_found;
    if (n == 1) {
        const why = FsError.denied;
        throw why;
    }
    if (n == 2) throw NetError.timeout;
    return n;
}

fn through(n: i32) !i32 {
    return try load(n);
}

fn show(n: i32) void {
    const v = through(n) catch |e| {
        if (e is FsError f) {
            if (f == .not_found) io.println("not_found");
            if (f == .denied) io.println("denied");
            return;
        }
        if (!(e is FsError)) io.println("other");
        return;
    };
    io.println($"ok {v}");
    const r = through(0) catch |e| {
        if (#error_name(e).ends_with("FsError.not_found")) io.println("name ok");
        return;
    };
    _ = r;
}

pub fn main() void {
    for n in 0..4 { show(n as i32); }
}
