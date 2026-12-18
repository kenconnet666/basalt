// Mach-O 映像（macOS 的可执行文件和 dSYM 里的 DWARF 文件）：段和节按名字取出 DWARF 的几个节、UUID、__TEXT 的加载地址。
// 64 位小端（arm64、x86_64）；通用二进制（fat）不认——basalt 编出来的是单架构的。macOS 的链接器不把调试信息拷进可执行文件，dsymutil 收进旁边的
// `<名字>.dSYM/Contents/Resources/DWARF/<名字>`（那也是个 Mach-O，DWARF 在 __DWARF 段里），读符号读它。

import std.core.mem;
import .dwarf;

pub const Section = struct {
    segment: [16]u8,
    name: [16]u8,
    addr: u64, // 链接时的地址（运行时加上 slide）
    size: u64,
    offset: u32, // 在文件里的位置
};

pub const MachO = struct {
    data: []const u8,
    text_vmaddr: u64, // __TEXT 段链接时的地址：运行时的加载地址减它就是 slide
    text_size: u64 = 0,
    uuid: [16]u8 = undefined,
    has_uuid: bool = false,
    sections: []Section, // 按加载命令里的先后：nlist 的 n_sect 从 1 数就是它的下标加一
    symoff: u32 = 0, // LC_SYMTAB：nlist_64 表和字符串表在文件里的位置
    nsyms: u32 = 0,
    stroff: u32 = 0,
    strsize: u32 = 0,

    pub fn deinit(self: *MachO, a: mem.Allocator) void {
        mem.free(a, self.sections);
    }

    // 段名 + 节名（"__DWARF" "__debug_info"）取内容；没有是空的
    pub fn section(self: *const MachO, segment: []const u8, name: []const u8) []const u8 {
        for s in self.sections {
            if (cstr(&s.segment) != segment or cstr(&s.name) != name) continue;
            const off = s.offset as usize;
            if (off > self.data.len or s.size > (self.data.len - off) as u64) return "";
            return self.data[off .. off + s.size as usize];
        }
        return "";
    }

    // dSYM 和可执行文件必须来自同一次链接。
    pub fn matches(self: *const MachO, other: *const MachO) bool {
        if (!self.has_uuid or !other.has_uuid) return false;
        for i in [0..16) { if (self.uuid[i] != other.uuid[i]) return false; }
        return true;
    }

    // 包着 addr（链接时的地址）的函数名：nlist_64 里定义在 __TEXT 段的节里、不晚于 addr 的最后一个符号（Mach-O 的符号不带大小，
    // 到所在节的末尾为止）；去掉 C 名字前面的下划线。没有调试信息的函数（运行时里汇编写的跳板）靠它显示名字
    pub fn function_at(self: *const MachO, addr: u64) ?[]const u8 {
        const table = self.symoff as usize;
        const strings = self.stroff as usize;
        if (self.nsyms == 0 or table + (self.nsyms as usize) * 16 > self.data.len or strings + self.strsize as usize > self.data.len) return null;
        var best: ?[]const u8 = null;
        var start: u64 = 0;
        for i in [0 .. self.nsyms as usize) {
            const at = table + i * 16;
            const kind = self.data[at + 4];
            if (kind & 0xe0 != 0 or kind & 0x0e != 0x0e) continue; // 调试用的 stab；不是定义在节里的
            const sect = self.data[at + 5] as usize;
            if (sect == 0 or sect > self.sections.len) continue;
            const s = &self.sections[sect - 1];
            if (cstr(&s.segment) != "__TEXT") continue;
            const value = u64_at(self.data, at + 8) catch return null;
            if (addr < value or addr - s.addr >= s.size or value < s.addr or (best != null and value <= start)) continue;
            const name_at = (u32_at(self.data, at) catch return null) as usize;
            if (name_at >= self.strsize) continue;
            var name = cstr(self.data[strings + name_at .. strings + self.strsize as usize]);
            if (name.len == 0) continue;
            if (name[0] == '_') name = name[1..];
            start = value;
            best = name;
        }
        return best;
    }

    pub fn dwarf_sections(self: *const MachO) dwarf.Sections {
        return .{
            .info = self.section("__DWARF", "__debug_info"),
            .abbrev = self.section("__DWARF", "__debug_abbrev"),
            .str = self.section("__DWARF", "__debug_str"),
            .line = self.section("__DWARF", "__debug_line"),
            .line_str = self.section("__DWARF", "__debug_line_str"),
            .loc = self.section("__DWARF", "__debug_loc"),
            .ranges = self.section("__DWARF", "__debug_ranges"),
            .rnglists = self.section("__DWARF", "__debug_rnglists"),
            .addr = self.section("__DWARF", "__debug_addr"),
            .str_offsets = self.section("__DWARF", "__debug_str_offs"),
        };
    }
};

