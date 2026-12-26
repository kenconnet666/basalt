//*
Arena（docs/std.md 第 5 节）：从后备分配器一大块一大块地要（每块至少是上一块的两倍，到 max_chunk 为止），按顺序切给调用方。
单个的 free / resize 只对最后一块起作用（别的什么也不做）；reset 全部收回、合成一块留着下次用；deinit 都还给后备分配器。只给一个线程用。

    var arena = mem.Arena.init(mem.c_allocator());
    // 用完后调用 arena.deinit()，提前返回也要释放。
    const a = arena.allocator();
*//

import std.core.collections.arena_containers.{ArenaList, ArenaMap}; // arena.list(T)、arena.map(K, V) 造的

// 块的头：放在每块的开头，块串成链表（最新的在前）
const Chunk = struct {
    next: ?*Chunk,
    size: usize, // 整块的大小（含头）
};

const first_chunk: usize = 4096;
// 再大就不翻倍了：最后一块平均空着一半，翻倍的话几百 MB 的 arena 要多占几百 MB（申请了就算进程的，哪怕一个字节没写；
// 2026-12-21 编译器的语言服务量的：用了 383 MB、占着 734 MB）。4 MB 一块时块的开销看不见
const max_chunk: usize = 4 << 20;
const kept_chunk: usize = 64 << 20; // reset 最多留这么多：偶尔特别大的一轮不一直占着

pub const Arena = struct {
    backing: Allocator,
    chunks: ?*Chunk = null,
    end: usize = 0, // 最新那块用到哪（从块的开头算，含头）

    pub fn init(backing: Allocator) Arena {
        return .{ .backing };
    }

    // 全还给后备分配器（之前切出去的都不能再用）
    pub fn deinit(self: *Arena) void {
        var it = self.chunks;
        while (it) |chunk| {
            it = chunk.next;
            self.backing.free(chunk as [*]u8, chunk.size, 16);
        }
        self.chunks = null;
        self.end = 0;
    }

    // 全部收回，留一块接着用。这一轮用了好几块的换成一块、有它们加起来那么大（同 Zig 的 retain_capacity，最多 kept_chunk）：
    // 每一轮差不多大的（界面的一帧）以后不再向后备分配器要
    pub fn reset(self: *Arena) void {
        const first = self.chunks ?? return;
        self.end = #size_of(Chunk);
        if (first.next == null) return;
        var total: usize = 0;
        var it: ?*Chunk = first;
        while (it) |chunk| {
            it = chunk.next;
            total += chunk.size;
            self.backing.free(chunk as [*]u8, chunk.size, 16);
        }
        self.chunks = null;
        self.end = 0;
        _ = self.add_chunk(#min(total, kept_chunk)); // 要不到：下次用时再要
    }

    // 接口值：借着 self，self 要比用它的东西活得久
    // 绑在这块 arena 上的列表、表（std.core.collections 的 ArenaList / ArenaMap）：增删不用传分配器，不用 deinit（跟着 arena 一起放）
    pub fn list(self: *Arena, T: type) ArenaList(T) {
        return .{ .arena = self };
    }

    pub fn map(self: *Arena, K: type, V: type) ArenaMap(K, V) {
        return .{ .arena = self };
    }

    pub fn allocator(self: *Arena) Allocator {
        return self as Allocator;
    }

    pub fn alloc(self: *Arena, size: usize, align: usize) ?[*]u8 {
        if (self.chunks) |chunk| {
            const base = #int_from_ptr(chunk);
            const start = align_forward(base + self.end, align) - base;
            if (start <= chunk.size and chunk.size - start >= size) {
                self.end = start + size;
                return (chunk as [*]u8) + start;
            }
        }
        return self.alloc_chunk(size, align);
    }

    // 新的一块：放得下这次的（连头、对齐），至少是上一块的两倍（少走的那条路，不内联进 alloc）
    @cold
    @inline(.never)
    fn alloc_chunk(self: *Arena, size: usize, align: usize) ?[*]u8 {
        var want = #size_of(Chunk) + size + align;
        if (self.chunks) |chunk| {
            want = #max(want, #min(chunk.size * 2, max_chunk));
        } else if (want < first_chunk) {
            want = first_chunk;
        }
        if (!self.add_chunk(want)) return null;
        return self.alloc(size, align);
    }

    fn add_chunk(self: *Arena, size: usize) bool {
        const p = self.backing.alloc(size, 16) ?? return false;
        const chunk = p as *Chunk;
        chunk.* = .{ .next = self.chunks, .size };
        self.chunks = chunk;
        self.end = #size_of(Chunk);
        return true;
    }

    pub fn resize(self: *Arena, p: [*]u8, old: usize, new: usize, align: usize) bool {
        _ = align;
        const chunk = self.chunks ?? return false;
        if (!self.is_last(p, old)) return new <= old; // 中间的块：变小就当变了（多出来的不收回）
        const start = self.end - old;
        if (chunk.size - start < new) return false;
        self.end = start + new;
        return true;
    }

    pub fn free(self: *Arena, p: [*]u8, size: usize, align: usize) void {
        _ = align;
        if (self.is_last(p, size)) self.end -= size;
    }

    fn is_last(self: *const Arena, p: [*]u8, size: usize) bool {
        const chunk = self.chunks ?? return false;
        return size <= self.end and p == (chunk as [*]u8) + (self.end - size);
    }
};

import std.core.testing;

test "reset：用过好几块的合成一块，下一轮一样多就不再向后备要" {
    var arena = Arena.init(testing.allocator());
    defer arena.deinit();
    const round = |x: *Arena| => { for i in [0..64) { _ = x.alloc(1 << 10 << (i % 4), 8); } };
    round(&arena);
    try #expect(arena.chunks.!.next != null);
    arena.reset();
    const only = arena.chunks.!;
    try #expect(only.next == null);
    for _ in [0..3) {
        round(&arena);
        try #expect(arena.chunks == only and only.next == null);
        arena.reset();
    }
}
