// PDB 读取（微软的调试信息文件）：MSF 容器 → 流；DBI 流里的模块表和节贡献 → 地址对应哪个模块；
// 模块流里的符号记录（函数的名字和范围）和 C13 行号子节 → 文件、行。格式照 LLVM 的文档 / 实现（llvm/docs/PDB、DebugInfo/PDB/Native），
// 按需读取 TPI 类型、IPI 内联函数名和符号记录，C13 给出初始行与文件。
//
// 一次查询只解开一个模块的流（地址 → 节贡献 → 模块），大程序里的 panic 调用栈不用解析整个 PDB。

import std.core.mem;
import std.core.collections.{List, HashMap, RawList};
import .frame;
import .codeview;
import .frame.{Frame};

const msf_magic = "Microsoft C/C++ MSF 7.00\r\n\x1a" ++ "DS\x00\x00\x00";

// 小端的一个 T，越界是 error.bad_pdb
fn read_int(T: type, b: []const u8, off: usize) !T {
    return mem.try_int_at(T, b, off, .little) ?? return error.bad_pdb;
}

// ---------------------------------------------------------------- MSF 容器：一堆流，每个流是散在文件里的几个块

pub const Msf = struct {
    data: []const u8,
    block_size: u32,
    sizes: []u32, // 每个流的字节数（没有的流记成 0）
    starts: []u32, // 每个流的块表在 blocks 里的开头
    blocks: []u32,

    pub fn open(a: mem.Allocator, data: []const u8) !Msf {
        if (data.len < 56 or !(data[0..32] == msf_magic)) return error.bad_pdb;
        const bs = try read_int(u32, data, 32);
        const dir_bytes = (try read_int(u32, data, 44)) as usize;
        const map_block = (try read_int(u32, data, 52)) as usize;
        if (bs < 512 or bs > 65536 or bs & (bs - 1) != 0) return error.bad_pdb;
        if (dir_bytes > data.len) return error.bad_pdb;
        const ndir = dir_bytes.div_ceil(bs);
        // 目录自己也散在几个块里，块号写在块表那一块里
        const dir = mem.alloc(a, u8, ndir * bs);
        defer mem.free(a, dir);
        for i in [0..ndir) {
            const blk = (try read_int(u32, data, map_block * bs + i * 4)) as usize;
            if ((blk + 1) * bs > data.len) return error.bad_pdb;
            mem.copy(dir[i * bs .. (i + 1) * bs], data[blk * bs .. (blk + 1) * bs]);
        }
        const n = (try read_int(u32, dir, 0)) as usize;
        if (4 + n * 4 > dir_bytes) return error.bad_pdb;
        const sizes = mem.alloc(a, u32, n);
        errdefer mem.free(a, sizes); // 成功时这三份交给 Msf
        const starts = mem.alloc(a, u32, n + 1);
        errdefer mem.free(a, starts);
        var total: usize = 0;
        for i in [0..n) {
            var sz = try read_int(u32, dir, 4 + i * 4);
            if (sz == 0xffffffff) sz = 0; // 删掉的流
            sizes[i] = sz;
            starts[i] = total as u32;
            total += (sz as usize + bs - 1) / bs;
        }
        starts[n] = total as u32;
        if (4 + n * 4 + total * 4 > dir_bytes) return error.bad_pdb;
        const blocks = mem.alloc(a, u32, total);
        errdefer mem.free(a, blocks);
        for i in [0..total) { blocks[i] = try read_int(u32, dir, 4 + n * 4 + i * 4); }
        return .{ .data, .block_size = bs, .sizes, .starts, .blocks };
    }

    pub fn deinit(self: *Msf, a: mem.Allocator) void {
        mem.free(a, self.sizes);
        mem.free(a, self.starts);
        mem.free(a, self.blocks);
    }

    // 流的全部字节（拼成连续的一块，从 a 分配）；没有这个流是空的
    pub fn stream(self: *const Msf, a: mem.Allocator, i: usize) ![]u8 {
        if (i >= self.sizes.len) return error.bad_pdb;
        const size = self.sizes[i] as usize;
        const out = mem.alloc(a, u8, size);
        errdefer mem.free(a, out);
        const bs = self.block_size as usize;
        var done: usize = 0;
        var k = self.starts[i] as usize;
        while (done < size) : (k += 1) {
            const blk = self.blocks[k] as usize;
            if ((blk + 1) * bs > self.data.len) return error.bad_pdb;
            const n = #min(bs, size - done);
            mem.copy(out[done .. done + n], self.data[blk * bs .. blk * bs + n]);
            done += n;
        }
        return out;
    }
};

// ---------------------------------------------------------------- DBI：模块表、节贡献

const Module = struct {
    stream: u16, // 模块的调试流；没有是 0xffff
    sym_bytes: u32, // 流里符号记录的字节数（含开头 4 字节签名）
    c11_bytes: u32,
    c13_bytes: u32,
};

// 一个模块贡献的一段代码：段号:偏移 起 size 字节
const Contrib = struct { isect: u16, off: u32, size: u32, imod: u16 };

// 段号:偏移
pub const Spot = struct { isect: u16, off: u32 };

// 一个过程记录（S_GPROC32 / S_LPROC32；带 _ID 的是新写法，类型号指到 IPI 里的 LF_FUNC_ID，再转一道）
const Proc = struct {
    name: []const u8,
    seg: u16,
    off: u32,
    size: u32,
    type_id: u32,
    by_id: bool,
    body: usize, // 里面的记录（变量、块、内联的调用点）从哪起、它的 S_END 在哪
    end: usize,

    fn covers(self: *const Proc, isect: u16, off: u32) bool {
        return self.seg == isect and off >= self.off and off - self.off < self.size;
    }
};

fn is_proc(kind: u16) bool {
    return kind == 0x1110 or kind == 0x110f or kind == 0x1147 or kind == 0x1146;
}

// 一个模块的过程，一个个往下。s 是它的符号那一段：2 字节长度（不含自己）、2 字节种类、内容，一条接一条
const Procs = struct {
    s: []const u8,
    at: usize = 4, // 开头 4 个字节是签名

    fn next(self: *Procs) !?Proc {
        const s = self.s;
        while (self.at + 4 <= s.len) {
            const at = self.at;
            const len = (try read_int(u16, s, at)) as usize;
            const kind = try read_int(u16, s, at + 2);
            const body = at + 2 + len;
            if (len < 2 or body > s.len) return null;
            self.at = body;
            if (!is_proc(kind)) continue;
            if (len < 37) return error.bad_pdb;
            const d = s[at + 4 .. body];
            const end = (try read_int(u32, d, 4)) as usize;
            if (end > body and end < s.len) self.at = end; // 里面的不用一条条看
            return .{
                .name = mem.cstr_at(d, 35), .seg = try read_int(u16, d, 32), .off = try read_int(u32, d, 28),
                .size = try read_int(u32, d, 12), .type_id = try read_int(u32, d, 24),
                .by_id = kind == 0x1147 or kind == 0x1146, .body, .end
            };
        }
        return null;
    }
};

const CachedStream = struct { index: usize, data: []u8 };

@derive(.eq, .hash)
const TypeName = struct { kind: u16, unique: bool, name: []const u8 };

