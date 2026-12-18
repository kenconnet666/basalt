//*
MSF 容器（PDB 的外层，参考 microsoft-pdb 的 msf.cpp、raddebugger 的 msf、LLVM 的 MSFBuilder）：一堆编了号的流，每个流散在文件里的几个块上。
块 0 是超级块（魔数、块大小、块数、目录多大、目录的块表在哪一块）；块 1、2 是空闲块位图（以后每 block_size 个块的第 1、2 块也是，
不能给流用）；目录是“流的个数、各流的字节数、各流的块号”，自己也放在几个块上，这些块的块号写在块表那一块里。
写的时候各流按编号接着放，再放目录和块表；位图里用了的块记 0、没用的记 1。读回来用 std.diag.sym.pdb 的 Msf（测试里对着它查）。
*//
import std.core.mem;
import std.core.collections.{List, RawList};

pub const block_size: u32 = 4096;

const magic = "Microsoft C/C++ MSF 7.00\r\n\x1a" ++ "DS\x00\x00\x00";

pub const Msf = struct {
    a: mem.Allocator,
    streams: RawList(RawList(u8)) = .{},

    pub fn init(a: mem.Allocator) Msf {
        return .{ .a };
    }

    pub fn deinit(self: *Msf) void {
        for *s in self.streams.items { s.deinit(self.a); }
        self.streams.deinit(self.a);
    }

    // 新加一个流（空的），给出编号
    pub fn add(self: *Msf) u32 {
        self.streams.push(self.a, .{});
        return (self.streams.items.len - 1) as u32;
    }

    // 编号是 n 的流（不够的话补上空的）：往里写内容
    pub fn stream(self: *Msf, n: u32) *RawList(u8) {
        while (self.streams.items.len <= n as usize) self.streams.push(self.a, .{});
        return &self.streams.items[n];
    }

    // 拼成整个文件（从 a 分配）
    pub fn finish(self: *Msf, a: mem.Allocator) []u8 {
        const bs = block_size as usize;
        var next: u32 = 3; // 0 超级块，1、2 位图
        // 每个流的块号
        var blocks = List(u32).init(a);
        defer blocks.deinit();
        for s in self.streams.items {
            for _ in [0..s.items.len.div_ceil(bs)) { blocks.push(take(&next)); }
        }
        // 目录：流的个数、各流的字节数、各流的块号
        var dir = List(u8).init(a);
        defer dir.deinit();
        dir.append_int(u32, self.streams.items.len as u32, .little);
        for s in self.streams.items { dir.append_int(u32, s.items.len as u32, .little); }
        for b in blocks.items { dir.append_int(u32, b, .little); }
        const dir_blocks = mem.alloc(a, u32, dir.items.len.div_ceil(bs));
        defer mem.free(a, dir_blocks);
        for *b in dir_blocks { b.* = take(&next); }
        const map_block = take(&next); // 块表：目录的块号（一块装 1024 个，目录到 4 MB 都够）
        const nblocks = next as usize;
        const out = mem.alloc(a, u8, nblocks * bs);
        mem.set(out, 0);
        // 超级块
        mem.copy(out, magic);
        mem.write(u32, out[32..].ptr, block_size, .little);
        mem.write(u32, out[36..].ptr, 1, .little); // 用块 1 的那份位图
        mem.write(u32, out[40..].ptr, nblocks as u32, .little);
        mem.write(u32, out[44..].ptr, dir.items.len as u32, .little);
        mem.write(u32, out[52..].ptr, map_block, .little);
        // 流
        var k: usize = 0;
        for s in self.streams.items {
            var done: usize = 0;
            while (done < s.items.len) {
                const n = #min(bs, s.items.len - done);
                const at = blocks.items[k] as usize * bs;
                mem.copy(out[at .. at + n], s.items[done .. done + n]);
                done += n;
                k += 1;
            }
        }
        // 目录和块表
        for b, i in dir_blocks, [0..) {
            const n = #min(bs, dir.items.len - i * bs);
            mem.copy(out[b as usize * bs ..], dir.items[i * bs .. i * bs + n]);
            mem.write(u32, out[map_block as usize * bs + 4 * i ..].ptr, b, .little);
        }
        // 位图：各区间的第 1 块拼成一张大位图（先全记成空闲），再把用了的块清 0
        var fpm: usize = 1;
        while (fpm < nblocks) : (fpm += bs) { mem.set(out[fpm * bs .. (fpm + 1) * bs], 0xff); }
        mark_used(out, nblocks);
        return out;
    }
};

// 下一个能给流用的块：跳过各区间的第 1、2 块（位图）
fn take(next: *u32) u32 {
    while (next.* % block_size == 1 or next.* % block_size == 2) next.* += 1;
    const b = next.*;
    next.* += 1;
    return b;
}

// 位图：块 b 的那一位在第 1 块位图的第 b 位（块 1 起连续的几块位图拼起来当一张大位图；同 LLVM 的 MSFBuilder：
// 位图块散在每个区间的第 1 块，按区间顺序拼）；0..nblocks 都用了，清 0
fn mark_used(out: []u8, nblocks: usize) void {
    const bs = block_size as usize;
    for b in [0..nblocks) {
        const byte = b / 8;
        const fpm_block = 1 + (byte / bs) * bs; // 第几个区间的位图块
        out[fpm_block * bs + byte % bs] &= ~((1 as u8) << #trunc(u3, b % 8));
    }
}

// ---------------------------------------------------------------- 测试

import std.diag.sym.pdb as read_pdb; // 读回来对照

test "MSF：写几个流、读回来一样（空的流、跨块的、一块正好装满的）" {
    const a = mem.c_allocator();
    var m = Msf.init(a);
    defer m.deinit();
    const s0 = m.add();
    const s1 = m.add();
    const s2 = m.add();
    const s3 = m.add();
    _ = s0; // 空的
    for i in [0..10000) { m.stream(s1).push(a, #trunc(u8, i * 7)); }
    for i in [0..4096) { m.stream(s2).push(a, #trunc(u8, i)); }
    m.stream(s3).append_slice(a, "hello");
    const file = m.finish(a);
    defer mem.free(a, file);
    try #expect(file.len % 4096 == 0);
    var r = try read_pdb.Msf.open(a, file);
    defer r.deinit(a);
    try #expect(r.sizes.len == 4);
    const b1 = try r.stream(a, 1);
    defer mem.free(a, b1);
    try #expect(b1.len == 10000 and b1[9999] == #trunc(u8, 9999 * 7));
    const b2 = try r.stream(a, 2);
    defer mem.free(a, b2);
    try #expect(b2.len == 4096 and b2[4095] == 0xff);
    const b3 = try r.stream(a, 3);
    defer mem.free(a, b3);
    try #expect(b3 == "hello");
    const b0 = try r.stream(a, 0);
    defer mem.free(a, b0);
    try #expect(b0.len == 0);
}
