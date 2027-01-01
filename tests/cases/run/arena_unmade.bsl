// #exit: 101
// #output: panic: this mem.Arena was never made: it's still 'undefined'
// 结构体整个写了 undefined，里面的 Arena 没 init 就要内存：说的是没造过，不是搬走了
import std.core.mem;

const Client = struct { n: i32, arena: mem.Arena };

pub fn main() void {
    var c: Client = undefined;
    const a = c.arena.allocator();
    _ = mem.new(a, 3 as i32);
}
