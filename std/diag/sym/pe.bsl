// PE 映像头（Windows 的 .exe / .dll）：节表、映像基址、调试目录里 CodeView 的 PDB 路径和签名。
// 读符号用（pdb.bsl 的 地址 → 段号:偏移 要节表，找 PDB 要 RSDS 记录）；只读文件里的头，不需要映像加载进内存。

import builtin;
import std.core.mem;
import std.core.testing;
import std.io;

pub const Error = error{ bad_pe, out_of_memory };

pub const Section = struct {
    name: [8]u8,
    rva: u32, // 加载后相对基址的开头
    vsize: u32,
    raw_ptr: u32, // 在文件里的开头
    raw_size: u32,
};

// 段号（从 1 数）:段内偏移
pub const Spot = struct { isect: u16, off: u32 };

pub const Pe = struct {
    machine: u16,
    image_base: u64,
    sections: []Section, // 按文件里的先后（段号从 1 数，pdb 的 isect 是它的下标 + 1）
    // 调试目录里的 CodeView（RSDS）：PDB 的路径、签名和 age；没有就是空的
    pdb_path: []const u8 = "",
    guid: [16]u8 = undefined,
    age: u32 = 0,
    has_pdb: bool = false,

    pub fn deinit(self: *Pe, a: mem.Allocator) void {
        mem.free(a, self.sections);
    }

    // rva → (段号从 1 数, 段内偏移)；不在任何节里的是 null
    pub fn locate(self: *const Pe, rva: u32) ?Spot {
        for (self.sections, 0..) |s, i| {
            if (rva >= s.rva and rva - s.rva < #max(s.vsize, s.raw_size)) return .{ .isect = (i + 1) as u16, .off = rva - s.rva };
        }
        return null;
    }

    // 段号:偏移 → rva
    pub fn rva_of(self: *const Pe, isect: u16, off: u32) ?u32 {
        if (isect == 0 or isect as usize > self.sections.len) return null;
        return self.sections[isect - 1].rva + off;
    }
};

fn u16_at(b: []const u8, off: usize) Error!u16 {
    if (off + 2 > b.len) return error.bad_pe;
    return mem.read(u16, b[off..].ptr, .little);
}

fn u32_at(b: []const u8, off: usize) Error!u32 {
    if (off + 4 > b.len) return error.bad_pe;
    return mem.read(u32, b[off..].ptr, .little);
}

fn u64_at(b: []const u8, off: usize) Error!u64 {
    if (off + 8 > b.len) return error.bad_pe;
    return mem.read(u64, b[off..].ptr, .little);
}

// 解析整个文件的字节（字符串指回 data：data 要活得比结果久）
pub fn parse(a: mem.Allocator, data: []const u8) Error!Pe {
    if (data.len < 64 or data[0] != 'M' or data[1] != 'Z') return error.bad_pe;
    const pe_at = try u32_at(data, 0x3c) as usize;
    if (pe_at + 24 > data.len or data[pe_at] != 'P' or data[pe_at + 1] != 'E' or data[pe_at + 2] != 0 or data[pe_at + 3] != 0) return error.bad_pe;
    const coff = pe_at + 4;
    const machine = try u16_at(data, coff);
    const nsec = try u16_at(data, coff + 2) as usize;
    const opt_size = try u16_at(data, coff + 16) as usize;
    const opt = coff + 20;
    const magic = try u16_at(data, opt);
    var base: u64 = 0;
    var dirs: usize = 0; // 数据目录的开头
    if (magic == 0x20b) {
        base = try u64_at(data, opt + 24);
        dirs = opt + 112;
    } else if (magic == 0x10b) {
        base = try u32_at(data, opt + 28) as u64;
        dirs = opt + 96;
    } else {
        return error.bad_pe;
    }
    const sec_at = opt + opt_size;
    if (sec_at + nsec * 40 > data.len) return error.bad_pe;
    const secs = mem.alloc(a, Section, nsec) catch return error.out_of_memory;
    errdefer mem.free(a, secs);
    for (secs, 0..) |*s, i| {
        const at = sec_at + i * 40;
        for (0..8) |k| s.name[k] = data[at + k];
        s.vsize = try u32_at(data, at + 8);
        s.rva = try u32_at(data, at + 12);
        s.raw_size = try u32_at(data, at + 16);
        s.raw_ptr = try u32_at(data, at + 20);
    }
    var out = Pe{ .machine, .image_base = base, .sections = secs };
    // 调试目录是第 7 项（下标 6）：8 字节一项（rva、大小）；目录项 28 字节，类型 2 是 CodeView
    const dd = dirs + 6 * 8;
    if (dd + 8 <= data.len) {
        const dir_rva = try u32_at(data, dd);
        const dir_size = try u32_at(data, dd + 4) as usize;
        if (dir_rva != 0) {
            var i: usize = 0;
            while (i + 28 <= dir_size) : (i += 28) {
                const fo = file_offset(secs, dir_rva) orelse break;
                const e = fo + i;
                if (e + 28 > data.len) break;
                if (try u32_at(data, e + 12) != 2) continue;
                const raw = try u32_at(data, e + 24) as usize;
                if (raw + 24 > data.len or data[raw] != 'R' or data[raw + 1] != 'S' or data[raw + 2] != 'D' or data[raw + 3] != 'S') continue;
                for (0..16) |k| out.guid[k] = data[raw + 4 + k];
                out.age = try u32_at(data, raw + 20);
                var end = raw + 24;
                while (end < data.len and data[end] != 0) end += 1;
                out.pdb_path = data[raw + 24 .. end];
                out.has_pdb = true;
                break;
            }
        }
    }
    return out;
}

fn file_offset(secs: []const Section, rva: u32) ?usize {
    for (secs) |s| {
        if (rva >= s.rva and rva - s.rva < s.raw_size) return s.raw_ptr as usize + (rva - s.rva) as usize;
    }
    return null;
}

test "PE：读自己这个测试程序的头（节表、基址、PDB 路径）" {
    // 内存里的映像头：Windows 的 .exe 开头就是 MZ；别的平台不是 PE，跳过
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    const path = (try io.process.exe_path(a)) orelse return;
    defer mem.free(a, path);
    const exe = try io.read_file(io.blocking(), a, path);
    defer mem.free(a, exe);
    var pe = try parse(a, exe);
    defer pe.deinit(a);
    try #expect(pe.sections.len >= 3);
    try #expect(pe.image_base != 0);
    try #expect(pe.has_pdb);
}