fn cstr(b: []const u8) []const u8 {
    var e: usize = 0;
    while (e < b.len and b[e] != 0) e += 1;
    return b[0..e];
}

fn u32_at(b: []const u8, off: usize) !u32 {
    if (off + 4 > b.len) return error.bad_macho;
    return mem.read(u32, b[off..].ptr, .little);
}

fn u64_at(b: []const u8, off: usize) !u64 {
    if (off + 8 > b.len) return error.bad_macho;
    return mem.read(u64, b[off..].ptr, .little);
}

// 解析整个文件（字符串指回 data：data 要活得比结果久）
pub fn parse(a: mem.Allocator, data: []const u8) !MachO {
    if (data.len < 32) return error.bad_macho;
    const magic = try u32_at(data, 0);
    if (magic == 0xbebafeca or magic == 0xcafebabe) return error.unsupported; // 通用二进制
    if (magic != 0xfeedfacf) return error.bad_macho; // 只认 64 位小端
    const ncmds = try u32_at(data, 16);
    const command_end = 32 + ((try u32_at(data, 20)) as usize);
    if (command_end > data.len) return error.bad_macho;
    var secs = List(Section).init(a);
    errdefer secs.deinit();
    var out = MachO{ .data, .text_vmaddr = 0, .sections = &.{} };
    var at: usize = 32;
    var i: u32 = 0;
    while (i < ncmds) : (i += 1) {
        const cmd = try u32_at(data, at);
        const size = (try u32_at(data, at + 4)) as usize;
        if (size < 8 or at + size > command_end) return error.bad_macho;
        if (cmd == 0x19) { // LC_SEGMENT_64
            if (size < 72) return error.bad_macho;
            var seg: [16]u8 = undefined;
            for k in [0..16) { seg[k] = data[at + 8 + k]; }
            const vmaddr = try u64_at(data, at + 24);
            const nsects = (try u32_at(data, at + 64)) as usize;
            if (cstr(&seg) == "__TEXT") {
                out.text_vmaddr = vmaddr;
                out.text_size = try u64_at(data, at + 32);
            }
            var s = at + 72;
            for _ in [0..nsects) {
                if (s + 80 > at + size) return error.bad_macho;
                var sec = Section{ .segment = seg, .name = undefined, .addr = try u64_at(data, s + 32), .size = try u64_at(data, s + 40), .offset = try u32_at(data, s + 48) };
                for k in [0..16) { sec.name[k] = data[s + k]; }
                var sg: [16]u8 = undefined;
                for k in [0..16) { sg[k] = data[s + 16 + k]; }
                sec.segment = sg; // 节自己记着所在段的名字
                secs.push(sec);
                s += 80;
            }
        } else if (cmd == 0x2 and size >= 24) { // LC_SYMTAB
            out.symoff = try u32_at(data, at + 8);
            out.nsyms = try u32_at(data, at + 12);
            out.stroff = try u32_at(data, at + 16);
            out.strsize = try u32_at(data, at + 20);
        } else if (cmd == 0x1b and size >= 24) { // LC_UUID
            for k in [0..16) { out.uuid[k] = data[at + 8 + k]; }
            out.has_uuid = true;
        }
        at += size;
    }
    out.sections = secs.to_owned_slice();
    return out;
}

// ---------------------------------------------------------------- 测试：手搭一个最小的 Mach-O

import std.core.testing;
import std.core.collections.{List, RawList};

fn put32(o: *RawList(u8), a: mem.Allocator, v: u32) void {
    const raw = mem.bytes_of(u32, v, .little);
    o.append_slice(a, &raw);
}

fn put64(o: *RawList(u8), a: mem.Allocator, v: u64) void {
    const raw = mem.bytes_of(u64, v, .little);
    o.append_slice(a, &raw);
}

fn put_name(o: *RawList(u8), a: mem.Allocator, s: []const u8) void {
    for i in [0..16) { o.push(a, if (i < s.len) s[i] else 0); }
}

// nlist_64：名字在字符串表里的偏移、类型、所在的节（这里都是第一个节 __text）、n_desc、值
fn put_sym(o: *RawList(u8), a: mem.Allocator, strx: u32, kind: u8, value: u64) void {
    put32(o, a, strx);
    o.push(a, kind);
    o.push(a, 1);
    o.push(a, 0);
    o.push(a, 0);
    put64(o, a, value);
}

