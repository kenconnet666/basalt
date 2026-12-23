// 方法里的结构体看得见外层类型里的名字（类型、常量、函数）；联合的字段简写 .{ .px }
// #output: 8 4 10
// #output: 3 0
import std.io;

const Size = union(enum) { px: f32, auto };

fn show(s: Size) f32 {
    return switch (s) { .px => |v| v, .auto => 0 };
}

const Outer = struct {
    const Kind = enum { a, b };
    const base = 10;
    v: i32,

    fn go(self: Outer, k: Kind) i32 {
        const Local = struct {
            fn of(kind: Kind, o: Outer) i32 {
                return if (kind == .a) o.v else helper(o.v);
            }

            fn deep() i32 {
                const Inner = struct {
                    fn get() i32 {
                        return base;
                    }
                };
                return Inner.get();
            }
        };
        return if (self.v == 0) Local.deep() else Local.of(k, self);
    }

    fn helper(x: i32) i32 {
        return x * 2;
    }
};

pub fn main() void {
    const o = Outer{ .v = 4 };
    const none = Outer{ .v = 0 };
    io.println($"{o.go(.b)} {o.go(.a)} {none.go(.a)}");
    const px: f32 = 3;
    const s: Size = .{ .px };
    io.println($"{show(s)} {show(.auto)}");
}
