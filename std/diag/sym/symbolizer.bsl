// 符号化：运行中的程序里的一个地址 → 帧（函数、文件、行，内联的展开成几帧）。
// 读程序自己的映像文件和它的调试信息：Windows 读 PE + PDB，Linux / 安卓读 ELF + DWARF；全是 basalt 写的（pe / pdb / elf / dwarf.bsl），
// 不用 DbgHelp、libbacktrace。第一次查才把文件读进来（整个读进内存；panic 的调用栈用，不求快）；
// Linux 和安卓还按加载器的可执行段解析共享库。主程序和共享库均优先 DWARF，其次查 ELF 符号表。
//
// 查询给的是返回地址：内部减一，落在调用的那一行。

import builtin;
import std.sys.posix;
import std.core.mem;
import std.core.hash.{crc32};
import std.core.collections.{List};
import .frame.{Frame};
import .pe;
import .pdb.{Pdb};
import .elf;
import .dwarf.{Dwarf};
import .macho;

pub const Error = error{ no_image, no_debug_info, out_of_memory, failed };

const WinImage = struct { base: u64, image: pe.Pe, pdb: Pdb };
// 只缓存最后命中的一个共享映像。必须先从当前加载表找到地址；卸载或重载后即使复用原地址也重新读。
pub const Mapping = struct {
    path: []const u8,
    bias: u64,
    adds: u64 = 0,
    subs: u64 = 0,

    fn same(self: Mapping, other: Mapping) bool {
        return self.adds != 0 and self.adds == other.adds and self.subs == other.subs and
            self.bias == other.bias and self.path == other.path;
    }
};

