//*
系统 DLL 的函数从哪来（自己的链接器找导入用，pe.bsl）：
- 归档（GNU 的 .a、COFF 的 .lib，开头都是 "!<arch>\n"）：按符号找成员——第一个链接成员 "/" 是符号 → 成员头的位置（大端，两种格式都有）；
  导入库里一个函数一条的短导入记录（PE 格式第 7 节的 Import Header）解成 DLL 和导入名；
- DLL 本身（System32 里的）：导出表里的名字（PE 格式第 6.3 节），不用工具链带的导入库。
*//
import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaMap};
import std.core.time;
import std.io;
import std.io.process;

/// 链接器的一个输入整个读进来；读不到时 why 是带着原因的一句话。几个构建共用缓存，别人正换着、杀毒软件正看着的那一会儿
/// 打不开（Windows 上见过，全测时千百次里一次）：隔一会儿再试几次，文件不在的不等
pub fn read_input(al: mem.Allocator, path: []const u8, why: *[]const u8) ?[]u8 {
    for round in [0..5) {
        if (io.read_file(io.blocking(), al, path)) |data| return data else |e| {
            why.* = fmt.alloc_print(al, $"can't read {path}: {#error_name(e)}");
            if (e == error.not_found and round > 0) return null;
        }
        io.blocking().sleep(time.Duration.from_ms(20 << round)) catch {};
    }
    return null;
}

pub const Archive = struct {
    data: []const u8,
    index: ArenaMap([]const u8, u32), // 符号 → 成员头的位置

    // 不是归档、符号表坏了是 null；没有符号表的是空的（什么都找不到）
    pub fn parse(arena: *mem.Arena, data: []const u8) ?Archive {
        if (data.len < 8 or data[0..8] != "!<arch>\n") return null;
        var out = Archive{ .data, .index = arena.map([]const u8, u32) };
        const first = member_at(data, 8) ?? return null;
        if (first.name != "/") return out;
        const t = first.body;
        if (t.len < 4) return null;
        const n = mem.int_at(u32, t, 0, .big) as usize;
        if (4 + 4 * n > t.len) return null;
        var at = 4 + 4 * n;
        for i in [0..n) {
            if (at >= t.len) return null;
            const name = mem.cstr_at(t, at);
            at += name.len + 1;
            if (!out.index.contains(name)) out.index.put(name, mem.int_at(u32, t, 4 + 4 * i, .big)); // 同名的认第一个（同链接器的规矩）
        }
        return out;
    }

    // 定义了 sym 的成员的内容；没有是 null
    pub fn member(self: *const Archive, sym: []const u8) ?[]const u8 {
        return self.body_at(self.offset(sym) ?? return null);
    }

    // 定义了 sym 的成员头在归档里的位置（同一个成员只读一次按它认）；没有是 null
    pub fn offset(self: *const Archive, sym: []const u8) ?u32 {
        return self.index.get(sym);
    }

    // at 处成员的内容
    pub fn body_at(self: *const Archive, at: u32) ?[]const u8 {
        const m = member_at(self.data, at as usize) ?? return null;
        return m.body;
    }
};

const Member = struct { name: []const u8, body: []const u8 };

// at 处的成员：名字（去掉结尾的空格和 GNU 的 '/'；符号表本身叫 "/"）和内容
fn member_at(data: []const u8, at: usize) ?Member {
    if (at + 60 > data.len or data[at + 58] != '`' or data[at + 59] != '\n') return null;
    var size: usize = 0;
    for c in data[at + 48 .. at + 58] {
        if (c == ' ') break;
        if (c < '0' or c > '9') return null;
        size = size * 10 + (c - '0') as usize;
    }
    if (at + 60 + size > data.len) return null;
    var e: usize = 16;
    while (e > 0 and data[at + e - 1] == ' ') e -= 1;
    var name = data[at .. at + e];
    if (name.len > 1 and name[name.len - 1] == '/') name = name[0 .. name.len - 1];
    return .{ .name, .body = data[at + 60 .. at + 60 + size] };
}

// 导入库里一个函数（或者数据）的短导入记录
pub const ShortImport = struct {
    dll: []const u8,
    name: []const u8, // 按名字导入的名字；按序号导入的是空的
    hint: u16, // 按序号导入的是序号；按名字的是提示（名字在 DLL 的导出名字表里的大概位置）
    by_ordinal: bool,
    code: bool, // 函数：直接调它要一个跳转；数据、常量只经 __imp_ 引用
};

