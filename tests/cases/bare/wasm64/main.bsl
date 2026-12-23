// 裸的 wasm64（wasm64-none、std.wasm）：入口 _start、经宿主的输出，64 位指针的切片、结构体的拷贝、128 位整数的乘（soft_ti）、
// #round（一半的远离 0：没有指令也没有 C 数学库，编译器自己展开）、
// main 返回错误（错误名打到标准错误、退出码 1）；在 Node 里跑（tools/ci/wasm_run.mjs 给宿主的导入）
// #targets: wasm64-none
// #release
// #exit: 1
// #output: hello from wasm64
// #output: ptr 8
// #output: copy ok
// #output: slice ok
// #output: wide ok
// #output: round ok
// #output: error.done
import std.wasm;

const Point = struct { x: i64, y: i64, tag: [6]u8 };

fn wide(a: u128, b: u128) u128 {
    return a * b;
}

fn sum(xs: []const u32) u32 {
    var s: u32 = 0;
    for x in xs { s += x; }
    return s;
}

pub fn main() !void {
    wasm.print("hello from wasm64\n");
    if (#size_of(usize) == 8 and #size_of(*u8) == 8) wasm.print("ptr 8\n");
    const a = Point{ .x = 1, .y = 2, .tag = .{ 'a', 'b', 'c', 'd', 'e', 'f' } };
    var b = a;
    b.x += 40;
    if (a.x == 1 and b.x == 41 and b.tag[5] == 'f') wasm.print("copy ok\n");
    const xs = [_]u32{ 1, 2, 3, 4, 5 };
    if (sum(xs[1..#black_box(4 as usize)]) == 9) wasm.print("slice ok\n");
    if (wide(#black_box(0x1_0000_0000_0000_0000 as u128), 3) == 0x3_0000_0000_0000_0000) wasm.print("wide ok\n");
    if (#round(#black_box(2.5 as f64)) == 3 and #round(#black_box(-2.5 as f32)) == -3 and #round(#black_box(0.49 as f64)) == 0)
        wasm.print("round ok\n");
    return error.done;
}
