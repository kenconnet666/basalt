//*
DWARF 5 写出。一个编译单元生成 .debug_abbrev、.debug_info 和 .debug_line。
encode 用已知地址写出，to_elf 可单独封装调试段。encode_relocatable 另外记录需要链接器修正的字段，
调用方负责目标文件格式、符号和重定位。DWARF 32，地址宽度 8；变量相对 CFA 定位，指定存活区间时另写 .debug_loclists。
*//

import std.core.mem;
import std.core.mem.leb128;
import std.core.collections.{List};
import .frame.{Block, Scopes};

pub const Error = error{ out_of_memory, invalid_range, invalid_type };

pub const File = struct { dir: u32 = 0, name: []const u8 };
pub const Row = struct { addr: u64, file: u32 = 0, line: u32, end_sequence: bool = false };
pub const Kind = enum { base, pointer, structure, array, enumeration, overlay };
pub const Enumerator = struct { name: []const u8, value: i64 };
pub const Member = struct { name: []const u8, type_index: u32, offset: u32 };
// 类型：基本类型（name、size、encoding）、指针（target）、结构体（name、size、members）、数组（target 是元素、count 个）；target / type_index 是 Unit.types 的下标
pub const Type = struct { kind: Kind = .base, name: []const u8 = "", size: u32 = 0, encoding: u8 = enc_unsigned, target: u32 = 0, members: []const Member = &.{}, count: u64 = 0, enumerators: []const Enumerator = &.{} };
pub const BaseType = Type;
// 形参 / 局部变量：在帧里的位置（相对帧基址 DW_OP_call_frame_cfa 的偏移）和类型（Unit.types 的下标）
pub const Lifetime = struct { begin: u64, end: u64 }; // 相对函数入口，左闭右开
pub const Var = struct { name: []const u8, type_index: u32 = 0, frame_offset: i64, indirect: ?u32 = null, is_param: bool = false, live: ?Lifetime = null, scope: u32 = 0 };
pub const Inlinee = struct { file: u32 = 0, name: []const u8, line: u32, result_type: u32 };
pub const Label = struct { name: []const u8, offset: u32 };
pub const Func = struct { labels: []const Label = &.{}, inlinees: []const Inlinee = &.{}, name: []const u8, low: u64, size: u64, file: u32 = 0, line: u32 = 0, result_type: ?u32 = null, vars: []const Var = &.{}, blocks: []const Block = &.{} };

// DW_ATE_*
pub const enc_boolean: u8 = 2;
pub const enc_float: u8 = 4;
pub const enc_signed: u8 = 5;
pub const enc_unsigned: u8 = 7;

pub const Unit = struct {
    producer: []const u8 = "basalt",
    name: []const u8, // 主源文件
    comp_dir: []const u8 = "",
    dirs: []const []const u8 = &.{}, // 目录表（0 号是编译目录）
    files: []const File = &.{}, // 文件表（DWARF 5：0 号是主源文件）
    types: []const BaseType = &.{}, // 基本类型（变量的类型指到这里）
    funcs: []const Func = &.{},
    rows: []const Row = &.{}, // 按地址排好；一段连续的代码以 end_sequence 结尾
};

pub const Sections = struct { abbrev: []u8, info: []u8, line: []u8, loclists: []u8 = &.{} };

const tag_compile_unit: u8 = 0x11;
const tag_subprogram: u8 = 0x2e;
const tag_base_type: u8 = 0x24;
const tag_pointer_type: u8 = 0x0f;
const tag_structure_type: u8 = 0x13;
const tag_member: u8 = 0x0d;
const tag_array_type: u8 = 0x01;
const tag_subrange_type: u8 = 0x21;
const tag_enumeration_type: u8 = 0x04;
const tag_enumerator: u8 = 0x28;
const tag_formal_parameter: u8 = 0x05;
const tag_variable: u8 = 0x34;
const at_name: u8 = 0x03;
const at_byte_size: u8 = 0x0b;
const at_encoding: u8 = 0x3e;
const at_type: u8 = 0x49;
const at_location: u8 = 0x02;
const at_frame_base: u8 = 0x40;
const at_data_member_location: u8 = 0x38;
const at_count: u8 = 0x37;
const at_const_value: u8 = 0x1c;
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
const form_sdata: u8 = 0x0d;
const form_sec_offset: u8 = 0x17;
const form_ref4: u8 = 0x13;
const form_exprloc: u8 = 0x18;

fn b(o: *List(u8), a: mem.Allocator, v: u8) Error!void {
    o.push(a, v) catch return error.out_of_memory;
}

