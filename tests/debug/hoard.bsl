// 给 basalt profile --memory 看的（debug.py）：hold 要的一直占着，churn 要了就还，占得最多的是 burst 那一会儿
import std.io;
import std.core.mem;
import std.core.time;
import std.core.collections.{List};
import std.thread;

@inline(.never)
fn hold(a: mem.Allocator, n: usize) []u8 {
    const xs = mem.alloc(a, u8, n);
    xs.fill(1);
    return xs;
}

@inline(.never)
fn burst(a: mem.Allocator) usize {
    var xs = List([]u8).init(a);
    defer xs.deinit();
    defer { for x in xs.items { mem.free(a, x); } }
    for _ in [0..20) {
        const x = mem.alloc(a, u8, 1 << 20);
        x.fill(2);
        xs.push(x);
        thread.sleep(time.Duration.from_ms(5));
    }
    thread.sleep(time.Duration.from_ms(80)); // 占得最多的那一刻留一会儿：机器忙的时候也采得到
    return xs.items.len;
}

pub fn main() !void {
    const a = mem.c_allocator();
    const kept = hold(a, 6 << 20);
    defer mem.free(a, kept);
    thread.sleep(time.Duration.from_ms(100));
    const n = burst(a);
    thread.sleep(time.Duration.from_ms(100));
    io.println($"done {n} {kept[7]}");
}
