// 插值的 :c（syntax.md 第 15 节）：一个字节照原样写，一个码点写成 UTF-8；能带宽度、对齐。编译期就算好的插值照同样的格式
// #output: [b] [  b] [b  ] [中] [  中]
// #output: a b c 中
// #output: h.i
// #output: [ff] [00007] [   ab] [ab.] [true ] [x] [😀] [i32]
// #output: [ff] [00007] [   ab] [ab.] [true ] [x] [😀] [i32]
// #output: 65 0x41
import std.io;
import std.core.text;

const made: []const u8 = $"[{255:x}] [{7:05}] [{"ab":>5}] [{"ab":.<3}] [{true:<5}] [{'x':c}] [{0x1F600:c}] [{i32}]";

pub fn main() void {
    const s = "a b c 中";
    const b = s[2];
    var it = text.chars("中");
    const ch = it.next().!;
    io.println($"[{b:c}] [{b:>3c}] [{b:<3c}] [{ch:c}] [{ch:>4c}]");
    for x in s { io.print($"{x:c}"); }
    io.println("");
    for x in "h\ti" { io.print($"{(if (x < ' ') '.' else x):c}"); }
    io.println("");
    io.println(made);
    io.println($"[{255:x}] [{7:05}] [{"ab":>5}] [{"ab":.<3}] [{true:<5}] [{'x':c}] [{0x1F600:c}] [{i32}]");
    io.println($"{'A' as u8} 0x{'A':x}");
}
