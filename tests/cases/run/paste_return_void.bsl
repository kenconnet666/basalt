// 贴进调用处的函数（收插值字符串、收回调的）里也能写 return f();，f 是 void：先算它再跳出去，同普通的函数
// #output: loud: 7
// #output: quiet: 7
// #output: after
import std.core.fmt;
import std.io;

fn loud(s: fmt.Interp) void {
    io.print("loud: ");
    io.println(s);
}

fn say(big: bool, s: fmt.Interp) void {
    if (big) return loud(s);
    io.print("quiet: ");
    return io.println(s);
}

pub fn main() void {
    const n: u32 = 7;
    say(true, $"{n}");
    say(false, $"{n}");
    io.println("after");
}
