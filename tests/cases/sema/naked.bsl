// @naked（syntax.md 第 19.3 节）：没有序言、尾声，体只能是 #asm；参数是标量、汇编里引用不到，返回 void 或 noreturn、不是 inline 的

@naked
export fn fine() void {
    #asm("bx lr");
}

@naked
fn never_back() noreturn {
    #asm("b .");
}

// 标量的参数：按约定在寄存器里，汇编自己读（没用到也不报）
@naked
fn takes(x: u32, p: *u8) void {
    #asm("bx lr");
}

@naked
fn wide(s: []const u8) void { // #error(S025): integers, floats, bools or pointers
    #asm("bx lr");
}

@naked
fn reads(x: u32) void {
    #asm("mov r0, {0}", .{ .in = .{.{ "r", x }} }); // #error(S025): inputs are functions or constants
}

@naked
fn constant(x: u32) void {
    #asm("mov r0, {0}", .{ .in = .{.{ "i", 7 as u32 }} });
}

@naked(1) // #error(S025): '@naked' takes no arguments
fn args() void {
    #asm("bx lr");
}

@naked
fn gives() u32 { // #error(S025): returns void or noreturn
    #asm("bx lr");
}

@naked
fn locals() void {
    var x: u32 = 1; // #error(S025): only '#asm(…)' statements
    x += 1;
}

pub fn main() void {
    fine();
    never_back();
}
