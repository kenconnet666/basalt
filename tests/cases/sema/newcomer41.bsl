// 写带形状的矩阵、神经网络时自己撞上的（2026-12-28）
import std.core.mem;
import std.core.random.{Random};
import std.core.math;
import std.core.types;
import std.io;

const Row = struct {
    at: [4]f32,
    pub fn operator[](self: *const Row, i: usize) f32 { return self.at[i]; }
};

const Table = struct {
    at: [4]f32,
    pub fn operator[]=(self: *Table, i: usize, v: f32) void { self.at[i] = v; } // #error(P001): there's no 'operator[]=': let 'operator[]' give a pointer
};

const Args = union(enum) { train: struct { epochs: u32 = 5 }, stop };

fn train(args: #TypeOf(Args.train)) void { _ = args; } // #error(S002): what '.train' carries is the type 'types.FieldType(Args, "train")'

const Card = types.Pick(Row, &.{"att"}); // #error(S029): Row has no field 'att': it has at

fn square(rows: usize, cols: usize) void {
    comptime if (rows != cols) return; // #error(P001): an 'if' takes no 'comptime'
}

fn fill(r: *Random, row: *Row) void {
    row[0] = 1; // #error(S009): its 'operator[]' gives a value; one that gives a pointer
    row.at[1] = r.float(f32); // #error(S010): 'float' takes no type, it gives f64: write '(r.float() as f32)'
    row.at[2] = mem.max(row.at[0..]); // #error(S012): it's a method of the slice: 'xs.max()'
}

pub fn main() void {
    var r = Random.init(1);
    var row = Row{ .at = .{ 1, 2, 3, 4 } };
    const p = &row;
    fill(&r, &p); // #error(S002): it's a pointer already: drop the '&'
    const turn: f64 = 1.5;
    near() catch {};
    io.println($"{math.degrees(turn)}"); // #error(S002): expected f32, found f64
}

fn near() !void {
    try #expect_approx_eq(1.0, 1.0, 0.1); // #error(S001): 'try #expect(math.approx_eq(a, b, 0.001))'
}
