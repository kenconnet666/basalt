// 在快速后端接入前，用明确的指令样本隔离目标文件写出。对应 tests/debug/object.bsl。
import std.core.mem;
import std.core.fmt;
import std.core.testing;
import std.io;
import std.io.process;
import std.diag.sym.elf as reader;
import std.diag.sym.frame.{Block};
import .x64;
import .elf;
import .coff;

fn sample(a: mem.Allocator, windows: bool, second: bool) !x64.Function {
    const base: u8 = if (windows) 0x41 else 0x47;
    const pass: u8 = if (windows) 0xc1 else 0xc7;
    const code = [_]u8{
        0x8d, base, 3, 0x89, 0x45, 0xf8, // next = x +% 3
        0x85, 0xc0, 0x78, 7, // 负数跳到尾声
        0x89, pass, 0xe8, 0, 0, 0, 0, // 传入 next，外部函数的地址由链接器填写
    };
    const first: u32 = if (second) 10 else 4;
    const rows = [_]x64.Line{ .{ .offset = 0, .line = first + 1 }, .{ .offset = 6, .line = first + 2 }, .{ .offset = 10, .line = first + 3 } };
    const Parts = struct {
        const names = [_][]const u8{"object_external"};
        const calls = [_]x64.Call{.{ .offset = 12, .symbol = 0 }};
        const locals = [_]x64.Local{ .{ .name = "x", .slot = 4, .param = true }, .{ .name = "next", .slot = 8, .start = 6 } };
    };
    const cwd = try process.cwd(a);
    return .{ .name = if (second) "object_second" else "object_branch", .line = first, .source = try fmt.alloc_print(a, $"{cwd}/tests/debug/object.bsl"), .body = try mem.dupe(a, u8, &code), .lines = try mem.dupe(a, x64.Line, &rows), .imports = &Parts.names, .calls = &Parts.calls, .locals = &Parts.locals };
}

// 同一个函数同时经过窄整数、扩展寄存器和栈上传参。正文只使用帧槽，不假定入参寄存器仍然有效。
fn mixed(arena: *mem.Arena) !x64.Function {
    const params = [_]x64.Local{
        .{ .name = "small", .ty = .i8, .slot = 1, .param = true },
        .{ .name = "digit", .ty = .u8, .slot = 2, .param = true },
        .{ .name = "delta", .ty = .i16, .slot = 4, .param = true },
        .{ .name = "count", .ty = .u16, .slot = 6, .param = true },
        .{ .name = "offset", .ty = .i32, .slot = 12, .param = true },
        .{ .name = "mask", .ty = .u32, .slot = 16, .param = true },
        .{ .name = "big", .ty = .i64, .slot = 24, .param = true },
        .{ .name = "wide", .ty = .u64, .slot = 32, .param = true },
    };
    var vars = arena.list(x64.Local);
    try vars.append_slice(&params);
    var code = x64.Bytes.init(arena);
    try code.add(&.{ 0x45, 0x31, 0xd2 }); // xor r10d, r10d
    for (params) |v| {
        try v.load_rax(&code);
        try code.add(&.{ 0x49, 0x01, 0xc2 }); // add r10, rax
    }
    try code.add(&.{ 0x4c, 0x89, 0x55, 0xd8 }); // [rbp-40] = r10
    const done = code.pos();
    try vars.push(.{ .name = "total", .ty = .i64, .slot = 40, .start = done });
    try code.add(&.{ 0x4c, 0x89, 0xd0, 0x48, 0x83, 0xf0, 85 });
    const rows = [_]x64.Line{ .{ .offset = 0, .line = 17 }, .{ .offset = done, .line = 18 } };
    const a = arena.allocator();
    const cwd = try process.cwd(a);
    return .{ .name = "object_mix", .line = 16, .result = .u64, .source = try fmt.alloc_print(a, $"{cwd}/tests/debug/object.bsl"), .body = code.data(), .lines = try mem.dupe(a, x64.Line, &rows), .locals = vars.items() };
}

test "目标文件写出：八种整数、栈参数与变长栈帧" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const f = try mixed(&arena);
    const sysv = try f.layout(&arena, false);
    const win = try f.layout(&arena, true);
    try #expect(sysv.stack == 48 and win.stack == 80 and win.params == 8);
    try #expect(win.body_at > sysv.body_at);
    const bytes = try elf.encode(a, &f);
    const obj = try coff.encode(a, &f);
    if (try process.env_var(a, "BASALT_OBJECT_TEST_DIR")) |dir| {
        try io.write_file(io.blocking(), try fmt.alloc_print(a, $"{dir}/{f.name}.o"), bytes);
        try io.write_file(io.blocking(), try fmt.alloc_print(a, $"{dir}/{f.name}.obj"), obj);
    }
}

