// PE 映像头（Windows 的 .exe / .dll）：节表、映像基址、调试目录里 CodeView 的 PDB 路径和签名。
// 读符号用（pdb.bsl 的 地址 → 段号:偏移 要节表，找 PDB 要 RSDS 记录）；只读文件里的头，不需要映像加载进内存。

import std.core.mem;

pub const Section = struct {
    name: [8]u8,
    rva: u32, // 加载后相对基址的开头
    vsize: u32,
    raw_ptr: u32, // 在文件里的开头
    raw_size: u32,
    writable: bool = false,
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
            if (rva >= s.rva and rva - s.rva < #max(s.vsize, s.raw_size))
                return .{ .isect = (i + 1) as u16, .off = rva - s.rva };
        }
        return null;
    }

    // 段号:偏移 → rva
    pub fn rva_of(self: *const Pe, isect: u16, off: u32) ?u32 {
        if (isect == 0 or isect as usize > self.sections.len) return null;
        return self.sections[isect - 1].rva + off;
    }
};

// 小端的一个 T，越界是 error.bad_pe
fn read_int(T: type, b: []const u8, off: usize) !T {
    return mem.try_int_at(T, b, off, .little) ?? return error.bad_pe;
}

// 解析整个文件的字节（字符串指回 data：data 要活得比结果久）
pub fn parse(a: mem.Allocator, data: []const u8) !Pe {
    if (data.len < 64 or data[0] != 'M' or data[1] != 'Z') return error.bad_pe;
    const pe_at = (try read_int(u32, data, 0x3c)) as usize;
    if (pe_at + 24 > data.len
            or data[pe_at] != 'P'
            or data[pe_at + 1] != 'E'
            or data[pe_at + 2] != 0
            or data[pe_at + 3] != 0)
        return error.bad_pe;
    const coff = pe_at + 4;
    const machine = try read_int(u16, data, coff);
    const nsec = (try read_int(u16, data, coff + 2)) as usize;
    const opt_size = (try read_int(u16, data, coff + 16)) as usize;
    const opt = coff + 20;
    const magic = try read_int(u16, data, opt);
    var base: u64 = 0;
    var dirs: usize = 0; // 数据目录的开头
    if (magic == 0x20b) {
        base = try read_int(u64, data, opt + 24);
        dirs = opt + 112;
    } else if (magic == 0x10b) {
        base = (try read_int(u32, data, opt + 28)) as u64;
        dirs = opt + 96;
    } else {
        return error.bad_pe;
    }
    const sec_at = opt + opt_size;
    if (sec_at + nsec * 40 > data.len) return error.bad_pe;
    const secs = mem.alloc(a, Section, nsec);
    var out = Pe{ .machine, .image_base = base, .sections = secs };
    errdefer out.deinit(a);
    try read_sections(data, sec_at, secs);
    try read_codeview(data, dirs, &out);
    return out;
}

fn read_sections(data: []const u8, sec_at: usize, secs: []Section) !void {
    for *s, i in secs, [0..) {
        const at = sec_at + i * 40;
        for k in [0..8) { s.name[k] = data[at + k]; }
        s.vsize = try read_int(u32, data, at + 8);
        s.rva = try read_int(u32, data, at + 12);
        s.raw_size = try read_int(u32, data, at + 16);
        s.raw_ptr = try read_int(u32, data, at + 20);
        s.writable = (try read_int(u32, data, at + 36)) >> 31 != 0; // IMAGE_SCN_MEM_WRITE
    }
}

fn read_codeview(data: []const u8, dirs: usize, out: *Pe) !void {
    // 调试目录是第 7 项（下标 6）：8 字节一项（rva、大小）；目录项 28 字节，类型 2 是 CodeView
    const dd = dirs + 6 * 8;
    if (dd + 8 <= data.len) {
        const dir_rva = try read_int(u32, data, dd);
        const dir_size = (try read_int(u32, data, dd + 4)) as usize;
        if (dir_rva != 0) {
            var i: usize = 0;
            while (i + 28 <= dir_size) : (i += 28) {
                const fo = file_offset(out.sections, dir_rva) ?? break;
                const e = fo + i;
                if (e + 28 > data.len) break;
                if ((try read_int(u32, data, e + 12)) != 2) continue;
                const raw = (try read_int(u32, data, e + 24)) as usize;
                if (raw + 24 > data.len
                        or data[raw] != 'R'
                        or data[raw + 1] != 'S'
                        or data[raw + 2] != 'D'
                        or data[raw + 3] != 'S')
                    continue;
                for k in [0..16) { out.guid[k] = data[raw + 4 + k]; }
                out.age = try read_int(u32, data, raw + 20);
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
