//*
一个产物里谁占多大：各节、每个函数（`basalt size`，同 bloaty、cargo-bloat）。只读文件，不用跑它，别的系统的产物也能看。

    var s = try sizes.read(a, "app.exe");      // PE 照 RSDS 找 .pdb，ELF 读自己的 DWARF，Mach-O 读旁边的 .dSYM
    for f in s.functions { … f.name、f.size }   // 从大到小；链接时合成一份的（内容一样的函数）只算一次

函数的大小是机器码的，从调试信息来：没有调试信息的（系统库的静态部分、汇编写的）不在里面，code 减去它们的和就是说不清的那部分。
*//
import std.core.fmt;
import std.core.mem;
import std.core.collections.{RawList};
import std.io;
import .pe;
import .pdb.{Pdb};
import .elf;
import .macho;
import .dwarf.{Dwarf};

pub const Part = struct { name: []const u8, size: u64, code: bool = false }; // 一节，在文件里占的
pub const Function = struct { name: []const u8, size: u64, at: u64 = 0 };

pub const Sizes = struct {
    arena: mem.Arena,
    file: u64 = 0, // 整个文件
    code: u64 = 0, // 放代码的几节
    parts: []const Part = &.{}, // 从大到小
    functions: []const Function = &.{},

    pub fn deinit(self: *Sizes) void {
        self.arena.deinit();
    }
};

pub fn read(a: mem.Allocator, path: []const u8) !Sizes {
    var out = Sizes{ .arena = mem.Arena.init(a) };
    errdefer out.deinit();
    const k = out.arena.allocator();
    var tmp = mem.Arena.init(a);
    defer tmp.deinit();
    const t = tmp.allocator();
    const data = try io.read_file(io.blocking(), t, path);
    out.file = data.len as u64;
    @allow(.deinit) // 在区里
    var parts: RawList(Part) = .{};
    @allow(.deinit)
    var all: RawList(Function) = .{};
    if (data.starts_with("MZ")) {
        @allow(.deinit) // 在区里
        const image = try pe.parse(t, data);
        for s in image.sections {
            const name = mem.cstr_at(&s.name, 0);
            parts.push(k, .{ .name = mem.dupe(k, u8, name), .size = s.raw_size as u64, .code = name == ".text" });
        }
        try of_pdb(t, k, path, &image, &all);
    } else if (data.starts_with("\x7fELF")) {
        const image = try elf.parse(data);
        try image.each_section(|name, size, code| => {
            parts.push(k, .{ .name = mem.dupe(k, u8, name), .size, .code });
        });
        @allow(.deinit)
        var owned: RawList([]u8) = .{};
        try of_dwarf(t, k, try image.dwarf_sections(t, &owned), &all);
    } else {
        @allow(.deinit) // 同上
        const image = try macho.parse(t, data);
        for s in image.sections {
            const name = mem.cstr_at(&s.name, 0);
            parts.push(k, .{ .name = mem.dupe(k, u8, name), .size = s.size, .code = name == "__text" });
        }
        const side = fmt.alloc_print(t, $"{path}.dSYM/Contents/Resources/DWARF/{io.path.file_name(path)}");
        const debug = io.read_file(io.blocking(), t, side) catch return error.no_debug_info;
        try of_dwarf(t, k, (try macho.parse(t, debug)).dwarf_sections(), &all);
    }
    for x in parts.items { if (x.code) out.code += x.size; }
    parts.items.sort_by(|x, y| => x.size > y.size);
    out.parts = parts.items;
    out.functions = once_each(all.items);
    return out;
}

// 同一处的只留一个（内容一样的函数链接时合成一份，几个名字指着它），从大到小排
fn once_each(all: []Function) []const Function {
    all.sort_by(|x, y| => x.at < y.at or (x.at == y.at and x.size > y.size));
    var n: usize = 0;
    for x in all {
        if (x.size == 0 or (n != 0 and all[n - 1].at == x.at)) continue;
        all[n] = x;
        n += 1;
    }
    const kept = all[0..n];
    kept.sort_by(|x, y| => x.size > y.size or (x.size == y.size and x.at < y.at));
    return kept;
}

fn of_pdb(t: mem.Allocator, k: mem.Allocator, path: []const u8, image: *const pe.Pe, out: *RawList(Function)) !void {
    if (!image.has_pdb) return error.no_debug_info;
    // 旁边的（产物拷到别处、改了名），再按链接时写下的路径；要是同一次链接的
    const names = [_][]const u8{
        io.path.sibling(t, path, io.path.file_name(image.pdb_path)),
        io.path.sibling(t, path, fmt.alloc_print(t, $"{io.path.stem(path)}.pdb")), image.pdb_path
    };
    var stale = false;
    for name in names {
        const data = io.read_file(io.blocking(), t, name) catch continue;
        var p = try Pdb.open(t, data);
        defer p.deinit();
        if (p.guid[0..].eql(image.guid[0..])) return from_pdb(k, &p, image, out);
        stale = true;
    }
    return if (stale) error.other_debug_info else error.no_debug_info;
}

fn from_pdb(k: mem.Allocator, p: *const Pdb, image: *const pe.Pe, out: *RawList(Function)) !void {
    try p.each_function(|name, spot, size| => {
        const at = image.rva_of(spot.isect, spot.off) ?? return;
        out.push(k, .{ .name = mem.dupe(k, u8, name), .size = size as u64, .at = at as u64 });
    });
}

fn of_dwarf(t: mem.Allocator, k: mem.Allocator, from: dwarf.Sections, out: *RawList(Function)) !void {
    if (from.info.len == 0) return error.no_debug_info;
    var d = try Dwarf.open(t, from);
    defer d.deinit();
    try d.each_function(|name, at, size| => {
        if (at != 0) out.push(k, .{ .name = mem.dupe(k, u8, name), .size, .at }); // 0：链接时去掉了的
    });
}

import .dwarf;
import std.core.testing;
import std.io.process;

@inline(.never)
fn known_function(x: u32) u32 {
    return #black_box(x) *% 0x9e37_79b9 ^ #black_box(x) >> 3;
}

test "产物的大小：读测试程序自己，认得出这里的函数，几节加起来不比文件大，函数加起来不比代码大" {
    const a = testing.allocator();
    _ = known_function(3);
    const me = (try process.exe_path(a)).!;
    defer mem.free(a, me);
    var s = try read(a, me);
    defer s.deinit();
    var sum: u64 = 0;
    var found = false;
    for f, i in s.functions, [0..) {
        sum += f.size;
        found = found or f.name.ends_with("sizes.known_function");
        try #expect(i == 0 or s.functions[i - 1].size >= f.size);
    }
    var held: u64 = 0;
    for p in s.parts { held += p.size; }
    try #expect(found and s.code > 0 and sum <= s.code and held <= s.file);
}