// 同级块复用 [rbp-12]。内部块结束后，调试器必须继续解析后面的同级块。
fn scoped(a: mem.Allocator) !x64.Function {
    const Data = struct {
        const body = [_]u8{
            0x8b, 0x45, 0xfc, 0x89, 0x45, 0xf8, // result = seed
            0x83, 0xc0, 1, 0x89, 0x45, 0xf4, // first = seed +% 1
            0x83, 0xc0, 4, 0x89, 0x45, 0xf0, // child = first +% 4
            0x01, 0x45, 0xf8, // result +%= child
            0x8b, 0x45, 0xfc, 0x83, 0xe8, 2, 0x89, 0x45, 0xf4, // second = seed -% 2
            0x29, 0x45, 0xf8, // result -%= second
            0x8b, 0x45, 0xf8, // return result
        };
        const rows = [_]x64.Line{
            .{ .offset = 0, .line = 22 }, .{ .offset = 6, .line = 24 },
            .{ .offset = 12, .line = 26 }, .{ .offset = 18, .line = 27 },
            .{ .offset = 21, .line = 31 }, .{ .offset = 30, .line = 32 },
            .{ .offset = 33, .line = 34 },
        };
        const blocks = [_]Block{
            .{ .begin = 6, .end = 21 },
            .{ .parent = 1, .begin = 12, .end = 21 },
            .{ .begin = 21, .end = 33 },
        };
        const locals = [_]x64.Local{
            .{ .name = "seed", .slot = 4, .param = true },
            .{ .name = "result", .slot = 8, .start = 6 },
            .{ .name = "first", .slot = 12, .start = 12, .scope = 1 },
            .{ .name = "child", .slot = 16, .start = 18, .scope = 2 },
            .{ .name = "second", .slot = 12, .start = 30, .scope = 3 },
        };
    };
    const cwd = try process.cwd(a);
    return .{ .name = "object_scope", .source = try fmt.alloc_print(a, $"{cwd}/tests/debug/object.bsl"), .line = 21, .body = &Data.body, .lines = &Data.rows, .blocks = &Data.blocks, .locals = &Data.locals };
}

test "目标文件写出：词法块边界、存活范围与栈槽复用" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var f = try scoped(a);
    const bytes = try elf.encode(a, &f);
    const obj = try coff.encode(a, &f);
    if (try process.env_var(a, "BASALT_OBJECT_TEST_DIR")) |dir| {
        try io.write_file(io.blocking(), try fmt.alloc_print(a, $"{dir}/{f.name}.o"), bytes);
        try io.write_file(io.blocking(), try fmt.alloc_print(a, $"{dir}/{f.name}.obj"), obj);
    }
    const vars = try mem.dupe(a, x64.Local, f.locals);
    f.locals = vars;
    vars[3].ty = .i64; // 覆盖 first 的后四字节
    try #expect_error(error.invalid_object, f.validate());
    vars[3].ty = .i32;
    vars[3].end = 22;
    try #expect_error(error.invalid_object, f.validate());
    vars[3].end = null;
    const blocks = try mem.dupe(a, Block, f.blocks);
    f.blocks = blocks;
    blocks[2].begin = 20;
    try #expect_error(error.invalid_object, f.validate());
    blocks[2].begin = 21;
    blocks[1].parent = 2;
    try #expect_error(error.invalid_object, f.validate());
}

test "目标文件写出：检查调用位移、符号下标、栈槽和行表边界" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var f = try sample(a, false, false);
    try f.validate();
    const invalid = [_]x64.Call{ .{ .offset = 16, .symbol = 0 }, .{ .offset = 12, .symbol = 1 }, .{ .offset = 11, .symbol = 0 } };
    for (invalid, 0..) |_, i| {
        f.calls = invalid[i .. i + 1];
        try #expect_error(error.invalid_object, f.validate());
    }
    const overlap = [_]x64.Call{ .{ .offset = 12, .symbol = 0 }, .{ .offset = 12, .symbol = 0 } };
    f.calls = &overlap;
    try #expect_error(error.invalid_object, f.validate());
    f.calls = overlap[0..1];
    const body = try mem.dupe(a, u8, f.body);
    body[13] = 1;
    f.body = body;
    try #expect_error(error.invalid_object, f.validate());
    f.calls = &.{};
    const late_param = [_]x64.Local{ .{ .name = "tmp", .slot = 4 }, .{ .name = "arg", .slot = 8, .param = true } };
    f.locals = &late_param;
    try #expect_error(error.invalid_object, f.validate());
    const misaligned = [_]x64.Local{.{ .name = "value", .slot = 12, .ty = .u64 }};
    f.locals = &misaligned;
    try #expect_error(error.invalid_object, f.validate());
    const bad = [_]x64.Local{.{ .name = "bad", .slot = 84, .start = 0 }};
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
        try #expect((try img.section(".text")) == (try f.layout(&arena, false)).code);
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
        const frame = try win.layout(&arena, true);
        try #expect(obj[start .. start + frame.size()] == frame.code);
        if (dir) |d| {
            try io.write_file(io.blocking(), try fmt.alloc_print(a, $"{d}/{f.name}.o"), bytes);
            try io.write_file(io.blocking(), try fmt.alloc_print(a, $"{d}/{f.name}.obj"), obj);
        }
    }
}
