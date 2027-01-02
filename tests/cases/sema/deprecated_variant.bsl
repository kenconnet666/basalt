// 联合的变体上写“废弃了”：造它的地方警告，switch、is 里还得列着它，不说（2027-01-01）
const Shape = union(enum) {
    circle: f32,
    @deprecated("use 'circle'") round: f32,
    @deprecated none
};

fn size(s: Shape) f32 {
    if (s is .none) return 0;
    return switch (s) { .circle, .round => |r| r, .none => 0 };
}

pub fn main() void {
    const a = Shape{ .round = 2 }; // #error(S105): 'round' is deprecated: use 'circle'
    const b: Shape = .{ .round = 3 }; // #error(S105): 'round' is deprecated: use 'circle'
    const c: Shape = .none; // #error(S105): 'none' is deprecated
    _ = size(a) + size(b) + size(c) + size(.{ .circle = 1 });
}
