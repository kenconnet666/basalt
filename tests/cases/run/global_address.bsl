// 全局的初值里放地址常量（同 C：链接时才定的地址）：&全局变量、它的字段、常量下标的元素、#ptr_from_int(常量)；
// 放在结构体、数组、可空里也行；指向的全局在后面才声明、别的全局再指回来也行
// #output: 5 7 8 30 2 1 double
// #output: 9 9 41 1 true
// #output: b a b
import std.io;

fn double(x: i32) i32 {
    return x * 2;
}

const Pair = struct { a: i32, b: i32 };
const Op = struct { name: []const u8, ctx: *anyopaque, run: *fn (i32) i32, at: ?*i32 = null };
const Node = struct { name: []const u8, next: ?*const Node };

var counter: i32 = 5;
var pair = Pair{ .a = 7, .b = 8 };
var grid = [_][3]i32{ .{ 10, 20, 30 }, .{ 40, 50, 60 } };

const at: *i32 = &counter;
const second: *i32 = &pair.b;
const cell: *i32 = &grid[0][2];
const row: *[3]i32 = &grid[1];
var later_ptr: *i32 = &later; // 指向的在后面才声明
var later: i32 = 2;
const sentinel = #ptr_from_int(*anyopaque, 1);
const op = Op{ .name = "double", .ctx = #ptr_from_int(*anyopaque, 1), .run = double, .at = &counter };
const ops = [_]Op{ op, .{ .name = "raw", .ctx = &pair, .run = double } };
const erased: *anyopaque = &counter;
const maybe: ?*i32 = &pair.a;

// 两个全局互相指（都写了类型：不然谁的类型都要先看对方的）
const first: Node = .{ .name = "a", .next = &last };
const last: Node = .{ .name = "b", .next = &first };

pub fn main() void {
    io.println($"{at.*} {pair.a} {second.*} {cell.*} {later_ptr.*} {#int_from_ptr(sentinel)} {op.name}");
    at.* = 9; // 指着的就是那个全局变量
    row[0] = 41;
    const through = erased as *i32;
    io.println($"{counter} {through.*} {grid[1][0]} {#int_from_ptr(ops[0].ctx)} {ops[1].ctx == (&pair as *anyopaque) and maybe.! == &pair.a}");
    io.println($"{first.next.!.name} {last.next.!.name} {first.next.!.next.!.next.!.name}");
}
