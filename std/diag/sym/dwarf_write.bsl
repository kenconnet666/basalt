//*
自己写的 DWARF 5 写出（用户 2026-12-15 定“C 层开第一步”：以后用它代替 LLVM 的 DIBuilder，先做成独立的、能验证的库）。
这一步：一个编译单元（函数的名字、范围、声明位置）+ 行号表 → `.debug_abbrev` / `.debug_info` / `.debug_line` 三个段的字节
（名字、路径都内联写成 DW_FORM_string，不用 `.debug_str` / `.debug_line_str`，所以没有重定位）；`to_elf` 再把它们包成只有调试段的 ELF 目标文件，
llvm-dwarfdump --verify、llvm-symbolizer、lldb 都能读。验证：和 dwarf.bsl 的读取互相对（编出来再读回来）、llvm-dwarfdump --verify（见测试和 docs/plan.md）。
没做（接进编译器以前要补）：类型、变量、形参、内联、词法块、`.debug_aranges`、重定位（接进编译器时地址是链接后才知道的）、32 位目标、DWARF 64。
*//

import std.core.mem;
import std.core.collections.{List};

pub const Error = error{out_of_memory};

pub const File = struct { dir: u32 = 0, name: []const u8 };
pub const Row = struct { addr: u64, file: u32 = 0, line: u32, end_sequence: bool = false };
pub const Func = struct { name: []const u8, low: u64, size: u64, file: u32 = 0, line: u32 = 0 };

pub const Unit = struct {
    producer: []const u8 = "basalt",
    name: []const u8, // 主源文件
    comp_dir: []const u8 = "",
    dirs: []const []const u8 = &.{}, // 目录表（0 号是编译目录）
    files: []const File = &.{}, // 文件表（DWARF 5：0 号是主源文件）
    funcs: []const Func = &.{},
    rows: []const Row = &.{}, // 按地址排好；一段连续的代码以 end_sequence 结尾
};

pub const Sections = struct { abbrev: []u8, info: []u8, line: []u8 };

const tag_compile_unit: u8 = 0x11;
const tag_subprogram: u8 = 0x2e;
const at_name: u8 = 0x03;
const at_stmt_list: u8 = 0x10;
const at_low_pc: u8 = 0x11;
const at_high_pc: u8 = 0x12;
const at_language: u8 = 0x13;
const at_comp_dir: u8 = 0x1b;
const at_producer: u8 = 0x25;
const at_decl_file: u8 = 0x3a;
const at_decl_line: u8 = 0x3b;
const form_addr: u8 = 0x01;
const form_data2: u8 = 0x05;
const form_data8: u8 = 0x07;
const form_string: u8 = 0x08;
const form_udata: u8 = 0x0f;
const form_sec_offset: u8 = 0x17;

fn b(o: *List(u8), a: mem.Allocator, v: u8) Error!void {
    o.push(a, v) catch return error.out_of_memory;
}

