// 方案 A，所有结果都按值返回，调用方显式分支。
// #output: values 7 8 9 10
// #release
import std.io;

const Failure = enum { bad };
const Result = u32 | bool | Failure | null;

fn read(mode: u32) Result {
    if (mode == 0) {
        return 7;
    }
    if (mode == 1) {
        return true;
    }
    if (mode == 2) {
        return Failure.bad;
    }
    return null;
}

fn show(v: null | Failure | bool | u32) u32 {
    return switch (v) {
        u32 n => n,
        bool ok => if (ok) 8 else 0,
        Failure err => if (err == Failure.bad) 9 else 0,
        null => 10,
    };
}

fn by_type(v: Result) u32 {
    if (v is Failure) {
        if (v == Failure.bad) {
            return 9;
        }
        return 0;
    }
    if (v == null) {
        return 10;
    }
    if (v is bool) {
        return if (v) 8 else 0;
    }
    return v;
}

fn lookup(ok: bool, count: *u32) u32 | Failure | null {
    count.* += 1;
    if (!ok) {
        return Failure.bad;
    }
    return null;
}

fn forward(ok: bool, count: *u32) u32 | Failure | null {
    const result = lookup(ok, count);
    if (result is Failure) {
        return result;
    }
    if (result == null) {
        return null;
    }
    return result;
}

fn maybe(v: u32 | null) u32 {
    const first = if (v == null) 0 else v;
    const second = if (v != null) v else 0;
    return first + second;
}

fn save(ok: bool) void | Failure {
    if (ok) {
        return;
    }
    return Failure.bad;
}

const First = struct { x: u32 };
const Second = struct { x: u32 };

fn pick(first: bool) First | Second {
    if (first) {
        return First{ .x = 25 };
    }
    return Second{ .x = 9 };
}

fn project(v: Second | First) u32 {
    if (v is First) {
        return v.x;
    } else {
        return v.x + 1;
    }
}

pub fn main() anyerror!void {
    if (project(pick(true)) != 25 or project(pick(false)) != 10) {
        return error.identity;
    }
    const mask: u32 = 4 as u32 | 2;
    if (mask != 6) {
        return error.bits;
    }
    for i in [0..4) {
        const v = read(i as u32);
        if (by_type(v) != show(v)) {
            return error.narrow;
        }
    }
    if (maybe(5) != 10 or maybe(null) != 0) {
        return error.maybe;
    }
    var count: u32 = 0;
    if (forward(true, &count) != null) {
        return error.absent;
    }
    if (forward(false, &count) is Failure) {
        if (count != 2) {
            return error.cleanup;
        }
    } else {
        return error.forwarding;
    }
    switch (save(true)) {
        void => {},
        Failure => return error.saving,
    }
    const a = show(read(0));
    const b = show(read(1));
    const c = show(read(2));
    const d = show(read(3));
    io.println($"values {a} {b} {c} {d}");
    if (read(3) != null or read(1) == null) {
        return error.null_check;
    }
    if (read(2) is Failure) {
        return;
    }
    return error.type_check;
}
