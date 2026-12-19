// 容器：排序、HashMap 的增删查、List 的追加（比较、分支预测、内存访问）
import std.core.collections.{HashMap, List};
import std.core.slice;
import std.core.mem;

var sink: u64 = 0;

bench "排序 10 万个 u64" {
    const xs = mem.alloc(alloc(), u64, 100_000);
    defer mem.free(alloc(), xs);
    for *x in xs { x.* = next(); }
    slice.sort(xs);
    sink +%= xs[0];
}

bench "HashMap：10 万次插入、查找" {
    var m = HashMap(u64, u64){};
    defer m.deinit(alloc());
    for i in [0..100_000) { m.put(alloc(), (i as u64) *% 0x9E3779B97F4A7C15, i as u64); }
    var hit: u64 = 0;
    for i in [0..100_000) {
        if (m.get((i as u64) *% 0x9E3779B97F4A7C15)) |v| hit +%= v;
    }
    sink +%= hit;
}

bench "List：追加 100 万个再求和" {
    var l = List(u32).init(alloc());
    defer l.deinit();
    for i in [0..1_000_000) { l.push(i as u32); }
    var s: u64 = 0;
    for v in l.items { s += v; }
    sink +%= s;
}
