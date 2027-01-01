// 写一个 MQTT 代理撞出来的：别的语言里内存写手的名字、没有的写法说到点子上
import std.io;
import std.core.mem;
import std.core.text.ascii;

pub fn main() void {
    const a = mem.c_allocator();
    const w = io.MemoryWriter.init(a); // #error(S012): did you mean 'BytesWriter'?
    _ = w;
    var b = io.BytesWriter.init(a);
    defer b.deinit();
    b.write_u16(1); // #error(S012): did you mean 'int'?
    b.append("x"); // #error(S012): did you mean 'add'?
    _ = b.written(); // #error(S012): did you mean 'data'?
    _ = ascii.is_ascii('x');
    _ = kind_of(6);
}

// 每一支都是枚举的名字、.{ … } 的 switch，后面写 as 就有类型了
const Kind = enum { wired, wireless, other };
fn maybe(n: i32) ?Kind { return if (n == 0) .other else null; }
fn kind_of(n: i32) Kind {
    const k = maybe(n) ?? (switch (n) { 6 => .wired, 71 => .wireless, else => .other }) as Kind;
    return k;
}

// 区间后面写 .step(2)：序列那边叫 step_by
fn stepped(n: usize) usize {
    var t: usize = 0;
    for i in [0..n).step(2) { t += i; } // #error(P001): 'seq.range(0, n).step_by(2)'
    return t;
}
