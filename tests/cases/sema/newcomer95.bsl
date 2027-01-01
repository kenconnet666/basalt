// 照别的语言的习惯写，提示要说到点子上（2026-12-31，写 protobuf 的编解码时撞出来的）
import std.core.collections.{List};
import std.core.mem;
import std.core.num;
import std.io.fs;

const Kind = enum(u8) { a, b };
const Two = struct { n: u32, m: u32 };
const Mark = struct { @Two(5) x: u32 = 0 }; // #error(S002): expected Two, found integer literal

fn bytes(a: mem.Allocator) []u8 {
    var out = List(u8).init(a);
    return out.to_owned(); // #error(S012): did you mean 'to_owned_slice'?
}

fn kind(n: u8) Kind {
    return #enum_cast(Kind, n); // #error(S001): 'num.checked_cast(n, Kind)' gives null
}

fn back(k: Kind) i64 {
    return (k as #tag_type(Kind)) as i64; // #error(S001): an enum converts straight to a number: 'x as i64'
}

fn four(x: u32) []const u8 {
    return &num.to_bytes(x, .little); // #error(S012): a number's bytes are 'mem.bytes_of(u32, x, .little)'
}

pub fn main() !void {
    _ = fs.host(); // #error(S012): did you mean 'blocking'?
    _ = Mark{};
}

const Any = struct {
    v: f64,
    pub fn operator*(a: Self, b: $B) Self { return .{ .v = a.v * (b as f64) }; }
};
const Meters = struct {
    v: f64,
    pub fn operator*(a: Self, b: f64) Self { return .{ .v = a.v * b }; }
};

fn scaled(x: Any, y: Meters) f64 {
    const p = x * 1.5; // #error(S026): takes any type on the right, so a literal has to say which: '* 1.5 as f64'
    const q = 2.5 * y; // #error(S012): Meters takes the number on its right: turn it around, 'y * 2.5'
    return p.v + q.v;
}

// 编译期拼字的函数：参数、变量要标 comptime
fn joined(n: u8) []const u8 {
    var s: []const u8 = "";
    if (n > 1) s = s ++ "x"; // #error(S002): a text put together while compiling is a 'comptime var'
    return s;
}
