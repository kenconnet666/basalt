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
            if (mem.cstr_at(&s.segment, 0) != segment or mem.cstr_at(&s.name, 0) != name) continue;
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
        return self.symbol_at(addr, false);
    }

    // 同上，找的是数据：全局变量、接口的表（vtable）。调试器给指针标名字
    pub fn object_at(self: *const MachO, addr: u64) ?[]const u8 {
        return self.symbol_at(addr, true);
    }

    fn symbol_at(self: *const MachO, addr: u64, object: bool) ?[]const u8 {
        const table = self.symoff as usize;
        const strings = self.stroff as usize;
        if (self.nsyms == 0
                or table + (self.nsyms as usize) * 16 > self.data.len
                or strings + self.strsize as usize > self.data.len)
            return null;
        var best: ?[]const u8 = null;
        var start: u64 = 0;
        for i in [0 .. self.nsyms as usize) {
            const at = table + i * 16;
            const kind = self.data[at + 4];
            if (kind & 0xe0 != 0 or kind & 0x0e != 0x0e) continue; // 调试用的 stab；不是定义在节里的
            const sect = self.data[at + 5] as usize;
            if (sect == 0 or sect > self.sections.len) continue;
            const s = &self.sections[sect - 1];
            // 常量的表在 __DATA_CONST（要重定位的）或者 __TEXT,__const；代码是 __TEXT 里别的节（__text、__stubs）
            const data = mem.cstr_at(&s.segment, 0) != "__TEXT" or mem.cstr_at(&s.name, 0) == "__const";
            if (data != object) continue;
            const value = read_int(u64, self.data, at + 8) catch return null;
            if (addr < value or addr - s.addr >= s.size or value < s.addr or (best != null and value <= start))
                continue;
            const name_at = (read_int(u32, self.data, at) catch return null) as usize;
            if (name_at >= self.strsize) continue;
            var name = mem.cstr_at(self.data[strings + name_at .. strings + self.strsize as usize], 0);
            if (name.len == 0) continue;
            if (name[0] == '_') name = name[1..];
            start = value;
            best = name;
        }
        return best;
    }

    pub fn dwarf_sections(self: *const MachO) dwarf.Sections {
        var out = dwarf.Sections{};
        var name: [32]u8 = undefined;
        for i in [0..dwarf.section_count) { // 节名最长 16 个字节：__debug_str_offsets 在这里是 __debug_str_offs
            const which = i as dwarf.Section;
            out.put(which, self.section("__DWARF", dwarf.section_name(&name, "__debug_", which, 16)));
        }
        return out;
    }
};

// 小端的一个 T，越界是 error.bad_macho
fn read_int(T: type, b: []const u8, off: usize) !T {
    return mem.try_int_at(T, b, off, .little) ?? return error.bad_macho;
}

