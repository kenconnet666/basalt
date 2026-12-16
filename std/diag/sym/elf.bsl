// ELF 映像（Linux、Android 等的可执行文件和 .so）：节表按名字取出 DWARF 的几个段，程序头给出加载偏移。
// 32 位和 64 位 ELF，字节序取自文件头；压缩的调试段（SHF_COMPRESSED）暂不认。

import std.core.mem;
import .dwarf;

pub const Error = error{ bad_elf, unsupported, out_of_memory };

pub const Elf = struct {
    data: []const u8,
    is64: bool,
    order: mem.Endian,
    machine: u16,
    shoff: usize,
    shnum: usize,
    shentsize: usize,
    shstr: usize = 0, // 节名表在文件里的开头
    names: []const u8 = "", // 节名的偏移相对这个切片
    phoff: usize,
    phnum: usize,
    phentsize: usize,
    is_pie: bool, // ET_DYN：地址要加加载基址

    // 名字叫 name 的节的内容（没有是空的）
    pub fn section(self: *const Elf, name: []const u8) Error![]const u8 {
        for i in [0..self.shnum) {
            const at = self.shoff + i * self.shentsize;
            const name_off = self.u32_at(at) catch |err| return err;
            if (cstr(self.names, name_off) != name) continue;
            const sh = self.header_fields(at) catch |err| return err;
            if (sh.flags & 0x800 != 0) return error.unsupported; // SHF_COMPRESSED
            if (sh.kind == 8) return ""; // SHT_NOBITS
            if (sh.offset > self.data.len or sh.size > self.data.len - sh.offset) return error.bad_elf;
            return self.data[sh.offset .. sh.offset + sh.size];
        }
        return "";
    }

    // 节在运行时的地址（sh_addr，没加载偏移）；没有这个节是 null
    pub fn section_addr(self: *const Elf, name: []const u8) Error!?u64 {
        for i in [0..self.shnum) {
            const at = self.shoff + i * self.shentsize;
            const name_off = self.u32_at(at) catch |err| return err;
            if (cstr(self.names, name_off) != name) continue;
            return if (self.is64) (self.u64_at(at + 16) catch |err| return err) else (self.u32_at(at + 12) catch |err| return err) as u64;
        }
        return null;
    }

    pub fn dwarf_sections(self: *const Elf) Error!dwarf.Sections {
        return .{
            .order = self.order,
            .info = self.section(".debug_info") catch |err| return err,
            .abbrev = self.section(".debug_abbrev") catch |err| return err,
            .str = self.section(".debug_str") catch |err| return err,
            .line = self.section(".debug_line") catch |err| return err,
            .line_str = self.section(".debug_line_str") catch |err| return err,
            .loc = self.section(".debug_loc") catch |err| return err,
            .loclists = self.section(".debug_loclists") catch |err| return err,
            .ranges = self.section(".debug_ranges") catch |err| return err,
            .rnglists = self.section(".debug_rnglists") catch |err| return err,
            .addr = self.section(".debug_addr") catch |err| return err,
            .str_offsets = self.section(".debug_str_offsets") catch |err| return err,
        };
    }

    // 加载偏移：文件头在内存里的地址（ehdr）减去它所在的 PT_LOAD 段的 p_vaddr；用这个偏移把运行时地址换回文件里的地址
    pub fn load_bias(self: *const Elf, ehdr_addr: u64) Error!u64 {
        for i in [0..self.phnum) {
            const at = self.phoff + i * self.phentsize;
            if ((self.u32_at(at) catch |err| return err) != 1) continue; // PT_LOAD
            const vaddr = if (self.is64) (self.u64_at(at + 16) catch |err| return err) else (self.u32_at(at + 8) catch |err| return err) as u64;
            const offset = if (self.is64) (self.u64_at(at + 8) catch |err| return err) else (self.u32_at(at + 4) catch |err| return err) as u64;
            if (offset == 0) return ehdr_addr -% vaddr;
        }
        return error.bad_elf;
    }

    fn u16_at(self: *const Elf, off: usize) Error!u16 {
        if (off + 2 > self.data.len) return error.bad_elf;
        return mem.read_ordered(u16, self.data[off..].ptr, self.order);
    }

    fn u32_at(self: *const Elf, off: usize) Error!u32 {
        if (off + 4 > self.data.len) return error.bad_elf;
        return mem.read_ordered(u32, self.data[off..].ptr, self.order);
    }

    fn u64_at(self: *const Elf, off: usize) Error!u64 {
        if (off + 8 > self.data.len) return error.bad_elf;
        return mem.read_ordered(u64, self.data[off..].ptr, self.order);
    }

    fn header_fields(self: *const Elf, at: usize) Error!Sh {
        if (self.is64) return .{ .kind = self.u32_at(at + 4) catch |err| return err, .flags = self.u64_at(at + 8) catch |err| return err, .offset = (self.u64_at(at + 24) catch |err| return err) as usize, .size = (self.u64_at(at + 32) catch |err| return err) as usize };
        return .{ .kind = self.u32_at(at + 4) catch |err| return err, .flags = (self.u32_at(at + 8) catch |err| return err) as u64, .offset = (self.u32_at(at + 16) catch |err| return err) as usize, .size = (self.u32_at(at + 20) catch |err| return err) as usize };
    }
};