fn u16le(o: *List(u8), a: mem.Allocator, v: u16) Error!void {
    b(o, a, #trunc(u8, v)) catch |err| return err;
    b(o, a, #trunc(u8, v >> 8)) catch |err| return err;
}

fn u32le(o: *List(u8), a: mem.Allocator, v: u32) Error!void {
    u16le(o, a, #trunc(u16, v)) catch |err| return err;
    u16le(o, a, #trunc(u16, v >> 16)) catch |err| return err;
}

fn u64le(o: *List(u8), a: mem.Allocator, v: u64) Error!void {
    u32le(o, a, #trunc(u32, v)) catch |err| return err;
    u32le(o, a, #trunc(u32, v >> 32)) catch |err| return err;
}

fn uleb(o: *List(u8), a: mem.Allocator, v: u64) Error!void {
    var buf: leb128.Buffer = undefined;
    const len = leb128.encode_unsigned(&buf, v);
    o.append_slice(a, buf[0..len]) catch return error.out_of_memory;
}

fn sleb(o: *List(u8), a: mem.Allocator, v: i64) Error!void {
    var buf: leb128.Buffer = undefined;
    const len = leb128.encode_signed(&buf, v);
    o.append_slice(a, buf[0..len]) catch return error.out_of_memory;
}

fn cstr(o: *List(u8), a: mem.Allocator, s: []const u8) Error!void {
    o.append_slice(a, s) catch return error.out_of_memory;
    b(o, a, 0) catch |err| return err;
}

fn attr(o: *List(u8), a: mem.Allocator, at: u8, form: u8) Error!void {
    uleb(o, a, at) catch |err| return err;
    uleb(o, a, form) catch |err| return err;
}

// 三个段（调用方用 a 释放每一个）
// 跨节引用不能只写零。链接多个对象时每个单元的缩写表和行表都会有各自的新起点。
pub const Fixup = struct {
    pub const Section = enum { info, line };
    pub const Target = enum { text, abbrev, line, loclists };
    section: Section,
    offset: usize,
    target: Target,
    addend: u64 = 0,
};

// 无返回类型的函数保留原缩写 2 / 4。16 / 17 带结果类型，引用与变量共用的类型表。
fn function_abbrev(abbrev: *List(u8), a: mem.Allocator, id: u8) Error!void {
    const children = id == 4 or id == 17;
    uleb(abbrev, a, id) catch |err| return err;
    uleb(abbrev, a, tag_subprogram) catch |err| return err;
    b(abbrev, a, if (children) 1 else 0) catch |err| return err;
    attr(abbrev, a, at_name, form_string) catch |err| return err;
    if (id >= 16) (attr(abbrev, a, at_type, form_ref4) catch |err| return err);
    attr(abbrev, a, at_decl_file, form_udata) catch |err| return err;
    attr(abbrev, a, at_decl_line, form_udata) catch |err| return err;
    attr(abbrev, a, at_low_pc, form_addr) catch |err| return err;
    attr(abbrev, a, at_high_pc, form_data8) catch |err| return err;
    if (children) (attr(abbrev, a, at_frame_base, form_exprloc) catch |err| return err);
    attr(abbrev, a, 0, 0) catch |err| return err;
}

pub fn encode(a: mem.Allocator, u: *const Unit) Error!Sections {
    return encode_relocatable(a, u, null);
}

// fixups 非空时写入 RELA 所用的零占位，把实际节内偏移作为加数交给调用者。
pub fn encode_relocatable(a: mem.Allocator, u: *const Unit, fixups: ?*List(Fixup)) Error!Sections {
    // 缩写表：1 编译单元（有子项）、2 函数
    var abbrev: List(u8) = .{};
    uleb(&abbrev, a, 1) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, tag_compile_unit) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 1) catch |err| { abbrev.deinit(a); return err; }; // DW_CHILDREN_yes
    attr(&abbrev, a, at_producer, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_language, form_data2) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_comp_dir, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_stmt_list, form_sec_offset) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_low_pc, form_addr) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_high_pc, form_data8) catch |err| { abbrev.deinit(a); return err; }; // 长度
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    function_abbrev(&abbrev, a, 2) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 3) catch |err| { abbrev.deinit(a); return err; }; // 基本类型
    uleb(&abbrev, a, tag_base_type) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_byte_size, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_encoding, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    function_abbrev(&abbrev, a, 4) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 5) catch |err| { abbrev.deinit(a); return err; }; // 形参
    uleb(&abbrev, a, tag_formal_parameter) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_type, form_ref4) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_location, form_exprloc) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 6) catch |err| { abbrev.deinit(a); return err; }; // 局部变量
    uleb(&abbrev, a, tag_variable) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_type, form_ref4) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_location, form_exprloc) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 7) catch |err| { abbrev.deinit(a); return err; }; // 指针
    uleb(&abbrev, a, tag_pointer_type) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_byte_size, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_type, form_ref4) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 8) catch |err| { abbrev.deinit(a); return err; }; // 结构体（有子项：成员）
    uleb(&abbrev, a, tag_structure_type) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 1) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_byte_size, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 9) catch |err| { abbrev.deinit(a); return err; }; // 成员
    uleb(&abbrev, a, tag_member) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_type, form_ref4) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_data_member_location, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 10) catch |err| { abbrev.deinit(a); return err; }; // 数组（有子项：范围）
    uleb(&abbrev, a, tag_array_type) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 1) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_type, form_ref4) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 11) catch |err| { abbrev.deinit(a); return err; }; // 数组的范围
    uleb(&abbrev, a, tag_subrange_type) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_count, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 12) catch |err| { abbrev.deinit(a); return err; }; // 枚举（有子项：枚举值）
    uleb(&abbrev, a, tag_enumeration_type) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 1) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_byte_size, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_type, form_ref4) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 13) catch |err| { abbrev.deinit(a); return err; }; // 枚举值
    uleb(&abbrev, a, tag_enumerator) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_const_value, form_sdata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    for ([_]u8{ tag_formal_parameter, tag_variable }, 0..) |tag, i| {
        uleb(&abbrev, a, 14 + i) catch |err| { abbrev.deinit(a); return err; };
        uleb(&abbrev, a, tag) catch |err| { abbrev.deinit(a); return err; };
        b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
        attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
        attr(&abbrev, a, at_type, form_ref4) catch |err| { abbrev.deinit(a); return err; };
        attr(&abbrev, a, at_location, form_sec_offset) catch |err| { abbrev.deinit(a); return err; };
        attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    }
    function_abbrev(&abbrev, a, 16) catch |err| { abbrev.deinit(a); return err; };
    function_abbrev(&abbrev, a, 17) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 18) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 0x0b) catch |err| { abbrev.deinit(a); return err; }; // DW_TAG_lexical_block
    b(&abbrev, a, 1) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_low_pc, form_addr) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_high_pc, form_data8) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 19) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 0x17) catch |err| { abbrev.deinit(a); return err; }; // DW_TAG_union_type
    b(&abbrev, a, 1) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_byte_size, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 20) catch |err| { abbrev.deinit(a); return err; }; // 被内联函数的抽象定义，多个调用点共享
    uleb(&abbrev, a, tag_subprogram) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_type, form_ref4) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_decl_file, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_decl_line, form_udata) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0x20, form_udata) catch |err| { abbrev.deinit(a); return err; }; // DW_AT_inline
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 21) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 0x1d) catch |err| { abbrev.deinit(a); return err; }; // DW_TAG_inlined_subroutine
    b(&abbrev, a, 1) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0x31, form_ref4) catch |err| { abbrev.deinit(a); return err; }; // DW_AT_abstract_origin
    attr(&abbrev, a, 0x58, form_udata) catch |err| { abbrev.deinit(a); return err; }; // DW_AT_call_file
    attr(&abbrev, a, 0x59, form_udata) catch |err| { abbrev.deinit(a); return err; }; // DW_AT_call_line
    attr(&abbrev, a, at_low_pc, form_addr) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_high_pc, form_data8) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 22) catch |err| { abbrev.deinit(a); return err; };
    uleb(&abbrev, a, 0x0a) catch |err| { abbrev.deinit(a); return err; }; // DW_TAG_label
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_name, form_string) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, at_low_pc, form_addr) catch |err| { abbrev.deinit(a); return err; };
    attr(&abbrev, a, 0, 0) catch |err| { abbrev.deinit(a); return err; };
    b(&abbrev, a, 0) catch |err| { abbrev.deinit(a); return err; }; // 表结束

    // 编译单元覆盖的地址范围
    var lo: u64 = 0xffffffffffffffff;
    var hi: u64 = 0;
    for (u.funcs) |f| {
        lo = #min(lo, f.low);
        const end = #checked_add(f.low, f.size) orelse { abbrev.deinit(a); return error.invalid_range; };
        hi = #max(hi, end);
    }
    if (u.funcs.len == 0) lo = 0;

    var info: List(u8) = .{};
    u32le(&info, a, 0) catch |err| { info.deinit(a); abbrev.deinit(a); return err; }; // 单元长度（最后回填）
    u16le(&info, a, 5) catch |err| { info.deinit(a); abbrev.deinit(a); return err; }; // 版本
    b(&info, a, 1) catch |err| { info.deinit(a); abbrev.deinit(a); return err; }; // DW_UT_compile
    b(&info, a, 8) catch |err| { info.deinit(a); abbrev.deinit(a); return err; }; // 地址宽度
    if (fixups) |list| list.push(a, .{ .section = .info, .offset = info.items.len, .target = .abbrev }) catch { info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
    u32le(&info, a, 0) catch |err| { info.deinit(a); abbrev.deinit(a); return err; }; // 缩写表的偏移
    uleb(&info, a, 1) catch |err| { info.deinit(a); abbrev.deinit(a); return err; };
    cstr(&info, a, u.producer) catch |err| { info.deinit(a); abbrev.deinit(a); return err; };
    u16le(&info, a, 0x1d) catch |err| { info.deinit(a); abbrev.deinit(a); return err; }; // DW_LANG_C11：DWARF 5 里还没有 basalt 的编号，借 C 的（调试器不挑）
    cstr(&info, a, u.name) catch |err| { info.deinit(a); abbrev.deinit(a); return err; };
    cstr(&info, a, u.comp_dir) catch |err| { info.deinit(a); abbrev.deinit(a); return err; };
    if (fixups) |list| list.push(a, .{ .section = .info, .offset = info.items.len, .target = .line }) catch { info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
    u32le(&info, a, 0) catch |err| { info.deinit(a); abbrev.deinit(a); return err; }; // 行号表在 .debug_line 的开头
    address(&info, a, fixups, .info, lo) catch |err| { info.deinit(a); abbrev.deinit(a); return err; };
    u64le(&info, a, hi - lo) catch |err| { info.deinit(a); abbrev.deinit(a); return err; };
    // 基本类型放在最前面：变量的类型引用是从单元开头算的偏移（info 缓冲区从单元头开始，位置就是偏移）
    // 类型之间会互相引用（指针指着后面的类型、结构体里有指向自己的指针）：先量一遍每个类型占多少字节（引用都是固定的 4 字节）得到偏移，再真的写
    const unit_head = info.items.len as u32;
    var type_at: List(u32) = .{};
    for (0..u.types.len) |_| type_at.push(a, 0) catch { type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
    var tb: List(u8) = .{};
    var pass: u32 = 0;
    while (pass < 2) : (pass += 1) {
        tb.clear();
        for (u.types, 0..) |ty, i| {
            type_at.items[i] = unit_head + (tb.items.len as u32);
            write_type(&tb, a, ty, type_at.items) catch |err| { tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        }
    }
    var lists: List(u8) = .{};
    info.append_slice(a, tb.items) catch { lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
    for (u.funcs) |f| {
        var origins: List(u32) = .{};
        for (f.inlinees) |origin| {
            if (origin.name.len == 0 or origin.line == 0 or origin.result_type >= type_at.items.len) { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_type; };
            origins.push(a, info.items.len as u32) catch { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
            uleb(&info, a, 20) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            cstr(&info, a, origin.name) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            u32le(&info, a, type_at.items[origin.result_type]) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            if (origin.file >= #max(u.files.len, 1)) { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_range; };
            uleb(&info, a, origin.file) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            uleb(&info, a, origin.line) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            uleb(&info, a, 3) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }; // DW_INL_declared_inlined
        }
        const children = f.vars.len != 0 or f.labels.len != 0;
        const code: u8 = if (f.result_type == null) (if (children) 4 else 2) else (if (children) 17 else 16);
        uleb(&info, a, code) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        cstr(&info, a, f.name) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        if (f.result_type) |idx| {
            if (idx >= type_at.items.len) { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_type; };
            u32le(&info, a, type_at.items[idx]) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        }
        uleb(&info, a, f.file) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        uleb(&info, a, f.line) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        address(&info, a, fixups, .info, f.low) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        u64le(&info, a, f.size) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        if (!children) {
            if (f.blocks.len != 0) { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_range; };
            origins.deinit(a);
            continue;
        }
        uleb(&info, a, 1) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }; // 帧基址：DW_OP_call_frame_cfa
        b(&info, a, 0x9c) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        for (f.labels) |label| {
            if (label.offset >= f.size or label.name.len == 0 or label.name.index_of_byte(0) != null) { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_range; };
            uleb(&info, a, 22) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            cstr(&info, a, label.name) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            address(&info, a, fixups, .info, f.low + label.offset) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        }
        var scopes = Scopes.init(f.blocks, f.size) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        const scope_files = mem.alloc(a, u32, f.blocks.len + 1) catch |err| { origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
        scope_files[0] = f.file;
        for (f.vars) |v| {
            if (v.scope > f.blocks.len or (v.is_param and v.scope != 0 and f.blocks[v.scope - 1].site == null)) { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_range; };
            while (scopes.next(v.scope) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }) |event| {
                switch (event) {
                    .enter => |block| {
                        scope_files[scopes.active] = scope_files[block.parent];
                        if (block.site) |site| {
                            if (site.origin >= origins.items.len) { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_range; };
                            uleb(&info, a, 21) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                            u32le(&info, a, origins.items[site.origin]) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                            uleb(&info, a, scope_files[block.parent]) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                            uleb(&info, a, site.call_line) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                            scope_files[scopes.active] = f.inlinees[site.origin].file;
                        } else uleb(&info, a, 18) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                        address(&info, a, fixups, .info, f.low + block.begin) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                        u64le(&info, a, block.end - block.begin) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                    },
                    .leave => b(&info, a, 0) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; },
                }
            }
            const first: u64 = if (v.live == null) 5 else 14;
            uleb(&info, a, if (v.is_param) first else first + 1) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            cstr(&info, a, v.name) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            if (v.type_index >= type_at.items.len) { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_type; };
            u32le(&info, a, type_at.items[v.type_index]) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            var loc: List(u8) = .{}; // DW_OP_fbreg 偏移
            b(&loc, a, 0x91) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            sleb(&loc, a, v.frame_offset) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            if (v.indirect) |offset| {
                b(&loc, a, 0x06) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }; // DW_OP_deref
                b(&loc, a, 0x23) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }; // DW_OP_plus_uconst
                uleb(&loc, a, offset) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            }
            if (v.live) |span| {
                if (span.begin >= span.end or span.end > f.size) { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_range; };
                if (v.scope != 0) {
                    const block = f.blocks[v.scope - 1];
                    if (span.begin < block.begin or span.end > block.end) { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.invalid_range; };
                }
                if (lists.items.len == 0) {
                    u32le(&lists, a, 0) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                    u16le(&lists, a, 5) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                    b(&lists, a, 8) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                    b(&lists, a, 0) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                    u32le(&lists, a, 0) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }; // DW_FORM_sec_offset 直接指向列表，不另建索引
                }
                if (fixups) |list| list.push(a, .{ .section = .info, .offset = info.items.len, .target = .loclists, .addend = lists.items.len }) catch { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
                u32le(&info, a, if (fixups == null) lists.items.len as u32 else 0) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                b(&lists, a, 4) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }; // DW_LLE_offset_pair 相对编译单元的 low_pc
                uleb(&lists, a, f.low - lo + span.begin) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                uleb(&lists, a, f.low - lo + span.end) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                uleb(&lists, a, loc.items.len) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                lists.append_slice(a, loc.items) catch { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
                b(&lists, a, 0) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
            } else {
                uleb(&info, a, loc.items.len) catch |err| { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
                info.append_slice(a, loc.items) catch { loc.deinit(a); mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
            }
            loc.deinit(a);
        }
        while (scopes.next(null) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }) |_| (b(&info, a, 0) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; });
        b(&info, a, 0) catch |err| { mem.free(a, scope_files); origins.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }; // 函数的子项结束
        mem.free(a, scope_files);
        origins.deinit(a);
    }
    b(&info, a, 0) catch |err| { lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; }; // 编译单元的子项结束
    patch32(info.items, 0, (info.items.len - 4) as u32);

    var line: List(u8) = .{};
    line_program(&line, a, u, fixups) catch |err| { line.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return err; };
    if (lists.items.len != 0) patch32(lists.items, 0, (lists.items.len - 4) as u32);
    const ab = abbrev.to_owned_slice(a) catch { line.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
    const di = info.to_owned_slice(a) catch { mem.free(a, ab); line.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
    const dl = line.to_owned_slice(a) catch { mem.free(a, di); mem.free(a, ab); line.deinit(a); lists.deinit(a); tb.deinit(a); type_at.deinit(a); info.deinit(a); abbrev.deinit(a); return error.out_of_memory; };
    const outcome: Error!Sections = finish: {
        break :finish .{ .abbrev = ab, .info = di, .line = dl, .loclists = lists.to_owned_slice(a) catch break :finish error.out_of_memory };
    };
    if (outcome) |_| {} else |_| { mem.free(a, dl); mem.free(a, di); mem.free(a, ab); line.deinit(a); lists.deinit(a); }
    tb.deinit(a);
    type_at.deinit(a);
    if (outcome) |_| {} else |_| { info.deinit(a); abbrev.deinit(a); }
    return outcome;
}

fn type_ref(refs: []const u32, i: u32) Error!u32 {
    if (i >= refs.len) return error.invalid_type;
    return refs[i];
}

fn write_type(o: *List(u8), a: mem.Allocator, ty: Type, refs: []const u32) Error!void {
    switch (ty.kind) {
        .base => {
            uleb(o, a, 3) catch |err| return err;
            cstr(o, a, ty.name) catch |err| return err;
            uleb(o, a, ty.size) catch |err| return err;
            uleb(o, a, ty.encoding) catch |err| return err;
        },
        .pointer => {
            uleb(o, a, 7) catch |err| return err;
            uleb(o, a, 8) catch |err| return err;
            u32le(o, a, type_ref(refs, ty.target) catch |err| return err) catch |err| return err;
        },
        .structure, .overlay => {
            uleb(o, a, if (ty.kind == .structure) 8 else 19) catch |err| return err;
            cstr(o, a, ty.name) catch |err| return err;
            uleb(o, a, ty.size) catch |err| return err;
            for (ty.members) |m| {
                if (ty.kind == .overlay and m.offset != 0) return error.invalid_type;
                uleb(o, a, 9) catch |err| return err;
                cstr(o, a, m.name) catch |err| return err;
                u32le(o, a, type_ref(refs, m.type_index) catch |err| return err) catch |err| return err;
                uleb(o, a, m.offset) catch |err| return err;
            }
            b(o, a, 0) catch |err| return err;
        },
        .enumeration => {
            uleb(o, a, 12) catch |err| return err;
            cstr(o, a, ty.name) catch |err| return err;
            uleb(o, a, ty.size) catch |err| return err;
            u32le(o, a, type_ref(refs, ty.target) catch |err| return err) catch |err| return err; // 底层整数类型
            for (ty.enumerators) |e| {
                uleb(o, a, 13) catch |err| return err;
                cstr(o, a, e.name) catch |err| return err;
                sleb(o, a, e.value) catch |err| return err;
            }
            b(o, a, 0) catch |err| return err;
        },
        .array => {
            uleb(o, a, 10) catch |err| return err;
            u32le(o, a, type_ref(refs, ty.target) catch |err| return err) catch |err| return err;
            uleb(o, a, 11) catch |err| return err;
            uleb(o, a, ty.count) catch |err| return err;
            b(o, a, 0) catch |err| return err;
        },
    }
}

fn patch32(buf: []u8, at: usize, v: u32) void {
    buf[at] = #trunc(u8, v);
    buf[at + 1] = #trunc(u8, v >> 8);
    buf[at + 2] = #trunc(u8, v >> 16);
    buf[at + 3] = #trunc(u8, v >> 24);
}

fn address(o: *List(u8), a: mem.Allocator, fixups: ?*List(Fixup), section: Fixup.Section, value: u64) Error!void {
    if (fixups) |list| {
        list.push(a, .{ .section, .offset = o.items.len, .target = .text, .addend = value }) catch return error.out_of_memory;
        u64le(o, a, 0) catch |err| return err;
    } else u64le(o, a, value) catch |err| return err;
}

// 行号程序（DWARF 5）：每个序列设一次地址，后续行和序列结束只记录增量。
fn line_program(o: *List(u8), a: mem.Allocator, u: *const Unit, fixups: ?*List(Fixup)) Error!void {
    u32le(o, a, 0) catch |err| return err; // 单元长度（回填）
    u16le(o, a, 5) catch |err| return err;
    b(o, a, 8) catch |err| return err; // 地址宽度
    b(o, a, 0) catch |err| return err; // 段选择符宽度
    u32le(o, a, 0) catch |err| return err; // 头长度（回填）
    const hdr_start = o.items.len;
    b(o, a, 1) catch |err| return err; // 最小指令长度
    b(o, a, 1) catch |err| return err; // 每条指令的操作数
    b(o, a, 1) catch |err| return err; // 默认 is_stmt
    b(o, a, 0xfb) catch |err| return err; // line_base = -5
    b(o, a, 14) catch |err| return err; // line_range
    b(o, a, 13) catch |err| return err; // 标准操作码 1..12，后面的特殊操作码从 13 起
    for ([_]u8{ 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 }) |n| (b(o, a, n) catch |err| return err);
    b(o, a, 1) catch |err| return err; // 目录的格式：一对
    uleb(o, a, 1) catch |err| return err; // DW_LNCT_path
    uleb(o, a, form_string) catch |err| return err;
    uleb(o, a, #max(u.dirs.len, 1)) catch |err| return err;
    if (u.dirs.len == 0) (cstr(o, a, u.comp_dir) catch |err| return err) else for (u.dirs) |d| (cstr(o, a, d) catch |err| return err);
    b(o, a, 2) catch |err| return err; // 文件的格式：路径、目录号
    uleb(o, a, 1) catch |err| return err;
    uleb(o, a, form_string) catch |err| return err;
    uleb(o, a, 2) catch |err| return err; // DW_LNCT_directory_index
    uleb(o, a, form_udata) catch |err| return err;
    uleb(o, a, #max(u.files.len, 1)) catch |err| return err;
    if (u.files.len == 0) {
        cstr(o, a, u.name) catch |err| return err;
        uleb(o, a, 0) catch |err| return err;
    } else {
        for (u.files) |f| {
            cstr(o, a, f.name) catch |err| return err;
            uleb(o, a, f.dir) catch |err| return err;
        }
    }
    patch32(o.items, 8, (o.items.len - hdr_start) as u32); // 头长度：从“最小指令长度”到头结束
    var cur_addr: u64 = 0;
    var cur_line: i64 = 1;
    var cur_file: u32 = 1; // DWARF 5 的默认文件号是 1
    var in_seq = false;
    for (u.rows) |r| {
        if (!in_seq) { // 一个序列开头：设地址
            b(o, a, 0) catch |err| return err;
            uleb(o, a, 9) catch |err| return err;
            b(o, a, 2) catch |err| return err; // DW_LNE_set_address
            address(o, a, fixups, .line, r.addr) catch |err| return err;
            cur_addr = r.addr;
            in_seq = true;
        } else if (r.addr != cur_addr) {
            b(o, a, 2) catch |err| return err; // DW_LNS_advance_pc
            uleb(o, a, r.addr - cur_addr) catch |err| return err;
            cur_addr = r.addr;
        }
        if (r.end_sequence) {
            b(o, a, 0) catch |err| return err;
            uleb(o, a, 1) catch |err| return err;
            b(o, a, 1) catch |err| return err; // DW_LNE_end_sequence
            in_seq = false;
            cur_line = 1;
            cur_file = 1;
            continue;
        }
        if (r.file != cur_file) {
            b(o, a, 4) catch |err| return err; // DW_LNS_set_file
            uleb(o, a, r.file) catch |err| return err;
            cur_file = r.file;
        }
        if (r.line as i64 != cur_line) {
            b(o, a, 3) catch |err| return err; // DW_LNS_advance_line
            sleb(o, a, r.line as i64 - cur_line) catch |err| return err;
            cur_line = r.line as i64;
        }
        b(o, a, 1) catch |err| return err; // DW_LNS_copy：记一行
    }
    patch32(o.items, 0, (o.items.len - 4) as u32);
}

// 把调试段包成 ELF64 可重定位目标文件（x86-64，小端）：工具（llvm-dwarfdump、llvm-symbolizer）能直接读。
// 段里的地址都是绝对的、没有重定位。返回的字节归调用方
pub fn to_elf(a: mem.Allocator, s: *const Sections) Error![]u8 {
    const names = "\x00.debug_abbrev\x00.debug_info\x00.debug_line\x00.shstrtab\x00.debug_loclists\x00";
    const all = [_][]const u8{ s.abbrev, s.info, s.line, names, s.loclists };
    const bodies = all[0..if (s.loclists.len == 0) 4 else 5];
    const name_at = [_]u32{ 1, 15, 27, 39, 49 };
    var out: List(u8) = .{};
    const outcome: Error![]u8 = finish: {
        // ELF 头（64 字节）
        for ([_]u8{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0 }) |x| (b(&out, a, x) catch |err| break :finish err);
        u64le(&out, a, 0) catch |err| break :finish err;
        u16le(&out, a, 1) catch |err| break :finish err; // ET_REL
        u16le(&out, a, 62) catch |err| break :finish err; // EM_X86_64
        u32le(&out, a, 1) catch |err| break :finish err;
        u64le(&out, a, 0) catch |err| break :finish err; // 入口
        u64le(&out, a, 0) catch |err| break :finish err; // 程序头表
        const shoff_at = out.items.len;
        u64le(&out, a, 0) catch |err| break :finish err; // 节表的偏移（回填）
        u32le(&out, a, 0) catch |err| break :finish err;
        u16le(&out, a, 64) catch |err| break :finish err;
        u16le(&out, a, 0) catch |err| break :finish err;
        u16le(&out, a, 0) catch |err| break :finish err;
        u16le(&out, a, 64) catch |err| break :finish err;
        u16le(&out, a, (bodies.len + 1) as u16) catch |err| break :finish err;
        u16le(&out, a, 4) catch |err| break :finish err; // 节名表是第 4 节
        var offs: [5]u64 = undefined;
        for (bodies, 0..) |body, i| {
            offs[i] = out.items.len as u64;
            out.append_slice(a, body) catch break :finish error.out_of_memory;
        }
        while (out.items.len % 8 != 0) (b(&out, a, 0) catch |err| break :finish err);
        const sh = out.items.len;
        out.items[shoff_at] = 0; // 回填节表偏移（文件不大：低 4 字节够）
        patch32(out.items, shoff_at, sh as u32);
        for (0..64) |_| (b(&out, a, 0) catch |err| break :finish err); // 第 0 节：空
        for (bodies, 0..) |body, i| {
            u32le(&out, a, name_at[i]) catch |err| break :finish err;
            u32le(&out, a, if (i == 3) 3 else 1) catch |err| break :finish err; // SHT_STRTAB / SHT_PROGBITS
            u64le(&out, a, 0) catch |err| break :finish err; // 标志（调试段不加载）
            u64le(&out, a, 0) catch |err| break :finish err;
            u64le(&out, a, offs[i]) catch |err| break :finish err;
            u64le(&out, a, body.len as u64) catch |err| break :finish err;
            u32le(&out, a, 0) catch |err| break :finish err;
            u32le(&out, a, 0) catch |err| break :finish err;
            u64le(&out, a, 1) catch |err| break :finish err;
            u64le(&out, a, 0) catch |err| break :finish err;
        }
        break :finish out.to_owned_slice(a) catch break :finish error.out_of_memory;
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .dwarf.{Dwarf};
import .frame.{Frame};

// 样例的形参、局部变量和基本类型
const sample_vars = [_]Var{
    .{ .name = "argc", .type_index = 0, .frame_offset = -20, .is_param = true },
    .{ .name = "total", .type_index = 1, .frame_offset = -32 },
    .{ .name = "head", .type_index = 3, .frame_offset = -40 },
    .{ .name = "grid", .type_index = 4, .frame_offset = -56 },
};
const sample_members = [_]Member{ .{ .name = "x", .type_index = 0, .offset = 0 }, .{ .name = "next", .type_index = 3, .offset = 8 } };
const sample_colors = [_]Enumerator{ .{ .name = "red", .value = 0 }, .{ .name = "green", .value = 1 }, .{ .name = "blue", .value = -2 } };
const sample_types = [_]Type{
    .{ .name = "i32", .size = 4, .encoding = enc_signed },
    .{ .name = "f64", .size = 8, .encoding = enc_float },
    .{ .kind = .structure, .name = "Node", .size = 16, .members = &sample_members },
    .{ .kind = .pointer, .target = 2 }, // *Node：结构体里的 next 指向它（向后的引用）
    .{ .kind = .array, .target = 0, .count = 4 }, // [4]i32
    .{ .kind = .enumeration, .name = "Color", .size = 4, .target = 0, .enumerators = &sample_colors },
};

fn sample() Unit {
    const F = struct {
        const dirs = [_][]const u8{"/proj"};
        const files = [_]File{ .{ .dir = 0, .name = "main.bsl" }, .{ .dir = 0, .name = "main.bsl" }, .{ .dir = 0, .name = "util.bsl" } };
        const funcs = [_]Func{
            .{ .name = "app.main", .low = 0x1000, .size = 0x40, .file = 1, .line = 10, .vars = &sample_vars },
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
    return .{ .name = "main.bsl", .comp_dir = "/proj", .dirs = &F.dirs, .files = &F.files, .types = &sample_types, .funcs = &F.funcs, .rows = &F.rows };
}

fn expect_frame(a: mem.Allocator, d: *const Dwarf, addr: u64, func: []const u8, file: []const u8, line: u32) anyerror!void {
    var frames: List(Frame) = .{};
    const failed_with: ?anyerror = finish: {
        #expect(d.lookup(a, addr, &frames) catch |err| break :finish err) catch |err| break :finish err;
        #expect(frames.items.len == 1) catch |err| break :finish err;
        #expect(frames.items[0].func == func) catch |err| break :finish err;
        #expect(frames.items[0].file == file) catch |err| break :finish err;
        #expect(frames.items[0].line == line) catch |err| break :finish err;
        break :finish null;
    };
    frames.deinit(a);
    if (failed_with) |failure| return failure;
}

test "DWARF 写出：拒绝悬空类型引用和带偏移的联合成员" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        var members = [_]Member{.{ .name = "value", .type_index = 0, .offset = 1 }};
        const types = [_]Type{
            .{ .name = "u32", .size = 4 },
            .{ .kind = .overlay, .name = "Payload", .size = 4, .members = &members },
        };
        const u = Unit{ .name = "types.bsl", .types = &types };
        #expect_error(error.invalid_type, encode(a, &u)) catch |err| break :finish err;
        members[0].offset = 0;
        members[0].type_index = 2;
        #expect_error(error.invalid_type, encode(a, &u)) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "DWARF 写出：无参函数的结果类型必须指向有效条目" {
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    var funcs = [_]Func{.{ .name = "answer", .low = 0x1000, .size = 16, .result_type = 0 }};
    const types = [_]Type{.{ .name = "i32", .size = 4, .encoding = enc_signed }};
    const unit = Unit{ .name = "answer.bsl", .funcs = &funcs, .types = &types };
    const sections = encode(a, &unit) catch |err| { arena.deinit(); return err; };
    var reader = Dwarf.open(a, .{ .info = sections.info, .abbrev = sections.abbrev, .line = sections.line }) catch |err| { arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        #expect((reader.find_function("answer") catch |err| break :finish err).? == 0x1000) catch |err| break :finish err;
        funcs[0].result_type = 1;
        #expect_error(error.invalid_type, encode(a, &unit)) catch |err| break :finish err;
        break :finish null;
    };
    reader.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "DWARF 写出：第二个函数的变量只在存活区间可见" {
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    var vars = [_]Var{.{ .name = "v", .frame_offset = -24, .live = .{ .begin = 9, .end = 20 } }};
    const funcs = [_]Func{
        .{ .name = "first", .low = 0x1000, .size = 32 },
        .{ .name = "second", .low = 0x1100, .size = 32, .vars = &vars },
    };
    const unit = Unit{ .name = "vars.bsl", .funcs = &funcs, .types = &sample_types };
    const s = encode(a, &unit) catch |err| { arena.deinit(); return err; };
    var d = Dwarf.open(a, .{ .info = s.info, .abbrev = s.abbrev, .line = s.line, .loclists = s.loclists }) catch |err| { arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        for ([_]u64{ 8, 9, 19, 20 }) |off| {
            const found = d.locals_at(a, 0x1100 + off) catch |err| break :finish err;
            #expect(found.len == (if (off >= 9 and off < 20) 1 else 0)) catch |err| break :finish err;
            if (found.len != 0) (#expect(found[0].frame_cfa and found[0].fbreg == -24 and found[0].name == "v") catch |err| break :finish err);
        }
        vars[0].live = .{ .begin = 10, .end = 33 };
        #expect_error(error.invalid_range, encode(a, &unit)) catch |err| break :finish err;
        break :finish null;
    };
    d.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "DWARF 写出：编出来的三个段用 dwarf.bsl 读回来，函数名、文件、行都对" {
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    const u = sample();
    const s = encode(a, &u) catch |err| { arena.deinit(); return err; };
    // 把 .text、缩写表、行表都放在偏移零，应用重定位后应该与直接编码逐字节一致。
    var fixups: List(Fixup) = .{};
    const obj = encode_relocatable(a, &u, &fixups) catch |err| { fixups.deinit(a); arena.deinit(); return err; };
    #expect(fixups.items.len == 6) catch |err| { fixups.deinit(a); arena.deinit(); return err; };
    for (fixups.items) |rel| {
        const dest = if (rel.section == .line) obj.line else obj.info;
        if (rel.target == .text) {
            #expect(mem.read(u64, dest[rel.offset..].ptr, .little) == 0) catch |err| { fixups.deinit(a); arena.deinit(); return err; };
            mem.write(u64, dest[rel.offset..].ptr, rel.addend, .little);
        }
    }
    #expect(s.info == obj.info and s.line == obj.line and s.abbrev == obj.abbrev) catch |err| { fixups.deinit(a); arena.deinit(); return err; };
    var d = Dwarf.open(a, .{ .info = s.info, .abbrev = s.abbrev, .line = s.line }) catch |err| { fixups.deinit(a); arena.deinit(); return err; };
    const vars = d.locals_at(a, 0x1000) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    #expect(vars.len == sample_vars.len) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    const grid = d.type_info(a, vars[3].type_ref) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    #expect(grid.kind == .array and grid.size == 16) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    const item = d.type_info(a, grid.target) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    #expect(item.kind == .signed and item.size == 4 and item.name == "i32") catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    expect_frame(a, &d, 0x1000, "app.main", "/proj/main.bsl", 10) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    expect_frame(a, &d, 0x1012, "app.main", "/proj/main.bsl", 11) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    expect_frame(a, &d, 0x103f, "app.main", "/proj/main.bsl", 9) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    expect_frame(a, &d, 0x1040, "app.util.helper", "/proj/util.bsl", 3) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    expect_frame(a, &d, 0x106f, "app.util.helper", "/proj/util.bsl", 300) catch |err| { d.deinit(); fixups.deinit(a); arena.deinit(); return err; };
    var frames: List(Frame) = .{};
    const failed_with: ?anyerror = finish: {
        #expect(!(d.lookup(a, 0x2000, &frames) catch |err| break :finish err)) catch |err| break :finish err;
        break :finish null;
    };
    frames.deinit(a);
    d.deinit();
    fixups.deinit(a);
    arena.deinit();
    if (failed_with) |failure| return failure;
}
