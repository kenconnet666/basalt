// PE 映像头（Windows 的 .exe / .dll）：节表、映像基址、调试目录里 CodeView 的 PDB 路径和签名。
// 读符号用（pdb.bsl 的 地址 → 段号:偏移 要节表，找 PDB 要 RSDS 记录）；只读文件里的头，不需要映像加载进内存。

import std.core.mem;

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
        for s, i in self.sections, [0..) {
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
    const pe_at = (u32_at(data, 0x3c) catch |err| return err) as usize;
    if (pe_at + 24 > data.len or data[pe_at] != 'P' or data[pe_at + 1] != 'E' or data[pe_at + 2] != 0 or data[pe_at + 3] != 0) return error.bad_pe;
    const coff = pe_at + 4;
    const machine = u16_at(data, coff) catch |err| return err;
    const nsec = (u16_at(data, coff + 2) catch |err| return err) as usize;
    const opt_size = (u16_at(data, coff + 16) catch |err| return err) as usize;
    const opt = coff + 20;
    const magic = u16_at(data, opt) catch |err| return err;
    var base: u64 = 0;
    var dirs: usize = 0; // 数据目录的开头
    if (magic == 0x20b) {
        base = u64_at(data, opt + 24) catch |err| return err;
        dirs = opt + 112;
    } else if (magic == 0x10b) {
        base = (u32_at(data, opt + 28) catch |err| return err) as u64;
        dirs = opt + 96;
    } else {
        return error.bad_pe;
    }
    const sec_at = opt + opt_size;
    if (sec_at + nsec * 40 > data.len) return error.bad_pe;
    const secs = mem.alloc(a, Section, nsec) catch return error.out_of_memory;
    var out = Pe{ .machine, .image_base = base, .sections = secs };
    read_sections(data, sec_at, secs) catch |err| { out.deinit(a); return err; };
    read_codeview(data, dirs, &out) catch |err| { out.deinit(a); return err; };
    return out;
}

fn read_sections(data: []const u8, sec_at: usize, secs: []Section) Error!void {
    for *s, i in secs, [0..) {
        const at = sec_at + i * 40;
        for k in [0..8) { s.name[k] = data[at + k]; }
        s.vsize = u32_at(data, at + 8) catch |err| return err;
        s.rva = u32_at(data, at + 12) catch |err| return err;
        s.raw_size = u32_at(data, at + 16) catch |err| return err;
        s.raw_ptr = u32_at(data, at + 20) catch |err| return err;
    }
}

fn read_codeview(data: []const u8, dirs: usize, out: *Pe) Error!void {
    // 调试目录是第 7 项（下标 6）：8 字节一项（rva、大小）；目录项 28 字节，类型 2 是 CodeView
    const dd = dirs + 6 * 8;
    if (dd + 8 <= data.len) {
        const dir_rva = u32_at(data, dd) catch |err| return err;
        const dir_size = (u32_at(data, dd + 4) catch |err| return err) as usize;
        if (dir_rva != 0) {
            var i: usize = 0;
            while (i + 28 <= dir_size) : (i += 28) {
                const fo = file_offset(out.sections, dir_rva) orelse break;
                const e = fo + i;
                if (e + 28 > data.len) break;
                if ((u32_at(data, e + 12) catch |err| return err) != 2) continue;
                const raw = (u32_at(data, e + 24) catch |err| return err) as usize;
                if (raw + 24 > data.len or data[raw] != 'R' or data[raw + 1] != 'S' or data[raw + 2] != 'D' or data[raw + 3] != 'S') continue;
                for k in [0..16) { out.guid[k] = data[raw + 4 + k]; }
                out.age = u32_at(data, raw + 20) catch |err| return err;
                var end = raw + 24;
                while (end < data.len and data[end] != 0) end += 1;
                out.pdb_path = data[raw + 24 .. end];
                out.has_pdb = true;
                break;
            }
        }
    }
}

fn file_offset(secs: []const Section, rva: u32) ?usize {
    for s in secs {
        if (rva >= s.rva and rva - s.rva < s.raw_size) return s.raw_ptr as usize + (rva - s.rva) as usize;
    }
    return null;
}
