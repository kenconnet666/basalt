// 枚举的符号和位宽、switch 的多路合流和错误出口。普通档和 BIR 共享同一份输入。
import std.io;
import std.core.mem;

const Signed = enum(i16) { below = -1, middle = 7, high = 20 };
const Unsigned = enum(u16) { first = 7, last = 255 };
const Failure = error{ absent, late, busy };

@flags
const Access = enum(u8) { read, write, admin };

@inline(.never)
fn to_signed(n: u8) Signed {
    return n as Signed;
}

@inline(.never)
fn to_unsigned(n: i8) Unsigned {
    return n as Unsigned;
}

@inline(.never)
fn mask(a: Access, b: Access) u8 {
    var result = a | b;
    result ^= .write;
    return (result & ~Access.admin) as u8;
}

@inline(.never)
fn label(k: Signed) []const u8 {
    return #tag_name(k);
}

@inline(.never)
fn code(k: Signed) i32 {
    return switch (k) {
        .below => -2,
        .middle, .high => k as i32,
    };
}

@inline(.never)
fn select(k: Signed) []const u8 {
    return switch (k) {
        .below => "negative",
        .middle => "seven",
        .high => "top",
    };
}

@inline(.never)
fn status(e: Failure) u32 {
    return switch (e) {
        error.absent, error.busy => 11,
        error.late => 12,
    };
}

@inline(.never)
fn invert(b: bool) bool {
    return switch (b) {
        true => false,
        false => true,
    };
}

@inline(.never)
fn range(n: i32) i32 {
    var a: i32 = 1;
    var b: i32 = 2;
    switch (n) {
        -1000...-50 => {
            a = 10;
            b = n;
        },
        -2...2 => {
            #branch_hint(.likely);
            a = n + 20;
        },
        7, 9 => return 77,
        100...999 => {
            b = 30;
        },
        else => {
            #branch_hint(.unlikely);
            a = 40;
            b = 2;
        },
    }
    return a + b;
}

@inline(.never)
fn narrow(n: u8) u8 {
    return switch (n) {
        0...63 => 1,
        64...128 => 2,
        129...255 => 3,
    };
}

var evaluations: u32 = 0;

@inline(.never)
fn once(x: u32) u32 {
    evaluations += 1;
    return x;
}

@inline(.never)
fn repeat(n: u32) u32 {
    var i: u32 = 0;
    var sum: u32 = 0;
    while (i < n) : (i += 1) {
        switch (once(i)) {
            0 => sum += 2,
            1, 2 => sum += 3,
            else => sum += i,
        }
    }
    return sum;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const n = args.list.len;
        if (n == 2) _ = to_unsigned(-1);
        if (n == 3) _ = to_signed(255);
        if (n == 4) _ = code(#bit_cast(Signed, 99 as i16));
        if (to_signed(7) != .middle or to_unsigned(7) != .first) break :finish error.casts;
        if (code(.below) != -2 or code(.middle) != 7 or code(.high) != 20) break :finish error.code;
        if (label(.below) != "below" or select(.high) != "top" or select(.middle) != "seven") break :finish error.names;
        if (mask(.read, .write) != 1 or mask(.admin, .read) != 3) break :finish error.flags;
        if (status(error.absent) != 11 or status(error.busy) != 11 or status(error.late) != 12) break :finish error.status;
        if (invert(true) or !invert(false)) break :finish error.bool_value;
        if (repeat(6) != 20 or evaluations != 6) break :finish error.repeated;
        var x: i32 = -1100;
        while (x <= 1100) : (x += 1) {
            const expected: i32 = if (x >= -1000 and x <= -50) x + 10 else if (x >= -2 and x <= 2) x + 22 else if (x == 7 or x == 9) 77 else if (x >= 100 and x <= 999) 31 else 42;
            if (range(x) != expected) break :finish error.ranges;
        }
        var u: u16 = 0;
        while (u < 256) : (u += 1) {
            const expected: u8 = if (u < 64) 1 else if (u <= 128) 2 else 3;
            if (narrow(u as u8) != expected) break :finish error.exhaustive;
        }
        io.println("dispatch ok");
        break :finish null;
    };
    args.deinit(a);
    if (failed_with) |failure| return failure;
}