// 成员是 x86_64 的短导入记录就解出来；不是（长格式的导入、真的目标文件、别的架构）是 null
pub fn short_import(m: []const u8) ?ShortImport {
    if (m.len < 22 or mem.int_at(u16, m, 0, .little) != 0 or mem.int_at(u16, m, 2, .little) != 0xffff) return null;
    if (mem.int_at(u16, m, 6, .little) != 0x8664) return null;
    const hint = mem.int_at(u16, m, 16, .little);
    const flags = mem.int_at(u16, m, 18, .little);
    const sym = mem.cstr_at(m, 20);
    const dll = mem.cstr_at(m, 20 + sym.len + 1);
    if (sym.len == 0 or dll.len == 0) return null;
    var name = sym;
    switch ((flags >> 2) & 7) {
        0 => name = "", // 按序号
        1 => {}, // 名字就是符号
        2 => name = no_prefix(sym), // 去掉开头的 ? @ _
        3 => { // 再去掉 @ 后面的修饰
            name = no_prefix(sym);
            for c, i in name, [0..) {
                if (c == '@') {
                    name = name[0..i];
                    break;
                }
            }
        },
        4 => name = mem.cstr_at(m, 20 + sym.len + 1 + dll.len + 1), // 导出名另写在 DLL 名后面
        else => return null,
    }
    return .{ .dll, .name, .hint, .by_ordinal = (flags >> 2) & 7 == 0, .code = flags & 3 == 0 };
}

