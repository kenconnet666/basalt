// 发布档里跳到了不是代码的地方（坏的函数指针、坏的枚举值进了跳转表）：照样报是什么、在哪，不是一声不吭地没了
// #not: wasm32, runner（没有子进程；模拟器里起不了自己）
// #release
// #output: code 102
// #output: crash: 
// #output: release_bad_jump.go
import std.heap;
import std.io;
import std.io.process;

var table: [4]*const u32 = undefined;
var word: u32 = 7;

@inline(.never)
fn go(n: usize) u32 {
    const f = #bit_cast(*fn (u32) u32, #int_from_ptr(table[n]));
    return f(3) + 1;
}

pub fn main() !void {
    const a = heap.gpa();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) {
        for *t in &table { t.* = &word; }
        io.println($"{go(args.list.len)}");
        return;
    }
    var r = try process.run(io.blocking(), a, .{ .argv = &.{ args.list[0], "x" } });
    defer r.deinit(a);
    io.println($"code {r.code}\n{r.stderr}");
}
