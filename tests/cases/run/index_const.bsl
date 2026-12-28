// 可写的（*Self → *T）和只读的（*const Self → T）两种 operator[] 写在一起：改得了的用前一种，const 的、经 *const 拿着的用后一种
// #output: 7 4 5 9
// #output: 12
import std.io;

const Grid = struct {
    cells: [4]f32 = .{ 1, 2, 3, 4 },

    // 只读的写在前面也一样
    pub fn operator[](self: *const Grid, x: usize, y: usize) f32 { return self.cells[y * 2 + x]; }
    pub fn operator[](self: *Grid, x: usize, y: usize) *f32 { return &self.cells[y * 2 + x]; }
};

fn corners(g: *const Grid) f32 { return g[0, 0] + g[1, 1]; }

fn double(g: *Grid) void { for y in [0 as usize .. 2) { for x in [0 as usize .. 2) { g[x, y] *= 2; } } }

pub fn main() void {
    var g = Grid{};
    g[1, 0] = 7;
    g[0, 1] += 1;
    const h = g;
    const p = &g[0, 0];
    p.* += 0;
    io.println($"{g[1, 0]} {h[0, 1]} {corners(&g)} {corners(&h) + h[0, 1]}");
    double(&g);
    io.println($"{g[0, 0] + g[0, 1] + 2}");
}
