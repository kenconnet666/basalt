// 对错误的 switch：种类认得出时分支齐了可以不写 else；认不出的一律要 else（docs/errors.md 第 4 节）
fn parse(n: i32) !i32 {
    if (n < 0) return error.negative;
    if (n == 0) return error.empty;
    return n;
}

fn forward(n: i32) !i32 {
    return try parse(n);
}

fn again(n: i32) !i32 {
    return parse(n);
}

fn replaced(n: i32) !i32 {
    return parse(n) catch return error.bad_input;
}

fn passed(n: i32) !i32 {
    const v = parse(n) catch |e| return e;
    return v;
}

fn odd(n: i32) !i32 {
    if (n == 0) return error.odd;
    return even(n - 1);
}

fn even(n: i32) !i32 {
    if (n == 0) return 0;
    return odd(n - 1);
}

fn complete(n: i32) i32 {
    const a = forward(n) catch |e| switch (e) {
        error.negative => return 1,
        error.empty => return 2,
    };
    const b = again(n) catch |e| switch (e) {
        error.negative, error.empty => return 3,
    };
    const c = replaced(n) catch |e| switch (e) {
        error.bad_input => return 4,
    };
    const d = passed(n) catch |e| switch (e) {
        error.negative, error.empty => return 5,
    };
    const f = even(n) catch |e| switch (e) {
        error.odd => return 6,
    };
    return a + b + c + d + f;
}

fn incomplete(n: i32) i32 {
    return forward(n) catch |e| switch (e) { // #error(S021): switch doesn't handle error.empty
        error.negative => return 1,
    };
}

fn impossible(n: i32) i32 {
    return replaced(n) catch |e| switch (e) { // #error(S021): 'error.negative' can't happen here
        error.negative => return 1,
        else => return 2,
    };
}

fn through_pointer(f: *fn (i32) !i32) i32 {
    return f(1) catch |e| switch (e) { // #error(S021): needs an 'else' prong
        error.negative => return 1,
    };
}

fn stored(n: i32) !i32 {
    var last: anyerror = error.a;
    if (n > 0) last = error.b;
    return last;
}

fn from_stored(n: i32) i32 {
    return stored(n) catch |e| switch (e) { // #error(S021): needs an 'else' prong
        error.a => return 1,
    };
}

fn unknown(f: *fn (i32) !i32, n: i32) !i32 {
    if (n == 0) return error.zero;
    return f(n);
}

fn from_unknown(f: *fn (i32) !i32) i32 {
    return unknown(f, 1) catch |e| switch (e) { // #error(S021): needs an 'else' prong
        error.zero => return 1,
    };
}

pub fn main() void {
    _ = complete(1) + incomplete(1) + impossible(1) + through_pointer(parse) + from_stored(1) + from_unknown(parse);
}
