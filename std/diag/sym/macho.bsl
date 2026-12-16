// Mach-O 映像（macOS 的可执行文件和 dSYM 里的 DWARF 文件）：段和节按名字取出 DWARF 的几个节、UUID、__TEXT 的加载地址。
// 64 位小端（arm64、x86_64）；通用二进制（fat）不认——basalt 编出来的是单架构的。macOS 的链接器不把调试信息拷进可执行文件，dsymutil 收进旁边的
// `<名字>.dSYM/Contents/Resources/DWARF/<名字>`（那也是个 Mach-O，DWARF 在 __DWARF 段里），读符号读它。

import std.core.mem;
import .dwarf;

pub const Error = error{ bad_macho, unsupported, out_of_memory };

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
    sections: []Section,

    pub fn deinit(self: *MachO, a: mem.Allocator) void {
        mem.free(a, self.sections);
    }

    // 段名 + 节名（"__DWARF" "__debug_info"）取内容；没有是空的
    pub fn section(self: *const MachO, segment: []const u8, name: []const u8) []const u8 {
        for (self.sections) |s| {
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
        for (0..16) |i| if (self.uuid[i] != other.uuid[i]) return false;
        return true;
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

fn u32_at(b: []const u8, off: usize) Error!u32 {
    if (off + 4 > b.len) return error.bad_macho;
    return mem.read(u32, b[off..].ptr, .little);
}

fn u64_at(b: []const u8, off: usize) Error!u64 {
    if (off + 8 > b.len) return error.bad_macho;
    return mem.read(u64, b[off..].ptr, .little);
}

// 解析整个文件（字符串指回 data：data 要活得比结果久）
pub fn parse(a: mem.Allocator, data: []const u8) Error!MachO {
    if (data.len < 32) return error.bad_macho;
    const magic = u32_at(data, 0) catch |err| return err;
    if (magic == 0xbebafeca or magic == 0xcafebabe) return error.unsupported; // 通用二进制
    if (magic != 0xfeedfacf) return error.bad_macho; // 只认 64 位小端
    const ncmds = u32_at(data, 16) catch |err| return err;
    const command_end = 32 + ((u32_at(data, 20) catch |err| return err) as usize);
    if (command_end > data.len) return error.bad_macho;
    var secs: List(Section) = .{};
    const outcome: Error!MachO = finish: {
        var out = MachO{ .data, .text_vmaddr = 0, .sections = &.{} };
        var at: usize = 32;
        var i: u32 = 0;
        while (i < ncmds) : (i += 1) {
            const cmd = u32_at(data, at) catch |err| break :finish err;
            const size = (u32_at(data, at + 4) catch |err| break :finish err) as usize;
            if (size < 8 or at + size > command_end) break :finish error.bad_macho;
            if (cmd == 0x19) { // LC_SEGMENT_64
                if (size < 72) break :finish error.bad_macho;
                var seg: [16]u8 = undefined;
                for (0..16) |k| seg[k] = data[at + 8 + k];
                const vmaddr = u64_at(data, at + 24) catch |err| break :finish err;
                const nsects = (u32_at(data, at + 64) catch |err| break :finish err) as usize;
                if (cstr(&seg) == "__TEXT") {
                    out.text_vmaddr = vmaddr;
                    out.text_size = u64_at(data, at + 32) catch |err| break :finish err;
                }
                var s = at + 72;
                for (0..nsects) |_| {
                    if (s + 80 > at + size) break :finish error.bad_macho;
                    var sec = Section{ .segment = seg, .name = undefined, .addr = u64_at(data, s + 32) catch |err| break :finish err, .size = u64_at(data, s + 40) catch |err| break :finish err, .offset = u32_at(data, s + 48) catch |err| break :finish err };
                    for (0..16) |k| sec.name[k] = data[s + k];
                    var sg: [16]u8 = undefined;
                    for (0..16) |k| sg[k] = data[s + 16 + k];
                    sec.segment = sg; // 节自己记着所在段的名字
                    secs.push(a, sec) catch break :finish error.out_of_memory;
                    s += 80;
                }
            } else if (cmd == 0x1b and size >= 24) { // LC_UUID
                for (0..16) |k| out.uuid[k] = data[at + 8 + k];
                out.has_uuid = true;
            }
            at += size;
        }
        out.sections = secs.to_owned_slice(a) catch break :finish error.out_of_memory;
        break :finish out;
    };
    if (outcome) |_| {} else |_| { secs.deinit(a); }
    return outcome;
}

// ---------------------------------------------------------------- 测试：手搭一个最小的 Mach-O

import std.core.testing;
import std.core.collections.{List};

fn put32(o: *List(u8), a: mem.Allocator, v: u32) void {
    for (0..4) |i| o.push(a, #trunc(u8, v >> #trunc(u5, i * 8))) catch {};
}

fn put64(o: *List(u8), a: mem.Allocator, v: u64) void {
    put32(o, a, #trunc(u32, v));
    put32(o, a, #trunc(u32, v >> 32));
}

fn put_name(o: *List(u8), a: mem.Allocator, s: []const u8) void {
    for (0..16) |i| o.push(a, if (i < s.len) s[i] else 0) catch {};
}

test "Mach-O：手搭的头、__TEXT 的地址、UUID、__DWARF 的节按名字取" {
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    var f: List(u8) = .{};
    // 头：魔数、cputype（arm64）、subtype、filetype、ncmds、sizeofcmds、flags、保留
    put32(&f, a, 0xfeedfacf);
    put32(&f, a, 0x0100000c);
    put32(&f, a, 0);
    put32(&f, a, 2);
    put32(&f, a, 3); // __TEXT、__DWARF 两个段 + UUID
    put32(&f, a, 72 + 80 + 72 + 80 + 24);
    put32(&f, a, 0);
    put32(&f, a, 0);
    // 内容放在最后：偏移先算好（头 32 + 命令 328 = 360）
    const body_at: u32 = 32 + 72 + 80 + 72 + 80 + 24;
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
    for (0..7) |_| put32(&f, a, 0);
    // UUID
    put32(&f, a, 0x1b);
    put32(&f, a, 24);
    for (0..16) |i| f.push(a, #trunc(u8, 0xa0 + i)) catch {};
    for ("ABCD") |c| f.push(a, c) catch {};
    var m = parse(a, f.items) catch |err| { f.deinit(a); arena.deinit(); return err; };
    #expect(m.text_vmaddr == 0x100000000 and m.text_size == 0x4000) catch |err| { m.deinit(a); f.deinit(a); arena.deinit(); return err; };
    #expect(m.has_uuid and m.uuid[0] == 0xa0 and m.uuid[15] == 0xaf) catch |err| { m.deinit(a); f.deinit(a); arena.deinit(); return err; };
    #expect(m.sections.len == 2) catch |err| { m.deinit(a); f.deinit(a); arena.deinit(); return err; };
    var other = parse(a, f.items) catch |err| { m.deinit(a); f.deinit(a); arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        #expect(m.matches(&other)) catch |err| break :finish err;
        other.uuid[4] ^= 1;
        #expect(!m.matches(&other)) catch |err| break :finish err;
        #expect(m.section("__DWARF", "__debug_info") == "ABCD") catch |err| break :finish err;
        #expect(m.section("__DWARF", "__debug_line").len == 0) catch |err| break :finish err;
        #expect(m.dwarf_sections().info == "ABCD") catch |err| break :finish err;
        // 不是 Mach-O
        if (parse(a, "not a mach-o file, just text........")) |_| {
            #expect(false) catch |err| break :finish err;
        } else |e| {
            #expect(e == error.bad_macho) catch |err| break :finish err;
        }
        break :finish null;
    };
    other.deinit(a);
    m.deinit(a);
    f.deinit(a);
    arena.deinit();
    if (failed_with) |failure| return failure;
}
