// 位棋盘的走法生成器里撞到的（2027-01-01）：把类型当成一个值来取字段；拿枚举当下标的数组 EnumArray
import std.io;
import std.core.collections.{EnumArray};

const Move = packed struct(u16) { from: u6, to: u6, what: enum(u4) { quiet, capture } = .quiet };
const Dir = enum { north, east, south, west };

fn land(what: #TypeOf(Move.what)) bool { return what == .capture; } // #error(S012): 'what' is a field: each Move has its own

// 小型 ECS 里撞到的：看 lambda 收哪几种组件，先起个名字
fn first(f: $F) void {
    _ = f;
    const ps = #params(F); // #error(S019): write 'comptime const ps = …'
    comptime const ok = #params(F);
    for p in ok { io.println(#type_name(p.type)); }
}

pub fn main() void {
    first(|x: u32| => { _ = x; });
    _ = land(.quiet);
    const step = EnumArray(Dir, [2]i32).init(.{ .north = .{ 0, -1 }, .east = .{ 1, 0 }, .south = .{ 0, 1 } }); // #error(S002): west
    var hits = EnumArray(Dir, u32).filled(0);
    hits.set(.east, 3); // #error(S012): it's indexed: 'x[i]' takes what's there, 'x[i] = v' puts it there
    for d, n in hits { io.println($"{d} {n} {step[d][0]}"); }
    const plain = [4]u32{ 1, 2, 3, 4 };
    const d = Dir.south;
    io.println($"{plain[d]}"); // #error(S002): an array with a place for each member, 'EnumArray(Dir, T)'
}
