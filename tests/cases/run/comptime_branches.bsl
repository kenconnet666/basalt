// 编译期就知道条件的 if / switch（syntax.md 第 7、9 节，同 Zig）：只查走到的那支；走到的那支 return / continue / break 了，
// 同一块里后面的语句在这个实例里也不查、不生成——提前 return 的写法和 if / else 链一样能写只对某些类型成立的代码
// #output: sign: signed unsigned not an int
// #output: kind: int uint float other
// #output: bits: 32 0
// #output: sum of u32 fields: 7
// #output: mode: 20 tag: 5
// #output: folded: true false
import std.io;

const P = struct { x: u32 };
const S = struct { a: u32, name: []const u8, b: u32 };
const Shape = union(enum) { circle: i32, rect: f32, none };

// 提前 return：P 走第一句的 return，后面的 #is_signed(P) 不查
fn sign(T: type) []const u8 {
    if (#type_kind(T) != .int) return "not an int";
    return if (#is_signed(T)) "signed" else "unsigned";
}

// 编译期的 switch：只查走到的分支（P、f32 时 .int 那支的 #is_signed 不查）
fn kind(T: type) []const u8 {
    switch (#type_kind(T)) {
        .int => return if (#is_signed(T)) "int" else "uint",
        .float => return "float",
        else => return "other",
    }
}

// switch 当值，走到的分支给值
fn bits(T: type) u32 {
    const n: u32 = switch (#type_kind(T)) {
        .int, .float => #bits(T),
        else => 0,
    };
    return n;
}

// 反射循环 里的 continue：不是 u32 的字段后面的 += 不查
fn sum_u32(s: S) u32 {
    var total: u32 = 0;
    for f in #fields(S) {
        if (f.type != u32) continue;
        total += #field(s, f.name);
    }
    return total;
}

// 常量上的 switch：没走到的分支不查（没有的成员不管；不认识的名字 basalt check 报，sema/dead_branches）；联合的常量也按标签挑，捕获照绑
const mode: u32 = 2;
const shape = Shape{ .rect = 5.0 };

fn pick() u32 {
    switch (mode) {
        1 => return shape.nowhere(),
        2 => return 20,
        else => unreachable,
    }
}

fn tag() u32 {
    switch (shape) {
        .circle => |r| return r as u32,
        .rect => |w| return w as u32,
        .none => return 0,
    }
}

// 提前 return 的 fn 也在检查时折成常量：调用处的 if 只查走到的那支
@inline(.always)
fn is_int(T: type) bool {
    if (#type_kind(T) == .int) return true;
    return false;
}

fn signed_or_false(T: type) bool {
    if (is_int(T)) {
        return #is_signed(T);
    } else {
        return false;
    }
}

pub fn main() void {
    io.println($"sign: {sign(i32)} {sign(u8)} {sign(P)}");
    io.println($"kind: {kind(i64)} {kind(u16)} {kind(f32)} {kind(P)}");
    io.println($"bits: {bits(f32)} {bits(P)}");
    const s = S{ .a = 3, .name = "n", .b = 4 };
    io.println($"sum of u32 fields: {sum_u32(s)}");
    io.println($"mode: {pick()} tag: {tag()}");
    io.println($"folded: {signed_or_false(i8)} {signed_or_false(P)}");
}
