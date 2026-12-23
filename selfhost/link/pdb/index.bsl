//*
PDB 写出（自己的链接器 pe.bsl 用；参考 LLVM 的 PDBFileBuilder / DbiStreamBuilder / GSIStreamBuilder / TpiStreamBuilder，lld 的 PDB.cpp，
raddebugger 的 pdb_builder.c）。流的编号：0 旧目录（空）、1 info、2 TPI、3 DBI、4 IPI，后面是 /names、各模块、全局符号（GSI）、
公开符号（PSI）、符号记录、节头。
- info：版本、签名、age、GUID（和可执行文件的调试目录里的 RSDS 一样）、命名流表、VC140 的特性码；
- TPI / IPI：头（下标的范围、记录的字节数、哈希流）、合并好的记录（types.bsl）；各带一个哈希流（每条记录一个哈希，lldb 按名字找类型要）；
- DBI：头、模块表（每个模块的流、符号 / C13 多大、第一段代码的节贡献）、节贡献、节映射、文件表、EC 名字表、可选的调试头（节头流）；
- 符号记录：公开符号（S_PUB32：链接器知道的每个外部定义）、全局过程的引用（S_PROCREF）、全局变量；GSI / PSI 是它们按名字的哈希（4096 个桶，
  桶里按名字排；PSI 再带一张按地址排的表）。
*//
import std.core.mem;
import std.core.collections.{RawList};
pub import .msf;
pub import .strings;
pub import .types;
pub import .module;

pub const Section = struct { name: []const u8, vsize: u32, rva: u32, raw_size: u32, raw_ptr: u32, chars: u32 };
pub const Contrib = struct { isect: u16, off: u32, size: u32, chars: u32, module: u16 };
pub const Public = struct { name: []const u8, isect: u16, off: u32, function: bool };

const Mod = struct { name: []const u8, m: module.Module = .{}, first: ?Contrib = null };

