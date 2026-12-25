// 判空收窄的字段路径可以经过联合的变体（2026-12-25）：n.data.leaf.next != null 以后 n.data.leaf.next 读起来是里面的值；
// 根是 var、经指针的取的时候带一次检查（同别的字段路径）；给根赋了值就不算数
// #output: 5 none 7 3
// #output: 2 -1 9
import std.io;

const Leaf = struct { value: i32, next: ?*Leaf = null, label: ?[]const u8 = null };
const Pair = struct { left: i32, right: ?i32 = null };
const Data = union(enum) { leaf: Leaf, pair: Pair, empty };
const Node = struct { data: Data };

fn next_value(n: Node) i32 {
    if (n.data == .leaf and n.data.leaf.next != null) return n.data.leaf.next.value; // 同一个条件的后半、判过的块里
    return -1;
}

fn label_of(n: *const Node) []const u8 {
    if (n.data != .leaf or n.data.leaf.label == null) return "none";
    return n.data.leaf.label; // 先 == null 退出以后；经指针：取的时候查一次
}

fn right_of(n: Node) i32 {
    switch (n.data) {
        .pair => {
            if (n.data.pair.right != null) return n.data.pair.right + n.data.pair.left;
            return n.data.pair.left;
        },
        else => return 0,
    }
}

fn after_assign() i32 {
    var n = Node{ .data = .{ .pair = .{ .left = 1, .right = 8 } } };
    if (n.data.pair.right == null) return 0;
    const before = n.data.pair.right; // 这里是 i32
    n = .{ .data = .{ .pair = .{ .left = 1 } } }; // 给根赋了值：后面不算判过
    const after = n.data.pair.right ?? -1;
    return before + after + 2;
}

pub fn main() void {
    var tail = Leaf{ .value = 5 };
    const head = Node{ .data = .{ .leaf = .{ .value = 1, .next = &tail } } };
    const named = Node{ .data = .{ .leaf = .{ .value = 2, .label = "x" } } };
    io.println($"{next_value(head)} {label_of(&head)} {right_of(.{ .data = .{ .pair = .{ .left = 3, .right = 4 } } })} {right_of(.{ .data = .{ .pair = .{ .left = 3 } } })}");
    io.println($"{label_of(&named).len + 1} {next_value(named)} {after_assign()}");
}