const Sh = struct { kind: u32, flags: u64, offset: usize, size: usize };

fn cstr(b: []const u8, off: usize) []const u8 {
    if (off >= b.len) return "";
    var e = off;
    while (e < b.len and b[e] != 0) e += 1;
    return b[off..e];
}

pub fn parse(data: []const u8) Error!Elf {
    if (data.len < 64 or data[0] != 0x7f or data[1] != 'E' or data[2] != 'L' or data[3] != 'F') return error.bad_elf;
    const order: mem.Endian = switch (data[5]) { 1 => .little, 2 => .big, else => return error.bad_elf };
    const is64 = data[4] == 2;
    if (!is64 and data[4] != 1) return error.bad_elf;
    var e = Elf{ .data, .is64, .order, .machine = 0, .shoff = 0, .shnum = 0, .shentsize = 0, .phoff = 0, .phnum = 0, .phentsize = 0, .is_pie = false };
    e.machine = e.u16_at(18) catch |err| return err;
    e.is_pie = (e.u16_at(16) catch |err| return err) == 3;
    var shstrndx: usize = 0;
    if (is64) {
        e.phoff = (e.u64_at(0x20) catch |err| return err) as usize;
        e.shoff = (e.u64_at(0x28) catch |err| return err) as usize;
        e.phentsize = (e.u16_at(0x36) catch |err| return err) as usize;
        e.phnum = (e.u16_at(0x38) catch |err| return err) as usize;
        e.shentsize = (e.u16_at(0x3a) catch |err| return err) as usize;
        e.shnum = (e.u16_at(0x3c) catch |err| return err) as usize;
        shstrndx = (e.u16_at(0x3e) catch |err| return err) as usize;
    } else {
        e.phoff = (e.u32_at(0x1c) catch |err| return err) as usize;
        e.shoff = (e.u32_at(0x20) catch |err| return err) as usize;
        e.phentsize = (e.u16_at(0x2a) catch |err| return err) as usize;
        e.phnum = (e.u16_at(0x2c) catch |err| return err) as usize;
        e.shentsize = (e.u16_at(0x2e) catch |err| return err) as usize;
        e.shnum = (e.u16_at(0x30) catch |err| return err) as usize;
        shstrndx = (e.u16_at(0x32) catch |err| return err) as usize;
    }
    if (e.shnum == 0 or shstrndx >= e.shnum or e.shentsize < (if (is64) 64 else 40) or e.shoff > data.len or e.shnum > (data.len - e.shoff) / e.shentsize) return error.bad_elf;
    const f = e.header_fields(e.shoff + shstrndx * e.shentsize) catch |err| return err;
    if (f.offset > data.len or f.size > data.len - f.offset) return error.bad_elf;
    e.shstr = f.offset;
    e.names = data[f.offset .. f.offset + f.size];
    return e;
}

test "DWARF：大端 ELF 的节名、目标架构和文件范围" {
    // ELF64，节表紧跟 64 字节文件头，三节依次为空、节名表和 .debug_info。
    var data = #zero([274]u8);
    mem.copy(&data, "\x7fELF\x02\x02\x01");
    mem.write(u16, data[18..].ptr, 22, .big);
    mem.write(u64, data[40..].ptr, 64, .big);
    mem.write(u16, data[58..].ptr, 64, .big);
    mem.write(u16, data[60..].ptr, 3, .big);
    mem.write(u16, data[62..].ptr, 1, .big);
    mem.write(u64, data[152..].ptr, 256, .big);
    mem.write(u64, data[160..].ptr, 13, .big);
    mem.write(u32, data[192..].ptr, 1, .big);
    mem.write(u64, data[216..].ptr, 269, .big);
    mem.write(u64, data[224..].ptr, 5, .big);
    mem.copy(data[256..], "\x00.debug_info\x00hello");
    const image = parse(&data) catch |err| return err;
    const sections = image.dwarf_sections() catch |err| return err;
    #expect(image.machine == 22 and sections.order == .big and sections.info == "hello") catch |err| return err;
    #expect_error(error.bad_elf, parse(data[0..267])) catch |err| return err;
    data[5] = 0;
    #expect_error(error.bad_elf, parse(&data)) catch |err| return err;
}
