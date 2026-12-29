// ELF 映像（Linux、Android 等的可执行文件和 .so）：节表按名字取出 DWARF 的几个段，程序头给出加载偏移。
// 32 位和 64 位 ELF，字节序取自文件头；压缩的调试段（SHF_COMPRESSED：zlib、zstd）读的时候解压。

import std.core.mem;
import std.core.collections.{RawList};
import std.compress;
import .dwarf;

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
    pub fn section(self: *const Elf, name: []const u8) ![]const u8 {
        for i in [0..self.shnum) {
            const at = self.shoff + i * self.shentsize;
            const name_off = try self.read_int(u32, at);
            if (mem.cstr_at(self.names, name_off) != name) continue;
            const sh = try self.header_fields(at);
            return self.section_bytes(sh);
        }
        return "";
    }

    /// 每一节：名字、在文件里占多少、是不是放代码的
    pub fn each_section(self: *const Elf, f: Fn([]const u8, u64, bool) void) !void {
        for i in [0..self.shnum) {
            const at = self.shoff + i * self.shentsize;
            const sh = try self.header_fields(at);
            if (sh.kind == 0 or sh.kind == 8) continue; // 空的；SHT_NOBITS 不占文件
            f(mem.cstr_at(self.names, try self.read_int(u32, at)), sh.size as u64, sh.flags & 6 == 6);
        }
    }

    // 节在运行时的地址（sh_addr，没加载偏移）；没有这个节是 null
    pub fn section_addr(self: *const Elf, name: []const u8) !?u64 {
        for i in [0..self.shnum) {
            const at = self.shoff + i * self.shentsize;
            const name_off = try self.read_int(u32, at);
            if (mem.cstr_at(self.names, name_off) != name) continue;
            return if (self.is64) (try self.read_int(u64, at + 16)) else (try self.read_int(u32, at + 12)) as u64;
        }
        return null;
    }

    // 跳过其他映像、非代码段和段间空洞，避免每个动态库地址都扫一遍主程序的符号表。
    pub fn contains_code(self: *const Elf, addr: u64) bool {
        return self.loads(addr, true);
    }

    // addr 在载入的哪一段里（code：只看能执行的段）
    pub fn loads(self: *const Elf, addr: u64, code: bool) bool {
        for i in [0..self.phnum) {
            const at = self.phoff + i * self.phentsize;
            if ((self.read_int(u32, at) catch return false) != 1) continue;
            const flags = self.read_int(u32, at + (if (self.is64) 4 else 24)) catch return false;
            if (code and flags & 1 == 0) continue;
            const start = self.word(at + (if (self.is64) 16 else 8)) catch return false;
            const len = self.word(at + (if (self.is64) 40 else 20)) catch return false;
            if (addr >= start and addr - start < len) return true;
        }
        return false;
    }

    // 先查完整符号表，再查动态符号表。addr 是扣除加载偏移后的虚拟地址，
    // 返回值借用映像文件。用 sh_link 找各自的字符串表，不依赖节名。
    pub fn function_at(self: *const Elf, addr: u64) ?[]const u8 {
        return self.symbol_at(addr, false);
    }

    // 哪个全局变量、表（接口的 vtable）占着 addr：调试器给指针标名字
    pub fn object_at(self: *const Elf, addr: u64) ?[]const u8 {
        return self.symbol_at(addr, true);
    }

    fn symbol_at(self: *const Elf, addr: u64, object: bool) ?[]const u8 {
        const kind = self.read_int(u16, 16) catch return null;
        if (kind != 2 and kind != 3) return null; // ET_EXEC / ET_DYN
        for wanted in ([_]u32{ 2, 11 }) {
            for i in [0..self.shnum) {
                const at = self.shoff + i * self.shentsize;
                if ((self.read_int(u32, at + 4) catch continue) != wanted) continue;
                if (self.table_symbol(at, addr, object) catch continue) |name| return name;
            }
        }
        return null;
    }

    fn table_symbol(self: *const Elf, at: usize, addr: u64, object: bool) !?[]const u8 {
        const table = try self.header_fields(at);
        const stride: usize = if (self.is64) 24 else 16;
        const entsize = try self.word(at + (if (self.is64) 56 else 36));
        if (entsize != stride or table.size % stride != 0) return error.bad_elf;
        const link = try self.read_int(u32, at + (if (self.is64) 40 else 24));
        if (link >= self.shnum) return error.bad_elf;
        const strings = try self.header_fields(self.shoff + link * self.shentsize);
        if (strings.kind != 3) return error.bad_elf; // SHT_STRTAB
        const names = try self.section_bytes(strings);
        const data = try self.section_bytes(table);
        var best: ?[]const u8 = null;
        var start: u64 = 0;
        var offset: usize = 0;
        while (offset < data.len) : (offset += stride) {
            const entry = table.offset + offset;
            const ty = data[offset + (if (self.is64) 4 else 12)] & 15;
            if (if (object) ty != 1 else ty != 2 and ty != 10) continue; // STT_OBJECT；STT_FUNC / STT_GNU_IFUNC
            const index = try self.read_int(u16, entry + (if (self.is64) 6 else 14));
            if (index == 0 or index >= self.shnum) continue;
            var value = try self.word(entry + (if (self.is64) 8 else 4));
            if (self.machine == 40) value &= ~(1 as u64); // ARM Thumb 函数入口的最低位是状态位
            if (addr < value or value < start) continue;
            const size = try self.word(entry + (if (self.is64) 16 else 8));
            if (addr != value and addr - value >= size) continue;
            const section_at = self.shoff + index * self.shentsize;
            const section = try self.header_fields(section_at);
            if (if (object) section.flags & 2 == 0 else section.flags & 6 != 6) continue; // SHF_ALLOC | SHF_EXECINSTR
            const base = try self.word(section_at + (if (self.is64) 16 else 12));
            if (value < base or addr - base >= section.size or size > section.size - (value - base)) continue;
            const name_off = try self.read_int(u32, entry);
            const name = mem.cstr_at(names, name_off);
            if (name.len == 0 or name_off + name.len >= names.len) continue;
            if (best == null or value > start) {
                start = value;
                best = name;
            }
        }
        return best;
    }

    fn section_bytes(self: *const Elf, sh: Sh) ![]const u8 {
        if (sh.flags & 0x800 != 0) return error.unsupported; // SHF_COMPRESSED
        if (sh.kind == 8) return ""; // SHT_NOBITS
        if (sh.offset > self.data.len or sh.size > self.data.len - sh.offset) return error.bad_elf;
        return self.data[sh.offset .. sh.offset + sh.size];
    }

    fn word(self: *const Elf, off: usize) !u64 {
        if (self.is64) return self.read_int(u64, off);
        return (try self.read_int(u32, off)) as u64;
    }

    fn file_size(self: *const Elf, off: usize) !usize {
        const n = try self.word(off);
        if (n > ~(0 as usize)) return error.bad_elf;
        return n as usize;
    }

    pub fn debug_link(self: *const Elf) ?DebugLink {
        const bytes = self.section(".gnu_debuglink") catch return null;
        if (bytes.len < 8 or bytes.len % 4 != 0) return null;
        const name = mem.cstr_at(bytes, 0);
        if (name.len == 0 or name.len >= bytes.len - 4 or name.len < bytes.len - 8) return null;
        if (name == "." or name == "..") return null;
        for c in name { if (c == '/' or c == '\\') return null; }
        return .{ .name, .crc = mem.read_ordered(u32, bytes[bytes.len - 4 ..].ptr, self.order) };
    }

    pub fn build_id(self: *const Elf) []const u8 {
        const b = self.section(".note.gnu.build-id") catch return "";
        if (b.len < 16 or mem.read_ordered(u32, b.ptr, self.order) != 4 or b[12..16] != "GNU\x00") return "";
        const len = mem.read_ordered(u32, b[4..].ptr, self.order);
        if (len < 2 or len > b.len - 16 or mem.read_ordered(u32, b[8..].ptr, self.order) != 3) return "";
        return b[16 .. 16 + len];
    }

    // DWARF 的几个段；压缩的解压到 a 上，解出来的缓冲放进 owned（调用方用完放：段借着它们的字节）
    pub fn dwarf_sections(self: *const Elf, a: mem.Allocator, owned: *RawList([]u8)) !dwarf.Sections {
        var out = dwarf.Sections{ .order = self.order };
        var name: [32]u8 = undefined;
        for i in [0..dwarf.section_count) {
            const which = i as dwarf.Section;
            out.put(which, try self.debug_section(a, dwarf.section_name(&name, ".debug_", which, name.len), owned));
        }
        return out;
    }

    // 同 section，压缩的（SHF_COMPRESSED）解压
    fn debug_section(self: *const Elf, a: mem.Allocator, name: []const u8, owned: *RawList([]u8)) ![]const u8 {
        for i in [0..self.shnum) {
            const at = self.shoff + i * self.shentsize;
            if (mem.cstr_at(self.names, try self.read_int(u32, at)) != name) continue;
            const sh = try self.header_fields(at);
            if (sh.flags & 0x800 == 0) return self.section_bytes(sh);
            return self.inflate(a, sh, owned);
        }
        return "";
    }

    // 压缩的节：前面是 Elf64_Chdr / Elf32_Chdr（ch_type 1 是 zlib、2 是 zstd，ch_size 是解出来多大），后面是数据
    fn inflate(self: *const Elf, a: mem.Allocator, sh: Sh, owned: *RawList([]u8)) ![]const u8 {
        if (sh.offset > self.data.len or sh.size > self.data.len - sh.offset) return error.bad_elf;
        const raw = self.data[sh.offset .. sh.offset + sh.size];
        const head: usize = if (self.is64) 24 else 12;
        if (raw.len < head) return error.bad_elf;
        const kind = mem.read_ordered(u32, raw.ptr, self.order);
        const size: u64 = if (self.is64) mem.read_ordered(u64, raw[8..].ptr, self.order)
            else mem.read_ordered(u32, raw[4..].ptr, self.order) as u64;
        const body = raw[head..];
        const out = switch (kind) {
            1 => compress.decompress(a, body, .zlib) catch return error.bad_elf,
            2 => compress.zstd.decompress(a, body) catch return error.bad_elf,
            else => return error.unsupported,
        };
        if (out.len != size) {
            mem.free(a, out);
            return error.bad_elf;
        }
        owned.push(a, out);
        return out;
    }

    // 加载偏移：文件头在内存里的地址（ehdr）减去它所在的 PT_LOAD 段的 p_vaddr；用这个偏移把运行时地址换回文件里的地址
    pub fn load_bias(self: *const Elf, ehdr_addr: u64) !u64 {
        for i in [0..self.phnum) {
            const at = self.phoff + i * self.phentsize;
            if ((try self.read_int(u32, at)) != 1) continue; // PT_LOAD
            const vaddr = if (self.is64) (try self.read_int(u64, at + 16)) else (try self.read_int(u32, at + 8)) as u64;
            const offset = if (self.is64) (try self.read_int(u64, at + 8)) else (try self.read_int(u32, at + 4)) as u64;
            if (offset == 0) return ehdr_addr -% vaddr;
        }
        return error.bad_elf;
    }

    // 按文件的字节序读一个 T，越界是 error.bad_elf
    fn read_int(self: *const Elf, T: type, off: usize) !T {
        if (off > self.data.len or self.data.len - off < #bits(T) / 8) return error.bad_elf;
        return mem.read_ordered(T, self.data[off..].ptr, self.order);
    }

    fn header_fields(self: *const Elf, at: usize) !Sh {
        return .{
            .kind = try self.read_int(u32, at + 4),
            .flags = try self.word(at + 8),
            .offset = try self.file_size(at + (if (self.is64) 24 else 16)),
            .size = try self.file_size(at + (if (self.is64) 32 else 20)),
        };
    }
};