test "Mach-O：手搭的头、__TEXT 的地址、UUID、__DWARF 的节按名字取" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var f: RawList(u8) = .{};
    defer f.deinit(a);
    // 头：魔数、cputype（arm64）、subtype、filetype、ncmds、sizeofcmds、flags、保留
    put32(&f, a, 0xfeedfacf);
    put32(&f, a, 0x0100000c);
    put32(&f, a, 0);
    put32(&f, a, 2);
    put32(&f, a, 4); // __TEXT、__DWARF 两个段 + UUID + 符号表
    put32(&f, a, 72 + 80 + 72 + 80 + 24 + 24);
    put32(&f, a, 0);
    put32(&f, a, 0);
    // 内容放在最后：偏移先算好（头 32 + 命令 352 = 384）："ABCD"，然后 3 个 nlist_64，然后字符串表
    const body_at: u32 = 32 + 72 + 80 + 72 + 80 + 24 + 24;
    // __TEXT 段：一个节 __text
    put32(&f, a, 0x19);
    put32(&f, a, 72 + 80);
    put_name(&f, a, "__TEXT");
    put64(&f, a, 0x100000000); // vmaddr
    put64(&f, a, 0x4000);
    put64(&f, a, 0);
    put64(&f, a, 0x4000);
    put32(&f, a, 5);
    put32(&f, a, 5);
    put32(&f, a, 1);
    put32(&f, a, 0);
    put_name(&f, a, "__text");
    put_name(&f, a, "__TEXT");
    put64(&f, a, 0x100000400);
    put64(&f, a, 16);
    put32(&f, a, 0x400);
    put32(&f, a, 2);
    put32(&f, a, 0);
    put32(&f, a, 0);
    put32(&f, a, 0x80000400);
    put32(&f, a, 0);
    put32(&f, a, 0);
    put32(&f, a, 0);
    // __DWARF 段：一个节 __debug_info，内容 4 个字节 "ABCD"
    put32(&f, a, 0x19);
    put32(&f, a, 72 + 80);
    put_name(&f, a, "__DWARF");
    put64(&f, a, 0x100010000);
    put64(&f, a, 4);
    put64(&f, a, body_at);
    put64(&f, a, 4);
    put32(&f, a, 7);
    put32(&f, a, 3);
    put32(&f, a, 1);
    put32(&f, a, 0);
    put_name(&f, a, "__debug_info");
    put_name(&f, a, "__DWARF");
    put64(&f, a, 0x100010000);
    put64(&f, a, 4);
    put32(&f, a, body_at);
    for _ in [0..7) { put32(&f, a, 0); }
    // UUID
    put32(&f, a, 0x1b);
    put32(&f, a, 24);
    for i in [0..16) { f.push(a, #trunc(u8, 0xa0 + i)); }
    // 符号表：__text 里的 _start（0x400）、_tramp（0x408），一条调试用的 stab
    put32(&f, a, 0x2);
    put32(&f, a, 24);
    put32(&f, a, body_at + 4);
    put32(&f, a, 3);
    put32(&f, a, body_at + 4 + 48);
    put32(&f, a, 20);
    for c in "ABCD" { f.push(a, c); }
    put_sym(&f, a, 1, 0x0f, 0x100000400);
    put_sym(&f, a, 8, 0x0f, 0x100000408);
    put_sym(&f, a, 15, 0x24, 0x10000040c);
    for c in "\x00_start\x00_tramp\x00stab\x00\x00" { f.push(a, c); }
    var m = try parse(a, f.items);
    defer m.deinit(a);
    try #expect(m.text_vmaddr == 0x100000000 and m.text_size == 0x4000);
    try #expect(m.has_uuid and m.uuid[0] == 0xa0 and m.uuid[15] == 0xaf);
    try #expect(m.sections.len == 2);
    var other = try parse(a, f.items);
    defer other.deinit(a);
    try #expect(m.matches(&other));
    other.uuid[4] ^= 1;
    try #expect(!m.matches(&other));
    try #expect(m.section("__DWARF", "__debug_info") == "ABCD");
    try #expect(m.section("__DWARF", "__debug_line").len == 0);
    try #expect(m.dwarf_sections().info == "ABCD");
    try #expect((m.function_at(0x100000403) ?? "") == "start");
    try #expect((m.function_at(0x10000040e) ?? "") == "tramp"); // stab 不算
    try #expect(m.function_at(0x1000003ff) == null and m.function_at(0x100000410) == null); // 节外
    // 不是 Mach-O
    if (parse(a, "not a mach-o file, just text........")) |_| {
        try #expect(false);
    } else |e| {
        try #expect(e == error.bad_macho);
    }
}
