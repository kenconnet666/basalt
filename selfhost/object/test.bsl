// 在快速后端接入前，用明确的指令样本隔离目标文件写出。对应 tests/debug/object.bsl。
import std.core.mem;
import std.core.fmt;
import std.core.testing;
import std.io;
import std.io.process;
import std.diag.sym.elf as reader;
import std.diag.sym.frame.{Block};
import .x64;
import .schema;
import .elf;
import .coff;

// 先描述存储类型，再引用它们组合 Packet。标签在联合之外，变体在 payload 中重叠。
const RecordSample = struct {
    const payload = [_]schema.Member{
        .{ .name = "raw", .ty = .u32 },
        .{ .name = "halves", .ty = .{ .composite = 0 } },
    };
    const cell = [_]schema.Member{
        .{ .name = "tag", .ty = .u8 },
        .{ .name = "payload", .ty = .{ .composite = 1 } },
    };
    const point = [_]schema.Member{
        .{ .name = "x", .ty = .i16 },
        .{ .name = "y", .ty = .u16 },
    };
    const packet = [_]schema.Member{
        .{ .name = "kind", .ty = .u8 },
        .{ .name = "serial", .ty = .i32 },
        .{ .name = "samples", .ty = .{ .composite = 4 } },
        .{ .name = "point", .ty = .{ .composite = 3 } },
        .{ .name = "cell", .ty = .{ .composite = 2 } },
    };
    const defs = [_]schema.Definition{
        .{ .array = .{ .element = .u16, .count = 2 } },
        .{ .overlay = .{ .name = "Cell.payload", .fields = &payload } },
        .{ .structure = .{ .name = "Cell", .fields = &cell } },
        .{ .structure = .{ .name = "Point", .fields = &point } },
        .{ .array = .{ .element = .i16, .count = 3 } },
        .{ .structure = .{ .name = "Packet", .fields = &packet } },
    };
    const names = [_][]const u8{"object_packet_read"};
    const calls = [_]x64.Call{.{ .offset = 52, .symbol = 0 }};
    const locals = [_]x64.Local{
        .{ .name = "x", .slot = 4, .param = true },
        .{ .name = "packet", .slot = 32, .start = 48, .ty = .{ .composite = 5 } },
    };
    const lines = [_]x64.Line{ .{ .offset = 0, .line = 43 }, .{ .offset = 48, .line = 44 } };
};

fn record_sample(a: mem.Allocator, windows: bool) anyerror!x64.Function {
    // 预先按 C 对照布局编码。运行时由 C 回调逐字段读取，独立检查调试记录的偏移。
    const body = [_]u8{
        0xc7, 0x45, 0xe0, 171, 0, 0, 0, // kind
        0x8b, 0x45, 0xfc, 0x89, 0x45, 0xe4, // serial
        0xc7, 0x45, 0xe8, 11, 0, 0xea, 0xff, // samples[0..2]
        0xc7, 0x45, 0xec, 33, 0, 0xd7, 0xff, // samples[2] 和 point.x
        0xc7, 0x45, 0xf0, 0x60, 0xea, 0, 0, // point.y
        0xc7, 0x45, 0xf4, 0, 0, 0, 0, // cell.tag
        0xc7, 0x45, 0xf8, 0x78, 0x56, 0x34, 0x12, // cell.payload
        0x48, 0x8d, if (windows) 0x4d else 0x7d, 0xe0, // 第一个参数是 packet 的地址
        0xe8, 0, 0, 0, 0,
    };
    const cwd = process.cwd(a) catch |err| return err;
    return .{ .name = "object_record", .source = fmt.alloc_print(a, $"{cwd}/tests/debug/object.bsl") catch |err| return err, .line = 42, .body = mem.dupe(a, u8, &body) catch |err| return err, .locals = &RecordSample.locals, .types = &RecordSample.defs, .imports = &RecordSample.names, .calls = &RecordSample.calls, .lines = &RecordSample.lines };
}

