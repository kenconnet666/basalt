// 字段的默认值编译期要跑函数、函数里用到别的 @derive 的类型：排在 @derive 生成以后算（以前报 can't handle field）
// #output: ok
import std.io;

@derive(.eq, .hash)
pub const Part = struct { n: i32, inner: Opts = .{ .size = comptime pick() } };
@derive(.eq, .hash)
pub const Opts = struct { size: i32 = 0 };
@derive(.eq, .hash)
const Key = struct { parts: []const Part };

fn pick() i32 {
    const a = Key{ .parts = &.{} };
    return if (a == Key{ .parts = &.{} }) 7 else 1;
}

pub fn main() void {
    const p = [_]Part{.{ .n = 1 }};
    if (Key{ .parts = &p } != Key{ .parts = &p } or p[0].inner.size != 7) #panic("derive order");
    io.println("ok");
}