pub const Writer = struct {
    a: mem.Allocator,
    merger: *types.Merger, // 合并好的类型：调的人给、调的人放（常驻时几次链接共用）
    names: strings.Names,
    mods: RawList(Mod) = .{},
    contribs: RawList(Contrib) = .{},
    publics: RawList(Public) = .{},
    sections: []const Section = &.{},
    guid: [16]u8 = #zero([16]u8),
    age: u32 = 1,

    pub fn init(a: mem.Allocator, merger: *types.Merger) Writer {
        return .{ .a, .merger, .names = strings.Names.init(a) };
    }

    pub fn deinit(self: *Writer) void {
        for *x in self.mods.items { x.m.deinit(self.a); }
        self.mods.deinit(self.a);
        self.contribs.deinit(self.a);
        self.publics.deinit(self.a);
        self.names.deinit();
    }

    // 加一个模块（一个目标文件），给出下标
    pub fn add_module(self: *Writer, name: []const u8) u16 {
        self.mods.push(self.a, .{ .name });
        return (self.mods.items.len - 1) as u16;
    }

    pub fn module_of(self: *Writer, i: u16) *module.Module {
        return &self.mods.items[i].m;
    }

    pub fn add_contrib(self: *Writer, c: Contrib) void {
        self.contribs.push(self.a, c);
        const m = &self.mods.items[c.module];
        if (m.first == null and c.chars & 0x20000000 != 0) m.first = c; // 模块表里记它的第一段代码
    }

    pub fn add_public(self: *Writer, p: Public) void {
        self.publics.push(self.a, p);
    }

    // 拼成整个 PDB（从 a 分配）
    pub fn finish(self: *Writer, a: mem.Allocator) []u8 {
        var f = msf.Msf.init(a);
        defer f.deinit();
        for _ in [0..5) { _ = f.add(); } // 0 旧目录、1 info、2 TPI、3 DBI、4 IPI
        const names_sn = f.add();
        const mod_sn = mem.alloc(a, u16, self.mods.items.len);
        defer mem.free(a, mod_sn);
        for x, i in self.mods.items, [0..) {
            const sn = f.add();
            mod_sn[i] = sn as u16;
            const s = f.stream(sn);
            s.append_slice(a, x.m.symbols.items);
            s.append_slice(a, x.m.c13.items);
            s.append_int(a, u32, 0, .little); // 全局引用：没有
        }
        const gsi_sn = f.add();
        const psi_sn = f.add();
        const sym_sn = f.add();
        const sec_sn = f.add();
        // 符号记录：公开符号在前，再是全局过程的引用
        const syms = f.stream(sym_sn);
        var pub_at: RawList(Hashed) = .{};
        defer pub_at.deinit(a);
        for p in self.publics.items {
            pub_at.push(a, .{ .name = p.name, .offset = syms.items.len as u32, .isect = p.isect, .off = p.off });
            const start = syms.items.len;
            syms.append_int(a, u16, 0, .little);
            syms.append_int(a, u16, 0x110e, .little); // S_PUB32
            syms.append_int(a, u32, if (p.function) 2 else 0, .little);
            syms.append_int(a, u32, p.off, .little);
            syms.append_int(a, u16, p.isect, .little);
            finish_record(a, syms, start, p.name);
        }
        var glob_at: RawList(Hashed) = .{};
        defer glob_at.deinit(a);
        for x, mi in self.mods.items, [0..) {
            for pr in x.m.procs.items {
                glob_at.push(a, .{ .name = pr.name, .offset = syms.items.len as u32 });
                const start = syms.items.len;
                syms.append_int(a, u16, 0, .little);
                syms.append_int(a, u16, if (pr.global) 0x1125 else 0x1127, .little); // S_PROCREF / S_LPROCREF
                syms.append_int(a, u32, 0, .little);
                syms.append_int(a, u32, pr.offset, .little);
                syms.append_int(a, u16, (mi + 1) as u16, .little); // 模块从 1 数
                finish_record(a, syms, start, pr.name);
            }
            for v in x.m.data.items { // 记录照抄（类型的下标已经换好）
                glob_at.push(a, .{ .name = v.name, .offset = syms.items.len as u32 });
                syms.append_slice(a, x.m.symbols.items[v.offset .. v.offset + v.len]);
            }
        }
        write_hash(a, f.stream(gsi_sn), glob_at.items);
        // PSI：头、哈希、按地址排的表
        const psi = f.stream(psi_sn);
        var hash: RawList(u8) = .{};
        defer hash.deinit(a);
        write_hash(a, &hash, pub_at.items);
        psi.append_int(a, u32, hash.items.len as u32, .little);
        psi.append_int(a, u32, 4 * pub_at.items.len as u32, .little);
        for _ in [0..5) { psi.append_int(a, u32, 0, .little); } // thunk 表、节的个数这些：没有
        psi.append_slice(a, hash.items);
        const by_addr = mem.dupe(a, Hashed, pub_at.items);
        defer mem.free(a, by_addr);
        by_addr.sort_by(|x, y| => x.isect < y.isect or (x.isect == y.isect and x.off < y.off));
        for x in by_addr { psi.append_int(a, u32, x.offset, .little); }
        // 节头流
        const sh = f.stream(sec_sn);
        for s in self.sections {
            var name: [8]u8 = #zero([8]u8);
            mem.copy(&name, s.name[0..#min(s.name.len, 8)]);
            sh.append_slice(a, &name);
            sh.append_int(a, u32, s.vsize, .little);
            sh.append_int(a, u32, s.rva, .little);
            sh.append_int(a, u32, s.raw_size, .little);
            sh.append_int(a, u32, s.raw_ptr, .little);
            for _ in [0..3) { sh.append_int(a, u32, 0, .little); }
            sh.append_int(a, u32, s.chars, .little);
        }
        const tpi_hash = f.add();
        f.stream(tpi_hash).append_slice(a, self.merger.hashes(false));
        const ipi_hash = f.add();
        f.stream(ipi_hash).append_slice(a, self.merger.hashes(true));
        self.write_tpi(a, f.stream(2), &self.merger.tpi, tpi_hash);
        self.write_tpi(a, f.stream(4), &self.merger.ipi, ipi_hash);
        self.write_dbi(a, f.stream(3), mod_sn, gsi_sn as u16, psi_sn as u16, sym_sn as u16, sec_sn as u16);
        self.names.write(a, f.stream(names_sn));
        self.write_info(a, f.stream(1), names_sn);
        return f.finish(a);
    }

    fn write_info(self: *Writer, a: mem.Allocator, s: *RawList(u8), names_sn: u32) void {
        s.append_int(a, u32, 20000404, .little); // VC70
        s.append_int(a, u32, 0, .little); // 签名（时间戳；可重现的构建写 0）
        s.append_int(a, u32, self.age, .little);
        s.append_slice(a, &self.guid);
        var ns = strings.NamedStreams.init(a);
        defer ns.deinit();
        ns.add("/names", names_sn);
        ns.write(a, s);
        s.append_int(a, u32, 0, .little); // 命名流表后面的 0（没有别的）
        s.append_int(a, u32, 20140508, .little); // 特性：VC140
    }

    fn write_tpi(self: *Writer, a: mem.Allocator, s: *RawList(u8), t: *const types.Stream, hash_sn: u32) void {
        _ = self;
        s.append_int(a, u32, 20040203, .little); // V80
        s.append_int(a, u32, 56, .little);
        s.append_int(a, u32, types.first_index, .little);
        s.append_int(a, u32, types.first_index + t.count(), .little);
        s.append_int(a, u32, t.records.items.len as u32, .little);
        s.append_int(a, u16, #trunc(u16, hash_sn), .little); // 哈希流（每条记录的哈希）
        s.append_int(a, u16, 0xffff, .little);
        s.append_int(a, u32, 4, .little);
        s.append_int(a, u32, 0x3ffff, .little);
        s.append_int(a, u32, 0, .little); // 哈希值在哈希流的开头
        s.append_int(a, u32, 4 * t.count(), .little);
        for _ in [0..4) { s.append_int(a, u32, 0, .little); } // 下标偏移、调整：没有
        s.append_slice(a, t.records.items);
    }

    fn write_dbi(
        self: *Writer, a: mem.Allocator, s: *RawList(u8), mod_sn: []const u16, gsi: u16, psi: u16, sym: u16, sec: u16
    ) void {
        // 模块表
        var modi: RawList(u8) = .{};
        defer modi.deinit(a);
        for x, i in self.mods.items, [0..) {
            modi.append_int(a, u32, 0, .little);
            write_contrib(a, &modi, x.first ?? .{
                .isect = 0xffff,
                .off = 0,
                .size = 0xffffffff,
                .chars = 0,
                .module = 0xffff
            });
            modi.append_int(a, u16, 0, .little); // 标志
            modi.append_int(a, u16, mod_sn[i], .little);
            modi.append_int(a, u32, x.m.symbols.items.len as u32, .little);
            modi.append_int(a, u32, 0, .little); // C11
            modi.append_int(a, u32, x.m.c13.items.len as u32, .little);
            modi.append_int(a, u16, x.m.files.items.len as u16, .little);
            modi.append_int(a, u16, 0, .little);
            modi.append_int(a, u32, 0, .little);
            modi.append_int(a, u32, 0, .little); // 源文件名、PDB 路径在名字表里的下标：不用
            modi.append_int(a, u32, 0, .little);
            modi.append_slice(a, x.name);
            modi.push(a, 0);
            modi.append_slice(a, x.name);
            modi.push(a, 0);
            while (modi.items.len % 4 != 0) modi.push(a, 0);
        }
        // 节贡献：按（节，偏移）排
        var contr: RawList(u8) = .{};
        defer contr.deinit(a);
        contr.append_int(a, u32, 0xeffe0000 + 19970605, .little); // Ver60
        const cs = mem.dupe(a, Contrib, self.contribs.items);
        defer mem.free(a, cs);
        cs.sort_by(|x, y| => x.isect < y.isect or (x.isect == y.isect and x.off < y.off));
        for c in cs { write_contrib(a, &contr, c); }
        // 节映射：每个节一项，最后一项是绝对地址
        var secmap: RawList(u8) = .{};
        defer secmap.deinit(a);
        const n = self.sections.len + 1;
        secmap.append_int(a, u16, n as u16, .little);
        secmap.append_int(a, u16, n as u16, .little);
        for x, i in self.sections, [0..) { map_entry(a, &secmap, sec_flags(x.chars), (i + 1) as u16, x.vsize); }
        map_entry(a, &secmap, 0x8 | 0x200, n as u16, 0xffffffff);
        // 文件表：各模块的文件在名字缓冲里的偏移
        var finfo: RawList(u8) = .{};
        defer finfo.deinit(a);
        var fnames: RawList(u8) = .{};
        defer fnames.deinit(a);
        var total: usize = 0;
        for x in self.mods.items { total += x.m.files.items.len; }
        finfo.append_int(a, u16, self.mods.items.len as u16, .little);
        finfo.append_int(a, u16, #trunc(u16, total), .little);
        var start: usize = 0;
        for x in self.mods.items {
            finfo.append_int(a, u16, #trunc(u16, start), .little);
            start += x.m.files.items.len;
        }
        for x in self.mods.items { finfo.append_int(a, u16, x.m.files.items.len as u16, .little); }
        for x in self.mods.items {
            for name in x.m.files.items {
                finfo.append_int(a, u32, fnames.items.len as u32, .little);
                fnames.append_slice(a, name);
                fnames.push(a, 0);
            }
        }
        finfo.append_slice(a, fnames.items);
        while (finfo.items.len % 4 != 0) finfo.push(a, 0);
        // EC 名字表：空的字符串表
        var ec: RawList(u8) = .{};
        defer ec.deinit(a);
        var ec_names = strings.Names.init(a);
        defer ec_names.deinit();
        ec_names.write(a, &ec);
        // 可选的调试头：11 个流号，只有节头（第 5 个）
        var dbg: RawList(u8) = .{};
        defer dbg.deinit(a);
        for i in [0..11) { dbg.append_int(a, u16, if (i == 5) sec else 0xffff, .little); }
        // 头
        s.append_int(a, i32, -1, .little);
        s.append_int(a, u32, 19990903, .little); // V70
        s.append_int(a, u32, self.age, .little);
        s.append_int(a, u16, gsi, .little);
        s.append_int(a, u16, 0x8e00, .little); // 新格式，14.0
        s.append_int(a, u16, psi, .little);
        s.append_int(a, u16, 0, .little);
        s.append_int(a, u16, sym, .little);
        s.append_int(a, u16, 0, .little);
        s.append_int(a, u32, modi.items.len as u32, .little);
        s.append_int(a, u32, contr.items.len as u32, .little);
        s.append_int(a, u32, secmap.items.len as u32, .little);
        s.append_int(a, u32, finfo.items.len as u32, .little);
        s.append_int(a, u32, 0, .little); // 类型服务器表
        s.append_int(a, u32, 0, .little);
        s.append_int(a, u32, dbg.items.len as u32, .little);
        s.append_int(a, u32, ec.items.len as u32, .little);
        s.append_int(a, u16, 0, .little); // 标志
        s.append_int(a, u16, 0x8664, .little);
        s.append_int(a, u32, 0, .little);
        s.append_slice(a, modi.items);
        s.append_slice(a, contr.items);
        s.append_slice(a, secmap.items);
        s.append_slice(a, finfo.items);
        s.append_slice(a, ec.items);
        s.append_slice(a, dbg.items);
    }
};

// 公开符号、全局符号进哈希的一项：名字、在符号记录流里的位置（公开的再带地址，按地址排的表要）
const Hashed = struct { name: []const u8, offset: u32, isect: u16 = 0, off: u32 = 0 };

// 名字（以 0 结尾）接上，记录补到 4 对齐，长度填回去
fn finish_record(a: mem.Allocator, s: *RawList(u8), start: usize, name: []const u8) void {
    s.append_slice(a, name);
    s.push(a, 0);
    while ((s.items.len - start) % 4 != 0) s.push(a, 0);
    mem.write(u16, s.items[start..].ptr, #trunc(u16, s.items.len - start - 2), .little);
}

fn write_contrib(a: mem.Allocator, out: *RawList(u8), c: Contrib) void {
    out.append_int(a, u16, c.isect, .little);
    out.append_int(a, u16, 0, .little);
    out.append_int(a, u32, c.off, .little);
    out.append_int(a, u32, c.size, .little);
    out.append_int(a, u32, c.chars, .little);
    out.append_int(a, u16, c.module, .little);
    out.append_int(a, u16, 0, .little);
    out.append_int(a, u32, 0, .little); // 数据、重定位的 CRC：不用
    out.append_int(a, u32, 0, .little);
}

fn map_entry(a: mem.Allocator, out: *RawList(u8), flags: u16, frame: u16, len: u32) void {
    out.append_int(a, u16, flags, .little);
    out.append_int(a, u16, 0, .little);
    out.append_int(a, u16, 0, .little);
    out.append_int(a, u16, frame, .little);
    out.append_int(a, u16, 0xffff, .little);
    out.append_int(a, u16, 0xffff, .little);
    out.append_int(a, u32, 0, .little);
    out.append_int(a, u32, len, .little);
}

// 节映射的标志：可读 1、可写 2、可执行 4、32 位地址 8、选择子 0x100（同 LLVM 的 toSecMapFlags）
fn sec_flags(chars: u32) u16 {
    var f: u16 = 0x8 | 0x100;
    if (chars & 0x40000000 != 0) f |= 1;
    if (chars & 0x80000000 != 0) f |= 2;
    if (chars & 0x20000000 != 0) f |= 4;
    return f;
}

// GSI 的哈希：头、按桶排的记录（在符号记录流里的位置 + 1、引用 1 次）、非空的桶的位图、每个非空的桶的第一条（按 12 字节一条算的偏移）
fn write_hash(a: mem.Allocator, out: *RawList(u8), xs: []const Hashed) void {
    const buckets: usize = 4096;
    const Rec = struct { bucket: u32, name: []const u8, offset: u32 };
    const recs = mem.alloc(a, Rec, xs.len);
    defer mem.free(a, recs);
    for x, i in xs, [0..) {
        recs[i] = .{ .bucket = strings.hash_v1(x.name) % 4096, .name = x.name, .offset = x.offset };
    }
    recs.sort_by(|x, y| => x.bucket < y.bucket
        or (x.bucket == y.bucket and (name_less(x.name, y.name) or (x.name == y.name and x.offset < y.offset))));
    const words = (buckets + 32) / 32;
    out.append_int(a, u32, 0xffffffff, .little);
    out.append_int(a, u32, 0xeffe0000 + 19990810, .little);
    out.append_int(a, u32, 8 * recs.len as u32, .little);
    var starts: RawList(u32) = .{};
    defer starts.deinit(a);
    const bitmap = mem.alloc(a, u32, words);
    defer mem.free(a, bitmap);
    for *w in bitmap { w.* = 0; }
    for r, i in recs, [0..) {
        if (i == 0 or recs[i - 1].bucket != r.bucket) {
            bitmap[r.bucket / 32] |= (1 as u32) << #trunc(u5, r.bucket % 32);
            starts.push(a, 12 * i as u32);
        }
    }
    out.append_int(a, u32, 4 * (words + starts.items.len) as u32, .little);
    for r in recs {
        out.append_int(a, u32, r.offset + 1, .little);
        out.append_int(a, u32, 1, .little);
    }
    for w in bitmap { out.append_int(a, u32, w, .little); }
    for x in starts.items { out.append_int(a, u32, x, .little); }
}

// 桶里的先后（同参考实现的 caseInsensitiveComparePchPchCchCch）：短的在前；一样长的都是 ASCII 时不分大小写比，不然按字节比
fn name_less(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return x.len < y.len;
    var ascii = true;
    for c in x { ascii = ascii and c < 0x80; }
    for c in y { ascii = ascii and c < 0x80; }
    for i in [0..x.len) {
        const p = if (ascii) lower(x[i]) else x[i];
        const q = if (ascii) lower(y[i]) else y[i];
        if (p != q) return p < q;
    }
    return false;
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

// ---------------------------------------------------------------- 测试

import std.diag.sym.pdb as read_pdb;

test "PDB：拼好的文件读回来：GUID、age、/names、模块表、节贡献、公开符号" {
    const a = mem.c_allocator();
    var merger = types.Merger.init(a);
    defer merger.deinit();
    var w = Writer.init(a, &merger);
    defer w.deinit();
    w.guid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const secs = [_]Section{.{
        .name = ".text",
        .vsize = 0x100,
        .rva = 0x1000,
        .raw_size = 0x200,
        .raw_ptr = 0x400,
        .chars = 0x60000020
    }};
    w.sections = &secs;
    const m0 = w.add_module("a.o");
    w.module_of(m0).symbols.append_int(a, u32, 4, .little);
    w.add_contrib(.{ .isect = 1, .off = 0x10, .size = 0x20, .chars = 0x60000020, .module = m0 });
    w.add_public(.{ .name = "main", .isect = 1, .off = 0x10, .function = true });
    _ = w.names.offset("C:\\src\\a.bsl");
    const file = w.finish(a);
    defer mem.free(a, file);
    var p = try read_pdb.Pdb.open(a, file);
    defer p.deinit();
    try #expect(p.guid[0] == 1 and p.guid[15] == 16 and p.age == 1);
    try #expect(p.modules.len == 1 and p.contribs.len == 1 and p.contribs[0].off == 0x10 and p.contribs[0].imod == 0);
    try #expect(mem.cstr_at(p.names, 12 + 1) == "C:\\src\\a.bsl");
}