pub const DebugLink = struct { name: []const u8, crc: u32 };

// GNU build-id 的前一个字节构成目录，其余字节构成文件名。
pub fn debug_path(buf: []u8, id: []const u8) ?[]const u8 {
    const prefix = "/usr/lib/debug/.build-id/";
    const suffix = ".debug";
    const fixed = prefix.len + 1 + suffix.len;
    if (id.len < 2 or buf.len < fixed or id.len > (buf.len - fixed) / 2) return null;
    mem.copy(buf, prefix);
    const digits = "0123456789abcdef";
    var at: usize = prefix.len;
    for byte, i in id, [0..) {
        if (i == 1) {
            buf[at] = '/';
            at += 1;
        }
        buf[at] = digits[byte >> 4];
        buf[at + 1] = digits[byte & 15];
        at += 2;
    }
    mem.copy(buf[at..], suffix);
    return buf[0 .. at + suffix.len];
}

const Sh = struct { kind: u32, flags: u64, offset: usize, size: usize };

pub fn parse(data: []const u8) !Elf {
    if (data.len < 64 or data[0] != 0x7f or data[1] != 'E' or data[2] != 'L' or data[3] != 'F') return error.bad_elf;
    const order: mem.Endian = switch (data[5]) { 1 => .little, 2 => .big, else => return error.bad_elf };
    const is64 = data[4] == 2;
    if (!is64 and data[4] != 1) return error.bad_elf;
    var e = Elf{
        .data,
        .is64,
        .order,
        .machine = 0,
        .shoff = 0,
        .shnum = 0,
        .shentsize = 0,
        .phoff = 0,
        .phnum = 0,
        .phentsize = 0,
        .is_pie = false
    };
    e.machine = try e.read_int(u16, 18);
    e.is_pie = (try e.read_int(u16, 16)) == 3;
    var shstrndx: usize = 0;
    if (is64) {
        e.phoff = try e.file_size(0x20);
        e.shoff = try e.file_size(0x28);
        e.phentsize = (try e.read_int(u16, 0x36)) as usize;
        e.phnum = (try e.read_int(u16, 0x38)) as usize;
        e.shentsize = (try e.read_int(u16, 0x3a)) as usize;
        e.shnum = (try e.read_int(u16, 0x3c)) as usize;
        shstrndx = (try e.read_int(u16, 0x3e)) as usize;
    } else {
        e.phoff = (try e.read_int(u32, 0x1c)) as usize;
        e.shoff = (try e.read_int(u32, 0x20)) as usize;
        e.phentsize = (try e.read_int(u16, 0x2a)) as usize;
        e.phnum = (try e.read_int(u16, 0x2c)) as usize;
        e.shentsize = (try e.read_int(u16, 0x2e)) as usize;
        e.shnum = (try e.read_int(u16, 0x30)) as usize;
        shstrndx = (try e.read_int(u16, 0x32)) as usize;
    }
    if (e.shnum == 0
            or shstrndx >= e.shnum
            or e.shentsize < (if (is64) 64 else 40)
            or e.shoff > data.len
            or e.shnum > (data.len - e.shoff) / e.shentsize)
        return error.bad_elf;
    if (e.phnum != 0
            and (e.phentsize < (if (is64) 56 else 32)
                or e.phoff > data.len
                or e.phnum > (data.len - e.phoff) / e.phentsize))
        return error.bad_elf;
    const f = try e.header_fields(e.shoff + shstrndx * e.shentsize);
    if (f.offset > data.len or f.size > data.len - f.offset) return error.bad_elf;
    e.shstr = f.offset;
    e.names = data[f.offset .. f.offset + f.size];
    return e;
}

