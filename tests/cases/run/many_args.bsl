// 参数多到寄存器放不下：多的在栈上传（AArch64 上整数、浮点各 8 个寄存器；成对的、128 位的、聚合的地址跨过边界）
// #release
// #output: ints 55
// #output: floats 66.5
// #output: slices 9 abc xyz
// #output: wide 340282366920938463463374607431768211455 7
// #output: structs 1 2 30 40
// #output: mixed 21 4.5 de
// #output: method 45
import std.io;

const P = struct { x: i64, y: i64, z: i64 };

const Acc = struct {
    base: i64,

    @inline(.never)
    fn sum(self: *const Acc, a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: i64) i64 {
        return self.base + a + b + c + d + e + f + g + h + i;
    }
};

@inline(.never)
fn ints(a: u8, b: i16, c: i32, d: i64, e: u32, f: u64, g: i8, h: u16, i: i32, j: i64) i64 {
    return (a as i64) + (b as i64) + (c as i64) + d + (e as i64) + (f as i64) + (g as i64) + (h as i64) + (i as i64) + j;
}

@inline(.never)
fn floats(a: f64, b: f32, c: f64, d: f64, e: f32, f: f64, g: f64, h: f64, i: f32, j: f64, k: f64) f64 {
    return a + (b as f64) + c + d + (e as f64) + f + g + h + (i as f64) + j + k;
}

@inline(.never)
fn slices(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, s: []const u8, t: []const u8) void {
    io.println($"slices {a + b + c + d + e + f + g - 19} {s} {t}");
}

@inline(.never)
fn wide(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, w: u128, h: i64) void {
    io.println($"wide {w} {a + b + c + d + e + f + g + h - 28}");
}

@inline(.never)
fn structs(a: P, b: P, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: P, j: P) void {
    io.println($"structs {a.x} {b.y} {i.z} {j.z + c + d + e + f + g + h - 21}");
}

@inline(.never)
fn mixed(a: i64, b: f64, c: i64, d: f64, e: i64, f: f64, g: i64, h: f64, i: i64, j: f64, k: i64, l: f64, m: i64, n: f64, o: i64, p: f64, q: i64, r: f64, s: []const u8) void {
    io.println($"mixed {a + c + e + g + i + k + m + o + q - 24} {b + d + f + h + j + l + n + p + r - 41} {s}");
}

pub fn main() void {
    io.println($"ints {ints(1, 2, 3, 4, 5, 6, 7, 8, 9, 10)}");
    io.println($"floats {floats(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11.5)}");
    slices(1, 2, 3, 4, 5, 6, 7, "abc", "xyz");
    wide(1, 2, 3, 4, 5, 6, 7, ~(0 as u128), 7);
    structs(.{ .x = 1, .y = 1, .z = 1 }, .{ .x = 2, .y = 2, .z = 2 }, 1, 2, 3, 4, 5, 6, .{ .x = 3, .y = 3, .z = 30 }, .{ .x = 4, .y = 4, .z = 40 });
    mixed(1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9.5, "de");
    const acc = Acc{ .base = 0 };
    io.println($"method {acc.sum(1, 2, 3, 4, 5, 6, 7, 8, 9)}");
}
