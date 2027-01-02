// 写一个尺寸在类型里的矩阵库时撞上的说法（2027-01-01）：@derive 写在类型函数前面、给泛型的类型另起一个名字
import std.core.fmt;
import std.io;

@derive(.eq) // #error(S025): a generic type of its own is declared '@derive(…) const Grid(…) = struct { … };'
fn Grid(comptime N: usize, T: type) type {
    return struct { at: [N]T };
}

@derive(.eq)
const Matrix(comptime R: usize, comptime C: usize, T: type) = struct { at: [R][C]T = #zero([R][C]T) };

const Vector(comptime N: usize, T: type) = Matrix(N, 1, T); // #error(S005): so it's a function: 'fn Vector(comptime N: usize, T: type) type { return Matrix(N, 1, T); }'

const Angle = struct {
    at: f64,

    pub fn format(self: Angle, w: io.Writer, comptime spec: fmt.Spec) !void { _ = spec; try w.print($"{self.at} rad"); }
};

fn pairs() void {
    for name, i in .{ "a", "b" }, comptime [0 as u32..2) { io.println($"{name}{i}"); } // #error(P001): 'comptime' goes once, in front of the first sequence
}

pub fn main() void {
    pairs();
    io.println($"{Angle{ .at = 1 }}"); // #error(S002): the format is handed over as a plain value
    const g = Grid(3, u8){ .at = .{ 1, 2, 3 } };
    const m = Matrix(2, 2, f32){};
    const v = Vector(4, f32){};
    _ = v;
    io.println($"{g.at[0]} {m == m}");
}