import std.core.testing;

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
    const image = try parse(&data);
    var owned: RawList([]u8) = .{};
    defer owned.deinit(testing.allocator());
    const sections = try image.dwarf_sections(testing.allocator(), &owned);
    try #expect(owned.items.len == 0);
    try #expect(image.machine == 22 and sections.order == .big and sections.info == "hello");
    try #expect_error(error.bad_elf, parse(data[0..267]));
    data[5] = 0;
    try #expect_error(error.bad_elf, parse(&data));
}

test "ELF：独立调试文件的构建标识、路径和校验字段" {
    var data = #zero([84]u8);
    var img = Elf{ .data = &data, .is64 = true, .order = .little, .machine = 62,
        .shoff = 0, .shnum = 1, .shentsize = 64, .names = "\x00.note.gnu.build-id\x00",
        .phoff = 0, .phnum = 0, .phentsize = 0, .is_pie = true };
    mem.write(u32, data[0..].ptr, 1, .little);
    mem.write(u64, data[24..].ptr, 64, .little);
    mem.write(u64, data[32..].ptr, 20, .little);
    mem.write(u32, data[64..].ptr, 4, .little);
    mem.write(u32, data[68..].ptr, 4, .little);
    mem.write(u32, data[72..].ptr, 3, .little);
    mem.copy(data[76..], "GNU\x00\x01\xab\x0c\xff");
    var buf: [64]u8 = undefined;
    const path = debug_path(&buf, img.build_id()) ?? "";
    try #expect(path == "/usr/lib/debug/.build-id/01/ab0cff.debug");
    try #expect(debug_path(buf[0 .. path.len - 1], img.build_id()) == null);
    data[68] = 5;
    try #expect(img.build_id().len == 0);
    img.names = "\x00.gnu_debuglink\x00";
    mem.write(u64, data[32..].ptr, 12, .little);
    mem.copy(data[64..], "a.debug\x00\x78\x56\x34\x12");
    const link = img.debug_link() ?? unreachable;
    try #expect(link.name == "a.debug" and link.crc == 0x12345678);
    mem.copy(data[64..], "../file");
    try #expect(img.debug_link() == null);
    data[32] = 11;
    try #expect(img.debug_link() == null);
}

