// 嵌入式的写法（syntax.md 第 19.3 节）
// *volatile T：*T 能当 *volatile T 用，反过来不行；取经 *volatile 的位置的地址得 *volatile；as 不能丢掉 volatile；切片不带 volatile，不让切
const Regs = struct { data: u32, buf: [4]u8 };

fn read(p: *u32) u32 {
    return p.*;
}

fn read_v(p: *volatile u32) u32 {
    return p.*;
}

fn opaque_of(p: *anyopaque) void {
    _ = p;
}

pub fn uses(r: *volatile Regs, m: [*]volatile u8, x: *u32) void {
    _ = read_v(x);
    _ = read_v(&r.data);
    _ = read(&r.data); // #error(S002): expected *u32, found *volatile u32
    _ = &r.data as *u32; // #error(S002): 'as' can't drop volatile from a pointer
    _ = &r.data as *volatile u32;
    _ = m[0..2]; // #error(S002): can't slice volatile memory
    _ = r.buf[0..2]; // #error(S002): can't slice volatile memory
    _ = m[1];
    opaque_of(r); // #error(S002): expected *anyopaque, found *volatile Regs
    const q: *volatile Regs = r;
    _ = q.*;
}

// #asm：模板和约束是编译期的字符串；操作数是整数、浮点、指针、向量；模板里的 {n} 要有那个操作数；pure 的要有输出
pub fn asm_uses(x: u32, r: Regs) u32 {
    #asm("cpsid i", .{ .clobber = .{"memory"} });
    const p = #asm("mrs {0}, primask", .{ .out = .{ "=r", u32 } });
    _ = #asm("add {0}, {1}, {2}", .{ .out = .{ "=r", u32 }, .in = .{ .{ "r", x }, .{ "r", p } }, .pure = true });
    _ = #asm("mov {1}, {0}", .{ .out = .{ "r", u32 }, .in = .{.{ "r", x }} }); // #error(S010): an output's constraint starts with '='
    _ = #asm("mov {3}, {0}", .{ .out = .{ "=r", u32 }, .in = .{.{ "r", x }} }); // #error(S010): the template uses operand 3, there are 2
    _ = #asm("mov {x}, {0}", .{ .out = .{ "=r", u32 } }); // #error(S010): '{x}' in the template isn't an operand
    #asm("nop", .{ .in = .{.{ "r", r }} }); // #error(S002): an '#asm' operand is an integer, a float, a pointer or a vector, found Regs
    #asm("nop", .{ .in = .{.{ "r", 3 }} }); // #error(S026): an '#asm' input needs a typed value
    #asm("nop", .{ .pure = true }); // #error(S010): a pure '#asm' needs an output
    #asm("nop", .{ .memory = true }); // #error(S010): '#asm' takes the template
    return p;
}
