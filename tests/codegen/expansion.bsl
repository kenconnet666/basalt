// 运行条件、跨文件嵌套展开和重复调用点共用一份输入。普通函数和插值洞各有源码位置。
import std.io;
import .reference;

var trace: u32 = 0;

@inline(.never)
fn mark(n: u32) u32 {
    trace = trace * 10 + n;
    return n;
}

@inline(.never)
fn resume_value(n: u32) u32 {
    return n * 2;
}

@inline(.never)
fn expanded(seed: u32, stop: bool) u32 {
    const before = seed + 1;
    const a = reference.pass_parts(before, $"{mark(2)} {mark(if (stop) 0 else 3)} {mark(4)}");
    const b = reference.pass_parts(a, $"{mark(5)}");
    return resume_value(b);
}

pub fn main() void {
    const first = expanded(10, true);
    if (trace != 205 or first != 40) #panic("early return");
    trace = 0;
    const second = expanded(20, false);
    if (trace != 2345 or second != 74) #panic("order");
    io.println("expansion ok");
}
