// ELF 映像（Linux、Android 等的可执行文件和 .so）：节表按名字取出 DWARF 的几个段，程序头给出加载偏移。
// 32 位和 64 位的小端 ELF；压缩的调试段（SHF_COMPRESSED）暂不认。

import builtin;
import std.core.mem;
import std.io;
import std.core.collections.{List};
import .dwarf;
import .frame.{Frame};

pub const Error = error{ bad_elf, unsupported, out_of_memory };

pub const Elf = struct {
    data: []const u8,
    is64: bool,
    machine: u16,
    shoff: usize,
    shnum: usize,
    shentsize: usize,
    shstr: usize, // 节名表在文件里的开头
    phoff: usize,
    phnum: usize,
    phentsize: usize,
    is_pie: bool, // ET_DYN：地址要加加载基址

    // 名字叫 name 的节的内容（没有是空的）
    pub fn section(self: *const Elf, name: []const u8) Error![]const u8 {
        for (0..self.shnum) |i| {
            const at = self.shoff + i * self.shentsize;
            const name_off = try self.u32_at(at);
            if (cstr(self.data, self.shstr + name_off as usize) != name) continue;
            const sh = try self.header_fields(at);
            if (sh.flags & 0x800 != 0) return error.unsupported; // SHF_COMPRESSED
            if (sh.kind == 8) return ""; // SHT_NOBITS
            if (sh.offset + sh.size > self.data.len) return error.bad_elf;
            return self.data[sh.offset .. sh.offset + sh.size];
        }
        return "";
    }

    pub fn dwarf_sections(self: *const Elf) Error!dwarf.Sections {
        return .{
            .info = try self.section(".debug_info"),
            .abbrev = try self.section(".debug_abbrev"),
            .str = try self.section(".debug_str"),
            .line = try self.section(".debug_line"),
            .line_str = try self.section(".debug_line_str"),
            .ranges = try self.section(".debug_ranges"),
            .rnglists = try self.section(".debug_rnglists"),
            .addr = try self.section(".debug_addr"),
            .str_offsets = try self.section(".debug_str_offsets"),
        };
    }

    // 加载偏移：文件头在内存里的地址（ehdr）减去它所在的 PT_LOAD 段的 p_vaddr；用这个偏移把运行时地址换回文件里的地址
    pub fn load_bias(self: *const Elf, ehdr_addr: u64) Error!u64 {
        for (0..self.phnum) |i| {
            const at = self.phoff + i * self.phentsize;
            if (try self.u32_at(at) != 1) continue; // PT_LOAD
            const vaddr = if (self.is64) try self.u64_at(at + 16) else try self.u32_at(at + 8) as u64;
            const offset = if (self.is64) try self.u64_at(at + 8) else try self.u32_at(at + 4) as u64;
            if (offset == 0) return ehdr_addr -% vaddr;
        }
        return error.bad_elf;
    }

    fn u16_at(self: *const Elf, off: usize) Error!u16 {
        if (off + 2 > self.data.len) return error.bad_elf;
        return mem.read(u16, self.data[off..].ptr, .little);
    }

    fn u32_at(self: *const Elf, off: usize) Error!u32 {
        if (off + 4 > self.data.len) return error.bad_elf;
        return mem.read(u32, self.data[off..].ptr, .little);
    }

    fn u64_at(self: *const Elf, off: usize) Error!u64 {
        if (off + 8 > self.data.len) return error.bad_elf;
        return mem.read(u64, self.data[off..].ptr, .little);
    }

    fn header_fields(self: *const Elf, at: usize) Error!Sh {
        if (self.is64) return .{ .kind = try self.u32_at(at + 4), .flags = try self.u64_at(at + 8), .offset = try self.u64_at(at + 24) as usize, .size = try self.u64_at(at + 32) as usize };
        return .{ .kind = try self.u32_at(at + 4), .flags = try self.u32_at(at + 8) as u64, .offset = try self.u32_at(at + 16) as usize, .size = try self.u32_at(at + 20) as usize };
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
    if (data[5] != 1) return error.unsupported; // 只认小端
    const is64 = data[4] == 2;
    if (!is64 and data[4] != 1) return error.bad_elf;
    var e = Elf{ .data, .is64, .machine = 0, .shoff = 0, .shnum = 0, .shentsize = 0, .shstr = 0, .phoff = 0, .phnum = 0, .phentsize = 0, .is_pie = false };
    e.machine = try e.u16_at(18);
    e.is_pie = try e.u16_at(16) == 3;
    var shstrndx: usize = 0;
    if (is64) {
        e.phoff = try e.u64_at(0x20) as usize;
        e.shoff = try e.u64_at(0x28) as usize;
        e.phentsize = try e.u16_at(0x36) as usize;
        e.phnum = try e.u16_at(0x38) as usize;
        e.shentsize = try e.u16_at(0x3a) as usize;
        e.shnum = try e.u16_at(0x3c) as usize;
        shstrndx = try e.u16_at(0x3e) as usize;
    } else {
        e.phoff = try e.u32_at(0x1c) as usize;
        e.shoff = try e.u32_at(0x20) as usize;
        e.phentsize = try e.u16_at(0x2a) as usize;
        e.phnum = try e.u16_at(0x2c) as usize;
        e.shentsize = try e.u16_at(0x2e) as usize;
        e.shnum = try e.u16_at(0x30) as usize;
        shstrndx = try e.u16_at(0x32) as usize;
    }
    if (e.shnum == 0 or shstrndx >= e.shnum or e.shentsize < 40 or e.shoff + e.shnum * e.shentsize > data.len) return error.bad_elf;
    const f = try e.header_fields(e.shoff + shstrndx * e.shentsize);
    e.shstr = f.offset;
    return e;
}

// ---------------------------------------------------------------- 测试：查自己这个测试程序里一个函数的位置

@inline(.never)
fn marker() u32 {
    return 7;
}

// /proc/self/maps 里这个可执行文件第一次映射（文件偏移 0）的开头 = ELF 头在内存里的地址
fn ehdr_address(a: mem.Allocator, exe_path: []const u8) !u64 {
    const maps = try io.read_file(io.blocking(), a, "/proc/self/maps");
    var rest: []const u8 = maps;
    while (rest.len != 0) {
        var nl: usize = 0;
        while (nl < rest.len and rest[nl] != '\n') nl += 1;
        const line = rest[0..nl];
        rest = if (nl < rest.len) rest[nl + 1 ..] else "";
        if (line.len < exe_path.len or !(line[line.len - exe_path.len ..] == exe_path)) continue;
        var v: u64 = 0;
        for (line) |ch| {
            if (ch == '-') break;
            v = v * 16 + (if (ch >= 'a') ch - 'a' + 10 else ch - '0') as u64;
        }
        return v;
    }
    return error.not_found;
}

test "ELF / DWARF：自己的一个函数按地址查出函数名、源文件和行（Linux）" {
    if (builtin.os != .linux) return;
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const exe_path = (try io.process.exe_path(a)) orelse return;
    const data = try io.read_file(io.blocking(), a, exe_path);
    const elf = try parse(data);
    var dw = try dwarf.Dwarf.open(a, try elf.dwarf_sections());
    defer dw.deinit();
    const bias = try elf.load_bias(try ehdr_address(a, exe_path));
    const fp: *fn () u32 = marker;
    var frames: List(Frame) = .{};
    defer frames.deinit(a);
    try #expect(try dw.lookup(a, #int_from_ptr(fp) - bias, &frames));
    try #expect(frames.items.len >= 1);
    try #expect(frames.items[0].func.contains("marker"));
    try #expect(frames.items[0].file.ends_with("elf.bsl"));
    try #expect(frames.items[0].line != 0);
}
