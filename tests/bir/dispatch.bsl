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
        [-1000..-50] => {
            a = 10;
            b = n;
        },
        [-2..2] => {
            #branch_hint(.likely);
            a = n + 20;
        },
        7, 9 => return 77,
        [100..999] => {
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
        [0..63] => 1,
        [64..128] => 2,
        [129..255] => 3,
    };
}

// 低 64 位相同的标签必须按完整值判重和检查穷尽。
const WideTag = enum(u128) { low = 7, high = 0x10000000000000007 };

@inline(.never)
fn wide_tag(value: WideTag) u8 {
    return switch (value) {
        .low => 1,
        .high => 2,
    };
}

@inline(.never)
fn wide_range(value: u511) u8 {
    return switch (value) {
        [0..63] => 1,
        (63..) => 2,
    };
}

@inline(.never)
fn signed_range(value: i512) u8 {
    return switch (value) {
        [-0x10000000000000000..-1] => 1,
        0 => 2,
        else => 3,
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
    const n = args.list.len;
    args.deinit(a);
    if (n == 2) _ = to_unsigned(-1);
    if (n == 3) _ = to_signed(255);
    if (n == 4) _ = code(#bit_cast(Signed, 99 as i16));
    if (to_signed(7) != .middle or to_unsigned(7) != .first) return error.casts;
    if (code(.below) != -2 or code(.middle) != 7 or code(.high) != 20) return error.code;
    if (label(.below) != "below" or select(.high) != "top" or select(.middle) != "seven") return error.names;
    if (mask(.read, .write) != 1 or mask(.admin, .read) != 3) return error.flags;
    if (status(error.absent) != 11 or status(error.busy) != 11 or status(error.late) != 12) return error.status;
    if (invert(true) or !invert(false)) return error.bool_value;
    if (wide_tag(.low) != 1 or wide_tag(.high) != 2) return error.high_bits;
    if (wide_range(63) != 1 or wide_range(64) != 2 or wide_range(~(0 as u511)) != 2) return error.upper_bound;
    if (signed_range(-0x10000000000000000) != 1 or signed_range(0) != 2 or signed_range(-0x10000000000000001) != 3) return error.lower_bound;
    if (repeat(6) != 20 or evaluations != 6) return error.repeated;
    var x: i32 = -1100;
    while (x <= 1100) : (x += 1) {
        const expected: i32 = if (x >= -1000 and x <= -50) x + 10 else if (x >= -2 and x <= 2) x + 22 else if (x == 7 or x == 9) 77 else if (x >= 100 and x <= 999) 31 else 42;
        if (range(x) != expected) return error.ranges;
    }
    var u: u16 = 0;
    while (u < 256) : (u += 1) {
        const expected: u8 = if (u < 64) 1 else if (u <= 128) 2 else 3;
        if (narrow(u as u8) != expected) return error.exhaustive;
    }
    io.println("dispatch ok");
}
