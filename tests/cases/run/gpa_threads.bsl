// 通用分配器压一遍：八个线程乱要乱放，大小从几个字节到 3 MB（小块、八格一页的、自己占几格的、找系统的都有），一半递给别的线程放，
// 每块写上自己的花纹、放以前核对；realloc 搬来搬去内容还在；线程都走了以后没有漏着的格子
// #not: wasm32
// #release
// #output: orphans: hardly any
// #output: blocks are their own: true
// #output: slots left: 0
// #output: given back after a burst: true
import std.core.atomic;
import std.core.mem;
import std.core.random;
import std.heap;
import std.io;
import std.thread;
import std.thread.sync;

const Block = struct { bytes: []u8, mark: u8 };

// 递块用的格子：放进去的换出来原来那块，换出来的自己放
const Shelf = struct { lock: sync.Mutex = .{}, slots: [256]?Block = #zero([256]?Block) };

var wrong = atomic.Atomic(u32){};

fn size_for(r: *random.Random) usize {
    const top = switch (r.index(10)) {
        0, 1, 2 => 200 as usize, 3, 4 => 9000, 5, 6 => 70_000, 7, 8 => 600_000, else => 3_000_000
    };
    return 1 + r.index(top);
}

// 头尾和中间隔一段写一个：大块不用每个字节都碰
fn paint(b: Block) void {
    var i: usize = 0;
    while (i < b.bytes.len) : (i += 509) b.bytes[i] = b.mark +% #trunc(u8, i);
    b.bytes[b.bytes.len - 1] = b.mark;
}

fn intact(b: Block) bool {
    if (b.bytes[b.bytes.len - 1] != b.mark) return false;
    var i: usize = 0;
    while (i + 1 < b.bytes.len) : (i += 509) { if (b.bytes[i] != b.mark +% #trunc(u8, i)) return false; }
    return true;
}

fn drop(a: mem.Allocator, b: Block) void {
    if (!intact(b)) _ = wrong.fetch_add(1, .relaxed);
    mem.free(a, b.bytes);
}

fn work(shelf: *Shelf, seed: u64) void {
    const a = heap.gpa();
    var r = random.Random.init(seed);
    var mine: [64]?Block = #zero([64]?Block);
    for n in [0 as u32..6000) {
        const i = r.index(mine.len);
        if (mine[i]) |b| {
            if (r.index(4) == 0) { // 变大变小：前面那段要还在
                const new = mem.realloc(a, b.bytes, size_for(&r));
                const kept = #min(new.len, b.bytes.len);
                var at: usize = 0;
                while (at + 1 < kept) : (at += 509) { if (new[at] != b.mark +% #trunc(u8, at)) _ = wrong.fetch_add(1, .relaxed); }
                mine[i] = .{ .bytes = new, .mark = b.mark };
                paint(mine[i].!);
                continue;
            }
            mine[i] = null;
            if (r.index(2) == 0) { drop(a, b); continue; }
            const k = r.index(shelf.slots.len);
            var g = shelf.lock.lock();
            const was = mem.replace(&shelf.slots[k], b);
            g.deinit();
            if (was) |x| drop(a, x);
            continue;
        }
        const b = Block{ .bytes = mem.alloc(a, u8, size_for(&r)), .mark = #trunc(u8, n) ^ #trunc(u8, seed * 37) };
        paint(b);
        mine[i] = b;
    }
    for x in mine { if (x) |b| drop(a, b); }
}

fn round(shelf: *Shelf, from: u64) !void {
    var all: [8]thread.Thread(void) = undefined;
    for *t, i in &all, [0 as u64 ..) { t.* = try thread.spawn(heap.gpa(), .{}, work, .{ shelf, from + i }); }
    for *t in &all { t.join(); }
}

pub fn main() !void {
    const shelf = mem.create(heap.gpa(), Shelf);
    shelf.* = .{};
    for i in [0 as u64..3) { try round(shelf, i * 8 + 1); } // 线程换了三批：上一批留下的没主的页要接着用
    for x in shelf.slots { if (x) |b| drop(heap.gpa(), b); }
    mem.destroy(heap.gpa(), shelf);
    const left = heap.gpa_stats(); // 块全放完了：没主的页不该留（正退出的那一下刚好有人放的除外）
    io.println($"orphans: {if (left.pages_abandoned < 4) "hardly any" else "many"}");
    io.println($"blocks are their own: {wrong.load(.relaxed) == 0}");
    try thread_leaves();
    burst();
}

// 另起一个线程，走的时候手里的都还掉；没主的页只有块全放完了的，收养来也就还了
fn thread_leaves() !void {
    const before = heap.gpa_stats();
    var t = try thread.spawn(heap.gpa(), .{}, work_alone, .{});
    t.join();
    const after = heap.gpa_stats();
    io.println($"slots left: {after.pages_used -| before.pages_used}");
}

fn work_alone() void {
    const a = heap.gpa();
    for size in [_]usize{ 20, 5000, 30_000, 64 * 1024, 64 * 1024 + 1, 128 * 1024, 1_000_000, 2_000_000, 2_200_000 } {
        for _ in [0..5) { mem.free(a, mem.alloc(a, u8, size)); }
    }
}

// 一下子要 300 MB 再全放掉：留着的（线程手里的、提交着没人用的）要落回几 MB，不是一直占着
fn burst() void {
    const a = heap.gpa();
    const before = heap.gpa_stats();
    const all = mem.alloc(a, []u8, 600);
    defer mem.free(a, all);
    for *b, i in all, [0..) { b.* = mem.alloc(a, u8, if (i % 2 == 0) 500_000 else 30_000 + i * 50); b.*[0] = 1; }
    for b in all { mem.free(a, b); }
    const after = heap.gpa_stats();
    const mine = after.pages_used -| before.pages_used; // 线程手里留的 4 MB，和几档各自最近用的那页
    io.println($"given back after a burst: {mine < 192 and after.pages_cached <= 2 * #max(after.pages_used, 64)}");
}
