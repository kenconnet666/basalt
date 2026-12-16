// Mach-O 符号的装入与刷新。与进程控制分开，非苹果宿主也可以用已有的映像与 dSYM 核对。
import std.core.mem;
import std.core.fmt;
import std.io;
import .debugserver as remote_protocol;
import .sym.macho;
import .sym.dwarf.{Dwarf};

pub fn load_macho(d: *Symbols, exe: []const u8, loaded: ?*const remote_protocol.LoadedImage) DebugError!void {
    const a = d.a;
    // 先找 dSYM。系统共享缓存里的库通常没有独立的调试文件，不应逐个读入整个映像。
    const path = fmt.alloc_print(a, $"{exe}.dSYM/Contents/Resources/DWARF/{io.path.file_name(exe)}") catch return error.out_of_memory;
    const symbols = os_read_file(a, path) orelse { mem.free(a, path); return error.no_symbols; };
    d.files.push(a, symbols) catch {
        mem.free(a, symbols);
        mem.free(a, path);
        return error.out_of_memory;
    };
    var dsym = macho.parse(a, symbols) catch { mem.free(a, path); return error.no_symbols; };
    const bytes = os_read_file(a, exe) orelse { dsym.deinit(a); mem.free(a, path); return error.launch_failed; };
    var img = macho.parse(a, bytes) catch { mem.free(a, bytes); dsym.deinit(a); mem.free(a, path); return error.launch_failed; };
    const failed_with: ?DebugError = finish: {
        if (!img.matches(&dsym) or img.text_size == 0) break :finish error.no_symbols;
        d.macho_uuid = img.uuid;
        d.lo = img.text_vmaddr;
        d.hi = #checked_add(img.text_vmaddr, img.text_size) orelse break :finish error.no_symbols;
        if (loaded) |image| (relocate_macho(d, image) catch |err| break :finish err);
        d.dwarf = Dwarf.open(a, dsym.dwarf_sections()) catch break :finish error.no_symbols;
        break :finish null;
    };
    img.deinit(a);
    mem.free(a, bytes);
    dsym.deinit(a);
    mem.free(a, path);
    if (failed_with) |failure| return failure;
}

// lo / hi 是进程里的半开区间，base 是把 DWARF 链接地址换成进程地址用的 slide。
pub fn relocate_macho(d: *Symbols, image: *const remote_protocol.LoadedImage) DebugError!void {
    if (image.load_address < d.lo or d.hi <= d.lo) return error.no_symbols;
    if ((image.library() or image.uuid.len != 0) and !image.matches(&d.macho_uuid)) return error.no_symbols;
    const hi = #checked_add(image.load_address, d.hi - d.lo) orelse return error.no_symbols;
    d.base = image.load_address - d.lo;
    d.lo = image.load_address;
    d.hi = hi;
}

fn still_loaded(lib: *const Symbols, loaded: []const remote_protocol.LoadedImage) bool {
    for (loaded) |*image| {
        if (image.load_address == lib.lo and image.library() and image.matches(&lib.macho_uuid)) return true;
    }
    return false;
}

fn add_library(d: *Debugger, image: *const remote_protocol.LoadedImage) DebugError!void {
    for (d.libraries.items) |lib| if (lib.lo == image.load_address) return;
    const a = mem.c_allocator();
    const lib = mem.create(a, Symbols) catch return error.out_of_memory;
    lib.* = .{ .a };
    load_macho(lib, image.pathname, image) catch |err| { lib.deinit(); mem.destroy(a, lib); return err; };
    d.libraries.push(d.a, lib) catch { lib.deinit(); mem.destroy(a, lib); return error.out_of_memory; };
}

pub fn refresh_macho(d: *Debugger, loaded: []const remote_protocol.LoadedImage) void {
    // 不完整的列表不能当成所有库都已卸载。先处理移除，再处理同一地址装入了另一份库。
    const main_image = remote_protocol.executable(loaded) orelse return;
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
    for (loaded) |*image| {
        if (image.library() and image.uuid.len != 0) add_library(d, image) catch continue;
    }
    d.eh_loaded = true;
}

import std.core.testing;

test "Mach-O：按 UUID 识别动态库，忽略残缺快照，移除同址换库的旧断点" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    const raw =
        \\{"images":[
        \\  {"load_address":8192,"pathname":"/tmp/bridge.dylib","mach_header":{"filetype":6},"uuid":"00010203-0405-0607-0809-0A0B0C0D0E0F"},
        \\  {"load_address":4096,"mach_header":{"filetype":2}}
        \\]}
    ;
    const loaded = remote_protocol.images(arena.allocator(), raw) catch |err| { arena.deinit(); return err; };
    const exe = remote_protocol.executable(loaded) orelse { arena.deinit(); return error.no_symbols; };
    #expect(exe.load_address == 4096 and !exe.library()) catch |err| { arena.deinit(); return err; };
    var d = Debugger{ .a, .primary = .{ .a, .lo = 4096, .hi = 8192 }, .done = true };
    const failed_with: ?anyerror = finish: {
        const lib = mem.create(a, Symbols) catch |err| break :finish err;
        lib.* = .{ .a, .lo = 0, .hi = 1024 };
        d.libraries.push(a, lib) catch |err| break :finish err;
        for (0..16) |i| lib.macho_uuid[i] = i as u8;
        relocate_macho(lib, &loaded[0]) catch |err| break :finish err;
        #expect(lib.lo == 8192 and lib.hi == 9216 and lib.base == 8192) catch |err| break :finish err;
        d.bps.push(a, .{ .id = 1, .addr = 8192, .inserted = false, .saved = 0 }) catch |err| break :finish err;
        d.bps.push(a, .{ .id = 2, .addr = 9216, .inserted = false, .saved = 0 }) catch |err| break :finish err;
        refresh_macho(&d, loaded);
        #expect(d.libraries.items.len == 1 and d.bps.items.len == 2) catch |err| break :finish err;
        refresh_macho(&d, &.{});
        #expect(d.libraries.items.len == 1) catch |err| break :finish err;
        var changed = loaded[0];
        changed.uuid = "00010203-0405-0607-0809-0a0b0c0d0e00";
        #expect(!changed.matches(&lib.macho_uuid)) catch |err| break :finish err;
        changed.uuid = "00010203-0405-0607-0809-0a0b0c0d0e0f";
        #expect(changed.matches(&lib.macho_uuid)) catch |err| break :finish err;
        changed.uuid = "broken";
        #expect(!changed.matches(&lib.macho_uuid)) catch |err| break :finish err;
        changed.uuid = "00010203-0405-0607-0809-0a0b0c0d0e00";
        #expect_error(error.no_symbols, relocate_macho(lib, &changed)) catch |err| break :finish err;
        refresh_macho(&d, &.{ changed, exe.* });
        #expect(d.libraries.items.len == 0 and d.break_addr(1) == null and d.break_addr(2).? == 9216) catch |err| break :finish err;
        break :finish null;
    };
    d.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}
