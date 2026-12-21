// ORM 的关系图要的几样（2026-12-21）：套着的类型函数的别名（const Me = Box(T); 在成员类型函数里）、类型位置上的 A.S(u8)、
// comptime 块和只在编译期调的函数里放编译期的值、返回局部的切片不报逃逸、按值套着的关系图整个是编译期的常量（取字段在检查时折掉）
// #output: 3 3 posts:Post keys=2 n=2
import std.io;

fn Outer(K: type) type {
    return struct {
        pub fn Box(T: type) type {
            return struct {
                const Me = Box(T);
                v: T,
                k: K = 0,
                pub fn get(self: *const Me) T {
                    return self.v;
                }
            };
        }
        pub fn make(T: type, v: T) Box(T) {
            return .{ .v = v };
        }
    };
}

const O = Outer(u8);

fn boxed(v: i32) O.Box(i32) { // 类型位置上的 O.Box(i32)
    return O.make(i32, v);
}

const Post = struct { id: i64 };
const Rel = struct { target: type, to: []const []const u8 };

// 签名只有编译期类型：体里能放枚举字面量、返回局部的切片（编译期是常量）
fn names(o: $O2) []const []const u8 {
    const k = o.to;
    return &.{#tag_name(k)};
}

fn many(T: type, o: $O2) Rel {
    return .{ .target = T, .to = names(o) };
}

fn Graph(comptime g: $G) type {
    return struct {
        pub const graph = g;
    };
}

const App = Graph(.{ .User = .{ .posts = many(Post, .{ .to = .user_id }) } });

fn count_rels(G: type) usize {
    comptime var n: usize = 0;
    comptime {
        const owner = G.graph.User; // comptime 块里放编译期的值
        for f in #fields(#TypeOf(owner)) {
            _ = f;
            n += 1;
        }
    }
    return n + 1;
}

pub fn main() void {
    const b = boxed(3);
    io.println($"{b.get()} {b.v} posts:{#type_name(App.graph.User.posts.target)} keys={#tag_name(.ab).len} n={count_rels(App)}");
}
