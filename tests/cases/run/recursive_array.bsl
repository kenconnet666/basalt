// 类型里切片的元素是装着自己的数组：arms: [][2]Expr（原来编译器崩在算它多大上）
// #output: 7 2
import std.io;

const Expr = union(enum) {
    value: i64,
    when: struct { arms: [][2]Expr, other: ?*Expr },
    grid: []?[2][3]Expr,

    fn run(self: *const Expr) i64 {
        return switch (self.*) {
            .value => |v| v,
            .when => |*w| {
                for *arm in w.arms { if (arm[0].run() != 0) return arm[1].run(); }
                return 0;
            },
            .grid => |g| g.len as i64,
        };
    }
};

pub fn main() void {
    var arms = [_][2]Expr{ .{ .{ .value = 0 }, .{ .value = 5 } }, .{ .{ .value = 1 }, .{ .value = 7 } } };
    const x = Expr{ .when = .{ .arms = &arms, .other = null } };
    var cells = [_]?[2][3]Expr{ null, null };
    const g = Expr{ .grid = &cells };
    io.println($"{x.run()} {g.run()}");
}