const ElfImage = struct {
    bias: u64,
    dw: ?Dwarf,
    image: ?elf.Elf = null, // macOS 的 dSYM 只用 DWARF
    separate: []u8 = &.{},
    compressed: bool = false,

    fn open(a: mem.Allocator, bytes: []const u8, bias: u64, path: ?[]const u8) ?ElfImage {
        const img = elf.parse(bytes) catch return null;
        // 缺少调试信息的映像仍可独立读取 ELF 函数符号。
        var result = ElfImage{ .bias, .image = img, .dw = null };
        result.dw = result.read_dwarf(a, &img);
        if (result.dw == null) result.load_debug(a, path);
        return result;
    }

    fn read_dwarf(self: *ElfImage, a: mem.Allocator, image: *const elf.Elf) ?Dwarf {
        const sections = image.dwarf_sections() catch |err| {
            if (err == error.unsupported) self.compressed = true;
            return null;
        };
        if (sections.info.len == 0) {
            if ((image.section(".zdebug_info") catch "").len != 0) self.compressed = true;
            return null;
        }
        return Dwarf.open(a, sections) catch null;
    }

    // 只接受和映像相符的独立文件，调试段借用的字节一直保留到 deinit。
    fn try_debug(self: *ElfImage, a: mem.Allocator, file: []const u8, checksum: ?u32, id: []const u8) bool {
        const bytes = os_read_file(a, file);
        if (bytes == null) return false;
        const orig = &self.image.!;
        const debug = elf.parse(bytes) catch { mem.free(a, bytes); return false; };
        if (debug.machine != orig.machine or debug.is64 != orig.is64 or debug.order != orig.order or
            (checksum != null and crc32(bytes) != checksum.!) or (id.len != 0 and debug.build_id() != id)) {
                mem.free(a, bytes);
                return false;
            }
        const found_dw = self.read_dwarf(a, &debug);
        if (found_dw == null) { mem.free(a, bytes); return false; }
        self.dw = found_dw;
        self.separate = bytes;
        return true;
    }

    fn load_debug(self: *ElfImage, a: mem.Allocator, path: ?[]const u8) void {
        const img = &self.image.!;
        const link = img.debug_link();
        if (link != null) {
            const owned: ?[]u8 = if (path == null) os_exe_path(a) else null;
            const filename: []const u8 = if (owned != null) owned else path orelse "";
            var start = filename.len;
            while (start > 0 and filename[start - 1] != '/') start -= 1;
            const dir = filename[0..start];
            var candidate: List(u8) = .{};
            for prefix in ([_][]const u8{ "", ".debug/", "/usr/lib/debug" }) {
                if (filename.len == 0) break;
                candidate.clear();
                if (prefix == "/usr/lib/debug") {
                    if (filename[0] != '/') continue;
                    candidate.append_slice(a, prefix) catch break;
                }
                candidate.append_slice(a, dir) catch break;
                if (prefix == ".debug/") candidate.append_slice(a, prefix) catch break;
                candidate.append_slice(a, link.name) catch break;
                if (self.try_debug(a, candidate.items, link.crc, "")) break;
            }
            candidate.deinit(a);
            if (owned != null) mem.free(a, owned);
            if (self.dw != null) return;
        }
        const id = img.build_id();
        if (id.len == 0) return;
        var path_buf: [160]u8 = undefined;
        const debug_path = elf.debug_path(&path_buf, id);
        if (debug_path == null) return;
        _ = self.try_debug(a, debug_path, null, id);
    }

    fn deinit(self: *ElfImage, a: mem.Allocator) void {
        if (self.dw) |*dw| dw.deinit();
        mem.free(a, self.separate);
    }

    fn lookup(self: *const ElfImage, out: mem.Allocator, at: u64, frames: *List(Frame)) bool {
        const relative = at -% self.bias;
        if (self.image) |*image| if (!image.contains_code(relative)) return false;
        const begin = frames.items.len;
        if (self.dw) |*dw| {
            if (dw.lookup(out, relative, frames) catch false) {
                if (frames.items.len > begin and frames.items[begin].func.len == 0) {
                    if (self.image) |*image| {
                        if (image.function_at(relative)) |name| frames.items[begin].func = mem.dupe(out, u8, name) catch return true;
                    }
                }
                return true;
            }
            frames.items = frames.items[0..begin];
        }
        // 压缩的 DWARF 仍交给平台后备，避免只返回函数名而遮住它能恢复的源码行。
        if (self.compressed) return false;
        const img = self.image;
        if (img == null) return false;
        const name = img.function_at(relative);
        if (name == null) return false;
        const owned = mem.dupe(out, u8, name) catch return false;
        frames.push(out, .{ .func = owned }) catch {
            mem.free(out, owned);
            return false;
        };
        return true;
    }
};

const Shared = struct {
    mapping: Mapping,
    bytes: []u8,
    loaded: ElfImage,

    fn deinit(self: *Shared, a: mem.Allocator) void {
        self.loaded.deinit(a);
        mem.free(a, self.bytes);
        mem.free(a, self.mapping.path);
    }
};