test "ELF：大端符号表按节关联字符串，拒绝越界、未定义和非代码符号" {
    // ELF64，四个节头从 64 开始，依次为空、代码、字符串、符号表。
    var data = #zero([384]u8);
    mem.copy(&data, "\x7fELF\x02\x02\x01");
    mem.write(u16, data[16..].ptr, 3, .big);
    mem.write(u64, data[40..].ptr, 64, .big);
    mem.write(u16, data[58..].ptr, 64, .big);
    mem.write(u16, data[60..].ptr, 4, .big);
    mem.write(u16, data[62..].ptr, 2, .big);
    mem.write(u32, data[132..].ptr, 1, .big);
    mem.write(u64, data[136..].ptr, 6, .big);
    mem.write(u64, data[144..].ptr, 0x1000, .big);
    mem.write(u64, data[160..].ptr, 16, .big);
    mem.write(u32, data[196..].ptr, 3, .big);
    mem.write(u64, data[216..].ptr, 320, .big);
    mem.write(u64, data[224..].ptr, 6, .big);
    mem.copy(data[320..], "\x00mark\x00");
    mem.write(u32, data[260..].ptr, 2, .big);
    mem.write(u64, data[280..].ptr, 336, .big);
    mem.write(u64, data[288..].ptr, 48, .big);
    mem.write(u32, data[296..].ptr, 2, .big);
    mem.write(u64, data[312..].ptr, 24, .big);
    mem.write(u32, data[360..].ptr, 1, .big);
    data[364] = 2;
    mem.write(u16, data[366..].ptr, 1, .big);
    mem.write(u64, data[368..].ptr, 0x1004, .big);
    mem.write(u64, data[376..].ptr, 8, .big);
    const image = try parse(&data);
    try #expect(image.function_at(0x1003) == null and image.function_at(0x100c) == null);
    try #expect((image.function_at(0x1004) ?? "") == "mark");
    mem.write(u32, data[260..].ptr, 11, .big);
    try #expect((image.function_at(0x100b) ?? "") == "mark");
    // 每次只破坏一个字节，恢复之后再验证下一个条件。
    for i in ([_]usize{ 143, 287, 295, 299, 319, 325, 363, 364, 367, 383 }) {
        const saved = data[i];
        data[i] = if (i == 325) 1 else 0;
        try #expect(image.function_at(0x1005) == null);
        data[i] = saved;
    }
    mem.write(u64, data[376..].ptr, ~(0 as u64), .big);
    try #expect(image.function_at(0x1004) == null);
    mem.write(u16, data[54..].ptr, 56, .big);
    mem.write(u16, data[56..].ptr, 1, .big);
    mem.write(u64, data[32..].ptr, 380, .big);
    try #expect_error(error.bad_elf, parse(&data));
}
