// 变体里就地写的 struct { … }：只有字段的照结构算，两个变体装一样的东西就是同一个类型
import std.io;

const Op = union(enum) {
    insert: struct { at: usize, text: []const u8 },
    remove: struct { at: usize, text: []const u8 },
    move: struct { from: usize, to: usize = 9 }, // 带缺省值的：这个变体自己的类型

    fn inverse(self: Op) Op {
        return switch (self) {
            .insert => |x| .{ .remove = x },
            .remove => |x| .{ .insert = x },
            .move => |m| .{ .move = .{ .from = m.to, .to = m.from } }
        };
    }

    fn text(self: *const Op) []const u8 {
        return switch (self.*) { .insert, .remove => |x| x.text, .move => "" };
    }
};

fn place(x: struct { at: usize, text: []const u8 }) usize { return x.at; }

pub fn main() void {
    const op = Op{ .insert = .{ .at = 3, .text = "abc" } };
    const back = op.inverse();
    io.println($"{back is .remove} {back.text()} {place(back.remove)}");
    const m = (Op{ .move = .{ .from = 1 } }).inverse();
    io.println($"{m.move.from} {m.move.to}");
}
// #output: true abc 3
// #output: 9 1
