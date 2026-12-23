// .{ … } as T、.名字 as T、null as ?T：照 T 查；x is not T、x is not .名字
// #output: 5 2 0
// #output: 3 4 -1
// #output: true false true
// #output: not int, flag
import std.io;

const Value = union(enum) { none, int: i64, real: f64, flag: bool };
const Point = struct { x: i32, y: i32 = 4 };
const Mode = enum { on, off };

fn show(v: Value) i64 {
    return switch (v) { .none => 0, .int => |n| n, .real => |x| x as i64, .flag => 1 };
}

pub fn main() void {
    const a = .{ .int = 5 } as Value;
    io.println($"{show(a)} {show(.{ .real = 2.5 } as Value)} {show(.none as Value)}");
    const p = .{ .x = 3 } as Point;
    const q = null as ?i32;
    io.println($"{p.x} {p.y} {q ?? -1}");
    const m = .off as Mode;
    io.println($"{m == .off} {a is not .int} {a is not .none}");
    const b: u8 | bool = true;
    if (b is not u8 and !(b is not bool)) io.print("not int, ");
    const c = Value{ .flag = true };
    if (c is not .none and c is not .int) io.println("flag");
}
