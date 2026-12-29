// if (comptime x) |v|：x 有没有编译期就知道——只查走得到的那支，v 也是编译期的值（能当 #field 的名字、进类型）；语句、当值都行
// #output: 5 -1 6 -2 3 0
// #output: rest 1
import std.io;

const Place = struct { name: []const u8, at: usize };

fn find(T: type) ?Place {
    for f, i in #fields(T), [0..) { if (f.name == "rest") return .{ .name = f.name, .at = i }; }
    return null;
}

const A = struct { x: i32 = 1, rest: i32 = 5 };
const B = struct { x: i32 = 1 };

fn show(T: type, v: T) i32 {
    if (comptime find(T)) |r| return #field(v, r.name) else return -1;
}

fn sum(T: type, v: T) i32 {
    if (comptime find(T)) |r| {
        return #field(v, r.name) + r.at as i32;
    }
    return -2;
}

// 当值；有的那支里能拿它做类型
fn room(T: type) usize {
    return if (comptime find(T)) |r| #size_of([r.at + 2]u8) else 0;
}

pub fn main() void {
    io.println($"{show(A, .{})} {show(B, .{})} {sum(A, .{})} {sum(B, .{})} {room(A)} {room(B)}");
    if (comptime find(A)) |.{ .name, .at }| io.println($"{name} {at}");
    if (comptime find(B)) |r| #compile_error($"never here: {r.name}");
}
