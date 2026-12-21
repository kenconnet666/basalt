// 函数名当值放进编译期参数（没有期望的类型时是不带上下文的 Fn）：编译期的解释器把它当函数值（能放、能传；ORM 的 query.many(Post, .{ .where = big_post })）
// #output: 7
import std.io;

const Rel = struct { target: type, to: []const u8 };
const P = struct { id: i64, ok: bool };

fn many(T: type, o: $O) Rel {
    return .{ .target = T, .to = #tag_name(o.to) };
}

fn good(p: P) bool {
    return p.ok;
}

fn G(comptime g: $X) type {
    return struct {
        pub const graph = g;
    };
}

const A = G(.{ .U = .{ .ps = many(P, .{ .to = .user_id, .where = good }) } });

pub fn main() void {
    io.println($"{A.graph.U.ps.to.len}");
}
