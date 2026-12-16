// PDB 读取（微软的调试信息文件）：MSF 容器 → 流；DBI 流里的模块表和节贡献 → 地址对应哪个模块；
// 模块流里的符号记录（函数的名字和范围）和 C13 行号子节 → 文件、行。格式照 LLVM 的文档 / 实现（llvm/docs/PDB、DebugInfo/PDB/Native），
// 按需读取 TPI 类型、IPI 内联函数名和符号记录，C13 给出初始行与文件。
//
// 一次查询只解开一个模块的流（地址 → 节贡献 → 模块），大程序里的 panic 调用栈不用解析整个 PDB。

import std.core.mem;
import std.core.collections.{List, HashMap};
import .frame;
import .codeview;
import .frame.{Frame};

pub const Error = error{ bad_pdb, out_of_memory };

const msf_magic = "Microsoft C/C++ MSF 7.00\r\n\x1a" ++ "DS\x00\x00\x00";

fn u16_at(b: []const u8, off: usize) Error!u16 {
    if (off + 2 > b.len) return error.bad_pdb;
    return mem.read(u16, b[off..].ptr, .little);
}

fn u32_at(b: []const u8, off: usize) Error!u32 {
    if (off + 4 > b.len) return error.bad_pdb;
    return mem.read(u32, b[off..].ptr, .little);
}

// 从 off 起到 0 结束的字符串（没有 0 就到末尾）
fn cstr_at(b: []const u8, off: usize) []const u8 {
    if (off >= b.len) return "";
    var e = off;
    while (e < b.len and b[e] != 0) e += 1;
    return b[off..e];
}

// ---------------------------------------------------------------- MSF 容器：一堆流，每个流是散在文件里的几个块