fn u16le(o: *List(u8), a: mem.Allocator, v: u16) Error!void {
    try b(o, a, #trunc(u8, v));
    try b(o, a, #trunc(u8, v >> 8));
}

fn u32le(o: *List(u8), a: mem.Allocator, v: u32) Error!void {
    try u16le(o, a, #trunc(u16, v));
    try u16le(o, a, #trunc(u16, v >> 16));
}

fn u64le(o: *List(u8), a: mem.Allocator, v: u64) Error!void {
    try u32le(o, a, #trunc(u32, v));
    try u32le(o, a, #trunc(u32, v >> 32));
}

fn uleb(o: *List(u8), a: mem.Allocator, v0: u64) Error!void {
    var v = v0;
    while (true) {
        const low: u8 = #trunc(u8, v & 0x7f);
        v >>= 7;
        if (v == 0) {
            try b(o, a, low);
            return;
        }
        try b(o, a, low | 0x80);
    }
}

fn sleb(o: *List(u8), a: mem.Allocator, v0: i64) Error!void {
    var v = v0;
    while (true) {
        const low: u8 = #trunc(u8, v & 0x7f);
        v >>= 7;
        const done = (v == 0 and (low & 0x40) == 0) or (v == -1 and (low & 0x40) != 0);
        if (done) {
            try b(o, a, low);
            return;
        }
        try b(o, a, low | 0x80);
    }
}

fn cstr(o: *List(u8), a: mem.Allocator, s: []const u8) Error!void {
    o.append_slice(a, s) catch return error.out_of_memory;
    try b(o, a, 0);
}

fn attr(o: *List(u8), a: mem.Allocator, at: u8, form: u8) Error!void {
    try uleb(o, a, at);
    try uleb(o, a, form);
}

// 三个段（调用方用 a 释放每一个）
pub fn encode(a: mem.Allocator, u: *const Unit) Error!Sections {
    // 缩写表：1 编译单元（有子项）、2 函数
    var abbrev: List(u8) = .{};
    errdefer abbrev.deinit(a);
    try uleb(&abbrev, a, 1);
    try uleb(&abbrev, a, tag_compile_unit);
    try b(&abbrev, a, 1); // DW_CHILDREN_yes
    try attr(&abbrev, a, at_producer, form_string);
    try attr(&abbrev, a, at_language, form_data2);
    try attr(&abbrev, a, at_name, form_string);
    try attr(&abbrev, a, at_comp_dir, form_string);
    try attr(&abbrev, a, at_stmt_list, form_sec_offset);
    try attr(&abbrev, a, at_low_pc, form_addr);
    try attr(&abbrev, a, at_high_pc, form_data8); // 长度
    try attr(&abbrev, a, 0, 0);
    try uleb(&abbrev, a, 2);
    try uleb(&abbrev, a, tag_subprogram);
    try b(&abbrev, a, 0);
    try attr(&abbrev, a, at_name, form_string);
    try attr(&abbrev, a, at_decl_file, form_udata);
    try attr(&abbrev, a, at_decl_line, form_udata);
    try attr(&abbrev, a, at_low_pc, form_addr);
    try attr(&abbrev, a, at_high_pc, form_data8);
    try attr(&abbrev, a, 0, 0);
    try b(&abbrev, a, 0); // 表结束

    // 编译单元覆盖的地址范围
    var lo: u64 = 0xffffffffffffffff;
    var hi: u64 = 0;
    for (u.funcs) |f| {
        lo = #min(lo, f.low);
        hi = #max(hi, f.low + f.size);
    }
    if (u.funcs.len == 0) lo = 0;

    var info: List(u8) = .{};
    errdefer info.deinit(a);
    try u32le(&info, a, 0); // 单元长度（最后回填）
    try u16le(&info, a, 5); // 版本
    try b(&info, a, 1); // DW_UT_compile
    try b(&info, a, 8); // 地址宽度
    try u32le(&info, a, 0); // 缩写表的偏移
    try uleb(&info, a, 1);
    try cstr(&info, a, u.producer);
    try u16le(&info, a, 0x1d); // DW_LANG_C11：DWARF 5 里还没有 basalt 的编号，借 C 的（调试器不挑）
    try cstr(&info, a, u.name);
    try cstr(&info, a, u.comp_dir);
    try u32le(&info, a, 0); // 行号表在 .debug_line 的开头
    try u64le(&info, a, lo);
    try u64le(&info, a, hi - lo);
    for (u.funcs) |f| {
        try uleb(&info, a, 2);
        try cstr(&info, a, f.name);
        try uleb(&info, a, f.file);
        try uleb(&info, a, f.line);
        try u64le(&info, a, f.low);
        try u64le(&info, a, f.size);
    }
    try b(&info, a, 0); // 编译单元的子项结束
    patch32(info.items, 0, (info.items.len - 4) as u32);

    var line: List(u8) = .{};
    errdefer line.deinit(a);
    try line_program(&line, a, u);
    return .{ .abbrev = abbrev.to_owned_slice(a) catch return error.out_of_memory, .info = info.to_owned_slice(a) catch return error.out_of_memory, .line = line.to_owned_slice(a) catch return error.out_of_memory };
}

fn patch32(buf: []u8, at: usize, v: u32) void {
    buf[at] = #trunc(u8, v);
    buf[at + 1] = #trunc(u8, v >> 8);
    buf[at + 2] = #trunc(u8, v >> 16);
    buf[at + 3] = #trunc(u8, v >> 24);
}

// 行号程序（DWARF 5）：头 + 每个序列：设地址、逐行（前进地址、前进行号、设文件、记一行）、序列结束
fn line_program(o: *List(u8), a: mem.Allocator, u: *const Unit) Error!void {
    try u32le(o, a, 0); // 单元长度（回填）
    try u16le(o, a, 5);
    try b(o, a, 8); // 地址宽度
    try b(o, a, 0); // 段选择符宽度
    try u32le(o, a, 0); // 头长度（回填）
    const hdr_start = o.items.len;
    try b(o, a, 1); // 最小指令长度
    try b(o, a, 1); // 每条指令的操作数
    try b(o, a, 1); // 默认 is_stmt
    try b(o, a, 0xfb); // line_base = -5
    try b(o, a, 14); // line_range
    try b(o, a, 13); // 标准操作码 1..12，后面的特殊操作码从 13 起
    for ([_]u8{ 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 }) |n| try b(o, a, n);
    try b(o, a, 1); // 目录的格式：一对
    try uleb(o, a, 1); // DW_LNCT_path
    try uleb(o, a, form_string);
    try uleb(o, a, #max(u.dirs.len, 1));
    if (u.dirs.len == 0) try cstr(o, a, u.comp_dir) else for (u.dirs) |d| try cstr(o, a, d);
    try b(o, a, 2); // 文件的格式：路径、目录号
    try uleb(o, a, 1);
    try uleb(o, a, form_string);
    try uleb(o, a, 2); // DW_LNCT_directory_index
    try uleb(o, a, form_udata);
    try uleb(o, a, #max(u.files.len, 1));
    if (u.files.len == 0) {
        try cstr(o, a, u.name);
        try uleb(o, a, 0);
    } else {
        for (u.files) |f| {
            try cstr(o, a, f.name);
            try uleb(o, a, f.dir);
        }
    }
    patch32(o.items, 8, (o.items.len - hdr_start) as u32); // 头长度：从“最小指令长度”到头结束
    var cur_addr: u64 = 0;
    var cur_line: i64 = 1;
    var cur_file: u32 = 1; // DWARF 5 的默认文件号是 1
    var in_seq = false;
    for (u.rows) |r| {
        if (!in_seq) { // 一个序列开头：设地址
            try b(o, a, 0);
            try uleb(o, a, 9);
            try b(o, a, 2); // DW_LNE_set_address
            try u64le(o, a, r.addr);
            cur_addr = r.addr;
            in_seq = true;
        } else if (r.addr != cur_addr) {
            try b(o, a, 2); // DW_LNS_advance_pc
            try uleb(o, a, r.addr - cur_addr);
            cur_addr = r.addr;
        }
        if (r.end_sequence) {
            try b(o, a, 0);
            try uleb(o, a, 1);
            try b(o, a, 1); // DW_LNE_end_sequence
            in_seq = false;
            cur_line = 1;
            cur_file = 1;
            continue;
        }
        if (r.file != cur_file) {
            try b(o, a, 4); // DW_LNS_set_file
            try uleb(o, a, r.file);
            cur_file = r.file;
        }
        if (r.line as i64 != cur_line) {
            try b(o, a, 3); // DW_LNS_advance_line
            try sleb(o, a, r.line as i64 - cur_line);
            cur_line = r.line as i64;
        }
        try b(o, a, 1); // DW_LNS_copy：记一行
    }
    patch32(o.items, 0, (o.items.len - 4) as u32);
}

// 把三个段包成只有调试段的 ELF64 可重定位目标文件（x86-64，小端）：工具（llvm-dwarfdump、llvm-symbolizer）能直接读。
// 段里的地址都是绝对的、没有重定位。返回的字节归调用方
pub fn to_elf(a: mem.Allocator, s: *const Sections) Error![]u8 {
    const names = "\x00.debug_abbrev\x00.debug_info\x00.debug_line\x00.shstrtab\x00";
    const bodies = [_][]const u8{ s.abbrev, s.info, s.line, names };
    const name_at = [_]u32{ 1, 15, 27, 39 };
    var out: List(u8) = .{};
    errdefer out.deinit(a);
    // ELF 头（64 字节）
    for ([_]u8{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0 }) |x| try b(&out, a, x);
    try u64le(&out, a, 0);
    try u16le(&out, a, 1); // ET_REL
    try u16le(&out, a, 62); // EM_X86_64
    try u32le(&out, a, 1);
    try u64le(&out, a, 0); // 入口
    try u64le(&out, a, 0); // 程序头表
    const shoff_at = out.items.len;
    try u64le(&out, a, 0); // 节表的偏移（回填）
    try u32le(&out, a, 0);
    try u16le(&out, a, 64);
    try u16le(&out, a, 0);
    try u16le(&out, a, 0);
    try u16le(&out, a, 64);
    try u16le(&out, a, 5); // 节数：空、三个调试段、节名表
    try u16le(&out, a, 4); // 节名表是第 4 节
    var offs: [4]u64 = undefined;
    for (bodies, 0..) |body, i| {
        offs[i] = out.items.len as u64;
        out.append_slice(a, body) catch return error.out_of_memory;
    }
    while (out.items.len % 8 != 0) try b(&out, a, 0);
    const sh = out.items.len;
    out.items[shoff_at] = 0; // 回填节表偏移（文件不大：低 4 字节够）
    patch32(out.items, shoff_at, sh as u32);
    for (0..64) |_| try b(&out, a, 0); // 第 0 节：空
    for (bodies, 0..) |body, i| {
        try u32le(&out, a, name_at[i]);
        try u32le(&out, a, if (i == 3) 3 else 1); // SHT_STRTAB / SHT_PROGBITS
        try u64le(&out, a, 0); // 标志（调试段不加载）
        try u64le(&out, a, 0);
        try u64le(&out, a, offs[i]);
        try u64le(&out, a, body.len as u64);
        try u32le(&out, a, 0);
        try u32le(&out, a, 0);
        try u64le(&out, a, 1);
        try u64le(&out, a, 0);
    }
    return out.to_owned_slice(a) catch return error.out_of_memory;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .dwarf.{Dwarf};
import .frame.{Frame};

fn sample() Unit {
    const F = struct {
        const dirs = [_][]const u8{"/proj"};
        const files = [_]File{ .{ .dir = 0, .name = "main.bsl" }, .{ .dir = 0, .name = "main.bsl" }, .{ .dir = 0, .name = "util.bsl" } };
        const funcs = [_]Func{
            .{ .name = "app.main", .low = 0x1000, .size = 0x40, .file = 1, .line = 10 },
            .{ .name = "app.util.helper", .low = 0x1040, .size = 0x30, .file = 2, .line = 3 },
        };
        const rows = [_]Row{
            .{ .addr = 0x1000, .file = 1, .line = 10 },
            .{ .addr = 0x1010, .file = 1, .line = 11 },
            .{ .addr = 0x1030, .file = 1, .line = 9 },
            .{ .addr = 0x1040, .file = 2, .line = 3 },
            .{ .addr = 0x1060, .file = 2, .line = 300 },
            .{ .addr = 0x1070, .file = 2, .line = 0, .end_sequence = true },
        };
    };
    return .{ .name = "main.bsl", .comp_dir = "/proj", .dirs = &F.dirs, .files = &F.files, .funcs = &F.funcs, .rows = &F.rows };
}

fn expect_frame(a: mem.Allocator, d: *const Dwarf, addr: u64, func: []const u8, file: []const u8, line: u32) !void {
    var frames: List(Frame) = .{};
    defer frames.deinit(a);
    try #expect(try d.lookup(a, addr, &frames));
    try #expect(frames.items.len == 1);
    try #expect(frames.items[0].func == func);
    try #expect(frames.items[0].file == file);
    try #expect(frames.items[0].line == line);
}

test "DWARF 写出：编出来的三个段用 dwarf.bsl 读回来，函数名、文件、行都对" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const u = sample();
    const s = try encode(a, &u);
    var d = try Dwarf.open(a, .{ .info = s.info, .abbrev = s.abbrev, .line = s.line });
    defer d.deinit(a);
    try expect_frame(a, &d, 0x1000, "app.main", "/proj/main.bsl", 10);
    try expect_frame(a, &d, 0x1012, "app.main", "/proj/main.bsl", 11);
    try expect_frame(a, &d, 0x103f, "app.main", "/proj/main.bsl", 9);
    try expect_frame(a, &d, 0x1040, "app.util.helper", "/proj/util.bsl", 3);
    try expect_frame(a, &d, 0x106f, "app.util.helper", "/proj/util.bsl", 300);
    var frames: List(Frame) = .{};
    defer frames.deinit(a);
    try #expect(!(try d.lookup(a, 0x2000, &frames)));
}
