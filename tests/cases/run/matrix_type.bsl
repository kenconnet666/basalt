// 编译期定大小的矩阵：类型函数的参数不用写 comptime、推断出来的个数（Mat(C, $K)、[$N]T）、参数里有推断变量的运算符、不收 spec 的 format
// #output: 86.0 69.0
// #output: 69.0 86.0
// #output: 87.0 69.0
// #output: 69.0 87.0
// #output: 1 1
// #output: 3 6
import std.io;

fn Mat(R: usize, C: usize) type {
    return struct {
        m: [R][C]f64 = #zero,

        pub fn identity() Self {
            if (R != C) #compile_error("identity needs a square matrix");
            var out = Self{};
            for i in [0..R) { out.m[i][i] = 1; }
            return out;
        }

        pub fn operator+(a: Self, b: Self) Self {
            var out = Self{};
            for i in [0..R) { for j in [0..C) { out.m[i][j] = a.m[i][j] + b.m[i][j]; } }
            return out;
        }

        pub fn operator*(a: Self, b: Mat(C, $K)) Mat(R, K) {
            var out = Mat(R, K){};
            for i in [0..R) { for j in [0..K) { for k in [0..C) { out.m[i][j] += a.m[i][k] * b.m[k][j]; } } }
            return out;
        }

        pub fn operator[](self: *Self, i: usize, j: usize) *f64 { return &self.m[i][j]; }

        pub fn transpose(self: Self) Mat(C, R) {
            var out = Mat(C, R){};
            for i in [0..R) { for j in [0..C) { out.m[j][i] = self.m[i][j]; } }
            return out;
        }

        pub fn format(self: Self, w: io.Writer) !void {
            for row in self.m {
                for x, j in row, [0..) { try w.print($"{if (j > 0) " " else ""}{x:.1}"); }
                try w.write("\n");
            }
        }
    };
}

fn cells(_: Mat($R, $C)) usize { return R * C; }

fn total(xs: [$N]i32) i32 {
    var out: i32 = 0;
    for i in [0..N) { out += xs[i]; }
    return out;
}

pub fn main() void {
    var a = Mat(2, 3){ .m = .{ .{ 1, 2, 3 }, .{ 4, 5, 6 } } };
    a[0, 2] = 9;
    a[1, 0] += 1;
    io.print($"{a * a.transpose()}");
    io.print($"{Mat(2, 2).identity() + a * a.transpose()}");
    const one = Mat(1, 2){ .m = .{.{ 3, 4 }} } * Mat(2, 1){ .m = .{ .{1}, .{1} } };
    io.println($"{one.m.len} {one.m[0].len}");
    io.println($"{total(.{ 1, 2 } as [2]i32)} {cells(a)}");
}
