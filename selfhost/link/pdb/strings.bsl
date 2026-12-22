//*
PDB 里的字符串和按名字查的表（参考 LLVM 的 Hash.cpp、NamedStreamMap、PDBStringTableBuilder，microsoft-pdb 的 misc.h、nmt.h）：
- hash_v1：PDB 用的字符串哈希（按 4 字节异或，忽略大小写的那一步同参考实现）；
- NamedStreams：info 流（流 1）里的命名流表（"/names" 这些名字 → 流号），序列化成 PDB 的哈希表（容量、存在位图、删除位图、按桶的键值）；
- Names：“/names” 流——文件名的字符串表，行号表、校验和表按偏移引用它，后面带一张按 hash_v1 放的桶表。
*//
import std.core.mem;
import std.core.collections.{List, RawList, HashMap};

// microsoft-pdb 的 hashSz / LLVM 的 hashStringV1
pub fn hash_v1(s: []const u8) u32 {
    var r: u32 = 0;
    var i: usize = 0;
    while (i + 4 <= s.len) : (i += 4) { r ^= mem.int_at(u32, s, i, .little); }
    if (s.len - i >= 2) {
        r ^= mem.int_at(u16, s, i, .little) as u32;
        i += 2;
    }
    if (i < s.len) r ^= s[i] as u32;
    r |= 0x20202020;
    r ^= r >> 11;
    return r ^ (r >> 16);
}

// 一张 PDB 的哈希表（键、值都是 u32）：桶 = hash % 容量，冲突往后找；装到 2/3 以上容量翻倍（同 LLVM 的 HashTable）
const Table = struct {
    keys: []u32,
    vals: []u32,
    present: []bool,
    size: u32 = 0,

    fn init(a: mem.Allocator, capacity: usize) Table {
        const t = Table{
            .keys = mem.alloc(a, u32, capacity),
            .vals = mem.alloc(a, u32, capacity),
            .present = mem.alloc(a, bool, capacity)
        };
        for *p in t.present { p.* = false; }
        return t;
    }

    fn deinit(self: *Table, a: mem.Allocator) void {
        mem.free(a, self.keys);
        mem.free(a, self.vals);
        mem.free(a, self.present);
    }

    fn put(self: *Table, hash: u32, key: u32, val: u32) void {
        var b = hash as usize % self.keys.len;
        while (self.present[b]) b = (b + 1) % self.keys.len;
        self.keys[b] = key;
        self.vals[b] = val;
        self.present[b] = true;
        self.size += 1;
    }

    // 容量、存在位图、删除位图（空的）、按桶的先后写存在的键值
    fn write(self: *const Table, a: mem.Allocator, out: *RawList(u8)) void {
        out.append_int(a, u32, self.size, .little);
        out.append_int(a, u32, self.keys.len as u32, .little);
        const words = self.keys.len.div_ceil(32);
        out.append_int(a, u32, words as u32, .little);
        for w in [0..words) {
            var bits: u32 = 0;
            for k in [0..32) {
                const b = w * 32 + k;
                if (b < self.keys.len and self.present[b]) bits |= (1 as u32) << #trunc(u5, k);
            }
            out.append_int(a, u32, bits, .little);
        }
        out.append_int(a, u32, 0, .little); // 删除位图：没有
        for b in [0..self.keys.len) {
            if (!self.present[b]) continue;
            out.append_int(a, u32, self.keys[b], .little);
            out.append_int(a, u32, self.vals[b], .little);
        }
    }
};

// info 流里的命名流表
pub const NamedStreams = struct {
    names: List([]const u8),
    streams: List(u32),

    pub fn init(a: mem.Allocator) NamedStreams {
        return .{ .names = List([]const u8).init(a), .streams = List(u32).init(a) };
    }

    pub fn deinit(self: *NamedStreams) void {
        self.names.deinit();
        self.streams.deinit();
    }

    pub fn add(self: *NamedStreams, name: []const u8, stream: u32) void {
        self.names.push(name);
        self.streams.push(stream);
    }

    // 字符串缓冲（各名字以 0 结尾）的大小和内容，再是哈希表（键是名字在缓冲里的偏移，按名字的 hash_v1 低 16 位放）
    pub fn write(self: *const NamedStreams, a: mem.Allocator, out: *RawList(u8)) void {
        var buf: RawList(u8) = .{};
        defer buf.deinit(a);
        var capacity: usize = 8;
        while (self.names.items.len >= capacity * 2 / 3 + 1) capacity *= 2;
        var t = Table.init(a, capacity);
        defer t.deinit(a);
        for name, i in self.names.items, [0..) {
            t.put(hash_v1(name) & 0xffff, buf.items.len as u32, self.streams.items[i]);
            buf.append_slice(a, name);
            buf.push(a, 0);
        }
        out.append_int(a, u32, buf.items.len as u32, .little);
        out.append_slice(a, buf.items);
        t.write(a, out);
    }
};

