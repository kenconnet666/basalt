// 裸机的基本功（syntax.md 第 19.3 节）：复位时拷 .data、清 .bss，结构体的拷贝（memcpy）、切片、经 *volatile 的读写、
// #asm 读 PRIMASK，semihosting 的输出；M0（ARMv6-M：没有除法、只有 Thumb-1）、M3、M4 都跑
// #targets: thumbv6m-none, thumbv7m-none, thumbv7em-none
// #release
// #output: data ok
// #output: bss ok
// #output: copy ok
// #output: volatile ok
// #output: asm ok
import std.cortex_m;

const Point = struct { x: i32, y: i32, tag: [6]u8 };

var counter: u32 = 41; // .data
var zeros: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 }; // 全是 0 的放 .bss
var reg: u32 = 0;

fn sum(xs: []const u32) u32 {
    var s: u32 = 0;
    for x in xs { s += x; }
    return s;
}

pub fn main() void {
    counter += 1;
    cortex_m.semihosting.println(if (counter == 42) "data ok" else "data wrong");
    cortex_m.semihosting.println(if (sum(&zeros) == 0) "bss ok" else "bss wrong");
    const a = Point{ .x = 3, .y = -4, .tag = .{ 'b', 'a', 's', 'a', 'l', 't' } };
    var b = a; // 整个结构体拷过去
    b.x += 1;
    cortex_m.semihosting.println(if (b.x == 4 and b.y == -4 and b.tag[5] == 't' and a.x == 3) "copy ok" else "copy wrong");
    const r: *volatile u32 = &reg;
    r.* = 5;
    r.* |= 2;
    cortex_m.semihosting.println(if (r.* == 7) "volatile ok" else "volatile wrong");
    cortex_m.semihosting.println(if (cortex_m.interrupts_enabled()) "asm ok" else "asm wrong");
}
