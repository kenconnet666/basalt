// 在快速后端接入前，用明确的指令样本隔离目标文件写出。对应 tests/debug/object.bsl。
import std.core.mem;
import std.core.fmt;
import std.core.testing;
import std.io;
import std.io.process;
import std.diag.sym.elf as reader;
import .x64;
import .elf;
import .coff;

fn sample(a: mem.Allocator, windows: bool, second: bool) !x64.Function {
    const arg: u8 = if (windows) 0x4d else 0x7d; // ecx / edi
    const base: u8 = if (windows) 0x41 else 0x47;
    const pass: u8 = if (windows) 0xc1 else 0xc7;
    const code = [_]u8{
        0x89, arg, 0xfc, // 保存参数
        0x8d, base, 3, 0x89, 0x45, 0xf8, // next = x +% 3
        0x85, 0xc0, 0x78, 7, // 负数跳到尾声
        0x89, pass, 0xe8, 0, 0, 0, 0, // 传入 next，外部函数的地址由链接器填写
    };
    const first: u32 = if (second) 10 else 4;
    const rows = [_]x64.Line{ .{ .offset = 0, .line = first }, .{ .offset = 3, .line = first + 1 }, .{ .offset = 9, .line = first + 2 }, .{ .offset = 13, .line = first + 3 } };
    const Parts = struct {
        const names = [_][]const u8{"object_external"};
        const calls = [_]x64.Call{.{ .offset = 15, .symbol = 0 }};
        const locals = [_]x64.Local{ .{ .name = "x", .slot = 4, .start = 3, .param = true }, .{ .name = "next", .slot = 8, .start = 9 } };
    };
    const cwd = try process.cwd(a);
    return .{ .name = if (second) "object_second" else "object_branch", .source = try fmt.alloc_print(a, $"{cwd}/tests/debug/object.bsl"), .body = try mem.dupe(a, u8, &code), .lines = try mem.dupe(a, x64.Line, &rows), .imports = &Parts.names, .calls = &Parts.calls, .locals = &Parts.locals };
}

test "目标文件写出：检查调用位移、符号下标、栈槽和行表边界" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var f = try sample(a, false, false);
    try f.validate();
    const invalid = [_]x64.Call{ .{ .offset = 16, .symbol = 0 }, .{ .offset = 15, .symbol = 1 }, .{ .offset = 11, .symbol = 0 } };
    for (invalid, 0..) |_, i| {
        f.calls = invalid[i .. i + 1];
        try #expect_error(error.invalid_object, f.validate());
    }
    const overlap = [_]x64.Call{ .{ .offset = 15, .symbol = 0 }, .{ .offset = 15, .symbol = 0 } };
    f.calls = &overlap;
    try #expect_error(error.invalid_object, f.validate());
    f.calls = overlap[0..1];
    const body = try mem.dupe(a, u8, f.body);
    body[16] = 1;
    f.body = body;
    try #expect_error(error.invalid_object, f.validate());
    f.calls = &.{};
    const bad = [_]x64.Local{.{ .name = "bad", .slot = 20, .start = 0 }};
    f.locals = &bad;
    try #expect_error(error.invalid_object, f.validate());
    f.locals = &.{};
    f.lines = f.lines[1..];
    try #expect_error(error.invalid_object, f.validate());
}

test "目标文件写出：分支、调用、调试位置和展开表" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try process.env_var(a, "BASALT_OBJECT_TEST_DIR");
    for (0..2) |i| {
        const f = try sample(a, false, i != 0);
        const bytes = try elf.encode(a, &f);
        const img = try reader.parse(bytes);
        try #expect(img.machine == 62 and img.is64);
        try #expect((try img.section(".text")) == try f.text(&arena, false));
        const call = try img.section(".rela.text");
        try #expect(call.len == 24 and mem.read(u64, call.ptr, .little) == 26 and mem.read(i64, call.ptr + 16, .little) == -4);
        try #expect((try img.section(".rela.eh_frame")).len == 24);
        try #expect((try img.section(".rela.debug_info")).len == 144);
        try #expect((try img.section(".rela.debug_line")).len == 24);
        const win = try sample(a, true, i != 0);
        const obj = try coff.encode(a, &win);
        try #expect(mem.read(u16, obj.ptr, .little) == 0x8664 and mem.read(u16, obj.ptr + 2, .little) == 5);
        try #expect(mem.read(u16, obj.ptr + 52, .little) == 1);
        const start = mem.read(u32, obj.ptr + 40, .little);
        try #expect(obj[start .. start + win.size()] == try win.text(&arena, true));
        if (dir) |d| {
            try io.write_file(io.blocking(), try fmt.alloc_print(a, $"{d}/{f.name}.o"), bytes);
            try io.write_file(io.blocking(), try fmt.alloc_print(a, $"{d}/{f.name}.obj"), obj);
        }
    }
}
