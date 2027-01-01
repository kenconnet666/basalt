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
}
