// 向量的浮点转整数：越界的饱和、NaN 是 0，和一个一个转的结果一样（各种宽度、有符号无符号、f32 和 f64）
// #output: ok 13
import std.io;

fn same(F: type, I: type, comptime n: usize, xs: *const [n]F) bool {
    const v = #black_box(xs.* as #Vector(n, F));
    const got = v as #Vector(n, I) as [n]I;
    for x, i in xs, [0..) {
        if (got[i] != x as I) {
            io.println($"{F} -> {I}: {x} gave {got[i]}, not {x as I}");
            return false;
        }
    }
    return true;
}

pub fn main() void {
    const nan: f32 = #bit_cast(f32, 0x7fc00000 as u32);
    const inf: f32 = #bit_cast(f32, 0x7f800000 as u32);
    const a = [8]f32{ 0, -1.9, 127.9, 128, -129, nan, inf, -inf };
    const b = [8]f32{ 2147483520, 2147483648, -2147483648, -2147483904, 4294967040, 4294967296, 1e30, -0.5 };
    const c = [4]f64{ 2147483647.9, 2147483648, -2147483648.9, nan as f64 };
    const d = [4]f64{ 4294967295.9, 65535.5, 65536, -1e300 };
    var n: i32 = 0;
    for ok in ([_]bool{
        same(f32, i32, 8, &a), same(f32, i32, 8, &b), same(f32, u32, 8, &a), same(f32, u32, 8, &b),
        same(f32, i8, 8, &a), same(f32, u8, 8, &a), same(f32, i16, 8, &b), same(f32, u16, 8, &b),
        same(f64, i32, 4, &c), same(f64, u32, 4, &d), same(f64, u16, 4, &d), same(f64, i64, 4, &c),
        same(f32, i64, 8, &b)
    }) { if (ok) n += 1; }
    io.println($"ok {n}");
}
