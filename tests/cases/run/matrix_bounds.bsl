// 矩阵 m[r, c] 的运行时下标：行、列各查各的（按列主序合成的下标在 16 以内也查得出行超了）
// #exit: 101
// #output: panic: index 4 is out of bounds for length 4
// #output: at tests/cases/run/matrix_bounds.bsl:9
import std.core.io;

fn get(m: #Matrix(4, 4, f32), r: usize, c: usize) f32 {
    _ = 0;
    return m[r, c];
}

pub fn main() void {
    const m = #identity(#Matrix(4, 4, f32));
    io.println($"{get(m, 1, 1):.1}");
    io.println($"{get(m, 4, 0):.1}");
}
