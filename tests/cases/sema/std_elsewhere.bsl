// 标准库的函数照别的语言叫：说这里在哪个模块、怎么写
import std.core.json;
import std.core.mem;
import std.core.time;
import std.io;
import std.thread;

pub fn main() void {
    const a = mem.c_allocator();
    const s = json.stringify(a, 1); // #error(S012): a value turns into text with 'try json.to_text(a, value)'
    const p = json.loads("1"); // #error(S001): unknown function 'json.loads': write 'try json.parse(T, a, "1")'
    time.sleep(1); // #error(S001): unknown function 'time.sleep': write 'thread.sleep(.from_secs(1))' (import std.thread)
    const t = time.time(); // #error(S001): unknown function 'time.time': write 'time.Instant.now()'
    const line = io.input("name"); // #error(S012): lines come from a reader
    const w = thread.start(1); // #error(S012): module 'thread' has no 'start'; did you mean 'spawn'?
    mem.memcpy(1, 2); // #error(S012): module 'mem' has no 'memcpy'; did you mean 'copy'?
    mem.memset(1, 2); // #error(S012): bytes are filled with 'mem.set(bytes, value)'
    _ = .{ s, p, t, line, w };
}
