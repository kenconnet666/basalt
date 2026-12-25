// Mach-O 符号的装入与刷新。与进程控制分开，非苹果宿主也可以用已有的映像与 dSYM 核对。
import std.core.mem;
import std.core.fmt;
import std.io;
import .debugserver as remote_protocol;
import ..sym.macho;
import ..sym.dwarf.{Dwarf};

pub fn load_macho(d: *Symbols, exe: []const u8, loaded: ?*const remote_protocol.LoadedImage) !void {
    const a = d.a;
    // 先找 dSYM。系统共享缓存里的库通常没有独立的调试文件，不应逐个读入整个映像。
    const path = fmt.alloc_print(a, $"{exe}.dSYM/Contents/Resources/DWARF/{io.path.file_name(exe)}");
    defer mem.free(a, path);
    const symbols = os_read_file(a, path) ?? return error.no_symbols;
    d.files.push(a, symbols);
    var dsym = macho.parse(a, symbols) catch return error.no_symbols;
    var keep = false; // 成功时交给 d.macho_image（符号表退回用）
    defer if (!keep) dsym.deinit(a);
    const bytes = os_read_file(a, exe) ?? return error.launch_failed;
    defer mem.free(a, bytes);
    var img = macho.parse(a, bytes) catch return error.launch_failed;
    defer img.deinit(a);
    if (!img.matches(&dsym) or img.text_size == 0) return error.no_symbols;
    d.macho_uuid = img.uuid;
    d.lo = img.text_vmaddr;
    d.hi = #checked_add(img.text_vmaddr, img.text_size) ?? return error.no_symbols;
    if (loaded != null) (try relocate_macho(d, loaded));
    d.dwarf = Dwarf.open(a, dsym.dwarf_sections()) catch return error.no_symbols;
    d.macho_image = dsym;
    keep = true;
}

// lo / hi 是进程里的半开区间，base 是把 DWARF 链接地址换成进程地址用的 slide。
pub fn relocate_macho(d: *Symbols, image: *const remote_protocol.LoadedImage) !void {
    if (image.load_address < d.lo or d.hi <= d.lo) return error.no_symbols;
    if ((image.library() or image.uuid.len != 0) and !image.matches(&d.macho_uuid)) return error.no_symbols;
    const hi = #checked_add(image.load_address, d.hi - d.lo) ?? return error.no_symbols;
    d.base = image.load_address - d.lo;
    d.lo = image.load_address;
    d.hi = hi;
}

fn still_loaded(lib: *const Symbols, loaded: []const remote_protocol.LoadedImage) bool {
    for *image in loaded {
        if (image.load_address == lib.lo and image.library() and image.matches(&lib.macho_uuid)) return true;
    }
    return false;
}

fn add_library(d: *Debugger, image: *const remote_protocol.LoadedImage) !void {
    for lib in d.libraries.items { if (lib.lo == image.load_address) return; }
    const a = mem.c_allocator();
    const lib = mem.create(a, Symbols);
    errdefer mem.destroy(a, lib);
    lib.* = .{ .a };
    errdefer lib.deinit();
    try load_macho(lib, image.pathname, image);
    d.libraries.push(d.a, lib);
}

pub fn refresh_macho(d: *Debugger, loaded: []const remote_protocol.LoadedImage) void {
    // 不完整的列表不能当成所有库都已卸载。先处理移除，再处理同一地址装入了另一份库。
    const main_image = remote_protocol.executable(loaded) ?? return;
    if (main_image.load_address != d.primary.lo) return;
    if (main_image.uuid.len != 0 and !main_image.matches(&d.primary.macho_uuid)) return;
    var i: usize = 0;
    while (i < d.libraries.items.len) {
        const lib = d.libraries.items[i];
        if (still_loaded(lib, loaded)) {
            i += 1;
            continue;
        }
        d.forget_range(lib.lo, lib.hi);
        _ = d.libraries.swap_remove(i);
        lib.deinit();
        mem.destroy(lib.a, lib);
    }
    for *image in loaded {
        if (image.library() and image.uuid.len != 0) add_library(d, image) catch continue;
    }
    d.eh_loaded = true;
}

import std.core.testing;
import ..sym.symbolizer_os.{os_read_file};

test "Mach-O：按 UUID 识别动态库，忽略残缺快照，移除同址换库的旧断点" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const raw =
        \\{"images":[
        \\  {"load_address":8192,"pathname":"/tmp/bridge.dylib","mach_header":{"filetype":6},"uuid":"00010203-0405-0607-0809-0A0B0C0D0E0F"},
        \\  {"load_address":4096,"mach_header":{"filetype":2}}
        \\]}
    ;
    const loaded = try remote_protocol.images(arena.allocator(), raw);
    const exe = remote_protocol.executable(loaded) ?? return error.no_symbols;
    try #expect(exe.load_address == 4096 and !exe.library());
    var d = Debugger{ .a, .primary = .{ .a, .lo = 4096, .hi = 8192 }, .done = true };
    defer d.deinit();
    const lib = mem.create(a, Symbols);
    lib.* = .{ .a, .lo = 0, .hi = 1024 };
    d.libraries.push(a, lib);
    for i in [0..16) { lib.macho_uuid[i] = i as u8; }
    try relocate_macho(lib, &loaded[0]);
    try #expect(lib.lo == 8192 and lib.hi == 9216 and lib.base == 8192);
    // 手工摆两个断点（没有进程可写）：断点、它落在哪、那里的断点指令三处都记上
    const spots = [_]u64{ 8192, 9216 };
    for addr, i in spots, [0..) {
        const id = (i + 1) as u32;
        d.bps.push(a, .{ .id, .addr, .inserted = false, .saved = 0 });
        d.points.push(a, .{ .id });
        d.places.push(a, .{ .id, .addr });
    }
    refresh_macho(&d, loaded);
    try #expect(d.libraries.items.len == 1 and d.bps.items.len == 2);
    refresh_macho(&d, &.{});
    try #expect(d.libraries.items.len == 1);
    var changed = loaded[0];
    changed.uuid = "00010203-0405-0607-0809-0a0b0c0d0e00";
    try #expect(!changed.matches(&lib.macho_uuid));
    changed.uuid = "00010203-0405-0607-0809-0a0b0c0d0e0f";
    try #expect(changed.matches(&lib.macho_uuid));
    changed.uuid = "broken";
    try #expect(!changed.matches(&lib.macho_uuid));
    changed.uuid = "00010203-0405-0607-0809-0a0b0c0d0e00";
    try #expect_error(error.no_symbols, relocate_macho(lib, &changed));
    refresh_macho(&d, &.{ changed, exe.* });
    try #expect(d.libraries.items.len == 0 and d.break_addr(1) == null and d.break_addr(2).! == 9216);
}