pub const Msf = struct {
    data: []const u8,
    block_size: u32,
    sizes: []u32, // 每个流的字节数（没有的流记成 0）
    starts: []u32, // 每个流的块表在 blocks 里的开头
    blocks: []u32,

    pub fn open(a: mem.Allocator, data: []const u8) Error!Msf {
        if (data.len < 56 or !(data[0..32] == msf_magic)) return error.bad_pdb;
        const bs = u32_at(data, 32) catch |err| return err;
        const dir_bytes = (u32_at(data, 44) catch |err| return err) as usize;
        const map_block = (u32_at(data, 52) catch |err| return err) as usize;
        if (bs < 512 or bs > 65536 or bs & (bs - 1) != 0) return error.bad_pdb;
        if (dir_bytes > data.len) return error.bad_pdb;
        const ndir = dir_bytes.div_ceil(bs);
        // 目录自己也散在几个块里，块号写在块表那一块里
        const dir = mem.alloc(a, u8, ndir * bs) catch return error.out_of_memory;
        for (0..ndir) |i| {
            const blk = (u32_at(data, map_block * bs + i * 4) catch |err| { mem.free(a, dir); return err; }) as usize;
            if ((blk + 1) * bs > data.len) { mem.free(a, dir); return error.bad_pdb; };
            mem.copy(dir[i * bs .. (i + 1) * bs], data[blk * bs .. (blk + 1) * bs]);
        }
        const n = (u32_at(dir, 0) catch |err| { mem.free(a, dir); return err; }) as usize;
        if (4 + n * 4 > dir_bytes) { mem.free(a, dir); return error.bad_pdb; };
        const sizes = mem.alloc(a, u32, n) catch { mem.free(a, dir); return error.out_of_memory; };
        const starts = mem.alloc(a, u32, n + 1) catch { mem.free(a, sizes); mem.free(a, dir); return error.out_of_memory; };
        var total: usize = 0;
        for (0..n) |i| {
            var sz = u32_at(dir, 4 + i * 4) catch |err| { mem.free(a, starts); mem.free(a, sizes); mem.free(a, dir); return err; };
            if (sz == 0xffffffff) sz = 0; // 删掉的流
            sizes[i] = sz;
            starts[i] = total as u32;
            total += (sz as usize + bs - 1) / bs;
        }
        starts[n] = total as u32;
        if (4 + n * 4 + total * 4 > dir_bytes) { mem.free(a, starts); mem.free(a, sizes); mem.free(a, dir); return error.bad_pdb; };
        const blocks = mem.alloc(a, u32, total) catch { mem.free(a, starts); mem.free(a, sizes); mem.free(a, dir); return error.out_of_memory; };
        const outcome: Error!Msf = finish: {
            for (0..total) |i| blocks[i] = u32_at(dir, 4 + n * 4 + i * 4) catch |err| break :finish err;
            break :finish .{ .data, .block_size = bs, .sizes, .starts, .blocks };
        };
        if (outcome) |_| {} else |_| { mem.free(a, blocks); mem.free(a, starts); mem.free(a, sizes); }
        mem.free(a, dir);
        return outcome;
    }

    pub fn deinit(self: *Msf, a: mem.Allocator) void {
        mem.free(a, self.sizes);
        mem.free(a, self.starts);
        mem.free(a, self.blocks);
    }

    // 流的全部字节（拼成连续的一块，从 a 分配）；没有这个流是空的
    pub fn stream(self: *const Msf, a: mem.Allocator, i: usize) Error![]u8 {
        if (i >= self.sizes.len) return error.bad_pdb;
        const size = self.sizes[i] as usize;
        const out = mem.alloc(a, u8, size) catch return error.out_of_memory;
        const outcome: Error![]u8 = finish: {
            const bs = self.block_size as usize;
            var done: usize = 0;
            var k = self.starts[i] as usize;
            while (done < size) : (k += 1) {
                const blk = self.blocks[k] as usize;
                if ((blk + 1) * bs > self.data.len) break :finish error.bad_pdb;
                const n = #min(bs, size - done);
                mem.copy(out[done .. done + n], self.data[blk * bs .. blk * bs + n]);
                done += n;
            }
            break :finish out;
        };
        if (outcome) |_| {} else |_| { mem.free(a, out); }
        return outcome;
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
    streams: List(CachedStream) = .{}, // 读过的模块流（按流号）：一次回溯要对每一帧查符号，不要每次都把整条流再拷一遍
    tpi: ?[]u8 = null, // 类型流（流 2）：第一次要用才读
    tpi_index: ?[]u32 = null, // 类型号 - tpi_begin → 记录在 tpi 里的偏移
    tpi_begin: u32 = 0x1000,
    ipi_index: ?[]u32 = null,

    // data 是整个 .pdb 的字节（要活得比 Pdb 久）
    pub fn open(a: mem.Allocator, data: []const u8) Error!Pdb {
        var msf = Msf.open(a, data) catch |err| return err;
        const info = msf.stream(a, 1) catch |err| { msf.deinit(a); return err; };
        var guid: [16]u8 = undefined;
        if (info.len < 28) { mem.free(a, info); msf.deinit(a); return error.bad_pdb; };
        for (0..16) |i| guid[i] = info[12 + i];
        const age = u32_at(info, 8) catch |err| { mem.free(a, info); msf.deinit(a); return err; };
        const names_idx = named_stream(info, "/names") catch |err| { mem.free(a, info); msf.deinit(a); return err; };
        const names = if (names_idx) |ni| (msf.stream(a, ni) catch |err| { mem.free(a, info); msf.deinit(a); return err; }) else mem.alloc(a, u8, 0) catch { mem.free(a, info); msf.deinit(a); return error.out_of_memory; };

        const dbi = msf.stream(a, 3) catch |err| { mem.free(a, names); mem.free(a, info); msf.deinit(a); return err; };
        if (dbi.len < 64) { mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return error.bad_pdb; };
        const modi_size = (u32_at(dbi, 24) catch |err| { mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return err; }) as usize;
        const contr_size = (u32_at(dbi, 28) catch |err| { mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return err; }) as usize;
        if (64 + modi_size + contr_size > dbi.len) { mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return error.bad_pdb; };

        // 模块表：每项 64 字节的头、模块名、对象文件名（各以 0 结束），整体对齐到 4
        var mods: List(Module) = .{};
        var at: usize = 64;
        while (at + 64 <= 64 + modi_size) {
            mods.push(a, .{
                .stream = u16_at(dbi, at + 34) catch |err| { mods.deinit(a); mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return err; },
                .sym_bytes = u32_at(dbi, at + 36) catch |err| { mods.deinit(a); mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return err; },
                .c11_bytes = u32_at(dbi, at + 40) catch |err| { mods.deinit(a); mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return err; },
                .c13_bytes = u32_at(dbi, at + 44) catch |err| { mods.deinit(a); mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return err; },
            }) catch { mods.deinit(a); mem.free(a, dbi); mem.free(a, names); mem.free(a, info); msf.deinit(a); return error.out_of_memory; };
            var e = at + 64;
            e += cstr_at(dbi, e).len + 1;
            e += cstr_at(dbi, e).len + 1;
            at = (e + 3) & ~(3 as usize);
        }

        // 节贡献：版本号（Ver60 一项 28 字节，V2 一项 32 字节）+ 一串；按段号:偏移找到哪个模块的代码
        var cs: List(Contrib) = .{};
        const outcome: Error!Pdb = finish: {
            const cb = 64 + modi_size;
            if (contr_size >= 4) {
                const ver = u32_at(dbi, cb) catch |err| break :finish err;
                const stride: usize = if (ver == 0xf13151e4) 32 else 28;
                var c = cb + 4;
                while (c + stride <= cb + contr_size) : (c += stride) {
                    cs.push(a, .{
                        .isect = u16_at(dbi, c) catch |err| break :finish err,
                        .off = u32_at(dbi, c + 4) catch |err| break :finish err,
                        .size = u32_at(dbi, c + 8) catch |err| break :finish err,
                        .imod = u16_at(dbi, c + 16) catch |err| break :finish err,
                    }) catch break :finish error.out_of_memory;
                }
            }
            break :finish .{ .a, .msf, .modules = mods.to_owned_slice(a) catch break :finish error.out_of_memory, .contribs = cs.to_owned_slice(a) catch break :finish error.out_of_memory, .names, .guid, .age, .sym_stream = u16_at(dbi, 20) catch |err| break :finish err };
        };
        if (outcome) |_| {} else |_| { cs.deinit(a); mods.deinit(a); }
        mem.free(a, dbi);
        if (outcome) |_| {} else |_| { mem.free(a, names); }
        mem.free(a, info);
        if (outcome) |_| {} else |_| { msf.deinit(a); }
        return outcome;
    }

    pub fn deinit(self: *Pdb) void {
        mem.free(self.a, self.modules);
        mem.free(self.a, self.contribs);
        mem.free(self.a, self.names);
        if (self.syms) |s| mem.free(self.a, s);
        if (self.tpi) |s| mem.free(self.a, s);
        for (self.streams.items) |s| mem.free(self.a, s.data);
        self.streams.deinit(self.a);
        if (self.tpi_index) |s| mem.free(self.a, s);
        if (self.ipi_index) |s| mem.free(self.a, s);
        self.msf.deinit(self.a);
    }

    // 一条流的内容，读过的缓存着（借用：不要放它，Pdb.deinit 一起放）
    fn cached_stream(self: *const Pdb, i: usize) Error![]const u8 {
        const me: *Pdb = #const_cast(self);
        for (me.streams.items) |s| {
            if (s.index == i) return s.data;
        }
        const data = self.msf.stream(self.a, i) catch |err| return err;
        me.streams.push(self.a, .{ .index = i, .data }) catch {
            mem.free(self.a, data);
            return error.out_of_memory;
        };
        return data;
    }

    // 段号:偏移 → 源码帧。最内层在前，调用者的位置仍由自己的行表决定。
    pub fn lookup(self: *Pdb, out: mem.Allocator, isect: u16, off: u32) Error!?Frame {
        var frames: List(Frame) = .{};
        const outcome: Error!?Frame = finish: {
            if (!(self.lookup_frames(out, isect, off, &frames) catch |err| break :finish err)) break :finish null;
            break :finish frames.items[0];
        };
        frames.deinit(out);
        return outcome;
    }

    fn module_at(self: *const Pdb, isect: u16, off: u32) ?Module {
        for (self.contribs) |c| {
            if (c.isect != isect or off < c.off or off - c.off >= c.size) continue;
            if (c.imod >= self.modules.len or self.modules[c.imod].stream == 0xffff) return null;
            return self.modules[c.imod];
        }
        return null;
    }

    // 自研写出器用 S_LABEL32，LLVM 用状态字段的 S_LOCAL 别名。两种标记
    // 都只在给定的恢复函数中匹配，地址必须落在函数范围内。
    pub fn coro_site(self: *const Pdb, isect: u16, entry: u32, label: []const u8) Error!?Spot {
        const m = self.module_at(isect, entry) orelse return null;
        const ms = self.cached_stream(m.stream) catch |err| return err;
        if (m.sym_bytes > ms.len) return error.bad_pdb;
        var at: usize = 4;
        var end = m.sym_bytes as usize;
        var size: u32 = 0;
        var matched = false;
        while (at + 4 <= end) {
            const len = (u16_at(ms, at) catch |err| return err) as usize;
            const kind = u16_at(ms, at + 2) catch |err| return err;
            if (len < 2 or len + 2 > end - at) return error.bad_pdb;
            const rec = ms[at + 4 .. at + 2 + len];
            at += 2 + len;
            if (kind == 0x1110 or kind == 0x110f or kind == 0x1147 or kind == 0x1146) {
                if (size != 0) break;
                if (rec.len < 35 or (u16_at(rec, 32) catch |err| return err) != isect or (u32_at(rec, 28) catch |err| return err) != entry) continue;
                size = u32_at(rec, 12) catch |err| return err;
                end = (u32_at(rec, 4) catch |err| return err) as usize;
                if (end < at or end > m.sym_bytes) return error.bad_pdb;
            } else if (size != 0) {
                if (kind == 0x1105 and rec.len >= 8 and cstr_at(rec, 7) == label) {
                    const addr = u32_at(rec, 0) catch |err| return err;
                    if ((u16_at(rec, 4) catch |err| return err) == isect and addr >= entry and addr - entry < size) return .{ .isect, .off = addr };
                }
                if (matched and kind == 0x1177 and rec.len >= 20 and (u16_at(rec, 2) catch |err| return err) == 0) {
                    const addr = u32_at(rec, 12) catch |err| return err;
                    if ((u16_at(rec, 16) catch |err| return err) == isect and addr >= entry and addr - entry < size and (u16_at(rec, 18) catch |err| return err) != 0) return .{ .isect, .off = addr };
                }
                matched = kind == 0x113e and rec.len > 6 and cstr_at(rec, 6) == label;
            }
        }
        return null;
    }

    pub fn lookup_frames(self: *Pdb, out: mem.Allocator, isect: u16, off: u32, frames: *List(Frame)) Error!bool {
        var f = Frame{};
        if (self.module_at(isect, off)) |m| (self.in_module(out, m, isect, off, &f, frames) catch |err| return err);
        if (f.func.len == 0) (self.in_publics(out, isect, off, &f) catch |err| return err);
        if (f.func.len == 0 and f.line == 0) return false;
        frames.push(out, f) catch return error.out_of_memory;
        return true;
    }

    // 扫描每层期间只进入包含目标地址的调用点。其他调用点直接跳过配对的 S_INLINESITE_END。
    fn inline_frames(self: *Pdb, out: mem.Allocator, syms: []const u8, start: usize, end: usize, pc: u32, tables: Tables, frames: *List(Frame)) Error!void {
        if (tables.inlinees.len == 0 or end > syms.len) return;
        const first = frames.items.len;
        var at = start;
        var stop = end;
        while (at + 4 <= stop) {
            const len = (u16_at(syms, at) catch |err| return err) as usize;
            const kind = u16_at(syms, at + 2) catch |err| return err;
            const next = at + 2 + len;
            if (len < 2 or next > stop) break;
            const site = at;
            at = next;
            if (kind != 0x114d and kind != 0x115d) continue; // S_INLINESITE / S_INLINESITE2
            const d = syms[site + 4 .. next];
            const header: usize = if (kind == 0x114d) 12 else 16;
            if (d.len < header) break;
            const close = (u32_at(d, 4) catch |err| return err) as usize;
            if (close < next or close > stop - 4 or (u16_at(syms, close + 2) catch |err| return err) != 0x114e) break;
            const id = u32_at(d, 8) catch |err| return err;
            const initial = (tables.initial(id) catch |err| return err) orelse {
                at = close + 4;
                continue;
            };
            const pos = codeview.position(d[header..], initial, pc) orelse {
                at = close + 4;
                continue;
            };
            const name = self.inline_name(id) catch break;
            if (name.len == 0) break;
            frames.push(out, .{
                .func = mem.dupe(out, u8, name) catch return error.out_of_memory,
                .file = self.source_name(out, tables.sums, pos.file) catch |err| return err,
                .line = pos.line, .inlined = true, .site,
            }) catch return error.out_of_memory;
            stop = close;
        }
        const nested = frames.items[first..];
        for (0 .. nested.len / 2) |i| {
            const other = nested.len - 1 - i;
            const tmp = nested[i];
            nested[i] = nested[other];
            nested[other] = tmp;
        }
    }

    fn in_module(self: *Pdb, out: mem.Allocator, m: Module, isect: u16, off: u32, f: *Frame, frames: *List(Frame)) Error!void {
        const ms = self.cached_stream(m.stream) catch |err| return err;
        if (m.sym_bytes < 4 or m.sym_bytes as usize > ms.len) return error.bad_pdb;
        const tables = Tables.read(ms, m) catch |err| return err;
        // 符号记录：2 字节长度（不含自己）、2 字节种类、内容
        var at: usize = 4;
        const sym_end = m.sym_bytes as usize;
        while (at + 4 <= sym_end) {
            const len = (u16_at(ms, at) catch |err| return err) as usize;
            const kind = u16_at(ms, at + 2) catch |err| return err;
            if (len < 2 or at + 2 + len > sym_end) break;
            if (kind == 0x1110 or kind == 0x110f or kind == 0x1147 or kind == 0x1146) { // S_GPROC32 / LPROC32（带 _ID 的是新写法）
                if (len < 37) return error.bad_pdb;
                const code_size = u32_at(ms, at + 4 + 12) catch |err| return err;
                const code_off = u32_at(ms, at + 4 + 28) catch |err| return err;
                const seg = u16_at(ms, at + 4 + 32) catch |err| return err;
                if (seg == isect and off >= code_off and off - code_off < code_size) {
                    f.func = mem.dupe(out, u8, cstr_at(ms[0 .. at + 2 + len], at + 4 + 35)) catch return error.out_of_memory;
                    const end = (u32_at(ms, at + 8) catch |err| return err) as usize;
                    self.inline_frames(out, ms[0..sym_end], at + 2 + len, end, off - code_off, tables, frames) catch |err| return err;
                    break;
                }
            }
            at += 2 + len;
        }
        self.lines(out, ms, m, isect, off, f, tables.sums) catch |err| return err;
    }

    // 公共符号（S_PUB32：标志 4、偏移 4、段 2、名字）里在同一个段、偏移不超过 off 的最近一个
    fn in_publics(self: *Pdb, out: mem.Allocator, isect: u16, off: u32, f: *Frame) Error!void {
        if (self.sym_stream == 0xffff) return;
        if (self.syms == null) self.syms = self.msf.stream(self.a, self.sym_stream) catch |err| return err;
        const s = self.syms.?;
        var at: usize = 0;
        var best_off: u32 = 0;
        var best: []const u8 = "";
        while (at + 4 <= s.len) {
            const len = (u16_at(s, at) catch |err| return err) as usize;
            const kind = u16_at(s, at + 2) catch |err| return err;
            if (len < 2 or at + 2 + len > s.len) break;
            if (kind == 0x110e and len >= 2 + 11) { // S_PUB32
                const o = u32_at(s, at + 8) catch |err| return err;
                const seg = u16_at(s, at + 12) catch |err| return err;
                if (seg == isect and o <= off and (best.len == 0 or o >= best_off)) {
                    best_off = o;
                    best = cstr_at(s[0 .. at + 2 + len], at + 14);
                }
            }
            at += 2 + len;
        }
        if (best.len != 0) f.func = mem.dupe(out, u8, best) catch return error.out_of_memory;
    }

    // 一个局部变量 / 形参：名字、类型号、相对帧指针的偏移、有效的地址范围（[lo, hi) 段内偏移）
    pub const Local = struct { name: []const u8, type_index: u32, is_param: bool, offset: i32, lo: u32, hi: u32, reg: ?u16 = null, base_reg: ?u16 = null, indirect: ?i64 = null };
    // 函数的帧：局部变量相对哪个寄存器（CodeView 编号：x64 的 RSP = 1、RBP = 2、R13 = 3 是 S_FRAMEPROC 里的编码）
    pub const Locals = struct { items: []Local, local_base: u8, param_base: u8 };

    // 段号:偏移 所在函数的、这个地址上有效的局部变量和形参（S_LOCAL + S_DEFRANGE_FRAMEPOINTER_REL / S_DEFRANGE_REGISTER_REL 里相对 RBP / RSP 的）
    pub fn locals_at(self: *const Pdb, out: mem.Allocator, isect: u16, off: u32, site: usize = 0) Error!?Locals {
        const m = self.module_at(isect, off) orelse return null;
        const ms = self.cached_stream(m.stream) catch |err| return err;
        if (m.sym_bytes < 4 or m.sym_bytes as usize > ms.len) return null;
        var items: List(Local) = .{};
        var sites: List(usize) = .{};
        const outcome: Error!?Locals = finish: {
            var in_proc = false;
            var depth: usize = 0;
            var hidden: usize = 0; // 不覆盖当前地址的最外层词法块，直到其 S_END 都不取变量
            var local_base: u8 = 0;
            var param_base: u8 = 0;
            var cur: ?usize = null; // 最近一个 S_LOCAL 在 items 里的位置（后面的范围记录属于它）
            var cur_ok = false;
            var at: usize = 4;
            const sym_end = m.sym_bytes as usize;
            while (at + 4 <= sym_end) {
                const len = (u16_at(ms, at) catch |err| break :finish err) as usize;
                const kind = u16_at(ms, at + 2) catch |err| break :finish err;
                if (len < 2 or at + 2 + len > sym_end) break;
                const d = ms[at + 4 .. at + 2 + len];
                if (kind == 0x1110 or kind == 0x110f or kind == 0x1147 or kind == 0x1146) {
                    if (in_proc) break; // 下一个函数了
                    if (d.len >= 35) {
                        const code_size = u32_at(d, 12) catch |err| break :finish err;
                        const code_off = u32_at(d, 28) catch |err| break :finish err;
                        const seg = u16_at(d, 32) catch |err| break :finish err;
                        in_proc = seg == isect and off >= code_off and off - code_off < code_size;
                    }
                } else if (in_proc) {
                    if (kind == 0x114d or kind == 0x115d) {
                        sites.push(out, at) catch break :finish error.out_of_memory;
                        cur = null;
                    } else if (kind == 0x114e) {
                        _ = sites.pop() orelse break :finish error.bad_pdb;
                        cur = null;
                    } else if (kind == 0x1103) { // S_BLOCK32
                        if (d.len < 18) break :finish error.bad_pdb;
                        depth += 1;
                        cur = null;
                        const start = u32_at(d, 12) catch |err| break :finish err;
                        const len_code = u32_at(d, 8) catch |err| break :finish err;
                        const seg = u16_at(d, 16) catch |err| break :finish err;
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
                        const flags = u32_at(d, 22) catch |err| break :finish err;
                        local_base = #trunc(u8, (flags >> 14) & 3);
                        param_base = #trunc(u8, (flags >> 16) & 3);
                    } else if (kind == 0x113e and d.len >= 7 and (if (sites.items.len == 0) 0 else sites.items[^1]) == site) { // S_LOCAL：类型号、标志（低位 1 是形参）、名字
                        if (cstr_at(d, 6).starts_with(frame.coro_marker)) {
                            cur = null;
                            at += 2 + len;
                            continue;
                        }
                        const flags = u16_at(d, 4) catch |err| break :finish err;
                        items.push(out, .{ .name = mem.dupe(out, u8, cstr_at(d, 6)) catch break :finish error.out_of_memory, .type_index = u32_at(d, 0) catch |err| break :finish err, .is_param = (flags & 1) != 0, .offset = 0, .lo = 0, .hi = 0 }) catch break :finish error.out_of_memory;
                        cur = items.items.len - 1;
                        cur_ok = false;
                    } else if ((kind == 0x1142 or kind == 0x1141 or kind == 0x1145 or kind == 0x1177) and cur != null and !cur_ok) {
                        // S_DEFRANGE_REGISTER_REL 和带间接寻址的 INDIR 多出偏移字段。
                        // 仅接受完整变量，保留所有位置记录共用的有效区间与空洞检查。
                        const relative = kind == 0x1145 or kind == 0x1177;
                        const header: usize = if (kind == 0x1177) 12 else if (relative) 8 else 4;
                        if (d.len < header + 8) break :finish error.bad_pdb;
                        const lo = u32_at(d, header) catch |err| break :finish err;
                        const rseg = u16_at(d, header + 4) catch |err| break :finish err;
                        const rlen = (u16_at(d, header + 6) catch |err| break :finish err) as u32;
                        var valid = rseg == isect and off >= lo and off - lo < rlen;
                        if (relative and ((u16_at(d, 2) catch |err| break :finish err) & 1) != 0) valid = false;
                        var gap = header + 8;
                        while (valid and gap + 4 <= d.len) : (gap += 4) {
                            const start = (u16_at(d, gap) catch |err| break :finish err) as u32;
                            const size = (u16_at(d, gap + 2) catch |err| break :finish err) as u32;
                            if (off - lo >= start and off - lo < start + size) valid = false;
                        }
                        if (valid) {
                            const l = &items.items[cur.?];
                            if (relative) {
                                l.base_reg = u16_at(d, 0) catch |err| break :finish err;
                                l.offset = #bit_cast(i32, u32_at(d, 4) catch |err| break :finish err);
                                if (kind == 0x1177) l.indirect = #bit_cast(i32, u32_at(d, 8) catch |err| break :finish err) as i64;
                            } else if (kind == 0x1141) l.reg = (u16_at(d, 0) catch |err| break :finish err) else l.offset = #bit_cast(i32, u32_at(d, 0) catch |err| break :finish err);
                            l.lo = lo;
                            l.hi = lo +% rlen;
                            cur_ok = true;
                        }
                    }
                }
                at += 2 + len;
            }
            if (!in_proc) break :finish null;
            // 只留有有效范围的（不支持的位置或这个地址上已经死了的变量不显示）
            var keep: List(Local) = .{};
            for (items.items) |l| {
                if (l.hi != 0) keep.push(out, l) catch break :finish error.out_of_memory;
            }
            break :finish .{ .items = keep.to_owned_slice(out) catch break :finish error.out_of_memory, .local_base, .param_base };
        };
        sites.deinit(out);
        items.deinit(out);
        return outcome;
    }

    // ---- 类型流（TPI）：类型的名字和大小
    pub const TypeInfo = frame.TypeInfo;
    pub const TypeKind = frame.TypeKind;

    fn aggregate_name(s: []const u8, at: usize, forward: bool) Error!?TypeName {
        const kind = u16_at(s, at + 2) catch |err| return err;
        if (kind != 0x1504 and kind != 0x1505 and kind != 0x1506) return null;
        const size = (u16_at(s, at) catch |err| return err) as usize;
        const data = s[at + 4 .. at + 2 + size];
        const flags = u16_at(data, 2) catch |err| return err;
        if (((flags & 0x80) != 0) != forward) return null;
        const start: usize = if (kind == 0x1506) 8 else 16;
        const n = numeric(data, start) catch |err| return err;
        const offset = start + n[1] as usize;
        const plain = cstr_at(data, offset);
        const unique = (flags & 0x200) != 0;
        const name = if (unique) cstr_at(data, offset + plain.len + 1) else plain;
        if (name.len == 0) return null;
        return .{ .kind, .unique, .name };
    }

    // TPI 和 IPI 共用记录头。索引只保存记录起点，内容留在缓存的流中。
    fn record_index(a: mem.Allocator, s: []const u8) Error![]u32 {
        if (s.len < 56) return error.bad_pdb;
        const header = (u32_at(s, 4) catch |err| return err) as usize;
        const begin = u32_at(s, 8) catch |err| return err;
        const end = u32_at(s, 12) catch |err| return err;
        const bytes = (u32_at(s, 16) catch |err| return err) as usize;
        if (end < begin or header < 56 or header > s.len or bytes > s.len - header or end - begin > bytes / 4) return error.bad_pdb;
        const idx = mem.alloc(a, u32, (end - begin) as usize) catch return error.out_of_memory;
        const outcome: Error![]u32 = finish: {
            var at = header;
            for (idx) |*slot| {
                if (at + 4 > header + bytes) break :finish error.bad_pdb;
                const len = (u16_at(s, at) catch |err| break :finish err) as usize;
                if (len < 2 or len + 2 > header + bytes - at) break :finish error.bad_pdb;
                slot.* = at as u32;
                at += len + 2;
            }
            break :finish idx;
        };
        if (outcome) |_| {} else |_| { mem.free(a, idx); }
        return outcome;
    }

    fn inline_name(self: *Pdb, id: u32) Error![]const u8 {
        const s = self.cached_stream(4) catch |err| return err;
        if (self.ipi_index == null) self.ipi_index = record_index(self.a, s) catch |err| return err;
        const begin = u32_at(s, 8) catch |err| return err;
        const idx = self.ipi_index.?;
        if (id < begin or id - begin >= idx.len) return "";
        const at = idx[id - begin] as usize;
        const kind = u16_at(s, at + 2) catch |err| return err;
        if (kind != 0x1601 and kind != 0x1602) return ""; // LF_FUNC_ID / LF_MFUNC_ID
        const end = at + 2 + ((u16_at(s, at) catch |err| return err) as usize);
        return cstr_at(s[0..end], at + 12);
    }

    fn load_tpi(self: *Pdb) Error!void {
        if (self.tpi != null) return;
        const s = self.msf.stream(self.a, 2) catch |err| return err;
        const begin = u32_at(s, 8) catch |err| { mem.free(self.a, s); return err; };
        const idx = record_index(self.a, s) catch |err| { mem.free(self.a, s); return err; };
        var definitions: HashMap(TypeName, u32) = .{};
        for (idx) |offset| {
            const at = offset as usize;
            if (aggregate_name(s, at, false) catch |err| { definitions.deinit(self.a); mem.free(self.a, idx); mem.free(self.a, s); return err; }) |key| {
                if (definitions.get_ptr(key)) |value| {
                    value.* = 0; // 多个完整定义同名时不猜选哪一份
                } else {
                    definitions.put(self.a, key, at as u32) catch { definitions.deinit(self.a); mem.free(self.a, idx); mem.free(self.a, s); return error.out_of_memory; };
                }
            }
        }
        // LLVM 的 LF_MEMBER 可指向零大小的前向记录。只重定向本地偏移索引，
        // 保留原类型号，读取大小和枚举字段就会落到同一个完整定义。
        for (idx) |*slot| {
            const key = (aggregate_name(s, slot.*, true) catch |err| { definitions.deinit(self.a); mem.free(self.a, idx); mem.free(self.a, s); return err; }) orelse continue;
            const full = definitions.get(key) orelse continue;
            if (full != 0) slot.* = full;
        }
        self.tpi = s;
        self.tpi_index = idx;
        self.tpi_begin = begin;
        definitions.deinit(self.a);
    }

    // 数值叶子（LF_NUMERIC）：小于 0x8000 的就是值本身，否则是 0x8000+ 的类型码后跟值；返回（值，占的字节）
    fn numeric(b: []const u8, at: usize) Error![2]u64 {
        const v = u16_at(b, at) catch |err| return err;
        if (v < 0x8000) return .{ v as u64, 2 };
        if ((v == 0x8000 and b.len - at < 3) or ((v == 0x8009 or v == 0x800a) and b.len - at < 10)) return error.bad_pdb;
        return switch (v) {
            0x8000 => .{ b[at + 2] as u64, 3 },
            0x8001 => .{ (u16_at(b, at + 2) catch |err| return err) as u64, 4 },
            0x8002 => .{ (u16_at(b, at + 2) catch |err| return err) as u64, 4 },
            0x8003 => .{ (u32_at(b, at + 2) catch |err| return err) as u64, 6 },
            0x8004 => .{ (u32_at(b, at + 2) catch |err| return err) as u64, 6 },
            0x8009 => .{ mem.read(u64, b[at + 2 ..].ptr, .little), 10 },
            0x800a => .{ mem.read(u64, b[at + 2 ..].ptr, .little), 10 },
            else => .{ 0, 2 },
        };
    }

    // 类型号 → 名字、大小、种类（简单类型 < 0x1000 按编码算；记录从 TPI 读）。名字拷进 out
    pub fn type_info(self: *Pdb, out: mem.Allocator, ti: u32) Error!TypeInfo {
        if (ti < 0x1000) return simple_type(ti);
        self.load_tpi() catch |err| return err;
        const s = self.tpi.?;
        const idx = self.tpi_index.?;
        if (ti < self.tpi_begin or ti - self.tpi_begin >= idx.len) return .{ .name = "?", .size = 0, .kind = .other };
        const at = idx[(ti - self.tpi_begin) as usize] as usize;
        const len = (u16_at(s, at) catch |err| return err) as usize;
        const kind = u16_at(s, at + 2) catch |err| return err;
        const d = s[at + 4 .. at + 2 + len];
        switch (kind) {
            0x1001 => { // LF_MODIFIER：const / volatile 包着的类型
                return self.type_info(out, u32_at(d, 0) catch |err| return err);
            },
            0x1002 => { // LF_POINTER：目标类型、属性（大小在 13～18 位）
                const attrs = u32_at(d, 4) catch |err| return err;
                const sz = (attrs >> 13) & 0x3f;
                // CodeView 的 PointerMode 占 5～7 位。只折叠左值和右值引用，保留普通指针和成员指针。
                const mode = (attrs >> 5) & 7;
                const is_reference = mode == 1 or mode == 4;
                const index = u32_at(d, 0) catch |err| return err;
                const target = self.type_info(out, index) catch |err| return err;
                const nm = std_concat(out, if (is_reference) "&" else "*", target.name) orelse return error.out_of_memory;
                return .{ .name = nm, .size = if (sz == 0) 8 else sz, .kind = .pointer, .target = index, .is_reference };
            },
            0x1504, 0x1505, 0x1506 => { // LF_CLASS / LF_STRUCTURE / LF_UNION
                const start: usize = if (kind == 0x1506) 8 else 16; // 联合没有派生类和虚表
                const nv = numeric(d, start) catch |err| return err;
                return .{ .name = mem.dupe(out, u8, cstr_at(d, start + nv[1] as usize)) catch return error.out_of_memory, .size = #trunc(u32, nv[0]), .kind = .aggregate };
            },
            0x1503 => { // LF_ARRAY：元素类型、下标类型、总字节数、名字
                const nv = numeric(d, 8) catch |err| return err;
                return .{ .name = mem.dupe(out, u8, cstr_at(d, 8 + nv[1] as usize)) catch return error.out_of_memory, .size = #trunc(u32, nv[0]), .kind = .array, .target = u32_at(d, 0) catch |err| return err };
            },
            0x1507 => { // LF_ENUM：个数、属性、底层类型、字段表、名字
                const under = self.type_info(out, u32_at(d, 4) catch |err| return err) catch |err| return err;
                return .{ .name = mem.dupe(out, u8, cstr_at(d, 12)) catch return error.out_of_memory, .size = under.size, .kind = .enumeration, .target = u32_at(d, 4) catch |err| return err };
            },
            else => return .{ .name = "?", .size = 0, .kind = .other },
        }
    }

    pub const Field = frame.Field;

    // 结构体和联合的字段：LF_FIELDLIST 里的 LF_MEMBER（属性、类型、偏移、名字），LF_INDEX 接着读后续的字段表。名字拷进 out
    pub fn fields(self: *Pdb, out: mem.Allocator, ti: u32) Error![]Field {
        self.load_tpi() catch |err| return err;
        const s = self.tpi.?;
        const idx = self.tpi_index.?;
        var list: List(Field) = .{};
        const outcome: Error![]Field = finish: {
            if (ti < self.tpi_begin or ti - self.tpi_begin >= idx.len) break :finish mem.alloc(out, Field, 0) catch break :finish error.out_of_memory;
            var at = idx[(ti - self.tpi_begin) as usize] as usize;
            const kind = u16_at(s, at + 2) catch |err| break :finish err;
            if (kind != 0x1504 and kind != 0x1505 and kind != 0x1506) break :finish mem.alloc(out, Field, 0) catch break :finish error.out_of_memory;
            var fl = u32_at(s, at + 4 + 4) catch |err| break :finish err; // 字段表的类型号
            var rounds: u32 = 0;
            while (fl >= self.tpi_begin and fl - self.tpi_begin < idx.len and rounds < 16) : (rounds += 1) {
                at = idx[(fl - self.tpi_begin) as usize] as usize;
                const len = (u16_at(s, at) catch |err| break :finish err) as usize;
                if ((u16_at(s, at + 2) catch |err| break :finish err) != 0x1203) break;
                const end = at + 2 + len;
                var p = at + 4;
                var next: u32 = 0;
                while (p + 2 <= end) {
                    const lk = u16_at(s, p) catch |err| break :finish err;
                    if (lk == 0x150d) { // LF_MEMBER：属性 u16、类型 u32、偏移（数值）、名字
                        const typ = u32_at(s, p + 4) catch |err| break :finish err;
                        const nv = numeric(s, p + 8) catch |err| break :finish err;
                        const nm = cstr_at(s[0..end], p + 8 + nv[1] as usize);
                        list.push(out, .{ .name = mem.dupe(out, u8, nm) catch break :finish error.out_of_memory, .type_index = typ, .offset = #trunc(u32, nv[0]) }) catch break :finish error.out_of_memory;
                        p += 8 + nv[1] as usize + nm.len + 1;
                    } else if (lk == 0x1404) { // LF_INDEX：字段表接在另一条记录里
                        next = u32_at(s, p + 4) catch |err| break :finish err;
                        p += 8;
                    } else {
                        break; // 别的成员（静态、方法、嵌套类型）：这一版只要数据成员
                    }
                    while (p < end and s[p] >= 0xf0) {
                        const padding = (s[p] & 0xf) as usize;
                        if (padding == 0 or padding > end - p) break :finish error.bad_pdb;
                        p += padding;
                    } // 填充字节（LF_PAD0..15）
                }
                if (next == 0) break;
                fl = next;
            }
            break :finish list.to_owned_slice(out) catch break :finish error.out_of_memory;
        };
        list.deinit(out);
        return outcome;
    }

    // 反向：函数名 → 地址（调试器下断点用）。name 要么和符号名一样，要么是符号名最后一段（"main" 对 "app.main"）；找不到是 null
    pub fn find_function(self: *const Pdb, name: []const u8) Error!?Spot {
        var best: ?Spot = null;
        var exact = false;
        for (self.modules) |m| {
            if (m.stream == 0xffff) continue;
            const ms = self.cached_stream(m.stream) catch |err| return err;
            if (m.sym_bytes < 4 or m.sym_bytes as usize > ms.len) continue;
            var at: usize = 4;
            const sym_end = m.sym_bytes as usize;
            while (at + 4 <= sym_end) {
                const len = (u16_at(ms, at) catch |err| return err) as usize;
                const kind = u16_at(ms, at + 2) catch |err| return err;
                if (len < 2 or at + 2 + len > sym_end) break;
                if (kind == 0x1110 or kind == 0x110f or kind == 0x1147 or kind == 0x1146) {
                    const nm = cstr_at(ms[0 .. at + 2 + len], at + 4 + 35);
                    const is_exact = nm == name;
                    if (is_exact or (!exact and nm.ends_with(name) and nm.len > name.len and nm[nm.len - name.len - 1] == '.')) {
                        const spot = Spot{ .isect = u16_at(ms, at + 4 + 32) catch |err| return err, .off = u32_at(ms, at + 4 + 28) catch |err| return err };
                        if (is_exact) return spot;
                        if (best == null) best = spot;
                    }
                }
                at += 2 + len;
            }
        }
        return best;
    }

    // 反向：源文件（路径结尾对得上 file_suffix）的第 line 行 → 地址。没有恰好这一行时取后面最近的有代码的行；同一行取最低地址
    const LineMatch = struct {
        line: u32 = 0xffffffff,
        spot: ?Spot = null,
        a: mem.Allocator,
        all: ?*List(Spot),

        fn offer(self: *LineMatch, isect: u16, off: u32, line: u32) Error!void {
            if (self.all) |items| {
                if (line < self.line) items.clear();
                if (line <= self.line) items.push(self.a, .{ .isect, .off }) catch return error.out_of_memory;
            }
            if (line < self.line or (line == self.line and self.spot != null and isect == self.spot.?.isect and off < self.spot.?.off)) {
                self.line = line;
                self.spot = .{ .isect, .off };
            }
        }
    };

    fn find_inline(self: *const Pdb, syms: []const u8, tables: Tables, suffix: []const u8, line: u32, best: *LineMatch) Error!void {
        if (tables.inlinees.len == 0) return;
        // 先按模块排除没有目标源文件的情形，避免遍历无关模块的符号。
        var file: usize = 0;
        while (file + 6 <= tables.sums.len) {
            if (self.file_matches(tables.sums, file as u32, suffix)) break;
            file = (file + 6 + tables.sums[file + 4] + 3) & ~(3 as usize);
        }
        if (file + 6 > tables.sums.len) return;
        var at: usize = 4;
        var proc_end: usize = 0;
        var code: u32 = 0;
        var size: u32 = 0;
        var seg: u16 = 0;
        while (at + 4 <= syms.len) {
            const len = (u16_at(syms, at) catch |err| return err) as usize;
            const kind = u16_at(syms, at + 2) catch |err| return err;
            if (len < 2 or len + 2 > syms.len - at) break;
            const d = syms[at + 4 .. at + 2 + len];
            at += 2 + len;
            if (kind == 0x1110 or kind == 0x110f or kind == 0x1147 or kind == 0x1146) {
                if (d.len < 35) return error.bad_pdb;
                proc_end = (u32_at(d, 4) catch |err| return err) as usize;
                code = u32_at(d, 28) catch |err| return err;
                size = u32_at(d, 12) catch |err| return err;
                seg = u16_at(d, 32) catch |err| return err;
            } else if ((kind == 0x114d or kind == 0x115d) and at <= proc_end) {
                const header: usize = if (kind == 0x114d) 12 else 16;
                if (d.len < header) continue;
                const initial = (tables.initial(u32_at(d, 8) catch |err| return err) catch |err| return err) orelse continue;
                var ranges = codeview.Ranges.init(d[header..], initial);
                var site_line: u32 = 0xffffffff;
                while (ranges.next()) |row| {
                    if (row.low >= size or row.pos.line < line or row.pos.line > best.line or row.pos.line >= site_line) continue;
                    if (!self.file_matches(tables.sums, row.pos.file, suffix)) continue;
                    best.offer(seg, #checked_add(code, row.low) orelse continue, row.pos.line) catch |err| return err;
                    site_line = row.pos.line;
                }
            }
        }
    }

    pub fn find_line(self: *const Pdb, file_suffix: []const u8, line: u32) Error!?Spot {
        return self.line_spots(file_suffix, line, self.a, null);
    }

    // 一个源码行可被内联进多个不同位置，保留最接近的可执行行的全部起点。
    pub fn line_spots(self: *const Pdb, file_suffix: []const u8, line: u32, a: mem.Allocator, all: ?*List(Spot)) Error!?Spot {
        var best = LineMatch{ .a, .all };
        if (all) |items| items.clear();
        for (self.modules) |m| {
            if (m.stream == 0xffff or m.c13_bytes == 0) continue;
            const ms = self.cached_stream(m.stream) catch |err| return err;
            const base = m.sym_bytes as usize + m.c11_bytes as usize;
            const end = #min(base + m.c13_bytes as usize, ms.len);
            if (base >= end) continue;
            const tables = Tables.read(ms, m) catch |err| return err;
            const sums = tables.sums;
            if (m.sym_bytes <= ms.len) (self.find_inline(ms[0..m.sym_bytes], tables, file_suffix, line, &best) catch |err| return err);
            var at = base;
            while (at + 8 <= end) {
                const kind = u32_at(ms, at) catch |err| return err;
                const len = (u32_at(ms, at + 4) catch |err| return err) as usize;
                if (at + 8 + len > end) break;
                if (kind == 0xf2 and len >= 12) {
                    const d = ms[at + 8 .. at + 8 + len];
                    const reloc_off = u32_at(d, 0) catch |err| return err;
                    const reloc_seg = u16_at(d, 4) catch |err| return err;
                    var p: usize = 12;
                    while (p + 12 <= d.len) {
                        const file_id = u32_at(d, p) catch |err| return err;
                        const n = (u32_at(d, p + 4) catch |err| return err) as usize;
                        const bsz = (u32_at(d, p + 8) catch |err| return err) as usize;
                        if (bsz < 12 or p + bsz > d.len) break;
                        if (self.file_matches(sums, file_id, file_suffix)) {
                            var q = p + 12;
                            // 每个函数的行表只保留目标源码行的第一段，内联点由 find_inline 独立收集。
                            var first_line: u32 = 0xffffffff;
                            for (0..n) |_| {
                                if (q + 8 > p + bsz) break;
                                const lo = reloc_off + (u32_at(d, q) catch |err| return err);
                                const ln = (u32_at(d, q + 4) catch |err| return err) & 0xffffff;
                                if (ln >= line and ln < first_line) {
                                    best.offer(reloc_seg, lo, ln) catch |err| return err;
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

    // 函数 / 行表里，比（段号:偏移）靠后的最近一条行记录的偏移（跳过函数的序言：第二条行记录就是函数体的开头）；同一个模块的、同一个段内
    pub fn next_row_after(self: *const Pdb, isect: u16, off: u32) Error!?u32 {
        var imod: ?usize = null;
        for (self.contribs) |c| {
            if (c.isect == isect and off >= c.off and off - c.off < c.size) {
                imod = c.imod;
                break;
            }
        }
        const mi = imod orelse return null;
        if (mi >= self.modules.len or self.modules[mi].stream == 0xffff) return null;
        const m = self.modules[mi];
        const ms = self.cached_stream(m.stream) catch |err| return err;
        const base = m.sym_bytes as usize + m.c11_bytes as usize;
        const end = #min(base + m.c13_bytes as usize, ms.len);
        var best: ?u32 = null;
        var at = base;
        while (at + 8 <= end) {
            const kind = u32_at(ms, at) catch |err| return err;
            const len = (u32_at(ms, at + 4) catch |err| return err) as usize;
            if (at + 8 + len > end) break;
            if (kind == 0xf2 and len >= 12) {
                const d = ms[at + 8 .. at + 8 + len];
                const reloc_off = u32_at(d, 0) catch |err| return err;
                const reloc_seg = u16_at(d, 4) catch |err| return err;
                if (reloc_seg == isect) {
                    var p: usize = 12;
                    while (p + 12 <= d.len) {
                        const n = (u32_at(d, p + 4) catch |err| return err) as usize;
                        const bsz = (u32_at(d, p + 8) catch |err| return err) as usize;
                        if (bsz < 12 or p + bsz > d.len) break;
                        var q = p + 12;
                        for (0..n) |_| {
                            if (q + 8 > p + bsz) break;
                            const lo = reloc_off + (u32_at(d, q) catch |err| return err);
                            if (lo > off and (best == null or lo < best.?)) best = lo;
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
        const name_off = u32_at(sums, file_id as usize) catch return false;
        if (self.names.len < 12 or 12 + name_off as usize >= self.names.len) return false;
        const nm = cstr_at(self.names, 12 + name_off as usize);
        if (nm.len < suffix.len) return false;
        const tail = nm[nm.len - suffix.len ..];
        for (tail, 0..) |c, i| {
            const x = if (c == '\\') '/' else c;
            const y = if (suffix[i] == '\\') '/' else suffix[i];
            if (x == y) continue;
            // VS Code 的 file URI 会把盘符改为小写。目录和文件名仍按原字节比较，
            // 保留启用大小写区分的目录中两个同名文件的区别。
            if (i == 0 and suffix.len >= 2 and suffix[1] == ':' and (x | 32) >= 'a' and (x | 32) <= 'z' and (x | 32) == (y | 32)) continue;
            return false;
        }
        return true;
    }

    // C13 行号：文件校验和子节（文件名在 /names 里）+ 行号子节
    const Tables = struct {
        sums: []const u8 = "",
        inlinees: []const u8 = "",

        fn read(ms: []const u8, m: Module) Error!Tables {
            const base = m.sym_bytes as usize + m.c11_bytes as usize;
            const end = #min(base + m.c13_bytes as usize, ms.len);
            var tables = Tables{};
            var at = base;
            while (at + 8 <= end) {
                const kind = u32_at(ms, at) catch |err| return err;
                const len = (u32_at(ms, at + 4) catch |err| return err) as usize;
                if (len > end - at - 8) break;
                const data = ms[at + 8 .. at + 8 + len];
                if (kind == 0xf4) tables.sums = data;
                if (kind == 0xf6) tables.inlinees = data;
                at = (at + 8 + len + 3) & ~(3 as usize);
            }
            return tables;
        }

        fn initial(self: Tables, id: u32) Error!?codeview.Position {
            const data = self.inlinees;
            if (data.len < 4) return null;
            const format = u32_at(data, 0) catch |err| return err;
            if (format > 1) return null;
            var at: usize = 4;
            while (at + 12 <= data.len) {
                if ((u32_at(data, at) catch |err| return err) == id) return .{ .file = u32_at(data, at + 4) catch |err| return err, .line = u32_at(data, at + 8) catch |err| return err };
                at += 12;
                if (format == 1) {
                    const extra = (u32_at(data, at) catch |err| return err) as usize;
                    at += 4;
                    if (extra > (data.len - at) / 4) return null;
                    at += 4 * extra;
                }
            }
            return null;
        }
    };

    fn source_name(self: *const Pdb, out: mem.Allocator, sums: []const u8, id: u32) Error![]const u8 {
        if (sums.len < 4 or id > sums.len - 4) return "";
        const off = (u32_at(sums, id) catch |err| return err) as usize;
        if (self.names.len <= 12 or off >= self.names.len - 12) return "";
        return mem.dupe(out, u8, cstr_at(self.names, 12 + off)) catch return error.out_of_memory;
    }

    fn lines(self: *const Pdb, out: mem.Allocator, ms: []const u8, m: Module, isect: u16, off: u32, f: *Frame, sums: []const u8) Error!void {
        const base = m.sym_bytes as usize + m.c11_bytes as usize;
        const end = #min(base + m.c13_bytes as usize, ms.len);
        if (base >= end) return;
        var at = base;
        var best_line: u32 = 0;
        var best_off: u32 = 0;
        var best_file: u32 = 0;
        var found = false;
        while (at + 8 <= end) {
            const kind = u32_at(ms, at) catch |err| return err;
            const len = (u32_at(ms, at + 4) catch |err| return err) as usize;
            if (at + 8 + len > end) break;
            if (kind == 0xf2 and len >= 12) {
                const d = ms[at + 8 .. at + 8 + len];
                const reloc_off = u32_at(d, 0) catch |err| return err;
                const reloc_seg = u16_at(d, 4) catch |err| return err;
                const flags = u16_at(d, 6) catch |err| return err;
                const code_size = u32_at(d, 8) catch |err| return err;
                if (reloc_seg == isect and off >= reloc_off and off - reloc_off < code_size) {
                    var p: usize = 12;
                    while (p + 12 <= d.len) { // 块：文件号、行数、块字节数；行 8 字节（偏移、行号 24 位 + 末行差 7 位 + 语句标志 1 位）、有列时再跟每行 4 字节
                        const file_id = u32_at(d, p) catch |err| return err;
                        const n = (u32_at(d, p + 4) catch |err| return err) as usize;
                        const bsz = (u32_at(d, p + 8) catch |err| return err) as usize;
                        if (bsz < 12 or p + bsz > d.len) break;
                        var q = p + 12;
                        for (0..n) |_| {
                            if (q + 8 > p + bsz) break;
                            const lo = reloc_off + (u32_at(d, q) catch |err| return err);
                            const word = u32_at(d, q + 4) catch |err| return err;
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
        f.file = self.source_name(out, sums, best_file) catch |err| return err;
    }
};

fn std_concat(a: mem.Allocator, x: []const u8, y: []const u8) ?[]u8 {
    const r = mem.alloc(a, u8, x.len + y.len) catch return null;
    for (x, 0..) |c, i| r[i] = c;
    for (y, 0..) |c, i| r[x.len + i] = c;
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

// info 流（流 1）里的命名流表：名字 → 流号（"/names" 是文件名的字符串表）
fn named_stream(info: []const u8, name: []const u8) Error!?usize {
    var at: usize = 28;
    const buf_size = (u32_at(info, at) catch |err| return err) as usize;
    at += 4;
    if (at + buf_size > info.len) return error.bad_pdb;
    const strs = info[at .. at + buf_size];
    at += buf_size;
    const size = (u32_at(info, at) catch |err| return err) as usize;
    at += 8; // 个数、容量
    const present_words = (u32_at(info, at) catch |err| return err) as usize;
    at += 4;
    const present = at;
    at += present_words * 4;
    const deleted_words = (u32_at(info, at) catch |err| return err) as usize;
    at += 4 + deleted_words * 4;
    var left = size;
    for (0 .. present_words * 32) |bit| {
        if (left == 0) break;
        const w = u32_at(info, present + (bit / 32) * 4) catch |err| return err;
        if ((w >> ((bit % 32) as u5)) & 1 == 0) continue;
        const key = u32_at(info, at) catch |err| return err;
        const val = u32_at(info, at + 4) catch |err| return err;
        at += 8;
        left -= 1;
        if (cstr_at(strs, key as usize) == name) return val as usize;
    }
    return null;
}
