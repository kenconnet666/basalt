// 编译器认的属性（syntax.md 第 4.1 节）：位域（@bits）、@layout(.packed)、@export 的名字、@inline / @cold / @section / @align 生成的 C 属性
// #output: 5 1 9 64 42
// #batch: 3
import std.io;

@layout(.packed)
const Header = struct {
    kind: u8 @bits(3),
    dirty: bool @bits(1),
    level: u8 @bits(4),
};

@export("basalt_answer")
fn answer() u32 {
    return 42;
}

@cold
@inline(.never)
fn report(n: u32) void {
    io.print($"{n}");
}

@inline(.always)
fn sq(x: u32) u32 {
    return x * x;
}

@align(64)
@section(".data.basalt")
var buffer: [16]u8 = undefined;

pub fn main() void {
    var h = Header{ .kind = 5, .dirty = false, .level = 3 };
    h.dirty = true;
    h.level = 9;
    io.print($"{h.kind} {h.dirty as u8} {h.level} ");
    report(sq(8));
    io.print(" ");
    buffer[0] = 1;
    io.println($"{answer()}");
}