// DLL 的导出表：按名字导出的名字 → 在名字表里的位置（导入时当提示）。只看名字：转发的、数据的照样按名字导入（装载器处理转发）
pub const Dll = struct {
    name: []const u8, // 导入表里写的 DLL 名（文件名）
    hints: ArenaMap([]const u8, u16),

    // 不是 PE32+、没有导出表的是 null
    pub fn parse(arena: *mem.Arena, name: []const u8, data: []const u8) ?Dll {
        if (data.len < 0x40 or data[0..2] != "MZ") return null;
        const pe = mem.int_at(u32, data, 0x3C, .little) as usize;
        if (pe + 24 > data.len or data[pe .. pe + 4] != "PE\x00\x00") return null;
        const sections = mem.int_at(u16, data, pe + 6, .little) as usize;
        const opt = pe + 24;
        const opt_size = mem.int_at(u16, data, pe + 20, .little) as usize;
        if (opt + 112 + 8 > data.len or mem.int_at(u16, data, opt, .little) != 0x20B) return null;
        const export_rva = mem.int_at(u32, data, opt + 112, .little);
        if (export_rva == 0) return null;
        const img = Image{ .data, .headers = opt + opt_size, .count = sections };
        const dir = img.offset(export_rva) ?? return null;
        if (dir + 40 > data.len) return null;
        const n = mem.int_at(u32, data, dir + 24, .little) as usize;
        const names = img.offset(mem.int_at(u32, data, dir + 32, .little)) ?? return null;
        if (names + 4 * n > data.len) return null;
        var out = Dll{ .name, .hints = arena.map([]const u8, u16) };
        for i in [0..n) {
            const at = img.offset(mem.int_at(u32, data, names + 4 * i, .little)) ?? continue;
            out.hints.put(mem.dupe(arena.allocator(), u8, mem.cstr_at(data, at)), #trunc(u16, i));
        }
        return out;
    }

    // 这个 DLL 按名字导出了 sym：当一条按名字、是函数的导入（直接调它时要跳转；数据的经 __imp_ 引用照样对）
    pub fn find(self: *const Dll, sym: []const u8) ?ShortImport {
        const hint = self.hints.get(sym) ?? return null;
        return .{ .dll = self.name, .name = sym, .hint, .by_ordinal = false, .code = true };
    }
};

// 映像里的节表：RVA 换成文件里的偏移
const Image = struct {
    data: []const u8,
    headers: usize, // 节表的开头
    count: usize,

    fn offset(self: Image, rva: u32) ?usize {
        for i in [0..self.count) {
            const h = self.headers + 40 * i;
            if (h + 40 > self.data.len) return null;
            const va = mem.int_at(u32, self.data, h + 12, .little);
            const size = #max(mem.int_at(u32, self.data, h + 8, .little), mem.int_at(u32, self.data, h + 16, .little));
            if (rva >= va and rva - va < size) {
                const at = (mem.int_at(u32, self.data, h + 20, .little) + (rva - va)) as usize;
                return if (at < self.data.len) at else null;
            }
        }
        return null;
    }
};

fn no_prefix(s: []const u8) []const u8 {
    if (s.len > 0 and (s[0] == '?' or s[0] == '@' or s[0] == '_')) return s[1..];
    return s;
}

// ---------------------------------------------------------------- 测试

fn header(name: []const u8, size: usize, out: []u8) void {
    mem.set(out, ' ');
    mem.copy(out, name);
    var digits: [10]u8 = undefined;
    var n = size;
    var k: usize = 10;
    while (true) {
        k -= 1;
        digits[k] = '0' + #trunc(u8, n % 10);
        n /= 10;
        if (n == 0) break;
    }
    mem.copy(out[48..], digits[k..]);
    out[58] = '`';
    out[59] = '\n';
}

test "归档：按符号找到成员，短导入记录解出 DLL 和导入名" {
    // 一个短导入记录：GetLastError，kernel32.dll，按名字、函数
    var imp: [20 + 13 + 13]u8 = undefined;
    mem.set(&imp, 0);
    mem.write(u16, imp[2..].ptr, 0xffff, .little);
    mem.write(u16, imp[6..].ptr, 0x8664, .little);
    mem.write(u32, imp[12..].ptr, 26, .little);
    mem.write(u16, imp[16..].ptr, 7, .little);
    mem.write(u16, imp[18..].ptr, 1 << 2, .little);
    mem.copy(imp[20..], "GetLastError");
    mem.copy(imp[33..], "kernel32.dll");
    // 符号表：两个符号都指向第二个成员
    const syms = "GetLastError\x00__imp_GetLastError\x00";
    var table: [4 + 8 + syms.len]u8 = undefined;
    mem.write(u32, table[0..].ptr, 2, .big);
    const member_at_off: u32 = 8 + 60 + table.len as u32 + (table.len as u32 & 1);
    mem.write(u32, table[4..].ptr, member_at_off, .big);
    mem.write(u32, table[8..].ptr, member_at_off, .big);
    mem.copy(table[12..], syms);
    var buf: [8 + 60 + table.len + 1 + 60 + imp.len]u8 = undefined;
    mem.set(&buf, '\n');
    mem.copy(&buf, "!<arch>\n");
    header("/", table.len, buf[8..68]);
    mem.copy(buf[68..], &table);
    const at = member_at_off as usize;
    header("kernel32.dll/", imp.len, buf[at .. at + 60]);
    mem.copy(buf[at + 60 ..], &imp);

    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const ar = Archive.parse(&arena, &buf) ?? return error.not_an_archive;
    const m = ar.member("__imp_GetLastError") ?? return error.missing;
    const si = short_import(m) ?? return error.not_short;
    try #expect(si.dll == "kernel32.dll" and si.name == "GetLastError" and si.hint == 7 and si.code and !si.by_ordinal);
    try #expect(ar.member("CreateFileW") == null);
    try #expect(Archive.parse(&arena, "not an archive") == null);
}

test "DLL 的导出表：本机的 kernel32 按名字导出 GetLastError，转发给 ntdll 的也认" {
    if (builtin.os != .windows) return;
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const root = (process.env_var(al, "SystemRoot") catch null) ?? return;
    const data = try io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{root}/System32/kernel32.dll"));
    const dll = Dll.parse(&arena, "kernel32.dll", data) ?? return error.no_exports;
    const si = dll.find("GetLastError") ?? return error.missing;
    try #expect(si.dll == "kernel32.dll" and si.name == "GetLastError" and si.code and !si.by_ordinal);
    try #expect(dll.find("AcquireSRWLockExclusive") != null); // 转发到 ntdll.RtlAcquireSRWLockExclusive
    try #expect(dll.find("NoSuchFunction") == null);
    try #expect(Dll.parse(&arena, "x.dll", "MZ not a pe") == null);
}
