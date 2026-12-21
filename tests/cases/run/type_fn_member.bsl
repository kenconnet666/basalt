// 类型里的类型函数（成员）在类型的位置上也能用：方法的签名、它自己造的类型的方法里；造出来的类型里直接写的名字也查外面的类型
// （basalt-query 的 Adapter：Session.query(q) 返回 Bound(Q)，Bound 里放着一份 Session）
// #output: 1 2 1 7
import std.io;

fn Outer(T: type) type {
    return struct {
        pub const Inner = struct {
            x: T,
            pub fn wrap(self: *const Inner, v: $V) Box(V) {
                return .{ .v = v, .owner = self.* };
            }
        };
        pub fn Box(V: type) type {
            return struct {
                v: V,
                owner: Inner, // 外面的类型里的名字
                pub fn again(self: Box(V)) T { // 自己的类型函数写在签名里
                    return self.owner.x;
                }
                pub fn with(self: Box(V), v: V) Box(V) {
                    var b = self;
                    b.v = v;
                    return b;
                }
            };
        }
    };
}

fn two() i64 {
    return 2;
}

pub fn main() void {
    const i = Outer(i32).Inner{ .x = 1 };
    const b = i.wrap(two());
    io.println($"{b.owner.x} {b.v} {b.again()} {b.with(7).v}");
}