// 解析整个文件（字符串指回 data：data 要活得比结果久）
pub fn parse(a: mem.Allocator, data: []const u8) !MachO {
    if (data.len < 32) return error.bad_macho;
    const magic = try read_int(u32, data, 0);
    if (magic == 0xbebafeca or magic == 0xcafebabe) return error.unsupported; // 通用二进制
    if (magic != 0xfeedfacf) return error.bad_macho; // 只认 64 位小端
    const ncmds = try read_int(u32, data, 16);
    const command_end = 32 + ((try read_int(u32, data, 20)) as usize);
    if (command_end > data.len) return error.bad_macho;
    var secs = List(Section).init(a);
    errdefer secs.deinit();
    var out = MachO{ .data, .text_vmaddr = 0, .sections = &.{} };
    var at: usize = 32;
    var i: u32 = 0;
    while (i < ncmds) : (i += 1) {
        const cmd = try read_int(u32, data, at);
        const size = (try read_int(u32, data, at + 4)) as usize;
        if (size < 8 or at + size > command_end) return error.bad_macho;
        if (cmd == 0x19) { // LC_SEGMENT_64
            if (size < 72) return error.bad_macho;
            var seg: [16]u8 = undefined;
            for k in [0..16) { seg[k] = data[at + 8 + k]; }
            const vmaddr = try read_int(u64, data, at + 24);
            const nsects = (try read_int(u32, data, at + 64)) as usize;
            if (mem.cstr_at(&seg, 0) == "__TEXT") {
                out.text_vmaddr = vmaddr;
                out.text_size = try read_int(u64, data, at + 32);
            }
            var s = at + 72;
            for _ in [0..nsects) {
                if (s + 80 > at + size) return error.bad_macho;
                var sec = Section{
                    .segment = seg,
                    .name = undefined,
                    .addr = try read_int(u64, data, s + 32),
                    .size = try read_int(u64, data, s + 40),
                    .offset = try read_int(u32, data, s + 48)
                };
                for k in [0..16) { sec.name[k] = data[s + k]; }
                var sg: [16]u8 = undefined;
                for k in [0..16) { sg[k] = data[s + 16 + k]; }
                sec.segment = sg; // 节自己记着所在段的名字
                secs.push(sec);
                s += 80;
            }
        } else if (cmd == 0x2 and size >= 24) { // LC_SYMTAB
            out.symoff = try read_int(u32, data, at + 8);
            out.nsyms = try read_int(u32, data, at + 12);
            out.stroff = try read_int(u32, data, at + 16);
            out.strsize = try read_int(u32, data, at + 20);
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

// 小端写一个 T（宽度跟着类型：put(o, a, u32, x)）
fn put(o: *RawList(u8), a: mem.Allocator, T: type, v: T) void {
    o.append_int(a, T, v, .little);
}

fn put_name(o: *RawList(u8), a: mem.Allocator, s: []const u8) void {
    for i in [0..16) { o.push(a, if (i < s.len) s[i] else 0); }
}

// nlist_64：名字在字符串表里的偏移、类型、所在的节（这里都是第一个节 __text）、n_desc、值
fn put_sym(o: *RawList(u8), a: mem.Allocator, strx: u32, kind: u8, value: u64) void {
    put(o, a, u32, strx);
    o.push(a, kind);
    o.push(a, 1);
    o.push(a, 0);
    o.push(a, 0);
    put(o, a, u64, value);
}

test "Mach-O：手搭的头、__TEXT 的地址、UUID、__DWARF 的节按名字取" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var f: RawList(u8) = .{};
    defer f.deinit(a);
    // 头：魔数、cputype（arm64）、subtype、filetype、ncmds、sizeofcmds、flags、保留
    put(&f, a, u32, 0xfeedfacf);
    put(&f, a, u32, 0x0100000c);
    put(&f, a, u32, 0);
    put(&f, a, u32, 2);
    put(&f, a, u32, 4); // __TEXT、__DWARF 两个段 + UUID + 符号表
    put(&f, a, u32, 72 + 80 + 72 + 80 + 24 + 24);
    put(&f, a, u32, 0);
    put(&f, a, u32, 0);
    // 内容放在最后：偏移先算好（头 32 + 命令 352 = 384）："ABCD"，然后 3 个 nlist_64，然后字符串表
    const body_at: u32 = 32 + 72 + 80 + 72 + 80 + 24 + 24;
    // __TEXT 段：一个节 __text
    put(&f, a, u32, 0x19);
    put(&f, a, u32, 72 + 80);
    put_name(&f, a, "__TEXT");
    put(&f, a, u64, 0x100000000); // vmaddr
    put(&f, a, u64, 0x4000);
    put(&f, a, u64, 0);
    put(&f, a, u64, 0x4000);
    put(&f, a, u32, 5);
    put(&f, a, u32, 5);
    put(&f, a, u32, 1);
    put(&f, a, u32, 0);
    put_name(&f, a, "__text");
    put_name(&f, a, "__TEXT");
    put(&f, a, u64, 0x100000400);
    put(&f, a, u64, 16);
    put(&f, a, u32, 0x400);
    put(&f, a, u32, 2);
    put(&f, a, u32, 0);
    put(&f, a, u32, 0);
    put(&f, a, u32, 0x80000400);
    put(&f, a, u32, 0);
    put(&f, a, u32, 0);
    put(&f, a, u32, 0);
    // __DWARF 段：一个节 __debug_info，内容 4 个字节 "ABCD"
    put(&f, a, u32, 0x19);
    put(&f, a, u32, 72 + 80);
    put_name(&f, a, "__DWARF");
    put(&f, a, u64, 0x100010000);
    put(&f, a, u64, 4);
    put(&f, a, u64, body_at);
    put(&f, a, u64, 4);
    put(&f, a, u32, 7);
    put(&f, a, u32, 3);
    put(&f, a, u32, 1);
    put(&f, a, u32, 0);
    put_name(&f, a, "__debug_info");
    put_name(&f, a, "__DWARF");
    put(&f, a, u64, 0x100010000);
    put(&f, a, u64, 4);
    put(&f, a, u32, body_at);
    for _ in [0..7) { put(&f, a, u32, 0); }
    // UUID
    put(&f, a, u32, 0x1b);
    put(&f, a, u32, 24);
    for i in [0..16) { f.push(a, #trunc(u8, 0xa0 + i)); }
    // 符号表：__text 里的 _start（0x400）、_tramp（0x408），一条调试用的 stab
    put(&f, a, u32, 0x2);
    put(&f, a, u32, 24);
    put(&f, a, u32, body_at + 4);
    put(&f, a, u32, 4);
    put(&f, a, u32, body_at + 4 + 64);
    put(&f, a, u32, 27);
    for c in "ABCD" { f.push(a, c); }
    put_sym(&f, a, 1, 0x0f, 0x100000400);
    put_sym(&f, a, 8, 0x0f, 0x100000408);
    put_sym(&f, a, 15, 0x24, 0x10000040c);
    // 第二个节里的一张表（真的在 __DATA_CONST 里，这里拿 __DWARF 那节充数）：数据，不是函数
    put(&f, a, u32, 20);
    f.push(a, 0x0e);
    f.push(a, 2);
    put(&f, a, u16, 0);
    put(&f, a, u64, 0x100010000);
    for c in "\x00_start\x00_tramp\x00stab\x00_table\x00" { f.push(a, c); }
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
    try #expect((m.object_at(0x100010003) ?? "") == "table" and m.function_at(0x100010003) == null);
    try #expect(m.object_at(0x100000403) == null);
    // 不是 Mach-O
    if (parse(a, "not a mach-o file, just text........")) |_| {
        try #expect(false);
    } else |e| {
        try #expect(e == error.bad_macho);
    }
}
