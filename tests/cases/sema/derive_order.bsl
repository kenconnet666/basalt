// @derive(.order) 处理不了的字段：说是哪个、里面那个类型少了什么
@derive(.order)
const Node = struct {
    name: []const u8,
    next: *const Node, // #error(S002): @derive(.order) can't handle field 'next' (*const Node)
};

const Plain = struct { x: i32 };

@derive(.order)
const Inside = struct {
    at: ?Plain, // #error(S002): can't handle field 'at' (?Plain): put '@derive(.order)' on Plain too
};

@derive(.order)
const Either = union(enum) {
    a: i32,
    b: Plain, // #error(S002): @derive(.order) can't handle variant 'b' (Plain): put '@derive(.order)' on Plain too
};

@derive(.eq)
const Color = enum(u8) { red }; // #error(S025): applies to structs and tagged unions

fn use(x: Node, y: Inside, z: Either) void { _ = .{ x, y, z, Color.red }; }
