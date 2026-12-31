// 照直觉写线程、拼文本撞到的：线程怎么起、通道在哪个模块、从中间开始找、往后接一截文本，各说得出这里怎么写
import std.core.mem;
import std.io;
import std.core.collections.{List};

fn work(jobs: *Channel(u32)) void { // #error(S001): it's in the module 'std.thread', add 'import std.thread.{Channel};'
    while (jobs.recv()) |j| { _ = j; }
}

fn threads() void {
    var ts: [2]Thread = undefined; // #error(S001): a thread is started with 'thread.spawn(a, .{}, f, .{ args })'
    _ = &ts;
    var m: Mutex = .{}; // #error(S001): it's in the module 'std.thread.sync'
    _ = &m;
}

fn text() void {
    const s = "a**b**";
    const i = s.index_of("**", 3) ?? 0; // #error(S010): 'index_of_from' takes (needle, from)
    var out: List(u8) = .init(mem.c_allocator());
    defer out.deinit();
    out.append("<b>"); // #error(S012): a piece of text goes on the end with 'append_slice(s)'
    out.append_slice("<b>");
    out.print($"{i}");
}

fn paths() void {
    const a = mem.c_allocator();
    const p = io.path.join(a, .{ "data", "a.txt" }); // #error(S010): 'join' takes the parts one by one, two to four of them, 'join_all' a list of any length: 'io.path.join(a, "data", "a.txt")'
    _ = p;
}

pub fn main() void {
    paths();
    threads();
    text();
}