// “/names” 流：去重的字符串，偏移从缓冲的开头算（偏移 0 是空串）
pub const Names = struct {
    a: mem.Allocator,
    buf: RawList(u8) = .{},
    at: HashMap([]const u8, u32) = .{},
    order: RawList([]const u8) = .{},

    pub fn init(a: mem.Allocator) Names {
        var n = Names{ .a };
        n.buf.push(a, 0);
        return n;
    }

    pub fn deinit(self: *Names) void {
        for x in self.order.items { mem.free(self.a, x); }
        self.buf.deinit(self.a);
        self.at.deinit(self.a);
        self.order.deinit(self.a);
    }

    // 字符串的偏移（第一次见到时加进去）
    pub fn offset(self: *Names, s: []const u8) u32 {
        if (s.len == 0) return 0;
        if (self.at.get(s)) |o| return o;
        const o = self.buf.items.len as u32;
        self.buf.append_slice(self.a, s);
        self.buf.push(self.a, 0);
        const owned = mem.dupe(self.a, u8, s); // 表的键另存一份：缓冲会搬家
        self.at.put(self.a, owned, o);
        self.order.push(self.a, owned);
        return o;
    }

    // 头（签名 0xEFFEEFFE、版本 1、缓冲多大）、缓冲、桶表（个数 + 各桶放字符串的偏移，0 是空）、字符串的个数
    pub fn write(self: *const Names, a: mem.Allocator, out: *RawList(u8)) void {
        out.append_int(a, u32, 0xeffeeffe, .little);
        out.append_int(a, u32, 1, .little);
        const size = mem.align_to(usize, self.buf.items.len, 4);
        out.append_int(a, u32, size as u32, .little);
        out.append_slice(a, self.buf.items);
        for _ in [self.buf.items.len..size) { out.push(a, 0); }
        const n = self.order.items.len;
        const buckets = mem.alloc(a, u32, bucket_count(n));
        defer mem.free(a, buckets);
        for *b in buckets { b.* = 0; }
        for s in self.order.items {
            var b = hash_v1(s) as usize % buckets.len;
            while (buckets[b] != 0) b = (b + 1) % buckets.len;
            buckets[b] = self.at.get(s).!;
        }
        out.append_int(a, u32, buckets.len as u32, .little);
        for b in buckets { out.append_int(a, u32, b, .little); }
        out.append_int(a, u32, n as u32, .little);
    }
};

// 桶的个数：照参考实现（microsoft-pdb 的 NMT::grow）一个个加进去时的增长
fn bucket_count(n: usize) usize {
    var buckets: usize = 1;
    for count in [1 .. n + 1) {
        if (buckets * 3 / 4 < count) buckets = buckets * 3 / 2 + 1;
    }
    return buckets;
}

// ---------------------------------------------------------------- 测试

test "PDB 的字符串哈希、/names 表、命名流表（对着 LLVM 的结果和读的那边）" {
    try #expect(hash_v1("/names") == hash_v1("/NAMES")); // 忽略大小写（| 0x20202020）
    try #expect(bucket_count(0) == 1
        and bucket_count(1) == 2
        and bucket_count(2) == 4
        and bucket_count(4) == 7
        and bucket_count(6) == 11);
    const a = mem.c_allocator();
    var names = Names.init(a);
    defer names.deinit();
    const x = names.offset("C:\\src\\main.bsl");
    const y = names.offset("C:\\src\\util.bsl");
    try #expect(x == 1 and names.offset("C:\\src\\main.bsl") == x and y > x);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    names.write(a, &out);
    try #expect(mem.cstr_at(out.items, 12 + y) == "C:\\src\\util.bsl");
    var ns = NamedStreams.init(a);
    defer ns.deinit();
    ns.add("/names", 5);
    ns.add("/LinkInfo", 6);
    var info: RawList(u8) = .{};
    defer info.deinit(a);
    for _ in [0..28) { info.push(a, 0); } // 版本、签名、age、GUID 的位置
    ns.write(a, &info);
    try #expect(named(info.items, "/names") ?? 0 == 5
        and named(info.items, "/LinkInfo") ?? 0 == 6
        and named(info.items, "/src") == null);
}

import std.diag.sym.pdb as read_pdb;

fn named(info: []const u8, name: []const u8) ?usize {
    return read_pdb.named_stream(info, name) catch null;
}
