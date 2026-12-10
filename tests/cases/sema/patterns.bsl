// 守卫、解构、字符串 switch、块的值的编译期检查
const Vec2 = struct { x: i32, y: i32 };
const Shape = union(enum) { rect: Vec2, none };

fn f(s: Shape, name: []const u8, n: u32) void {
    switch (s) { // #error(S021): doesn't handle rect
        .rect => |.{ .x, .y }| where (x == y) {},
        .none => {},
    }
    switch (s) {
        .rect => {},
        .rect => |r| where (r.x > 0) {}, // #error(S003): '.rect' is already handled
        .none => {},
    }
    switch (s) {
        .rect => |.{ .x, .w }| _ = x + w, // #error(S012): 'Vec2' has no field 'w'
        .none => |.{ .x }| _ = x, // #error(S002): '.none' carries no value
    }
    switch (name) { // #error(S021): a switch on strings needs an 'else' prong
        "a" => {},
    }
    switch (name) {
        "a", "b" => {},
        "a" => {}, // #error(S003): "a" is already handled
        else => {},
    }
    switch (n) {
        else => where (n > 1) {}, // #error(S002): the 'else' prong can't have a guard
    }
    for ("ab") |.{ .x }| _ = x; // #error(S002): only a struct can be destructured
    const v = blk: {
        break :blk; // #error(S002): this block gives a value
    };
    _ = v;
    {
        break 3; // #error(S013): 'break' outside a loop
    }
    lbl: {
        break :lbl 1; // #error(S002): 'break' with a value leaves a labeled block used as a value
    }
    const w = { // #error(S002): a block used as a value needs a label
        _ = n;
    };
    _ = w;
    if (name == 3) {} // #error(S002): expected []const u8
    switch (.{ s, n }) { // #error(S021): a switch on a tuple needs an 'else' prong
        .{ .rect, 1 } => {},
        .{ .none, _ } => {},
    }
    switch (.{ s, n }) {
        .{ .rect } => {}, // #error(S002): a prong on a tuple of 2 is '.{ p0, p1, … }'
        .{ .circle, _ } => {}, // #error(S012): 'Shape' has no variant 'circle'
        .{ _, n } => {}, // #error(S019): a switch prong needs a compile-time constant
        else => {},
    }
}

pub fn main() void {
    f(.none, "", 0);
}
