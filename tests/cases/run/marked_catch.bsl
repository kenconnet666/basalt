// catch 只分出标记的错误，普通枚举和 null 都是正常值。每个调用只求值一次。
// #output: catch 42 7 0 1 2 3 4 5
// #release
import std.io;

const AllocError = enum { out_of_memory };
const ReadError = enum { missing, denied };
const NetError = enum { timeout, denied };
const Outcome = u32 | bool | null | !ReadError | !NetError;
var calls: u32 = 0;
var logged: u32 = 0;

fn allocate(fail: bool) u32 | !AllocError {
    if (fail) return error.out_of_memory;
    return 42;
}

fn make(fail: bool) u32 | !AllocError {
    const value = allocate(fail) catch return error.out_of_memory;
    return value;
}

fn load(which: u32) Outcome {
    calls += 1;
    if (which == 0) return null;
    if (which == 1) return true;
    if (which == 2) return 2;
    if (which == 3) return error.missing;
    if (which == 4) return NetError.denied;
    return ReadError.denied;
}

fn forward(which: u32) Outcome {
    const value = load(which) catch |err| {
        logged += 1;
        return err;
    };
    return value;
}

fn identify(which: u32) u32 {
    const value = forward(which) catch |err| {
        return switch (err) {
            !ReadError e => if (e == error.missing) 3 else 5,
            !NetError => 4,
        };
    };
    return switch (value) {
        null => 0,
        bool ok => if (ok) 1 else 9,
        u32 n => n,
    };
}

fn update(fail: bool) void | !ReadError {
    if (fail) return error.missing;
    return;
}

fn ordinary(fail: bool) ReadError | !ReadError {
    if (fail) return error.denied;
    return ReadError.missing;
}

pub fn main() void | !AllocError {
    const ok = make(false) catch 0;
    const fallback = make(true) catch 7;
    if (ok != 42 or fallback != 7) #panic("catch fallback");
    io.print($"catch {ok} {fallback}");
    var i: u32 = 0;
    while (i < 6) {
        const code = identify(i);
        if (code != i) #panic("wrong branch");
        io.print($" {code}");
        i += 1;
    }
    io.println("");
    if (calls != 6 or logged != 3) #panic("wrong evaluation count");
    const n = load(3) catch null;
    if (n != null) #panic("null fallback");
    var failed = false;
    update(false) catch { failed = true; };
    if (failed) #panic("success");
    update(true) catch |err| { failed = err == error.missing; };
    if (!failed) #panic("failure");
    if ((ordinary(false) catch ReadError.denied) != ReadError.missing) #panic("ordinary enum");
    return;
}
