// 新手写法（六十三）：inline fn、let mut、final、constexpr、枚举里的 _、mem.fill、saturating_cast；
// 数上的方法照 Rust 叫的（rotl、powi、wrapping_add……）；编译期参数给了抓着外面变量的 lambda；
// ?? 右边是返回错误的函数、#expect_eq、一串没写类型的数只说一次
import std.core.mem;
import std.core.num;

inline fn a() void {} // #error(P001): 'inline fn' isn't part of basalt: declare 'fn'
export inline fn b() void {} // #error(P001): 'inline fn' isn't part of basalt: declare 'fn'
constexpr fn four() i32 { return 4; } // #error(P001): there's no 'constexpr' here: any function can be called at compile time
final const z = 1; // #error(P001): there's no 'final' here: a 'const' never changes
let mut v: i32 = 3; // #error(P001): a name is declared with 'const NAME = …' ('var' when it changes)

const T = struct { inline fn q() void {} }; // #error(P001): 'inline fn' isn't part of basalt
const U = struct { static fn r() void {} }; // #error(P001): there's no 'static' here

const Kind = enum(u8) { func = 1, table, _ }; // #error(P001): an enum lists all of its members, there's no '_' for the rest

pub fn main() void {
    a();
    b();
    T.q();
    U.r();
    v += four() + z;
    var x: [4]u8 = undefined;
    mem.fill(&x, 0); // #error(S012): module 'mem' has no 'fill': bytes are filled with 'mem.set(bytes, value)', any slice with 'xs.fill(value)'
    _ = num.saturating_cast(3.5 as f64, i32); // #error(S012): module 'num' has no 'saturating_cast'; did you mean 'saturate'?
    _ = Kind.func;
    numbers(x[0], v as f32);
}

fn twice(comptime f: Fn(u32) u32, x: u32) u32 {
    return f(f(x));
}

fn numbers(k: u8, y: f32) void {
    const x = k as u32;
    _ = x.rotl(3); // #error(S012): u32 has no method 'rotl'; did you mean 'rotate_left'?
    _ = x.popcount(); // #error(S012): u32 has no method 'popcount'; did you mean 'count_ones'?
    _ = x.wrapping_add(1); // #error(S012): u32 has no method 'wrapping_add': write 'x +% 1'
    _ = x.to_le_bytes(); // #error(S012): u32 has no method 'to_le_bytes': write 'mem.bytes_of(u32, x, .little)' (import std.core.mem)
    _ = y.powi(2); // #error(S012): f32 has no method 'powi': write '#pow(y, 2)'
    _ = y.to_bits(); // #error(S012): f32 has no method 'to_bits': write '#bit_cast(u32, y)'
    _ = x.is_power_of_two();
    _ = twice(|n| => n + x, 1); // #error(S019): this lambda uses 'x', which is only known when the program runs
}

fn failed() anyerror { return error.other; }
fn first(x: ?i32) !i32 {
    return x ?? failed(); // #error(S002): expected i32, found anyerror (to give up with that error from here, write 'return failed()')
}

fn table() void {
    const t = .{ .{ "a", 1, 2 }, .{ "b", 3, 4 } }; // #error(S006): give the tuple element a type: write '1 as i32', or put a type in front of the whole list
    _ = t;
}

fn check(x: i32) void {
    #expect_eq(x, 3); // #error(S001): unknown builtin '#expect_eq': there's no assert; write 'if (x != 3) #panic("expected x == 3")'
}