pub const Pdb = struct {
    a: mem.Allocator,
    msf: Msf,
    modules: []Module,
    contribs: []Contrib,
    names: []u8, // /names 流：文件名的字符串表（头 12 字节：签名、哈希版本、字节数；字符串的偏移从头后面起算）
    guid: [16]u8,
    age: u32,
    sym_stream: u16, // 符号记录流（里面有 S_PUB32 公共符号）
    syms: ?[]u8 = null, // 它的内容（第一次要用才读）
    streams: RawList(CachedStream) = .{}, // 读过的模块流（按流号）：一次回溯要对每一帧查符号，不要每次都把整条流再拷一遍
    tpi: ?[]u8 = null, // 类型流（流 2）：第一次要用才读
    tpi_index: ?[]u32 = null, // 类型号 - tpi_begin → 记录在 tpi 里的偏移
    tpi_begin: u32 = 0x1000,
    ipi_index: ?[]u32 = null,

    // data 是整个 .pdb 的字节（要活得比 Pdb 久）
    pub fn open(a: mem.Allocator, data: []const u8) !Pdb {
        var msf = try Msf.open(a, data);
        errdefer msf.deinit(a); // 成功时 msf、names、模块表、节贡献交给 Pdb
        const info = try msf.stream(a, 1);
        defer mem.free(a, info);
        var guid: [16]u8 = undefined;
        if (info.len < 28) return error.bad_pdb;
        for i in [0..16) { guid[i] = info[12 + i]; }
        const age = try read_int(u32, info, 8);
        const names_idx = try named_stream(info, "/names");
        const names = if (names_idx != null) (try msf.stream(a, names_idx)) else mem.alloc(a, u8, 0);
        errdefer mem.free(a, names);

        const dbi = try msf.stream(a, 3);
        defer mem.free(a, dbi);
        if (dbi.len < 64) return error.bad_pdb;
        const modi_size = (try read_int(u32, dbi, 24)) as usize;
        const contr_size = (try read_int(u32, dbi, 28)) as usize;
        if (64 + modi_size + contr_size > dbi.len) return error.bad_pdb;

        // 模块表：每项 64 字节的头、模块名、对象文件名（各以 0 结束），整体对齐到 4
        var mods = List(Module).init(a);
        errdefer mods.deinit();
        var at: usize = 64;
        while (at + 64 <= 64 + modi_size) {
            mods.push(.{
                .stream = try read_int(u16, dbi, at + 34),
                .sym_bytes = try read_int(u32, dbi, at + 36),
                .c11_bytes = try read_int(u32, dbi, at + 40),
                .c13_bytes = try read_int(u32, dbi, at + 44),
            });
            var e = at + 64;
            e += mem.cstr_at(dbi, e).len + 1;
            e += mem.cstr_at(dbi, e).len + 1;
            at = (e + 3) & ~(3 as usize);
        }

        // 节贡献：版本号（Ver60 一项 28 字节，V2 一项 32 字节）+ 一串；按段号:偏移找到哪个模块的代码
        var cs = List(Contrib).init(a);
        errdefer cs.deinit();
        const cb = 64 + modi_size;
        if (contr_size >= 4) {
            const ver = try read_int(u32, dbi, cb);
            const stride: usize = if (ver == 0xf13151e4) 32 else 28;
            var c = cb + 4;
            while (c + stride <= cb + contr_size) : (c += stride) {
                cs.push(.{
                    .isect = try read_int(u16, dbi, c),
                    .off = try read_int(u32, dbi, c + 4),
                    .size = try read_int(u32, dbi, c + 8),
                    .imod = try read_int(u16, dbi, c + 16),
                });
            }
        }
        return .{
            .a,
            .msf,
            .modules = mods.to_owned_slice(),
            .contribs = cs.to_owned_slice(),
            .names,
            .guid,
            .age,
            .sym_stream = try read_int(u16, dbi, 20)
        };
    }

    pub fn deinit(self: *Pdb) void {
        mem.free(self.a, self.modules);
        mem.free(self.a, self.contribs);
        mem.free(self.a, self.names);
        if (self.syms) |s| mem.free(self.a, s);
        if (self.tpi) |s| mem.free(self.a, s);
        for s in self.streams.items { mem.free(self.a, s.data); }
        self.streams.deinit(self.a);
        if (self.tpi_index) |s| mem.free(self.a, s);
        if (self.ipi_index) |s| mem.free(self.a, s);
        self.msf.deinit(self.a);
    }

    // 一条流的内容，读过的缓存着（借用：不要放它，Pdb.deinit 一起放）
    fn cached_stream(self: *const Pdb, i: usize) ![]const u8 {
        const me: *Pdb = #const_cast(self);
        for s in me.streams.items {
            if (s.index == i) return s.data;
        }
        const data = try self.msf.stream(self.a, i);
        me.streams.push(self.a, .{ .index = i, .data });
        return data;
    }

    // 段号:偏移 → 源码帧。最内层在前，调用者的位置仍由自己的行表决定。
    pub fn lookup(self: *Pdb, out: mem.Allocator, isect: u16, off: u32) !?Frame {
        var frames: RawList(Frame) = .{};
        defer frames.deinit(out);
        if (!(try self.lookup_frames(out, isect, off, &frames))) return null;
        return frames.items[0];
    }

    fn module_at(self: *const Pdb, isect: u16, off: u32) ?Module {
        for c in self.contribs {
            if (c.isect != isect or off < c.off or off - c.off >= c.size) continue;
            if (c.imod >= self.modules.len or self.modules[c.imod].stream == 0xffff) return null;
            return self.modules[c.imod];
        }
        return null;
    }

    // 模块 m 的过程一个个来；没有符号的是空的
    fn procs_of(self: *const Pdb, m: Module) !Procs {
        if (m.stream == 0xffff) return .{ .s = "" };
        const ms = try self.cached_stream(m.stream);
        if (m.sym_bytes < 4 or m.sym_bytes as usize > ms.len) return .{ .s = "" };
        return .{ .s = ms[0 .. m.sym_bytes as usize] };
    }

    /// 段号:偏移 所在的函数从哪到哪（段内偏移，[起, 止)）；没有调试信息的不知道，是 null
    pub fn function_at(self: *const Pdb, isect: u16, off: u32) !?[2]u32 {
        var it = try self.procs_of(self.module_at(isect, off) ?? return null);
        while (try it.next()) |f| { if (f.covers(isect, off)) return .{ f.off, f.off + f.size }; }
        return null;
    }

    pub fn lookup_frames(self: *Pdb, out: mem.Allocator, isect: u16, off: u32, frames: *RawList(Frame)) !bool {
        const first = frames.items.len;
        var f = Frame{};
        if (self.module_at(isect, off)) |m| (try self.in_module(out, m, isect, off, &f, frames));
        if (f.func.len == 0) (try self.in_publics(out, isect, off, &f));
        if (f.func.len == 0 and f.line == 0) return false;
        frames.push(out, f);
        frame.drop_thunks(frames, first);
        return true;
    }

    // 扫描每层期间只进入包含目标地址的调用点。其他调用点直接跳过配对的 S_INLINESITE_END。
    fn inline_frames(
        self: *Pdb, out: mem.Allocator, syms: []const u8, start: usize, end: usize, pc: u32, tables: Tables,
        frames: *RawList(Frame)
    ) !void {
        if (tables.inlinees.len == 0 or end > syms.len) return;
        const first = frames.items.len;
        var at = start;
        var stop = end;
        while (at + 4 <= stop) {
            const len = (try read_int(u16, syms, at)) as usize;
            const kind = try read_int(u16, syms, at + 2);
            const next = at + 2 + len;
            if (len < 2 or next > stop) break;
            const site = at;
            at = next;
            if (kind != 0x114d and kind != 0x115d) continue; // S_INLINESITE / S_INLINESITE2
            const d = syms[site + 4 .. next];
            const header: usize = if (kind == 0x114d) 12 else 16;
            if (d.len < header) break;
            const close = (try read_int(u32, d, 4)) as usize;
            if (close < next or close > stop - 4 or (try read_int(u16, syms, close + 2)) != 0x114e) break;
            const id = try read_int(u32, d, 8);
            const initial = (try tables.initial(id));
            if (initial == null) {
                at = close + 4;
                continue;
            }
            const pos = codeview.position(d[header..], initial, pc);
            if (pos == null) {
                at = close + 4;
                continue;
            }
            const name = self.inline_name(id) catch break;
            if (name.len == 0) break;
            frames.push(out, .{
                .func = mem.dupe(out, u8, name),
                .file = try self.source_name(out, tables.sums, pos.file),
                .line = pos.line, .inlined = true, .site, .declared = initial.line
            });
            stop = close;
        }
        const nested = frames.items[first..];
        for i in [0 .. nested.len / 2) {
            const other = nested.len - 1 - i;
            const tmp = nested[i];
            nested[i] = nested[other];
            nested[other] = tmp;
        }
    }

    fn in_module(
        self: *Pdb, out: mem.Allocator, m: Module, isect: u16, off: u32, f: *Frame, frames: *RawList(Frame)
    ) !void {
        const ms = try self.cached_stream(m.stream);
        if (m.sym_bytes < 4 or m.sym_bytes as usize > ms.len) return error.bad_pdb;
        const tables = try Tables.read(ms, m);
        var it = try self.procs_of(m);
        while (try it.next()) |p| {
            if (!p.covers(isect, off)) continue;
            f.func = mem.dupe(out, u8, p.name);
            try self.inline_frames(out, it.s, p.body, p.end, off - p.off, tables, frames);
            break;
        }
        try self.lines(out, ms, m, isect, off, f, tables.sums);
    }

    // 公共符号（S_PUB32：标志 4、偏移 4、段 2、名字）里在同一个段、偏移不超过 off 的最近一个
    fn in_publics(self: *Pdb, out: mem.Allocator, isect: u16, off: u32, f: *Frame) !void {
        if (self.sym_stream == 0xffff) return;
        if (self.syms == null) self.syms = try self.msf.stream(self.a, self.sym_stream);
        const s = self.syms;
        var at: usize = 0;
        var best_off: u32 = 0;
        var best: []const u8 = "";
        while (at + 4 <= s.len) {
            const len = (try read_int(u16, s, at)) as usize;
            const kind = try read_int(u16, s, at + 2);
            if (len < 2 or at + 2 + len > s.len) break;
            if (kind == 0x110e and len >= 2 + 11) { // S_PUB32
                const o = try read_int(u32, s, at + 8);
                const seg = try read_int(u16, s, at + 12);
                if (seg == isect and o <= off and (best.len == 0 or o >= best_off)) {
                    best_off = o;
                    best = mem.cstr_at(s[0 .. at + 2 + len], at + 14);
                }
            }
            at += 2 + len;
        }
        if (best.len != 0) f.func = mem.dupe(out, u8, best);
    }

    // 一个局部变量 / 形参：名字、类型号、相对帧指针的偏移、有效的地址范围（[lo, hi) 段内偏移）。
    // halves：16 字节的值拆在两个寄存器里（切片的 ptr、len）；lost：这个地址上没有它的值（优化掉了）
    pub const Local = struct {
        name: []const u8,
        type_index: u32,
        is_param: bool,
        offset: i32,
        lo: u32,
        hi: u32,
        reg: ?u16 = null,
        base_reg: ?u16 = null,
        indirect: ?i64 = null,
        halves: [2]?u16 = .{ null, null },
        lost: bool = false
    };
    // 函数的帧：局部变量相对哪个寄存器（CodeView 编号：x64 的 RSP = 1、RBP = 2、R13 = 3 是 S_FRAMEPROC 里的编码）
    pub const Locals = struct { items: []Local, local_base: u8, param_base: u8 };

    // 段号:偏移 所在函数的、这个地址上有效的局部变量和形参（S_LOCAL + S_DEFRANGE_FRAMEPOINTER_REL / S_DEFRANGE_REGISTER_REL 里相对 RBP / RSP 的）
    pub fn locals_at(self: *const Pdb, out: mem.Allocator, isect: u16, off: u32, site: usize = 0) !?Locals {
        const m = self.module_at(isect, off) ?? return null;
        const ms = try self.cached_stream(m.stream);
        if (m.sym_bytes < 4 or m.sym_bytes as usize > ms.len) return null;
        var items: RawList(Local) = .{};
        defer items.deinit(out);
        var sites = List(usize).init(out);
        defer sites.deinit();
        var in_proc = false;
        var optimized = false;
        var depth: usize = 0;
        var hidden: usize = 0; // 不覆盖当前地址的最外层词法块，直到其 S_END 都不取变量
        var local_base: u8 = 0;
        var param_base: u8 = 0;
        var cur: ?usize = null; // 最近一个 S_LOCAL 在 items 里的位置（后面的范围记录属于它）
        var cur_ok = false;
        var at: usize = 4;
        const sym_end = m.sym_bytes as usize;
        while (at + 4 <= sym_end) {
            const len = (try read_int(u16, ms, at)) as usize;
            const kind = try read_int(u16, ms, at + 2);
            if (len < 2 or at + 2 + len > sym_end) break;
            const d = ms[at + 4 .. at + 2 + len];
            if (is_proc(kind)) {
                if (in_proc) break; // 下一个函数了
                if (d.len >= 35) {
                    const code_size = try read_int(u32, d, 12);
                    const code_off = try read_int(u32, d, 28);
                    const seg = try read_int(u16, d, 32);
                    in_proc = seg == isect and off >= code_off and off - code_off < code_size;
                }
            } else if (in_proc) {
                if (kind == 0x114d or kind == 0x115d) {
                    sites.push(at);
                    cur = null;
                } else if (kind == 0x114e) {
                    _ = sites.pop() ?? return error.bad_pdb;
                    cur = null;
                } else if (kind == 0x1103) { // S_BLOCK32
                    if (d.len < 18) return error.bad_pdb;
                    depth += 1;
                    cur = null;
                    const start = try read_int(u32, d, 12);
                    const len_code = try read_int(u32, d, 8);
                    const seg = try read_int(u16, d, 16);
                    if (hidden == 0 and (seg != isect or off < start or off - start >= len_code)) hidden = depth;
                } else if (kind == 6) { // 块和函数都用 S_END
                    if (depth == 0) break;
                    if (hidden == depth) hidden = 0;
                    depth -= 1;
                    cur = null;
                } else if (hidden != 0) {
                    // 同级块的变量可能复用相同的帧槽，跳过当前不可见的记录。
                    at += 2 + len;
                    continue;
                } else if (kind == 0x1012 and d.len >= 26) { // S_FRAMEPROC：标志里 14～15 位是局部变量的基址寄存器、16～17 位是形参的
                    const flags = try read_int(u32, d, 22);
                    local_base = #trunc(u8, (flags >> 14) & 3);
                    param_base = #trunc(u8, (flags >> 16) & 3);
                    optimized = (flags >> 20) & 1 != 0; // OptimizedForSpeed（S_GPROC32 的 OPTDBGINFO 不能用：LLVM 没优化时也写）
                } else if (kind == 0x113e
                        and d.len >= 7
                        and (if (sites.items.len == 0) 0 else sites.items[^1]) == site) { // S_LOCAL：类型号、标志（低位 1 是形参）、名字
                    const flags = try read_int(u16, d, 4);
                    items.push(out, .{
                        .name = mem.dupe(out, u8, mem.cstr_at(d, 6)),
                        .type_index = try read_int(u32, d, 0),
                        .is_param = (flags & 1) != 0,
                        .offset = 0,
                        .lo = 0,
                        .hi = 0
                    });
                    cur = items.items.len - 1;
                    cur_ok = false;
                } else if (kind == 0x1107
                        and d.len >= 6
                        and (if (sites.items.len == 0) 0 else sites.items[^1]) == site) {
                    // S_CONSTANT：LLVM 给“有一处是常量”的变量写的，别处的位置都丢了，那个常量多半不是现在的值，不能当真
                    const n = try numeric(d, 4);
                    items.push(out, .{
                        .name = mem.dupe(out, u8, mem.cstr_at(d, 4 + n[1] as usize)),
                        .type_index = try read_int(u32, d, 0),
                        .is_param = false,
                        .offset = 0,
                        .lo = 0,
                        .hi = 0
                    });
                    cur = null;
                } else if (kind == 0x1143 and cur != null and !cur_ok) { // S_DEFRANGE_SUBFIELD_REGISTER：值的一部分在寄存器里
                    if (d.len < 16) return error.bad_pdb;
                    const part = (try read_int(u32, d, 4)) & 0xfff;
                    if ((part == 0 or part == 8) and try covers(d, 8, isect, off)) {
                        const l = &items.items[cur];
                        l.halves[(part / 8) as usize] = try read_int(u16, d, 0);
                        if (l.halves[0] != null and l.halves[1] != null) {
                            l.hi = off + 1;
                            cur_ok = true;
                        }
                    }
                } else if ((kind == 0x1142 or kind == 0x1141 or kind == 0x1145 or kind == 0x1177)
                        and cur != null
                        and !cur_ok) {
                    // S_DEFRANGE_REGISTER_REL 和带间接寻址的 INDIR 多出偏移字段。
                    // 仅接受完整变量，保留所有位置记录共用的有效区间与空洞检查。
                    const relative = kind == 0x1145 or kind == 0x1177;
                    const header: usize = if (kind == 0x1177) 12 else if (relative) 8 else 4;
                    if (d.len < header + 8) return error.bad_pdb;
                    const lo = try read_int(u32, d, header);
                    const rlen = (try read_int(u16, d, header + 6)) as u32;
                    const spilled = relative and ((try read_int(u16, d, 2)) & 1) != 0;
                    if (!spilled and try covers(d, header, isect, off)) {
                        const l = &items.items[cur];
                        if (relative) {
                            l.base_reg = try read_int(u16, d, 0);
                            l.offset = #bit_cast(i32, try read_int(u32, d, 4));
                            if (kind == 0x1177) l.indirect = #bit_cast(i32, try read_int(u32, d, 8)) as i64;
                        } else if (kind == 0x1141) l.reg = (try read_int(u16, d, 0))
                        else l.offset = #bit_cast(i32, try read_int(u32, d, 0));
                        l.lo = lo;
                        l.hi = lo +% rlen;
                        cur_ok = true;
                    }
                }
            }
            at += 2 + len;
        }
        if (!in_proc) return null;
        var keep = List(Local).init(out);
        for l in items.items {
            var x = l;
            x.lost = l.hi == 0; // 位置不认识的、这个地址上没有值的
            if (!x.lost or optimized) keep.push(x); // 没优化过的函数里是还没初始化完（或者已经离开）的，不列
        }
        return .{ .items = keep.to_owned_slice(), .local_base, .param_base };
    }

    /// 段号:偏移 所在的函数里（不管现在走没走到那个块）叫 name 的变量从哪条指令起有值（段内偏移）；没有是 null
    pub fn local_start(self: *const Pdb, isect: u16, off: u32, name: []const u8) !?u32 {
        const m = self.module_at(isect, off) ?? return null;
        const ms = try self.cached_stream(m.stream);
        if (m.sym_bytes < 4 or m.sym_bytes as usize > ms.len) return null;
        var in_proc = false;
        var ours = false; // 刚读到的 S_LOCAL 是它：后面那条范围记录的起点就是
        var at: usize = 4;
        while (at + 4 <= m.sym_bytes as usize) {
            const len = (try read_int(u16, ms, at)) as usize;
            const kind = try read_int(u16, ms, at + 2);
            if (len < 2 or at + 2 + len > m.sym_bytes as usize) break;
            const d = ms[at + 4 .. at + 2 + len];
            if (is_proc(kind)) {
                if (in_proc) return null;
                if (d.len >= 35) {
                    const from = try read_int(u32, d, 28);
                    in_proc = (try read_int(u16, d, 32)) == isect
                        and off >= from
                        and off - from < try read_int(u32, d, 12);
                }
            } else if (in_proc and kind == 0x113e and d.len >= 7) ours = mem.cstr_at(d, 6) == name
            else if (in_proc and ours and kind in .{ 0x1141, 0x1142, 0x1145, 0x1177 }) {
                const header: usize = if (kind == 0x1177) 12 else if (kind == 0x1145) 8 else 4;
                return if (d.len < header + 8) null else try read_int(u32, d, header);
            }
            at += 2 + len;
        }
        return null;
    }

    // 位置记录的有效区间（起点 4、段 2、长度 2，后面每 4 字节一个空洞）盖不盖得住这个地址
    fn covers(d: []const u8, at: usize, isect: u16, off: u32) !bool {
        const lo = try read_int(u32, d, at);
        const seg = try read_int(u16, d, at + 4);
        const n = (try read_int(u16, d, at + 6)) as u32;
        if (seg != isect or off < lo or off - lo >= n) return false;
        var gap = at + 8;
        while (gap + 4 <= d.len) : (gap += 4) {
            const start = (try read_int(u16, d, gap)) as u32;
            const size = (try read_int(u16, d, gap + 2)) as u32;
            if (off - lo >= start and off - lo < start + size) return false;
        }
        return true;
    }

    // ---- 类型流（TPI）：类型的名字和大小
    pub const TypeInfo = frame.TypeInfo;
    pub const TypeKind = frame.TypeKind;

    // 结构体、联合、枚举的记录：种类、是不是前向声明、名字、链接器去重用的唯一名字（没有是 ""）
    const Aggregate = struct { kind: u16, forward: bool, plain: []const u8, unique: []const u8 };

    fn aggregate(s: []const u8, at: usize) !?Aggregate {
        const kind = try read_int(u16, s, at + 2);
        if (kind != 0x1504 and kind != 0x1505 and kind != 0x1506 and kind != 0x1507) return null;
        const size = (try read_int(u16, s, at)) as usize;
        const data = s[at + 4 .. at + 2 + size];
        const flags = try read_int(u16, data, 2);
        var offset: usize = 12; // LF_ENUM：名字前面没有大小
        if (kind != 0x1507) {
            const start: usize = if (kind == 0x1506) 8 else 16;
            offset = start + (try numeric(data, start))[1] as usize;
        }
        const plain = mem.cstr_at(data, offset);
        return .{
            .kind, .forward = (flags & 0x80) != 0, .plain,
            .unique = if ((flags & 0x200) != 0) mem.cstr_at(data, offset + plain.len + 1) else ""
        };
    }

    // 前向声明和完整定义靠它对上：有唯一名字的按唯一名字
    fn aggregate_name(s: []const u8, at: usize, forward: bool) !?TypeName {
        const x = (try aggregate(s, at)) ?? return null;
        if (x.forward != forward) return null;
        const unique = x.unique.len != 0;
        const name = if (unique) x.unique else x.plain;
        if (name.len == 0) return null;
        return .{ .kind = x.kind, .unique, .name };
    }

    // TPI 和 IPI 共用记录头。索引只保存记录起点，内容留在缓存的流中。
    fn record_index(a: mem.Allocator, s: []const u8) ![]u32 {
        if (s.len < 56) return error.bad_pdb;
        const header = (try read_int(u32, s, 4)) as usize;
        const begin = try read_int(u32, s, 8);
        const end = try read_int(u32, s, 12);
        const bytes = (try read_int(u32, s, 16)) as usize;
        if (end < begin or header < 56 or header > s.len or bytes > s.len - header or end - begin > bytes / 4)
            return error.bad_pdb;
        const idx = mem.alloc(a, u32, (end - begin) as usize);
        errdefer mem.free(a, idx);
        var at = header;
        for *slot in idx {
            if (at + 4 > header + bytes) return error.bad_pdb;
            const len = (try read_int(u16, s, at)) as usize;
            if (len < 2 or len + 2 > header + bytes - at) return error.bad_pdb;
            slot.* = at as u32;
            at += len + 2;
        }
        return idx;
    }

    fn inline_name(self: *Pdb, id: u32) ![]const u8 {
        const s = try self.cached_stream(4);
        if (self.ipi_index == null) self.ipi_index = try record_index(self.a, s);
        const begin = try read_int(u32, s, 8);
        const idx = self.ipi_index;
        if (id < begin or id - begin >= idx.len) return "";
        const at = idx[id - begin] as usize;
        const kind = try read_int(u16, s, at + 2);
        if (kind != 0x1601 and kind != 0x1602) return ""; // LF_FUNC_ID / LF_MFUNC_ID
        const end = at + 2 + ((try read_int(u16, s, at)) as usize);
        return mem.cstr_at(s[0..end], at + 12);
    }

    fn load_tpi(self: *Pdb) !void {
        if (self.tpi != null) return;
        const s = try self.msf.stream(self.a, 2);
        errdefer mem.free(self.a, s);
        const begin = try read_int(u32, s, 8);
        const idx = try record_index(self.a, s);
        errdefer mem.free(self.a, idx);
        var definitions: HashMap(TypeName, u32) = .{};
        defer definitions.deinit(self.a);
        for offset in idx {
            const at = offset as usize;
            if (try aggregate_name(s, at, false)) |key| {
                if (definitions.get_ptr(key)) |value| {
                    value.* = 0; // 多个完整定义同名时不猜选哪一份
                } else {
                    definitions.put(self.a, key, at as u32);
                }
            }
        }
        // LLVM 的 LF_MEMBER 可指向零大小的前向记录。只重定向本地偏移索引，
        // 保留原类型号，读取大小和枚举字段就会落到同一个完整定义。
        for *slot in idx {
            const key = (try aggregate_name(s, slot.*, true)) ?? continue;
            const full = definitions.get(key) ?? continue;
            if (full != 0) slot.* = full;
        }
        self.tpi = s;
        self.tpi_index = idx;
        self.tpi_begin = begin;
    }

    // 数值叶子（LF_NUMERIC）：小于 0x8000 的就是值本身，否则是 0x8000+ 的类型码后跟值；返回（值，占的字节）
    fn numeric(b: []const u8, at: usize) ![2]u64 {
        const v = try read_int(u16, b, at);
        if (v < 0x8000) return .{ v as u64, 2 };
        if ((v == 0x8000 and b.len - at < 3) or ((v == 0x8009 or v == 0x800a) and b.len - at < 10))
            return error.bad_pdb;
        return switch (v) { // LF_CHAR、LF_SHORT、LF_LONG 带符号：扩展到 64 位（枚举成员是负数的）
            0x8000 => .{ #bit_cast(u64, #bit_cast(i8, b[at + 2]) as i64), 3 },
            0x8001 => .{ #bit_cast(u64, #bit_cast(i16, try read_int(u16, b, at + 2)) as i64), 4 },
            0x8002 => .{ (try read_int(u16, b, at + 2)) as u64, 4 },
            0x8003 => .{ #bit_cast(u64, #bit_cast(i32, try read_int(u32, b, at + 2)) as i64), 6 },
            0x8004 => .{ (try read_int(u32, b, at + 2)) as u64, 6 },
            0x8009 => .{ mem.read(u64, b[at + 2 ..].ptr, .little), 10 },
            0x800a => .{ mem.read(u64, b[at + 2 ..].ptr, .little), 10 },
            else => .{ 0, 2 },
        };
    }

    // 类型号 → 名字、大小、种类（简单类型 < 0x1000 按编码算；记录从 TPI 读）。名字拷进 out
    pub fn type_info(self: *Pdb, @arena out: mem.Allocator, ti: u32) !TypeInfo {
        if (ti < 0x1000) {
            var simple = simple_type(ti);
            if (simple.kind == .pointer) { // 指着基本类型的指针：名字照指着的拼（*u8、*i32）
                const to = simple_type(ti & 0xff).name;
                if (to != "?") simple.name = std_concat(out, "*", to) ?? return error.out_of_memory;
            }
            return simple;
        }
        try self.load_tpi();
        const s = self.tpi.!;
        const idx = self.tpi_index.!;
        if (ti < self.tpi_begin or ti - self.tpi_begin >= idx.len) return .{ .name = "?", .size = 0, .kind = .other };
        const at = idx[(ti - self.tpi_begin) as usize] as usize;
        const len = (try read_int(u16, s, at)) as usize;
        const kind = try read_int(u16, s, at + 2);
        const d = s[at + 4 .. at + 2 + len];
        switch (kind) {
            0x1001 => { // LF_MODIFIER：const / volatile 包着的类型
                return self.type_info(out, try read_int(u32, d, 0));
            },
            0x1002 => { // LF_POINTER：目标类型、属性（大小在 13～18 位）
                const attrs = try read_int(u32, d, 4);
                const sz = (attrs >> 13) & 0x3f;
                // CodeView 的 PointerMode 占 5～7 位。只折叠左值和右值引用，保留普通指针和成员指针。
                const mode = (attrs >> 5) & 7;
                const is_reference = mode == 1 or mode == 4;
                const index = try read_int(u32, d, 0);
                const target = try self.type_info(out, index);
                const nm = std_concat(out, if (is_reference) "&" else "*", target.name) ?? return error.out_of_memory;
                return .{
                    .name = nm,
                    .size = if (sz == 0) 8 else sz,
                    .kind = .pointer,
                    .target = index,
                    .is_reference
                };
            },
            0x1504, 0x1505, 0x1506 => { // LF_CLASS / LF_STRUCTURE / LF_UNION
                const start: usize = if (kind == 0x1506) 8 else 16; // 联合没有派生类和虚表
                const nv = try numeric(d, start);
                return .{
                    .name = mem.dupe(out, u8, mem.cstr_at(d, start + nv[1] as usize)),
                    .size = #trunc(u32, nv[0]),
                    .kind = .aggregate
                };
            },
            0x1503 => { // LF_ARRAY：元素类型、下标类型、总字节数、名字
                const nv = try numeric(d, 8);
                return .{
                    .name = mem.dupe(out, u8, mem.cstr_at(d, 8 + nv[1] as usize)),
                    .size = #trunc(u32, nv[0]),
                    .kind = .array,
                    .target = try read_int(u32, d, 0)
                };
            },
            0x1507 => { // LF_ENUM：个数、属性、底层类型、字段表、名字
                const under = try self.type_info(out, try read_int(u32, d, 4));
                const name = mem.cstr_at(d, 12);
                // u4、i24 这些不是整字节的整数（selfhost/llvm/debug.bsl 这样记）：不是枚举
                if (name.len > 1 and name[0] in .{ 'u', 'i' } and name[1..].all(|c| => c in ['0'..'9']))
                    return .{ ..under, .name = mem.dupe(out, u8, name) };
                return .{
                    .name = mem.dupe(out, u8, name),
                    .size = under.size,
                    .kind = .enumeration,
                    .target = try read_int(u32, d, 4)
                };
            },
            0x1008 => { // LF_PROCEDURE：返回类型、调用约定、属性、参数个数、参数表。名字拼成语言里的样子：fn (*Node) u32
                var name = List(u8).init(out);
                name.append_slice("fn (");
                const list = try read_int(u32, d, 8);
                if (list >= self.tpi_begin and list - self.tpi_begin < idx.len) {
                    const la = idx[(list - self.tpi_begin) as usize] as usize;
                    if ((try read_int(u16, s, la + 2)) == 0x1201) { // LF_ARGLIST：个数、各个参数的类型
                        const count = try read_int(u32, s, la + 4);
                        for i in [0 .. #min(count, 64) as usize) {
                            if (i != 0) name.append_slice(", ");
                            name.append_slice((try self.type_info(out, try read_int(u32, s, la + 8 + i * 4))).name);
                        }
                    }
                }
                name.append_slice(")");
                const ret = try self.type_info(out, try read_int(u32, d, 0));
                if (ret.name != "void") {
                    name.push(' ');
                    name.append_slice(ret.name);
                }
                return .{ .name = name.to_owned_slice(), .size = 0, .kind = .other };
            },
            else => return .{ .name = "?", .size = 0, .kind = .other },
        }
    }

    pub const Field = frame.Field;

    // 结构体和联合的字段：LF_FIELDLIST 里的 LF_MEMBER（属性、类型、偏移、名字），LF_INDEX 接着读后续的字段表。名字拷进 out
    pub fn fields(self: *Pdb, out: mem.Allocator, ti: u32) ![]Field {
        try self.load_tpi();
        const s = self.tpi.!;
        const idx = self.tpi_index.!;
        var list = List(Field).init(out);
        defer list.deinit();
        if (ti < self.tpi_begin or ti - self.tpi_begin >= idx.len) return mem.alloc(out, Field, 0);
        var at = idx[(ti - self.tpi_begin) as usize] as usize;
        const kind = try read_int(u16, s, at + 2);
        if (kind != 0x1504 and kind != 0x1505 and kind != 0x1506) return mem.alloc(out, Field, 0);
        var fl = try read_int(u32, s, at + 4 + 4); // 字段表的类型号
        var rounds: u32 = 0;
        while (fl >= self.tpi_begin and fl - self.tpi_begin < idx.len and rounds < 16) : (rounds += 1) {
            at = idx[(fl - self.tpi_begin) as usize] as usize;
            const len = (try read_int(u16, s, at)) as usize;
            if ((try read_int(u16, s, at + 2)) != 0x1203) break;
            const end = at + 2 + len;
            var p = at + 4;
            var next: u32 = 0;
            while (p + 2 <= end) {
                const lk = try read_int(u16, s, p);
                if (lk == 0x150d) { // LF_MEMBER：属性 u16、类型 u32、偏移（数值）、名字
                    const typ = try read_int(u32, s, p + 4);
                    const nv = try numeric(s, p + 8);
                    const nm = mem.cstr_at(s[0..end], p + 8 + nv[1] as usize);
                    var field = Field{ .name = mem.dupe(out, u8, nm), .type_index = typ, .offset = #trunc(u32, nv[0]) };
                    if (typ >= self.tpi_begin and typ - self.tpi_begin < idx.len) {
                        const bf = idx[(typ - self.tpi_begin) as usize] as usize;
                        if ((try read_int(u16, s, bf + 2)) == 0x1205) { // LF_BITFIELD：底下的类型 u32、位数 u8、起始位 u8
                            field.type_index = try read_int(u32, s, bf + 4);
                            field.bit_size = s[bf + 8];
                            field.bit_offset = s[bf + 9];
                        }
                    }
                    list.push(field);
                    p += 8 + nv[1] as usize + nm.len + 1;
                } else if (lk == 0x1404) { // LF_INDEX：字段表接在另一条记录里
                    next = try read_int(u32, s, p + 4);
                    p += 8;
                } else {
                    break; // 别的成员（静态、方法、嵌套类型）：这一版只要数据成员
                }
                while (p < end and s[p] >= 0xf0) {
                    const padding = (s[p] & 0xf) as usize;
                    if (padding == 0 or padding > end - p) return error.bad_pdb;
                    p += padding;
                } // 填充字节（LF_PAD0..15）
            }
            if (next == 0) break;
            fl = next;
        }
        return list.to_owned_slice();
    }

    // 枚举类型里值是 value 的那个成员的名字（LF_FIELDLIST 里的 LF_ENUMERATE：属性 u16、值（数值）、名字）；没有是 null。
    // 名字指着缓存的类型流，不用拷
    pub fn enum_name(self: *Pdb, ti: u32, value: u64) !?[]const u8 {
        const m = (try self.enum_member(ti, value, "")) ?? return null;
        return m.name;
    }

    /// 枚举类型里叫这个名字的成员的值
    pub fn enum_value(self: *Pdb, ti: u32, name: []const u8) !?u64 {
        const m = (try self.enum_member(ti, null, name)) ?? return null;
        return m.value;
    }

    // value 不是 null 就按值找，不然按名字找
    fn enum_member(self: *Pdb, ti: u32, value: ?u64, name: []const u8) !?frame.EnumMember {
        try self.load_tpi();
        const s = self.tpi.!;
        const idx = self.tpi_index.!;
        if (ti < self.tpi_begin or ti - self.tpi_begin >= idx.len) return null;
        var at = idx[(ti - self.tpi_begin) as usize] as usize;
        if ((try read_int(u16, s, at + 2)) != 0x1507) return null;
        var fl = try read_int(u32, s, at + 4 + 8);
        var rounds: u32 = 0;
        while (fl >= self.tpi_begin and fl - self.tpi_begin < idx.len and rounds < 64) : (rounds += 1) {
            at = idx[(fl - self.tpi_begin) as usize] as usize;
            if ((try read_int(u16, s, at + 2)) != 0x1203) break;
            const end = at + 2 + ((try read_int(u16, s, at)) as usize);
            var p = at + 4;
            var next: u32 = 0;
            while (p + 2 <= end) {
                const lk = try read_int(u16, s, p);
                if (lk == 0x1502) {
                    const nv = try numeric(s[0..end], p + 4);
                    const nm = mem.cstr_at(s[0..end], p + 4 + nv[1] as usize);
                    if (if (value) |want| nv[0] == want else nm == name) return .{ .name = nm, .value = nv[0] };
                    p += 4 + nv[1] as usize + nm.len + 1;
                } else if (lk == 0x1404) {
                    next = try read_int(u32, s, p + 4);
                    p += 8;
                } else break;
                while (p < end and s[p] >= 0xf0) {
                    const padding = (s[p] & 0xf) as usize;
                    if (padding == 0 or padding > end - p) return error.bad_pdb;
                    p += padding;
                }
            }
            if (next == 0) break;
            fl = next;
        }
        return null;
    }

    // 反向：函数名 → 地址（调试器下断点用）。怎么算对得上见 frame.name_match；有一字不差的只要它，
    // 不然对得上的都要（泛型函数的各个实例、几个模块里同名的函数）。给了 inlined 时它被内联进去的各处放在那里（每处最前面的
    // 一条指令）：优化过的代码里常常没有单独的一份，有的话也不一定从那里走
    pub fn functions_named(
        self: *Pdb, a: mem.Allocator, name: []const u8, all: *RawList(Spot), inlined: ?*RawList(Spot) = null
    ) !void {
        var best = frame.NameMatch.none;
        for m in self.modules {
            var it = try self.procs_of(m);
            while (try it.next()) |f| {
                const how = frame.name_match(f.name, name);
                const k = how.keep(&best);
                if (k == .no) continue;
                if (k == .instead) all.clear();
                all.push(a, .{ .isect = f.seg, .off = f.off });
            }
        }
        const more = inlined ?? return;
        for m in self.modules {
            if (m.stream == 0xffff or m.c13_bytes == 0) continue;
            const ms = try self.cached_stream(m.stream);
            const tables = try Tables.read(ms, m);
            if (tables.inlinees.len == 0 or m.sym_bytes as usize > ms.len) continue;
            var it = Sites{ .syms = ms[0 .. m.sym_bytes as usize] };
            while (try it.next()) |s| {
                const how = frame.name_match(self.inline_name(s.inlinee) catch continue, name);
                if (how == .none) continue;
                const initial = (try tables.initial(s.inlinee)) ?? continue;
                var low: ?u32 = null;
                var ranges = codeview.Ranges.init(s.notes, initial);
                while (ranges.next()) |row| { if (row.low < s.size) low = #min(low ?? row.low, row.low); }
                const off = s.code +% (low ?? continue);
                const k = how.keep(&best);
                if (k == .no) continue;
                if (k == .instead) {
                    all.clear();
                    more.clear();
                }
                more.push(a, .{ .isect = s.seg, .off });
            }
        }
    }

    /// 每个函数一次：名字、在哪、机器码多少字节
    pub fn each_function(self: *const Pdb, f: Fn([]const u8, Spot, u32) void) !void {
        for m in self.modules {
            var it = try self.procs_of(m);
            while (try it.next()) |p| f(p.name, .{ .isect = p.seg, .off = p.off }, p.size);
        }
    }

    /// 入口在 spot 的函数的签名（调试器里调用它时用）。没有类型记录的（汇编写的、编译器自己造的转接）是 null
    pub fn signature_at(self: *Pdb, a: mem.Allocator, spot: Spot) !?frame.Signature {
        for m in self.modules {
            var it = try self.procs_of(m);
            while (try it.next()) |f| {
                if (f.seg != spot.isect or f.off != spot.off) continue;
                return self.proc_signature(
                    a, if (f.by_id) (try self.func_type(f.type_id)) ?? return null else f.type_id
                );
            }
        }
        return null;
    }

    fn func_type(self: *Pdb, id: u32) !?u32 {
        const s = try self.cached_stream(4);
        if (self.ipi_index == null) self.ipi_index = try record_index(self.a, s);
        const begin = try read_int(u32, s, 8);
        const idx = self.ipi_index;
        if (id < begin or id - begin >= idx.len) return null;
        const at = idx[id - begin] as usize;
        const kind = try read_int(u16, s, at + 2);
        if (kind != 0x1601 and kind != 0x1602) return null; // LF_FUNC_ID / LF_MFUNC_ID：范围、类型、名字
        return try read_int(u32, s, at + 8);
    }

    fn proc_signature(self: *Pdb, a: mem.Allocator, ti: u32) !?frame.Signature {
        try self.load_tpi();
        const s = self.tpi.!;
        const idx = self.tpi_index.!;
        if (ti < self.tpi_begin or ti - self.tpi_begin >= idx.len) return null;
        const at = idx[(ti - self.tpi_begin) as usize] as usize;
        const len = (try read_int(u16, s, at)) as usize;
        const kind = try read_int(u16, s, at + 2);
        const d = s[at + 4 .. at + 2 + len];
        if (kind != 0x1008 and kind != 0x1009) return null; // LF_PROCEDURE、LF_MFUNCTION（多了类、this 两个类型号）
        var params: RawList(u32) = .{};
        errdefer params.deinit(a);
        if (kind == 0x1009) {
            const this = try read_int(u32, d, 8);
            if (this != 0) params.push(a, this);
        }
        const list = try read_int(u32, d, if (kind == 0x1008) 8 else 16);
        if (list >= self.tpi_begin and list - self.tpi_begin < idx.len) {
            const la = idx[(list - self.tpi_begin) as usize] as usize;
            if ((try read_int(u16, s, la + 2)) == 0x1201) { // LF_ARGLIST：个数、各个参数的类型
                const count = try read_int(u32, s, la + 4);
                for i in [0 .. #min(count, 64) as usize) { params.push(a, try read_int(u32, s, la + 8 + i * 4)); }
            }
        }
        const ret = try read_int(u32, d, 0);
        return .{ .ret = if (ret == 0x0003) null else ret, .params = params.to_owned_slice(a) }; // 0x0003：T_VOID
    }

    // 只要一个：一字不差的那个，不然第一个对得上的；找不到是 null
    pub fn find_function(self: *const Pdb, name: []const u8) !?Spot {
        var best: ?Spot = null;
        for m in self.modules {
            var it = try self.procs_of(m);
            while (try it.next()) |f| {
                const spot = Spot{ .isect = f.seg, .off = f.off };
                if (f.name == name) return spot;
                if (best == null and f.name.ends_with(name) and f.name.len > name.len
                    and f.name[f.name.len - name.len - 1] == '.') best = spot;
            }
        }
        return best;
    }

    /// 补全用：最后一段是 typed 开头的函数（frame.completes），名字抄进 a，不重复，最多 most 个
    pub fn functions_like(
        self: *const Pdb, a: mem.Allocator, typed: []const u8, most: usize, names: *RawList([]const u8)
    ) !void {
        for m in self.modules {
            var it = try self.procs_of(m);
            while (try it.next()) |f| {
                if (names.items.len >= most) return;
                const name = frame.completes(f.name, typed) ?? continue;
                if (!names.items.contains(name)) names.push(a, mem.dupe(a, u8, name));
            }
        }
    }

    // 全局变量（S_LDATA32 / S_GDATA32：类型 4、偏移 4、段 2、名字）：名字一样，或者是最后一段（"count" 对 "app.count"）；找不到是 null
    pub fn find_global(self: *Pdb, name: []const u8) !?DataSpot {
        if (self.sym_stream == 0xffff) return null;
        if (self.syms == null) self.syms = try self.msf.stream(self.a, self.sym_stream);
        const s = self.syms;
        var best: ?DataSpot = null;
        var at: usize = 0;
        while (at + 4 <= s.len) {
            const len = (try read_int(u16, s, at)) as usize;
            const kind = try read_int(u16, s, at + 2);
            if (len < 2 or at + 2 + len > s.len) break;
            if ((kind == 0x110c or kind == 0x110d) and len >= 2 + 11) {
                const nm = mem.cstr_at(s[0 .. at + 2 + len], at + 14);
                const last = nm.len > name.len and nm.ends_with(name) and nm[nm.len - name.len - 1] == '.';
                if (nm == name or (last and best == null)) {
                    best = .{
                        .spot = .{ .isect = try read_int(u16, s, at + 12), .off = try read_int(u32, s, at + 8) },
                        .type_index = try read_int(u32, s, at + 4)
                    };
                    if (nm == name) return best;
                }
            }
            at += 2 + len;
        }
        return best;
    }

    pub const DataSpot = struct { spot: Spot, type_index: u32 };

    // 反向：源文件（路径结尾对得上 file_suffix）的第 line 行 → 地址。没有恰好这一行时取后面最近的有代码的行；同一行取最低地址
    const LineMatch = struct {
        line: u32 = 0xffffffff,
        spot: ?Spot = null,
        a: mem.Allocator,
        all: ?*RawList(Spot),

        fn offer(self: *LineMatch, isect: u16, off: u32, line: u32) void {
            if (self.all) |items| {
                if (line < self.line) items.clear();
                if (line <= self.line) items.push(self.a, .{ .isect, .off });
            }
            if (line < self.line
                    or (line == self.line
                        and self.spot != null
                        and isect == self.spot.isect
                        and off < self.spot.off)) {
                self.line = line;
                self.spot = .{ .isect, .off };
            }
        }
    };

    fn find_inline(
        self: *const Pdb, syms: []const u8, tables: Tables, suffix: []const u8, line: u32, best: *LineMatch
    ) !void {
        if (tables.inlinees.len == 0) return;
        // 先按模块排除没有目标源文件的情形，避免遍历无关模块的符号。
        var file: usize = 0;
        while (file + 6 <= tables.sums.len) {
            if (self.file_matches(tables.sums, file as u32, suffix)) break;
            file = (file + 6 + tables.sums[file + 4] + 3) & ~(3 as usize);
        }
        if (file + 6 > tables.sums.len) return;
        var it = Sites{ .syms };
        while (try it.next()) |s| {
            const initial = (try tables.initial(s.inlinee)) ?? continue;
            var ranges = codeview.Ranges.init(s.notes, initial);
            var site_line: u32 = 0xffffffff;
            while (ranges.next()) |row| {
                if (row.low >= s.size or row.pos.line < line or row.pos.line > best.line or row.pos.line >= site_line)
                    continue;
                if (!self.file_matches(tables.sums, row.pos.file, suffix)) continue;
                best.offer(s.seg, #checked_add(s.code, row.low) ?? continue, row.pos.line);
                site_line = row.pos.line;
            }
        }
    }

    // 一个模块的符号里的内联点，一个个来：谁被内联、行号怎么走（notes）、在哪个函数里
    const Site = struct { inlinee: u32, notes: []const u8, seg: u16, code: u32, size: u32 };
    const Sites = struct {
        syms: []const u8,
        at: usize = 4,
        proc_end: usize = 0,
        seg: u16 = 0,
        code: u32 = 0,
        size: u32 = 0,

        fn next(self: *Sites) !?Site {
            while (self.at + 4 <= self.syms.len) {
                const len = (try read_int(u16, self.syms, self.at)) as usize;
                const kind = try read_int(u16, self.syms, self.at + 2);
                if (len < 2 or len + 2 > self.syms.len - self.at) return null;
                const d = self.syms[self.at + 4 .. self.at + 2 + len];
                self.at += 2 + len;
                if (is_proc(kind)) {
                    if (d.len < 35) return error.bad_pdb;
                    self.proc_end = (try read_int(u32, d, 4)) as usize;
                    self.code = try read_int(u32, d, 28);
                    self.size = try read_int(u32, d, 12);
                    self.seg = try read_int(u16, d, 32);
                } else if (kind in .{ 0x114d, 0x115d } and self.at <= self.proc_end) { // S_INLINESITE / S_INLINESITE2
                    const header: usize = if (kind == 0x114d) 12 else 16;
                    if (d.len < header) continue;
                    return Site{
                        .inlinee = try read_int(u32, d, 8),
                        .notes = d[header..],
                        .seg = self.seg,
                        .code = self.code,
                        .size = self.size
                    };
                }
            }
            return null;
        }
    };

    pub fn find_line(self: *const Pdb, file_suffix: []const u8, line: u32) !?Spot {
        return self.line_spots(file_suffix, line, self.a, null);
    }

    // 一个源码行可被内联进多个不同位置，保留最接近的可执行行的全部起点。
    pub fn line_spots(
        self: *const Pdb, file_suffix: []const u8, line: u32, a: mem.Allocator, all: ?*RawList(Spot)
    ) !?Spot {
        var best = LineMatch{ .a, .all };
        if (all != null) all.clear();
        for m in self.modules {
            if (m.stream == 0xffff or m.c13_bytes == 0) continue;
            const ms = try self.cached_stream(m.stream);
            const base = m.sym_bytes as usize + m.c11_bytes as usize;
            const end = #min(base + m.c13_bytes as usize, ms.len);
            if (base >= end) continue;
            const tables = try Tables.read(ms, m);
            const sums = tables.sums;
            if (m.sym_bytes <= ms.len) (try self.find_inline(ms[0..m.sym_bytes], tables, file_suffix, line, &best));
            var at = base;
            while (at + 8 <= end) {
                const kind = try read_int(u32, ms, at);
                const len = (try read_int(u32, ms, at + 4)) as usize;
                if (at + 8 + len > end) break;
                if (kind == 0xf2 and len >= 12) {
                    const d = ms[at + 8 .. at + 8 + len];
                    const reloc_off = try read_int(u32, d, 0);
                    const reloc_seg = try read_int(u16, d, 4);
                    var p: usize = 12;
                    while (p + 12 <= d.len) {
                        const file_id = try read_int(u32, d, p);
                        const n = (try read_int(u32, d, p + 4)) as usize;
                        const bsz = (try read_int(u32, d, p + 8)) as usize;
                        if (bsz < 12 or p + bsz > d.len) break;
                        if (self.file_matches(sums, file_id, file_suffix)) {
                            var q = p + 12;
                            // 每个函数的行表只保留目标源码行的第一段，内联点由 find_inline 独立收集。
                            var first_line: u32 = 0xffffffff;
                            for _ in [0..n) {
                                if (q + 8 > p + bsz) break;
                                const lo = reloc_off + (try read_int(u32, d, q));
                                const ln = (try read_int(u32, d, q + 4)) & 0xffffff;
                                if (ln >= line and ln < first_line) {
                                    best.offer(reloc_seg, lo, ln);
                                    first_line = ln;
                                }
                                q += 8;
                            }
                        }
                        p += bsz;
                    }
                }
                at = (at + 8 + len + 3) & ~(3 as usize);
            }
        }
        return best.spot;
    }

    // 只查覆盖入口的 C13 代码范围。单行函数没有第二行时，调用方保留入口断点。
    pub fn next_row_after(self: *const Pdb, isect: u16, off: u32) !?u32 {
        var imod: ?usize = null;
        for c in self.contribs {
            if (c.isect == isect and off >= c.off and off - c.off < c.size) {
                imod = c.imod;
                break;
            }
        }
        const mi = imod ?? return null;
        if (mi >= self.modules.len or self.modules[mi].stream == 0xffff) return null;
        const m = self.modules[mi];
        const ms = try self.cached_stream(m.stream);
        const base = m.sym_bytes as usize + m.c11_bytes as usize;
        const end = #min(base + m.c13_bytes as usize, ms.len);
        var best: ?u32 = null;
        var at = base;
        while (at + 8 <= end) {
            const kind = try read_int(u32, ms, at);
            const len = (try read_int(u32, ms, at + 4)) as usize;
            if (at + 8 + len > end) break;
            if (kind == 0xf2 and len >= 12) {
                const d = ms[at + 8 .. at + 8 + len];
                const reloc_off = try read_int(u32, d, 0);
                const reloc_seg = try read_int(u16, d, 4);
                const size = try read_int(u32, d, 8);
                if (reloc_seg == isect and off >= reloc_off and off - reloc_off < size) {
                    var p: usize = 12;
                    while (p + 12 <= d.len) {
                        const n = (try read_int(u32, d, p + 4)) as usize;
                        const bsz = (try read_int(u32, d, p + 8)) as usize;
                        if (bsz < 12 or p + bsz > d.len) break;
                        var q = p + 12;
                        for _ in [0..n) {
                            if (q + 8 > p + bsz) break;
                            const delta = try read_int(u32, d, q);
                            if (delta >= size or delta > 0xffffffff - reloc_off) break;
                            const lo = reloc_off + delta;
                            if (lo > off and (best == null or lo < best)) best = lo;
                            q += 8;
                        }
                        p += bsz;
                    }
                }
            }
            at = (at + 8 + len + 3) & ~(3 as usize);
        }
        return best;
    }

    // 校验和子节里 file_id 对应的文件名，结尾（斜杠统一后）是不是 suffix
    fn file_matches(self: *const Pdb, sums: []const u8, file_id: u32, suffix: []const u8) bool {
        if (file_id as usize + 4 > sums.len) return false;
        const name_off = read_int(u32, sums, file_id as usize) catch return false;
        if (self.names.len < 12 or 12 + name_off as usize >= self.names.len) return false;
        return path_ends_with(mem.cstr_at(self.names, 12 + name_off as usize), suffix);
    }

    // C13 行号：文件校验和子节（文件名在 /names 里）+ 行号子节
    const Tables = struct {
        sums: []const u8 = "",
        inlinees: []const u8 = "",

        fn read(ms: []const u8, m: Module) !Tables {
            const base = m.sym_bytes as usize + m.c11_bytes as usize;
            const end = #min(base + m.c13_bytes as usize, ms.len);
            var tables = Tables{};
            var at = base;
            while (at + 8 <= end) {
                const kind = try read_int(u32, ms, at);
                const len = (try read_int(u32, ms, at + 4)) as usize;
                if (len > end - at - 8) break;
                const data = ms[at + 8 .. at + 8 + len];
                if (kind == 0xf4) tables.sums = data;
                if (kind == 0xf6) tables.inlinees = data;
                at = (at + 8 + len + 3) & ~(3 as usize);
            }
            return tables;
        }

        fn initial(self: Tables, id: u32) !?codeview.Position {
            const data = self.inlinees;
            if (data.len < 4) return null;
            const format = try read_int(u32, data, 0);
            if (format > 1) return null;
            var at: usize = 4;
            while (at + 12 <= data.len) {
                if ((try read_int(u32, data, at)) == id)
                    return .{ .file = try read_int(u32, data, at + 4), .line = try read_int(u32, data, at + 8) };
                at += 12;
                if (format == 1) {
                    const extra = (try read_int(u32, data, at)) as usize;
                    at += 4;
                    if (extra > (data.len - at) / 4) return null;
                    at += 4 * extra;
                }
            }
            return null;
        }
    };

    fn source_name(self: *const Pdb, out: mem.Allocator, sums: []const u8, id: u32) ![]const u8 {
        if (sums.len < 4 or id > sums.len - 4) return "";
        const off = (try read_int(u32, sums, id)) as usize;
        if (self.names.len <= 12 or off >= self.names.len - 12) return "";
        return mem.dupe(out, u8, mem.cstr_at(self.names, 12 + off));
    }

    fn lines(
        self: *const Pdb, out: mem.Allocator, ms: []const u8, m: Module, isect: u16, off: u32, f: *Frame,
        sums: []const u8
    ) !void {
        const base = m.sym_bytes as usize + m.c11_bytes as usize;
        const end = #min(base + m.c13_bytes as usize, ms.len);
        if (base >= end) return;
        var at = base;
        var best_line: u32 = 0;
        var best_off: u32 = 0;
        var best_file: u32 = 0;
        var found = false;
        while (at + 8 <= end) {
            const kind = try read_int(u32, ms, at);
            const len = (try read_int(u32, ms, at + 4)) as usize;
            if (at + 8 + len > end) break;
            if (kind == 0xf2 and len >= 12) {
                const d = ms[at + 8 .. at + 8 + len];
                const reloc_off = try read_int(u32, d, 0);
                const reloc_seg = try read_int(u16, d, 4);
                const flags = try read_int(u16, d, 6);
                const code_size = try read_int(u32, d, 8);
                if (reloc_seg == isect and off >= reloc_off and off - reloc_off < code_size) {
                    var p: usize = 12;
                    while (p + 12 <= d.len) { // 块：文件号、行数、块字节数；行 8 字节（偏移、行号 24 位 + 末行差 7 位 + 语句标志 1 位）、有列时再跟每行 4 字节
                        const file_id = try read_int(u32, d, p);
                        const n = (try read_int(u32, d, p + 4)) as usize;
                        const bsz = (try read_int(u32, d, p + 8)) as usize;
                        if (bsz < 12 or p + bsz > d.len) break;
                        var q = p + 12;
                        for _ in [0..n) {
                            if (q + 8 > p + bsz) break;
                            const lo = reloc_off + (try read_int(u32, d, q));
                            const word = try read_int(u32, d, q + 4);
                            if (lo <= off and (!found or lo >= best_off)) {
                                found = true;
                                best_off = lo;
                                best_line = word & 0xffffff;
                                best_file = file_id;
                            }
                            q += 8;
                        }
                        _ = flags;
                        p += bsz;
                    }
                }
            }
            at = (at + 8 + len + 3) & ~(3 as usize);
        }
        if (!found) return;
        f.line = best_line;
        f.file = try self.source_name(out, sums, best_file);
    }
};

fn std_concat(a: mem.Allocator, x: []const u8, y: []const u8) ?[]u8 {
    const r = mem.alloc(a, u8, x.len + y.len);
    for c, i in x, [0..) { r[i] = c; }
    for c, i in y, [0..) { r[x.len + i] = c; }
    return r;
}

// 简单类型（类型号 < 0x1000）：低 8 位是种类、第 8～11 位是指针模式
fn simple_type(ti: u32) Pdb.TypeInfo {
    const mode = (ti >> 8) & 0xf;
    if (mode != 0) return .{ .name = "*", .size = if (mode >= 6) 8 else 4, .kind = .pointer, .target = ti & 0xff };
    return switch (ti & 0xff) {
        0x03 => .{ .name = "void", .size = 0, .kind = .other },
        0x10, 0x68 => .{ .name = "i8", .size = 1, .kind = .signed },
        0x20, 0x69 => .{ .name = "u8", .size = 1, .kind = .unsigned },
        0x70 => .{ .name = "char", .size = 1, .kind = .unsigned },
        0x11, 0x72 => .{ .name = "i16", .size = 2, .kind = .signed },
        0x21, 0x73 => .{ .name = "u16", .size = 2, .kind = .unsigned },
        0x12, 0x74 => .{ .name = "i32", .size = 4, .kind = .signed },
        0x22, 0x75 => .{ .name = "u32", .size = 4, .kind = .unsigned },
        0x13, 0x76 => .{ .name = "i64", .size = 8, .kind = .signed },
        0x23, 0x77 => .{ .name = "u64", .size = 8, .kind = .unsigned },
        0x14, 0x78 => .{ .name = "i128", .size = 16, .kind = .signed },
        0x24, 0x79 => .{ .name = "u128", .size = 16, .kind = .unsigned },
        0x46 => .{ .name = "f16", .size = 2, .kind = .float },
        0x42 => .{ .name = "f80", .size = 10, .kind = .float },
        0x43 => .{ .name = "f128", .size = 16, .kind = .float },
        0x40 => .{ .name = "f32", .size = 4, .kind = .float },
        0x41 => .{ .name = "f64", .size = 8, .kind = .float },
        0x30 => .{ .name = "bool", .size = 1, .kind = .boolean },
        0x31 => .{ .name = "bool16", .size = 2, .kind = .boolean },
        0x32 => .{ .name = "bool32", .size = 4, .kind = .boolean },
        0x71 => .{ .name = "wchar", .size = 2, .kind = .unsigned },
        0x7a => .{ .name = "u16", .size = 2, .kind = .unsigned },
        0x7b => .{ .name = "u32", .size = 4, .kind = .unsigned },
        else => .{ .name = "?", .size = 0, .kind = .other },
    };
}

// info 流（流 1）里的命名流表：名字 → 流号（"/names" 是文件名的字符串表）；写 PDB 的测试也拿它对照
pub fn named_stream(info: []const u8, name: []const u8) !?usize {
    var at: usize = 28;
    const buf_size = (try read_int(u32, info, at)) as usize;
    at += 4;
    if (at + buf_size > info.len) return error.bad_pdb;
    const strs = info[at .. at + buf_size];
    at += buf_size;
    const size = (try read_int(u32, info, at)) as usize;
    at += 8; // 个数、容量
    const present_words = (try read_int(u32, info, at)) as usize;
    at += 4;
    const present = at;
    at += present_words * 4;
    const deleted_words = (try read_int(u32, info, at)) as usize;
    at += 4 + deleted_words * 4;
    var left = size;
    for bit in [0 .. present_words * 32) {
        if (left == 0) break;
        const w = try read_int(u32, info, present + (bit / 32) * 4);
        if ((w >> ((bit % 32) as u5)) & 1 == 0) continue;
        const key = try read_int(u32, info, at);
        const val = try read_int(u32, info, at + 4);
        at += 8;
        left -= 1;
        if (mem.cstr_at(strs, key as usize) == name) return val as usize;
    }
    return null;
}