pub const Symbolizer = struct {
    a: mem.Allocator, // 读进来的文件（映像、PDB）放在这里，Symbolizer 活着就在
    win: ?WinImage = null,
    elf_img: ?ElfImage = null,
    shared: ?Shared = null,
    loaded: bool = false,
    failed: bool = false,
    files: List([]u8) = .{}, // 读进来的文件字节（Pdb / Dwarf 指着它们）

    pub fn init(a: mem.Allocator) Symbolizer {
        return .{ .a };
    }

    pub fn deinit(self: *Symbolizer) void {
        if (self.win) |*w| {
            w.pdb.deinit();
            w.image.deinit(self.a);
        }
        if (self.elf_img) |*e| e.deinit(self.a);
        if (self.shared) |*s| s.deinit(self.a);
        for f in self.files.items { mem.free(self.a, f); }
        self.files.deinit(self.a);
    }

    // 地址 pc（返回地址）的帧追加进 frames（最里面的在前），字符串从 out 分配。查得到是 true
    pub fn lookup(self: *Symbolizer, out: mem.Allocator, pc: usize, frames: *List(Frame)) bool {
        if (!self.loaded and !self.failed) {
            self.load() catch {
                self.failed = true;
            };
            self.loaded = !self.failed;
        }
        if (pc == 0) return false;
        const at = (pc as u64) - 1;
        if (builtin.os == .windows) {
            if (self.failed) return false;
            const w = &self.win.!;
            if (at < w.base or at - w.base > 0xffffffff) return false; // 映像外面的地址（系统库、栈、堆）
            const rva = #trunc(u32, at - w.base);
            const spot = w.image.locate(rva);
            if (spot == null) return false;
            return w.pdb.lookup_frames(out, spot.isect, spot.off, frames) catch false;
        }
        if (self.elf_img) |*img| {
            if (img.lookup(out, at, frames)) return true;
        }
        return self.lookup_shared(out, at, frames);
    }

    fn lookup_shared(self: *Symbolizer, out: mem.Allocator, at: u64, frames: *List(Frame)) bool {
        if (builtin.os == .windows or posix.darwin) return false;
        // 诊断可能运行在很小的协程栈上，路径缓冲放在堆上。
        const buf = mem.alloc(self.a, u8, 4096) catch return false;
        const found_mapped = os_shared_image(at, buf);
        if (found_mapped == null) { mem.free(self.a, buf); return false; }
        var mapped = found_mapped;
        if (self.shared) |*cached| {
            if (cached.mapping.same(mapped)) {
                mem.free(self.a, buf);
                return cached.loaded.lookup(out, at, frames);
            }
        }
        const path = mem.dupe(self.a, u8, mapped.path) catch { mem.free(self.a, buf); return false; };
        mem.free(self.a, buf);
        mapped.path = path;
        const bytes = os_read_file(self.a, path);
        if (bytes == null) { mem.free(self.a, path); return false; }
        const loaded = ElfImage.open(self.a, bytes, mapped.bias, path);
        if (loaded == null) {
            mem.free(self.a, bytes);
            mem.free(self.a, path);
            return false;
        }
        if (self.shared) |*cached| cached.deinit(self.a);
        self.shared = .{ .mapping = mapped, .bytes, .loaded };
        return self.shared.!.loaded.lookup(out, at, frames);
    }

    fn load(self: *Symbolizer) !void {
        if (posix.darwin) return self.load_macho(); // macOS：Mach-O，调试信息在 dsymutil 收进的 .dSYM 里
        const exe = os_read_exe(self.a);
        if (exe == null) return error.no_image;
        self.files.push(self.a, exe) catch { mem.free(self.a, exe); return error.out_of_memory; };
        if (builtin.os == .windows) {
            var image = pe.parse(self.a, exe) catch return error.no_image;
            if (!image.has_pdb) { image.deinit(self.a); return error.no_debug_info; };
            const bytes = os_read_file(self.a, image.pdb_path);
            if (bytes == null) { image.deinit(self.a); return error.no_debug_info; }
            self.files.push(self.a, bytes) catch { mem.free(self.a, bytes); image.deinit(self.a); return error.out_of_memory; };
            const base = os_main_base();
            if (base == null) { image.deinit(self.a); return error.no_image; }
            const db = Pdb.open(self.a, bytes) catch { image.deinit(self.a); return error.no_debug_info; };
            self.win = .{ .base, .image, .pdb = db };
        } else {
            const bias = os_main_base();
            if (bias == null) return error.no_image;
            const found_elf_img = ElfImage.open(self.a, exe, bias, null);
            if (found_elf_img == null) return error.no_image;
            self.elf_img = found_elf_img;
        }
    }

    // macOS：可执行文件旁边的 <名字>.dSYM/Contents/Resources/DWARF/<名字>（Mach-O，DWARF 在 __DWARF 段里）；地址是链接时的，运行时加 dyld 给的 slide
    fn load_macho(self: *Symbolizer) !void {
        if (!posix.darwin) return error.no_image;
        const path = os_exe_path(self.a);
        if (path == null) return error.no_image;
        self.files.push(self.a, path) catch { mem.free(self.a, path); return error.out_of_memory; };
        var base: usize = path.len;
        while (base > 0 and path[base - 1] != '/') base -= 1;
        const dsym = mem.alloc(self.a, u8, path.len + 32 + (path.len - base)) catch return error.out_of_memory;
        var n: usize = 0;
        for c in path {
            dsym[n] = c;
            n += 1;
        }
        for c in ".dSYM/Contents/Resources/DWARF/" {
            dsym[n] = c;
            n += 1;
        }
        for c in path[base..] {
            dsym[n] = c;
            n += 1;
        }
        const bytes = os_read_file(self.a, dsym[0..n]);
        if (bytes == null) { mem.free(self.a, dsym); return error.no_debug_info; }
        self.files.push(self.a, bytes) catch { mem.free(self.a, bytes); mem.free(self.a, dsym); return error.out_of_memory; };
        var img = macho.parse(self.a, bytes) catch { mem.free(self.a, dsym); return error.no_debug_info; };
        const run_load_macho: Fn() !void = || => {
            const dw = Dwarf.open(self.a, img.dwarf_sections()) catch return error.no_debug_info;
            self.elf_img = .{ .bias = os_main_base() orelse return error.no_image, .dw }; // bias 在 macOS 上是 slide
        };
        const result = run_load_macho();
        img.deinit(self.a);
        mem.free(self.a, dsym);
        return result;
    }
};

