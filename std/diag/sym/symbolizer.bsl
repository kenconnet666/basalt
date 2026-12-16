// 符号化：运行中的程序里的一个地址 → 帧（函数、文件、行，内联的展开成几帧）。
// 读程序自己的映像文件和它的调试信息：Windows 读 PE + PDB，Linux / 安卓读 ELF + DWARF；全是 basalt 写的（pe / pdb / elf / dwarf.bsl），
// 不用 DbgHelp、libbacktrace。第一次查才把文件读进来（整个读进内存；panic 的调用栈用，不求快）；
// 目前只认主程序的映像（动态库里的帧不符号化）。
//
// 查询给的是返回地址：内部减一，落在调用的那一行。

import builtin;
import std.sys.posix;
import std.core.mem;
import std.core.collections.{List};
import .frame.{Frame};
import .pe;
import .pdb.{Pdb};
import .elf;
import .dwarf.{Dwarf};
import .macho;

pub const Error = error{ no_image, no_debug_info, out_of_memory, failed };

const WinImage = struct { base: u64, image: pe.Pe, pdb: Pdb };
const ElfImage = struct { bias: u64, dw: Dwarf };

pub const Symbolizer = struct {
    a: mem.Allocator, // 读进来的文件（映像、PDB）放在这里，Symbolizer 活着就在
    win: ?WinImage = null,
    elf_img: ?ElfImage = null,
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
        if (self.elf_img) |*e| e.dw.deinit();
        for (self.files.items) |f| mem.free(self.a, f);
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
        if (self.failed) return false;
        const at = (pc as u64) -% 1;
        if (builtin.os == .windows) {
            const w = &self.win.?;
            if (at < w.base or at - w.base > 0xffffffff) return false; // 映像外面的地址（系统库、栈、堆）
            const rva = #trunc(u32, at - w.base);
            const spot = w.image.locate(rva) orelse return false;
            return w.pdb.lookup_frames(out, spot.isect, spot.off, frames) catch false;
        }
        const e = &self.elf_img.?;
        return e.dw.lookup(out, at -% e.bias, frames) catch false;
    }

    fn load(self: *Symbolizer) Error!void {
        if (posix.darwin) return self.load_macho(); // macOS：Mach-O，调试信息在 dsymutil 收进的 .dSYM 里
        const exe = os_read_exe(self.a) orelse return error.no_image;
        self.files.push(self.a, exe) catch return error.out_of_memory;
        if (builtin.os == .windows) {
            var image = pe.parse(self.a, exe) catch return error.no_image;
            if (!image.has_pdb) { image.deinit(self.a); return error.no_debug_info; };
            const bytes = os_read_file(self.a, image.pdb_path) orelse { image.deinit(self.a); return error.no_debug_info; };
            self.files.push(self.a, bytes) catch { image.deinit(self.a); return error.out_of_memory; };
            const db = Pdb.open(self.a, bytes) catch { image.deinit(self.a); return error.no_debug_info; };
            self.win = .{ .base = os_main_base() orelse { image.deinit(self.a); return error.no_image; }, .image, .pdb = db };
        } else {
            const img = elf.parse(exe) catch return error.no_image;
            const secs = img.dwarf_sections() catch return error.no_debug_info;
            const dw = Dwarf.open(self.a, secs) catch return error.no_debug_info;
            self.elf_img = .{ .bias = os_main_base() orelse return error.no_image, .dw };
        }
    }

    // macOS：可执行文件旁边的 <名字>.dSYM/Contents/Resources/DWARF/<名字>（Mach-O，DWARF 在 __DWARF 段里）；地址是链接时的，运行时加 dyld 给的 slide
    fn load_macho(self: *Symbolizer) Error!void {
        if (!posix.darwin) return error.no_image;
        const path = os_exe_path(self.a) orelse return error.no_image;
        self.files.push(self.a, path) catch return error.out_of_memory;
        var base: usize = path.len;
        while (base > 0 and path[base - 1] != '/') base -= 1;
        const dsym = mem.alloc(self.a, u8, path.len + 32 + (path.len - base)) catch return error.out_of_memory;
        var n: usize = 0;
        for (path) |c| {
            dsym[n] = c;
            n += 1;
        }
        for (".dSYM/Contents/Resources/DWARF/") |c| {
            dsym[n] = c;
            n += 1;
        }
        for (path[base..]) |c| {
            dsym[n] = c;
            n += 1;
        }
        const bytes = os_read_file(self.a, dsym[0..n]) orelse { mem.free(self.a, dsym); return error.no_debug_info; };
        self.files.push(self.a, bytes) catch { mem.free(self.a, dsym); return error.out_of_memory; };
        var img = macho.parse(self.a, bytes) catch { mem.free(self.a, dsym); return error.no_debug_info; };
        const failed_with: ?Error = finish: {
            const dw = Dwarf.open(self.a, img.dwarf_sections()) catch break :finish error.no_debug_info;
            self.elf_img = .{ .bias = os_main_base() orelse break :finish error.no_image, .dw }; // bias 在 macOS 上是 slide
            break :finish null;
        };
        img.deinit(self.a);
        mem.free(self.a, dsym);
        if (failed_with) |failure| return failure;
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
    const failed_with: ?anyerror = finish: {
        const fp: *fn () u64 = marker;
        // 给的是返回地址：函数开头 + 1 落在这个函数里
        #expect(sym.lookup(a, #int_from_ptr(fp) + 1, &frames)) catch |err| break :finish err;
        #expect(frames.items.len >= 1) catch |err| break :finish err;
        #expect(frames.items[0].func.contains("marker")) catch |err| break :finish err;
        #expect(frames.items[0].file.ends_with("symbolizer.bsl")) catch |err| break :finish err;
        #expect(frames.items[0].line != 0) catch |err| break :finish err;
        break :finish null;
    };
    frames.deinit(a);
    sym.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "符号化：整个映像里取样的地址都能查（坏地址不 panic）" {
    var arena = mem.Arena.init(mem.c_allocator());
    const a = arena.allocator();
    var sym = Symbolizer.init(mem.c_allocator());
    var frames: List(Frame) = .{};
    var base = os_main_base().?;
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
    for ([_]u64{ 0, 1, base -% 1, base +% 0xffffffff, base +% 0x100000000, base +% 0x7fffffffffff, 0xffffffffffffffff, 0x7ff800000000 }) |x| {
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
    const exe = os_read_exe(a).?;
    var image = pe.parse(a, exe) catch |err| { arena.deinit(); return err; };
    const bytes = os_read_file(a, image.pdb_path).?;
    var db = Pdb.open(a, bytes) catch |err| { image.deinit(a); arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        const fp: *fn () u64 = marker;
        const want = #int_from_ptr(fp) - os_main_base().?;
        // 函数名（带或不带包前缀）→ 地址
        const spot = (db.find_function("symbolizer.marker") catch |err| break :finish err).?;
        #expect(image.rva_of(spot.isect, spot.off).? == #trunc(u32, want)) catch |err| break :finish err;
        const spot2 = (db.find_function("marker") catch |err| break :finish err).?;
        #expect(spot2.off == spot.off) catch |err| break :finish err;
        #expect((db.find_function("no_such_function_here") catch |err| break :finish err) == null) catch |err| break :finish err;
        // 地址 → 行 → 地址：同一行的最低地址不比原来的高，查回来还是这一行
        const f = (db.lookup(a, spot.isect, spot.off + 1) catch |err| break :finish err).?;
        #expect(f.line != 0) catch |err| break :finish err;
        const back = (db.find_line("sym/symbolizer.bsl", f.line) catch |err| break :finish err).?;
        #expect(back.isect == spot.isect and back.off <= spot.off + 1) catch |err| break :finish err;
        const g = (db.lookup(a, back.isect, back.off) catch |err| break :finish err).?;
        #expect(g.line == f.line) catch |err| break :finish err;
        break :finish null;
    };
    db.deinit();
    image.deinit(a);
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "DWARF 反向：函数名和源文件行号找回地址（Linux，调试器下断点用）" {
    if (builtin.os == .windows or posix.darwin) return;
    var arena = mem.Arena.init(mem.c_allocator());
    const a = arena.allocator();
    const exe = os_read_exe(a).?;
    const img = elf.parse(exe) catch |err| { arena.deinit(); return err; };
    var dw = Dwarf.open(a, img.dwarf_sections() catch |err| { arena.deinit(); return err; }) catch |err| { arena.deinit(); return err; };
    const fp: *fn () u64 = marker;
    const bias = os_main_base().?;
    const want = #int_from_ptr(fp) - bias;
    const at = (dw.find_function("symbolizer.marker") catch |err| { dw.deinit(); arena.deinit(); return err; }).?;
    #expect(at == want) catch |err| { dw.deinit(); arena.deinit(); return err; };
    #expect((dw.find_function("marker") catch |err| { dw.deinit(); arena.deinit(); return err; }).? == want) catch |err| { dw.deinit(); arena.deinit(); return err; };
    #expect((dw.find_function("no_such_function_here") catch |err| { dw.deinit(); arena.deinit(); return err; }) == null) catch |err| { dw.deinit(); arena.deinit(); return err; };
    // 地址 → 行 → 地址
    var frames: List(Frame) = .{};
    const failed_with: ?anyerror = finish: {
        #expect(dw.lookup(a, at + 1, &frames) catch |err| break :finish err) catch |err| break :finish err;
        const line = frames.items[0].line;
        const back = (dw.find_line(a, "sym/symbolizer.bsl", line) catch |err| break :finish err).?;
        #expect(back <= at + 1) catch |err| break :finish err;
        frames.clear();
        #expect(dw.lookup(a, back, &frames) catch |err| break :finish err) catch |err| break :finish err;
        #expect(frames.items[0].line == line) catch |err| break :finish err;
        break :finish null;
    };
    frames.deinit(a);
    dw.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}
