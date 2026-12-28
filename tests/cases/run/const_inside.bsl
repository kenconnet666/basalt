// 外面只读的，里面也能直接当只读的用：[][]u8 → []const []const u8、*[]u8 → *const []const u8；外面能写的不行。
// 拿着锁算一个值带出来：with_lock 的回调有返回值
import std.core.mem;
import std.io;
import std.thread.sync;

fn total(words: []const []const u8) usize {
    var n: usize = 0;
    for w in words { n += w.len; }
    return n;
}

fn first(p: *const []const u8) u8 { return p.*[0]; }

fn count(w: ?[]const []const u8) usize { return if (w) |x| x.len else 0; }

pub fn main() void {
    const a = mem.c_allocator();
    const words = mem.alloc(a, []u8, 2);
    defer mem.free(a, words);
    words[0] = mem.dupe(a, u8, "ab");
    words[1] = mem.dupe(a, u8, "cde");
    defer for w in words { mem.free(a, w); };
    const view: []const []const u8 = words;
    io.println($"{total(words)} {view[1]} {first(&words[0]):c} {count(words)} {total(&[_][]u8{ words[1], words[0] })}");

    var lock = sync.Mutex{};
    var n: i32 = 4;
    const twice = lock.with_lock(|| => n * 2);
    lock.with_lock(|| => { n = twice; });
    var box = sync.Locked(i32){ .value = 5 };
    io.println($"{n} {box.with_lock(|p| => p.* + 1)}");
}
// #output: 5 cde a 2 5
// #output: 8 6
