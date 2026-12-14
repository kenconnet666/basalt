// @naked（syntax.md 第 19.3 节）：没有序言、尾声，体只能是 #asm；没有参数、返回 void 或 noreturn、不是 inline 的

@naked
export fn fine() void {
    #asm("bx lr");
}

@naked
fn never_back() noreturn {
    #asm("b .");
}

@naked // #error(S025): takes no parameters
fn takes(x: u32) void {
    _ = x;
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