// ---------------------------------------------------------------- 测试

// 有些 64 位 C ABI 要扩展 u32 返回值，*fn 会指向 .cfn 转接函数。
// 用 u64 让指针和 DWARF 都指向同一个函数入口。
@inline(.never)
fn marker() u64 {
    return 7;
}

test "符号化：自己的一个函数的地址查出函数名、源文件和行（两个平台同一份）" {
    var arena = mem.Arena.init(mem.c_allocator());
    const a = arena.allocator();
    var sym = Symbolizer.init(mem.c_allocator());
    var frames: List(Frame) = .{};
    const run_checks: Fn() !void = || => {
        const fp: *fn () u64 = marker;
        // 给的是返回地址：函数开头 + 1 落在这个函数里
        try #expect(sym.lookup(a, #int_from_ptr(fp) + 1, &frames));
        try #expect(frames.items.len >= 1);
        try #expect(frames.items[0].func.contains("marker"));
        try #expect(frames.items[0].file.ends_with("symbolizer.bsl"));
        try #expect(frames.items[0].line != 0);
    };
    const result = run_checks();
    frames.deinit(a);
    sym.deinit();
    arena.deinit();
    return result;
}

test "符号化：整个映像里取样的地址都能查（坏地址不 panic）" {
    var arena = mem.Arena.init(mem.c_allocator());
    const a = arena.allocator();
    var sym = Symbolizer.init(mem.c_allocator());
    var frames: List(Frame) = .{};
    var base = os_main_base().!;
    if (posix.darwin) { // macOS 的 os_main_base 是 slide，映像的开头是 0x100000000 + slide（arm64 / x86_64 的可执行文件的默认地址）
        const fp: *fn () u64 = marker;
        base = (#int_from_ptr(fp) & ~(0xfff as u64)) - 0x80000;
    }
    var found: usize = 0;
    var i: u64 = 0;
    while (i < 3 * 1024 * 1024) : (i += 4093) {
        frames.clear();
        if (sym.lookup(a, (base + i) as usize, &frames)) found += 1;
    }
    #expect(found > 10) catch |err| { frames.deinit(a); sym.deinit(); arena.deinit(); return err; };
    // 映像外面的、边界上的地址
    for x in ([_]u64{ 0, 1, base -% 1, base +% 0xffffffff, base +% 0x100000000, base +% 0x7fffffffffff, 0xffffffffffffffff, 0x7ff800000000 }) {
        frames.clear();
        _ = sym.lookup(a, x as usize, &frames);
    }
    frames.deinit(a);
    sym.deinit();
    arena.deinit();
}

test "PDB 反向：函数名和源文件行号找回地址（Windows，调试器下断点用）" {
    if (builtin.os != .windows) return;
    var arena = mem.Arena.init(mem.c_allocator());
    const a = arena.allocator();
    const exe = os_read_exe(a).!;
    var image = pe.parse(a, exe) catch |err| { arena.deinit(); return err; };
    const bytes = os_read_file(a, image.pdb_path).!;
    var db = Pdb.open(a, bytes) catch |err| { image.deinit(a); arena.deinit(); return err; };
    const run_checks: Fn() !void = || => {
        const fp: *fn () u64 = marker;
        const want = #int_from_ptr(fp) - os_main_base().!;
        // 函数名（带或不带包前缀）→ 地址
        const spot = (try db.find_function("symbolizer.marker")).!;
        try #expect(image.rva_of(spot.isect, spot.off).! == #trunc(u32, want));
        const spot2 = (try db.find_function("marker")).!;
        try #expect(spot2.off == spot.off);
        try #expect((try db.find_function("no_such_function_here")) == null);
        // 地址 → 行 → 地址：同一行的最低地址不比原来的高，查回来还是这一行
        const f = (try db.lookup(a, spot.isect, spot.off + 1)).!;
        try #expect(f.line != 0);
        const back = (try db.find_line("sym/symbolizer.bsl", f.line)).!;
        try #expect(back.isect == spot.isect and back.off <= spot.off + 1);
        const g = (try db.lookup(a, back.isect, back.off)).!;
        try #expect(g.line == f.line);
    };
    const result = run_checks();
    db.deinit();
    image.deinit(a);
    arena.deinit();
    return result;
}

test "DWARF 反向：函数名和源文件行号找回地址（Linux，调试器下断点用）" {
    if (builtin.os == .windows or posix.darwin) return;
    var arena = mem.Arena.init(mem.c_allocator());
    const a = arena.allocator();
    const exe = os_read_exe(a).!;
    const img = elf.parse(exe) catch |err| { arena.deinit(); return err; };
    var dw = Dwarf.open(a, img.dwarf_sections() catch |err| { arena.deinit(); return err; }) catch |err| { arena.deinit(); return err; };
    const fp: *fn () u64 = marker;
    const bias = os_main_base().!;
    const want = #int_from_ptr(fp) - bias;
    const at = (dw.find_function("symbolizer.marker") catch |err| { dw.deinit(); arena.deinit(); return err; }).!;
    #expect(at == want) catch |err| { dw.deinit(); arena.deinit(); return err; };
    #expect((dw.find_function("marker") catch |err| { dw.deinit(); arena.deinit(); return err; }).! == want) catch |err| { dw.deinit(); arena.deinit(); return err; };
    #expect((dw.find_function("no_such_function_here") catch |err| { dw.deinit(); arena.deinit(); return err; }) == null) catch |err| { dw.deinit(); arena.deinit(); return err; };
    // 地址 → 行 → 地址
    var frames: List(Frame) = .{};
    const run_checks: Fn() !void = || => {
        try #expect(try dw.lookup(a, at + 1, &frames));
        const line = frames.items[0].line;
        const back = (try dw.find_line(a, "sym/symbolizer.bsl", line)).!;
        try #expect(back <= at + 1);
        frames.clear();
        try #expect(try dw.lookup(a, back, &frames));
        try #expect(frames.items[0].line == line);
    };
    const result = run_checks();
    frames.deinit(a);
    dw.deinit();
    arena.deinit();
    return result;
}