test "目标文件写出：嵌套结构、联合、数组和字段对齐" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        const f = record_sample(a, false) catch |err| break :finish err;
        const win = record_sample(a, true) catch |err| break :finish err;
        const frame = f.layout(&arena, false) catch |err| break :finish err;
        const packet = frame.types[5];
        #expect(packet.size.bytes == 28 and packet.size.alignment == 4) catch |err| break :finish err;
        const expected = [_]u32{ 0, 4, 8, 14, 20 };
        for (expected, 0..) |offset, i| (#expect(packet.offsets[i] == offset) catch |err| break :finish err);
        #expect(frame.types[1].offsets[0] == 0 and frame.types[1].offsets[1] == 0) catch |err| break :finish err;
        #expect(frame.types[2].offsets[1] == 4) catch |err| break :finish err;
        const bytes = elf.encode(a, &f) catch |err| break :finish err;
        const obj = coff.encode(a, &win) catch |err| break :finish err;
        if (process.env_var(a, "BASALT_OBJECT_TEST_DIR") catch |err| break :finish err) |dir| {
            io.write_file(io.blocking(), fmt.alloc_print(a, $"{dir}/{f.name}.o") catch |err| break :finish err, bytes) catch |err| break :finish err;
            io.write_file(io.blocking(), fmt.alloc_print(a, $"{dir}/{f.name}.obj") catch |err| break :finish err, obj) catch |err| break :finish err;
        }
        const dup = [_]schema.Member{ .{ .name = "a", .ty = .i32 }, .{ .name = "a", .ty = .u8 } };
        const ambiguous = [_]schema.Definition{.{ .structure = .{ .name = "Ambiguous", .fields = &dup } }};
        #expect_error(error.invalid_object, schema.resolve(&arena, &ambiguous)) catch |err| break :finish err;
        const cyclic = [_]schema.Definition{.{ .array = .{ .element = .{ .composite = 0 }, .count = 2 } }};
        #expect_error(error.invalid_object, schema.resolve(&arena, &cyclic)) catch |err| break :finish err;
        const huge = [_]schema.Definition{.{ .array = .{ .element = .u64, .count = 0xffffffff } }};
        #expect_error(error.invalid_object, schema.resolve(&arena, &huge)) catch |err| break :finish err;
        var bad = f;
        const overlap = [_]x64.Local{ RecordSample.locals[0], .{ .name = "overlap", .slot = 28, .ty = .{ .composite = 5 } } };
        bad.locals = &overlap;
        #expect_error(error.invalid_object, bad.layout(&arena, true)) catch |err| break :finish err;
        bad = f;
        bad.result = .{ .composite = 5 };
        #expect_error(error.invalid_object, bad.layout(&arena, true)) catch |err| break :finish err;
        bad.result_local = bad.locals.len as u32;
        #expect_error(error.invalid_object, bad.layout(&arena, true)) catch |err| break :finish err;
        bad.result_local = 0;
        #expect_error(error.invalid_object, bad.layout(&arena, false)) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

fn sample(a: mem.Allocator, windows: bool, second: bool) anyerror!x64.Function {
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
    const cwd = process.cwd(a) catch |err| return err;
    return .{ .name = if (second) "object_second" else "object_branch", .line = first, .source = fmt.alloc_print(a, $"{cwd}/tests/debug/object.bsl") catch |err| return err, .body = mem.dupe(a, u8, &code) catch |err| return err, .lines = mem.dupe(a, x64.Line, &rows) catch |err| return err, .imports = &Parts.names, .calls = &Parts.calls, .locals = &Parts.locals };
}

// 同一个函数同时经过窄整数、扩展寄存器和栈上传参。正文只使用帧槽，不假定入参寄存器仍然有效。
fn mixed(arena: *mem.Arena) anyerror!x64.Function {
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
    vars.append_slice(&params) catch |err| return err;
    var code = x64.Bytes.init(arena);
    code.add(&.{ 0x45, 0x31, 0xd2 }) catch |err| return err; // xor r10d, r10d
    for (params) |v| {
        v.load_rax(&code) catch |err| return err;
        code.add(&.{ 0x49, 0x01, 0xc2 }) catch |err| return err; // add r10, rax
    }
    code.add(&.{ 0x4c, 0x89, 0x55, 0xd8 }) catch |err| return err; // [rbp-40] = r10
    const done = code.pos();
    vars.push(.{ .name = "total", .ty = .i64, .slot = 40, .start = done }) catch |err| return err;
    code.add(&.{ 0x4c, 0x89, 0xd0, 0x48, 0x83, 0xf0, 85 }) catch |err| return err;
    const rows = [_]x64.Line{ .{ .offset = 0, .line = 17 }, .{ .offset = done, .line = 18 } };
    const a = arena.allocator();
    const cwd = process.cwd(a) catch |err| return err;
    return .{ .name = "object_mix", .line = 16, .result = .u64, .source = fmt.alloc_print(a, $"{cwd}/tests/debug/object.bsl") catch |err| return err, .body = code.data(), .lines = mem.dupe(a, x64.Line, &rows) catch |err| return err, .locals = vars.items() };
}

test "目标文件写出：八种整数、栈参数与变长栈帧" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        const f = mixed(&arena) catch |err| break :finish err;
        const sysv = f.layout(&arena, false) catch |err| break :finish err;
        const win = f.layout(&arena, true) catch |err| break :finish err;
        #expect(sysv.stack == 48 and win.stack == 80 and win.params == 8) catch |err| break :finish err;
        #expect(win.body_at > sysv.body_at) catch |err| break :finish err;
        const bytes = elf.encode(a, &f) catch |err| break :finish err;
        const obj = coff.encode(a, &f) catch |err| break :finish err;
        if (process.env_var(a, "BASALT_OBJECT_TEST_DIR") catch |err| break :finish err) |dir| {
            io.write_file(io.blocking(), fmt.alloc_print(a, $"{dir}/{f.name}.o") catch |err| break :finish err, bytes) catch |err| break :finish err;
            io.write_file(io.blocking(), fmt.alloc_print(a, $"{dir}/{f.name}.obj") catch |err| break :finish err, obj) catch |err| break :finish err;
        }
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

// 同级块复用 [rbp-12]。内部块结束后，调试器必须继续解析后面的同级块。
fn scoped(a: mem.Allocator) anyerror!x64.Function {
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
    const cwd = process.cwd(a) catch |err| return err;
    return .{ .name = "object_scope", .source = fmt.alloc_print(a, $"{cwd}/tests/debug/object.bsl") catch |err| return err, .line = 21, .body = &Data.body, .lines = &Data.rows, .blocks = &Data.blocks, .locals = &Data.locals };
}

test "目标文件写出：词法块边界、存活范围与栈槽复用" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        var f = scoped(a) catch |err| break :finish err;
        const bytes = elf.encode(a, &f) catch |err| break :finish err;
        const obj = coff.encode(a, &f) catch |err| break :finish err;
        if (process.env_var(a, "BASALT_OBJECT_TEST_DIR") catch |err| break :finish err) |dir| {
            io.write_file(io.blocking(), fmt.alloc_print(a, $"{dir}/{f.name}.o") catch |err| break :finish err, bytes) catch |err| break :finish err;
            io.write_file(io.blocking(), fmt.alloc_print(a, $"{dir}/{f.name}.obj") catch |err| break :finish err, obj) catch |err| break :finish err;
        }
        const vars = mem.dupe(a, x64.Local, f.locals) catch |err| break :finish err;
        f.locals = vars;
        vars[3].ty = .i64; // 覆盖 first 的后四字节
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        vars[3].ty = .i32;
        vars[3].end = 22;
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        vars[3].end = null;
        const blocks = mem.dupe(a, Block, f.blocks) catch |err| break :finish err;
        f.blocks = blocks;
        blocks[2].begin = 20;
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        blocks[2].begin = 21;
        blocks[1].parent = 2;
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "目标文件写出：检查调用位移、符号下标、栈槽和行表边界" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        var f = sample(a, false, false) catch |err| break :finish err;
        _ = f.layout(&arena, false) catch |err| break :finish err;
        const invalid = [_]x64.Call{ .{ .offset = 16, .symbol = 0 }, .{ .offset = 12, .symbol = 1 }, .{ .offset = 11, .symbol = 0 } };
        for (invalid, 0..) |_, i| {
            f.calls = invalid[i .. i + 1];
            #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        }
        const overlap = [_]x64.Call{ .{ .offset = 12, .symbol = 0 }, .{ .offset = 12, .symbol = 0 } };
        f.calls = &overlap;
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        f.calls = overlap[0..1];
        const body = mem.dupe(a, u8, f.body) catch |err| break :finish err;
        body[13] = 1;
        f.body = body;
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        f.calls = &.{};
        const late_param = [_]x64.Local{ .{ .name = "tmp", .slot = 4 }, .{ .name = "arg", .slot = 8, .param = true } };
        f.locals = &late_param;
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        const misaligned = [_]x64.Local{.{ .name = "value", .slot = 12, .ty = .u64 }};
        f.locals = &misaligned;
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        const limit = [_]x64.Local{.{ .name = "limit", .slot = x64.max_stack }};
        f.locals = &limit;
        #expect((f.layout(&arena, false) catch |err| break :finish err).stack == x64.max_stack) catch |err| break :finish err;
        // Windows 还要预留 32 字节的调用区。
        #expect_error(error.invalid_object, f.layout(&arena, true)) catch |err| break :finish err;
        const bad = [_]x64.Local{.{ .name = "bad", .slot = x64.max_stack + 16, .start = 0 }};
        f.locals = &bad;
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        f.locals = &.{};
        f.lines = f.lines[1..];
        #expect_error(error.invalid_object, f.layout(&arena, false)) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "目标文件写出：跨页探测的起点、完整页和尾部" {
    for ([_]bool{ false, true }) |win| {
        for ([_]u32{ 4080, 4096, 4112, 8192, 12272, 524272, 524288 }) |n| {
            var arena = mem.Arena.init(testing.allocator());
            const locals = [_]x64.Local{.{ .name = "bottom", .slot = if (win) n - 32 else n }};
            const lines = [_]x64.Line{.{ .offset = 0, .line = 1 }};
            const f = x64.Function{ .name = "boundary", .source = "boundary.bsl", .line = 1, .body = "\x31\xc0", .lines = &lines, .locals = &locals };
            const frame = f.layout(&arena, win) catch |err| { arena.deinit(); return err; };
            #expect(frame.stack == n and frame.prologue == frame.body_at) catch |err| { arena.deinit(); return err; };
            if (n < 4096) {
                #expect(frame.alloc_end == 8 and frame.fp_end == 16) catch |err| { arena.deinit(); return err; };
                arena.deinit();
                continue;
            }
            // 两边循环的终点都是向下取整到完整页。尾数为零时不能额外访问下一页。
            const disp = mem.read(i32, frame.code[8..].ptr, .little);
            #expect(disp == -((n - n % 4096) as i32)) catch |err| { arena.deinit(); return err; };
            if (win) {
                #expect(frame.fp_end == frame.prologue) catch |err| { arena.deinit(); return err; };
                #expect(frame.alloc_end == (if (n % 4096 == 0) 34 else 41)) catch |err| { arena.deinit(); return err; };
                #expect(mem.read(u32, frame.code[frame.alloc_end - 4 ..].ptr, .little) == n) catch |err| { arena.deinit(); return err; };
            } else {
                #expect(frame.fp_end == 4 and frame.prologue == frame.alloc_end) catch |err| { arena.deinit(); return err; };
                #expect(frame.prologue == (if (n % 4096 == 0) 27 else if (n % 4096 <= 127) 34 else 37)) catch |err| { arena.deinit(); return err; };
            }
            arena.deinit();
        }
    }
}

test "目标文件写出：分支、调用、调试位置和展开表" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        const dir = process.env_var(a, "BASALT_OBJECT_TEST_DIR") catch |err| break :finish err;
        for (0..2) |i| {
            const f = sample(a, false, i != 0) catch |err| break :finish err;
            const bytes = elf.encode(a, &f) catch |err| break :finish err;
            const img = reader.parse(bytes) catch |err| break :finish err;
            #expect(img.machine == 62 and img.is64) catch |err| break :finish err;
            #expect((img.section(".text") catch |err| break :finish err) == (f.layout(&arena, false) catch |err| break :finish err).code) catch |err| break :finish err;
            const call = img.section(".rela.text") catch |err| break :finish err;
            #expect(call.len == 24 and mem.read(u64, call.ptr, .little) == 26 and mem.read(i64, call.ptr + 16, .little) == -4) catch |err| break :finish err;
            #expect((img.section(".rela.eh_frame") catch |err| break :finish err).len == 24) catch |err| break :finish err;
            #expect((img.section(".rela.debug_info") catch |err| break :finish err).len == 144) catch |err| break :finish err;
            #expect((img.section(".rela.debug_line") catch |err| break :finish err).len == 24) catch |err| break :finish err;
            const win = sample(a, true, i != 0) catch |err| break :finish err;
            const obj = coff.encode(a, &win) catch |err| break :finish err;
            #expect(mem.read(u16, obj.ptr, .little) == 0x8664 and mem.read(u16, obj.ptr + 2, .little) == 5) catch |err| break :finish err;
            #expect(mem.read(u16, obj.ptr + 52, .little) == 1) catch |err| break :finish err;
            const start = mem.read(u32, obj.ptr + 40, .little);
            const frame = win.layout(&arena, true) catch |err| break :finish err;
            #expect(obj[start .. start + frame.size()] == frame.code) catch |err| break :finish err;
            if (dir) |d| {
                io.write_file(io.blocking(), fmt.alloc_print(a, $"{d}/{f.name}.o") catch |err| break :finish err, bytes) catch |err| break :finish err;
                io.write_file(io.blocking(), fmt.alloc_print(a, $"{d}/{f.name}.obj") catch |err| break :finish err, obj) catch |err| break :finish err;
            }
        }
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "目标文件写出：内联的来源、调用行、形参和地址范围" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const params = [_]x64.Type{ .u64 };
        const origins = [_]x64.Inlinee{.{ .name = "helper", .line = 2, .result = .u64, .params = &params }};
        var blocks = [_]Block{.{ .begin = 1, .end = 2, .site = .{ .origin = 0, .call_line = 10 } }};
        var locals = [_]x64.Local{.{ .name = "x", .ty = .u64, .slot = 8, .param = true, .scope = 1, .start = 1 }};
        const lines = [_]x64.Line{ .{ .offset = 0, .line = 10 }, .{ .offset = 1, .line = 3 }, .{ .offset = 2, .line = 11 } };
        var f = x64.Function{ .name = "caller", .source = "inlined.bsl", .line = 9, .body = "\x90\x90\x31\xc0", .locals = &locals, .lines = &lines, .blocks = &blocks, .inlinees = &origins };
        for ([_]bool{ false, true }) |win| {
            // 第一项是内联函数的形参，不消耗外层函数的传参寄存器。
            const frame = f.layout(&arena, win) catch |err| break :finish err;
            #expect(frame.params == 0 and frame.ranges[0].begin == frame.body_at + 1 and frame.ranges[0].end == frame.body_at + 2) catch |err| break :finish err;
            f.inlinees = &.{};
            #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            f.inlinees = &origins;
            locals[0].ty = .i64;
            #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            locals[0].ty = .u64;
            locals[0].param = false;
            #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            locals[0].param = true;
            locals[0].start = 0;
            #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            locals[0].start = 1;
            blocks[0].site = .{ .origin = 0, .call_line = 0 };
            #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            blocks[0].site = .{ .origin = 0, .call_line = 10 };
            f.lines = lines[0..1];
            #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            f.lines = &lines;
        }
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "目标文件写出：拒绝协程状态和字段的越界、错位与重叠" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const params = [_]x64.Local{
            .{ .name = "frame", .ty = .u64, .slot = 8, .param = true },
            .{ .name = "mode", .ty = .u32, .slot = 12, .param = true },
        };
        var fields = [_]x64.Saved{
            .{ .name = "seed", .ty = .u64, .offset = 32, .start = 0, .param = true },
            .{ .name = "current", .ty = .u64, .offset = 40, .start = 2 },
        };
        var points = [_]u32{ 0, 2 };
        const lines = [_]x64.Line{ .{ .offset = 0, .line = 1 }, .{ .offset = 2, .line = 2 } };
        var f = x64.Function{ .name = "state", .source = "state.bsl", .line = 1, .locals = &params,
            .body = "\x90\x90\x90", .lines = &lines, .coroutine = .{ .bytes = 48, .states = &points, .fields = &fields } };
        for ([_]bool{ false, true }) |win| {
            _ = f.layout(&arena, win) catch |err| break :finish err;
            for ([_]u32{ 0, 1, 3 }) |bad| {
                points[1] = bad;
                #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            }
            points[1] = 2;
            for ([_]u32{ 24, 32, 36, 48 }) |bad| {
                fields[1].offset = bad;
                #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            }
            fields[1].offset = 40;
            f.locals = params[0..1];
            #expect_error(error.invalid_object, f.layout(&arena, win)) catch |err| break :finish err;
            f.locals = &params;
        }
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}
