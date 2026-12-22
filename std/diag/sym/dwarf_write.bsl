//*
DWARF 5 写出。一个编译单元生成 .debug_abbrev、.debug_info 和 .debug_line。
encode 用已知地址写出，to_elf 可单独封装调试段。encode_relocatable 另外记录需要链接器修正的字段，
调用方负责目标文件格式、符号和重定位。DWARF 32，地址宽度 8；变量相对 CFA 定位，指定存活区间时另写 .debug_loclists。
*//

import std.core.mem;
import std.core.collections.{List, RawList};
import .frame.{Block, Scopes};

pub const File = struct { dir: u32 = 0, name: []const u8 };
pub const Row = struct { addr: u64, file: u32 = 0, line: u32, end_sequence: bool = false };
pub const Kind = enum { base, pointer, structure, array, enumeration, overlay };
pub const Enumerator = struct { name: []const u8, value: i64 };
pub const Member = struct { name: []const u8, type_index: u32, offset: u32 };
// 类型：基本类型（name、size、encoding）、指针（target）、结构体（name、size、members）、数组（target 是元素、count 个）；target / type_index 是 Unit.types 的下标
pub const Type = struct {
    kind: Kind = .base,
    name: []const u8 = "",
    size: u32 = 0,
    encoding: u8 = enc_unsigned,
    target: u32 = 0,
    members: []const Member = &.{},
    count: u64 = 0,
    enumerators: []const Enumerator = &.{}
};
pub const BaseType = Type;
// 形参 / 局部变量：在帧里的位置（相对帧基址 DW_OP_call_frame_cfa 的偏移；给了 reg 就相对那个寄存器，DW_OP_bregN）和类型（Unit.types 的下标）
pub const Lifetime = struct { begin: u64, end: u64 }; // 相对函数入口，左闭右开
pub const Var = struct {
    name: []const u8,
    type_index: u32 = 0,
    frame_offset: i64,
    reg: ?u8 = null,
    indirect: ?u32 = null,
    is_param: bool = false,
    live: ?Lifetime = null,
    scope: u32 = 0
};
pub const Inlinee = struct { file: u32 = 0, name: []const u8, line: u32, result_type: u32 };
pub const Label = struct { name: []const u8, offset: u32 };
pub const Func = struct {
    labels: []const Label = &.{},
    inlinees: []const Inlinee = &.{},
    name: []const u8,
    low: u64,
    size: u64,
    file: u32 = 0,
    line: u32 = 0,
    result_type: ?u32 = null,
    vars: []const Var = &.{},
    blocks: []const Block = &.{}
};

// DW_ATE_*
pub const enc_boolean: u8 = 2;
pub const enc_float: u8 = 4;
pub const enc_signed: u8 = 5;
pub const enc_unsigned: u8 = 7;

// 单元级的变量（全局变量）：地址由调用方按符号重定位（Fixup 的 symbol / tls_symbol，symbol 原样带回去）
pub const Global = struct {
    name: []const u8,
    type_index: u32 = 0,
    external: bool = true,
    tls: bool = false,
    symbol: u32 = 0,
    file: u32 = 0,
    line: u32 = 0
};

pub const Unit = struct {
    producer: []const u8 = "basalt",
    name: []const u8, // 主源文件
    comp_dir: []const u8 = "",
    dirs: []const []const u8 = &.{}, // 目录表（0 号是编译目录）
    files: []const File = &.{}, // 文件表（DWARF 5：0 号是主源文件）
    types: []const BaseType = &.{}, // 基本类型（变量的类型指到这里）
    funcs: []const Func = &.{},
    globals: []const Global = &.{},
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

fn attr(o: *BytesWriter, at: u8, form: u8) void {
    o.uleb(at);
    o.uleb(form);
}

// 三个段（调用方用 a 释放每一个）
// 跨节引用不能只写零。链接多个对象时每个单元的缩写表和行表都会有各自的新起点。
pub const Fixup = struct {
    pub const Section = enum { info, line };
    pub const Target = enum { text, abbrev, line, loclists, symbol, tls_symbol }; // symbol：全局变量的地址；tls_symbol：线程局部变量的 DTPOFF
    section: Section,
    offset: usize,
    target: Target,
    addend: u64 = 0,
    symbol: u32 = 0, // target 是 symbol / tls_symbol 时：Global.symbol
};

// 无返回类型的函数保留原缩写 2 / 4。16 / 17 带结果类型，引用与变量共用的类型表。
fn function_abbrev(abbrev: *BytesWriter, id: u8) void {
    const children = id == 4 or id == 17;
    abbrev.uleb(id);
    abbrev.uleb(tag_subprogram);
    abbrev.byte(if (children) 1 else 0);
    attr(abbrev, at_name, form_string);
    if (id >= 16) (attr(abbrev, at_type, form_ref4));
    attr(abbrev, at_decl_file, form_udata);
    attr(abbrev, at_decl_line, form_udata);
    attr(abbrev, at_low_pc, form_addr);
    attr(abbrev, at_high_pc, form_data8);
    if (children) (attr(abbrev, at_frame_base, form_exprloc));
    attr(abbrev, 0, 0);
}

pub fn encode(a: mem.Allocator, u: *const Unit) !Sections {
    return encode_relocatable(a, u, null);
}

// fixups 非空时写入 RELA 所用的零占位，把实际节内偏移作为加数交给调用者。
pub fn encode_relocatable(a: mem.Allocator, u: *const Unit, fixups: ?*RawList(Fixup)) !Sections {
    // 缩写表：1 编译单元（有子项）、2 函数
    var abbrev = BytesWriter.init(a);
    errdefer abbrev.list.deinit(a);
    abbrev.uleb(1);
    abbrev.uleb(tag_compile_unit);
    abbrev.byte(1); // DW_CHILDREN_yes
    attr(&abbrev, at_producer, form_string);
    attr(&abbrev, at_language, form_data2);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_comp_dir, form_string);
    attr(&abbrev, at_stmt_list, form_sec_offset);
    attr(&abbrev, at_low_pc, form_addr);
    attr(&abbrev, at_high_pc, form_data8); // 长度
    attr(&abbrev, 0, 0);
    function_abbrev(&abbrev, 2);
    abbrev.uleb(3); // 基本类型
    abbrev.uleb(tag_base_type);
    abbrev.byte(0);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_byte_size, form_udata);
    attr(&abbrev, at_encoding, form_udata);
    attr(&abbrev, 0, 0);
    function_abbrev(&abbrev, 4);
    abbrev.uleb(5); // 形参
    abbrev.uleb(tag_formal_parameter);
    abbrev.byte(0);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_type, form_ref4);
    attr(&abbrev, at_location, form_exprloc);
    attr(&abbrev, 0, 0);
    abbrev.uleb(6); // 局部变量
    abbrev.uleb(tag_variable);
    abbrev.byte(0);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_type, form_ref4);
    attr(&abbrev, at_location, form_exprloc);
    attr(&abbrev, 0, 0);
    abbrev.uleb(7); // 指针
    abbrev.uleb(tag_pointer_type);
    abbrev.byte(0);
    attr(&abbrev, at_byte_size, form_udata);
    attr(&abbrev, at_type, form_ref4);
    attr(&abbrev, 0, 0);
    abbrev.uleb(8); // 结构体（有子项：成员）
    abbrev.uleb(tag_structure_type);
    abbrev.byte(1);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_byte_size, form_udata);
    attr(&abbrev, 0, 0);
    abbrev.uleb(9); // 成员
    abbrev.uleb(tag_member);
    abbrev.byte(0);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_type, form_ref4);
    attr(&abbrev, at_data_member_location, form_udata);
    attr(&abbrev, 0, 0);
    abbrev.uleb(10); // 数组（有子项：范围）
    abbrev.uleb(tag_array_type);
    abbrev.byte(1);
    attr(&abbrev, at_type, form_ref4);
    attr(&abbrev, 0, 0);
    abbrev.uleb(11); // 数组的范围
    abbrev.uleb(tag_subrange_type);
    abbrev.byte(0);
    attr(&abbrev, at_count, form_udata);
    attr(&abbrev, 0, 0);
    abbrev.uleb(12); // 枚举（有子项：枚举值）
    abbrev.uleb(tag_enumeration_type);
    abbrev.byte(1);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_byte_size, form_udata);
    attr(&abbrev, at_type, form_ref4);
    attr(&abbrev, 0, 0);
    abbrev.uleb(13); // 枚举值
    abbrev.uleb(tag_enumerator);
    abbrev.byte(0);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_const_value, form_sdata);
    attr(&abbrev, 0, 0);
    for tag, i in ([_]u8{ tag_formal_parameter, tag_variable }), [0..) {
        abbrev.uleb(14 + i);
        abbrev.uleb(tag);
        abbrev.byte(0);
        attr(&abbrev, at_name, form_string);
        attr(&abbrev, at_type, form_ref4);
        attr(&abbrev, at_location, form_sec_offset);
        attr(&abbrev, 0, 0);
    }
    function_abbrev(&abbrev, 16);
    function_abbrev(&abbrev, 17);
    abbrev.uleb(18);
    abbrev.uleb(0x0b); // DW_TAG_lexical_block
    abbrev.byte(1);
    attr(&abbrev, at_low_pc, form_addr);
    attr(&abbrev, at_high_pc, form_data8);
    attr(&abbrev, 0, 0);
    abbrev.uleb(19);
    abbrev.uleb(0x17); // DW_TAG_union_type
    abbrev.byte(1);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_byte_size, form_udata);
    attr(&abbrev, 0, 0);
    abbrev.uleb(20); // 被内联函数的抽象定义，多个调用点共享
    abbrev.uleb(tag_subprogram);
    abbrev.byte(0);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_type, form_ref4);
    attr(&abbrev, at_decl_file, form_udata);
    attr(&abbrev, at_decl_line, form_udata);
    attr(&abbrev, 0x20, form_udata); // DW_AT_inline
    attr(&abbrev, 0, 0);
    abbrev.uleb(21);
    abbrev.uleb(0x1d); // DW_TAG_inlined_subroutine
    abbrev.byte(1);
    attr(&abbrev, 0x31, form_ref4); // DW_AT_abstract_origin
    attr(&abbrev, 0x58, form_udata); // DW_AT_call_file
    attr(&abbrev, 0x59, form_udata); // DW_AT_call_line
    attr(&abbrev, at_low_pc, form_addr);
    attr(&abbrev, at_high_pc, form_data8);
    attr(&abbrev, 0, 0);
    abbrev.uleb(22);
    abbrev.uleb(0x0a); // DW_TAG_label
    abbrev.byte(0);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_low_pc, form_addr);
    attr(&abbrev, 0, 0);
    abbrev.uleb(23); // 单元级的变量（全局变量）
    abbrev.uleb(tag_variable);
    abbrev.byte(0);
    attr(&abbrev, at_name, form_string);
    attr(&abbrev, at_type, form_ref4);
    attr(&abbrev, at_decl_file, form_udata);
    attr(&abbrev, at_decl_line, form_udata);
    attr(&abbrev, 0x3f, 0x0b); // DW_AT_external, DW_FORM_data1
    attr(&abbrev, at_location, form_exprloc);
    attr(&abbrev, 0, 0);
    abbrev.byte(0); // 表结束

    // 编译单元覆盖的地址范围
    var lo: u64 = 0xffffffffffffffff;
    var hi: u64 = 0;
    for f in u.funcs {
        lo = #min(lo, f.low);
        const end = #checked_add(f.low, f.size) ?? return error.invalid_range;
        hi = #max(hi, end);
    }
    if (u.funcs.len == 0) lo = 0;

    var info = BytesWriter.init(a);
    errdefer info.list.deinit(a);
    info.put(u32, 0); // 单元长度（最后回填）
    info.put(u16, 5); // 版本
    info.byte(1); // DW_UT_compile
    info.byte(8); // 地址宽度
    if (fixups != null) fixups.push(a, .{ .section = .info, .offset = info.data().len, .target = .abbrev });
    info.put(u32, 0); // 缩写表的偏移
    info.uleb(1);
    info.cstr(u.producer);
    info.put(u16, 0x1d); // DW_LANG_C11：DWARF 5 里还没有 basalt 的编号，借 C 的（调试器不挑）
    info.cstr(u.name);
    info.cstr(u.comp_dir);
    if (fixups != null) fixups.push(a, .{ .section = .info, .offset = info.data().len, .target = .line });
    info.put(u32, 0); // 行号表在 .debug_line 的开头
    address(&info, a, fixups, .info, lo);
    info.put(u64, hi - lo);
    // 基本类型放在最前面：变量的类型引用是从单元开头算的偏移（info 缓冲区从单元头开始，位置就是偏移）
    // 类型之间会互相引用（指针指着后面的类型、结构体里有指向自己的指针）：先量一遍每个类型占多少字节（引用都是固定的 4 字节）得到偏移，再真的写
    const unit_head = info.data().len as u32;
    var type_at = List(u32).init(a);
    defer type_at.deinit();
    for _ in [0..u.types.len) { type_at.push(0); }
    var tb = BytesWriter.init(a);
    defer tb.list.deinit(a);
    var pass: u32 = 0;
    while (pass < 2) : (pass += 1) {
        tb.clear();
        for ty, i in u.types, [0..) {
            type_at.items[i] = unit_head + (tb.data().len as u32);
            try write_type(&tb, ty, type_at.items);
        }
    }
    var lists = BytesWriter.init(a);
    errdefer lists.list.deinit(a);
    info.add(tb.data());
    // 全局变量：DW_OP_addr 符号；线程局部的 DW_OP_const8u DTPOFF、DW_OP_form_tls_address
    for g in u.globals {
        if (g.type_index >= type_at.items.len) return error.invalid_type;
        info.uleb(23);
        info.cstr(g.name);
        info.put(u32, type_at.items[g.type_index]);
        info.uleb(g.file);
        info.uleb(g.line);
        info.byte(if (g.external) 1 else 0);
        info.uleb(if (g.tls) 10 else 9);
        info.byte(if (g.tls) 0x0e else 0x03);
        if (fixups != null)
            fixups.push(a, .{
                .section = .info,
                .offset = info.data().len,
                .target = if (g.tls) .tls_symbol else .symbol,
                .symbol = g.symbol
            });
        info.put(u64, 0);
        if (g.tls) info.byte(0x9b);
    }
    for f in u.funcs {
        var origins = List(u32).init(a);
        defer origins.deinit();
        for origin in f.inlinees {
            if (origin.name.len == 0 or origin.line == 0 or origin.result_type >= type_at.items.len)
                return error.invalid_type;
            origins.push(info.data().len as u32);
            info.uleb(20);
            info.cstr(origin.name);
            info.put(u32, type_at.items[origin.result_type]);
            if (origin.file >= #max(u.files.len, 1)) return error.invalid_range;
            info.uleb(origin.file);
            info.uleb(origin.line);
            info.uleb(3); // DW_INL_declared_inlined
        }
        const children = f.vars.len != 0 or f.labels.len != 0;
        const code: u8 = if (f.result_type == null) (if (children) 4 else 2) else (if (children) 17 else 16);
        info.uleb(code);
        info.cstr(f.name);
        if (f.result_type) |idx| {
            if (idx >= type_at.items.len) return error.invalid_type;
            info.put(u32, type_at.items[idx]);
        }
        info.uleb(f.file);
        info.uleb(f.line);
        address(&info, a, fixups, .info, f.low);
        info.put(u64, f.size);
        if (!children) {
            if (f.blocks.len != 0) return error.invalid_range;
            continue;
        }
        info.uleb(1); // 帧基址：DW_OP_call_frame_cfa
        info.byte(0x9c);
        for label in f.labels {
            if (label.offset >= f.size or label.name.len == 0 or label.name.index_of_byte(0) != null)
                return error.invalid_range;
            info.uleb(22);
            info.cstr(label.name);
            address(&info, a, fixups, .info, f.low + label.offset);
        }
        var scopes = try Scopes.init(f.blocks, f.size);
        const scope_files = mem.alloc(a, u32, f.blocks.len + 1);
        defer mem.free(a, scope_files);
        scope_files[0] = f.file;
        for v in f.vars {
            if (v.scope > f.blocks.len or (v.is_param and v.scope != 0 and f.blocks[v.scope - 1].site == null))
                return error.invalid_range;
            while (try scopes.next(v.scope)) |event| {
                switch (event) {
                    .enter => |block| {
                        scope_files[scopes.active] = scope_files[block.parent];
                        if (block.site) |site| {
                            if (site.origin >= origins.items.len) return error.invalid_range;
                            info.uleb(21);
                            info.put(u32, origins.items[site.origin]);
                            info.uleb(scope_files[block.parent]);
                            info.uleb(site.call_line);
                            scope_files[scopes.active] = f.inlinees[site.origin].file;
                        } else info.uleb(18);
                        address(&info, a, fixups, .info, f.low + block.begin);
                        info.put(u64, block.end - block.begin);
                    },
                    .leave => info.byte(0),
                }
            }
            const first: u64 = if (v.live == null) 5 else 14;
            info.uleb(if (v.is_param) first else first + 1);
            info.cstr(v.name);
            if (v.type_index >= type_at.items.len) return error.invalid_type;
            info.put(u32, type_at.items[v.type_index]);
            var loc = BytesWriter.init(a); // DW_OP_fbreg 偏移（或 DW_OP_bregN 偏移）
            defer loc.list.deinit(a);
            loc.byte(if (v.reg) |r| 0x70 + r else 0x91);
            loc.sleb(v.frame_offset);
            if (v.indirect) |offset| {
                loc.byte(0x06); // DW_OP_deref
                loc.byte(0x23); // DW_OP_plus_uconst
                loc.uleb(offset);
            }
            if (v.live) |span| {
                if (span.begin >= span.end or span.end > f.size) return error.invalid_range;
                if (v.scope != 0) {
                    const block = f.blocks[v.scope - 1];
                    if (span.begin < block.begin or span.end > block.end) return error.invalid_range;
                }
                if (lists.data().len == 0) {
                    lists.put(u32, 0);
                    lists.put(u16, 5);
                    lists.byte(8);
                    lists.byte(0);
                    lists.put(u32, 0); // DW_FORM_sec_offset 直接指向列表，不另建索引
                }
                if (fixups != null)
                    fixups.push(a, .{
                        .section = .info,
                        .offset = info.data().len,
                        .target = .loclists,
                        .addend = lists.data().len
                    });
                info.put(u32, if (fixups == null) lists.data().len as u32 else 0);
                lists.byte(4); // DW_LLE_offset_pair 相对编译单元的 low_pc
                lists.uleb(f.low - lo + span.begin);
                lists.uleb(f.low - lo + span.end);
                lists.uleb(loc.data().len);
                lists.add(loc.data());
                lists.byte(0);
            } else {
                info.uleb(loc.data().len);
                info.add(loc.data());
            }
        }
        while (try scopes.next(null)) |_| (info.byte(0));
        info.byte(0); // 函数的子项结束
    }
    info.byte(0); // 编译单元的子项结束
    patch32(info.data(), 0, (info.data().len - 4) as u32);

    var line = BytesWriter.init(a);
    errdefer line.list.deinit(a);
    line_program(&line, a, u, fixups);
    if (lists.data().len != 0) patch32(lists.data(), 0, (lists.data().len - 4) as u32);
    return .{
        .abbrev = abbrev.list.to_owned_slice(a),
        .info = info.list.to_owned_slice(a),
        .line = line.list.to_owned_slice(a),
        .loclists = lists.list.to_owned_slice(a)
    };
}

fn type_ref(refs: []const u32, i: u32) !u32 {
    if (i >= refs.len) return error.invalid_type;
    return refs[i];
}

fn write_type(o: *BytesWriter, ty: Type, refs: []const u32) !void {
    switch (ty.kind) {
        .base => {
            o.uleb(3);
            o.cstr(ty.name);
            o.uleb(ty.size);
            o.uleb(ty.encoding);
        },
        .pointer => {
            o.uleb(7);
            o.uleb(8);
            o.put(u32, try type_ref(refs, ty.target));
        },
        .structure, .overlay => {
            o.uleb(if (ty.kind == .structure) 8 else 19);
            o.cstr(ty.name);
            o.uleb(ty.size);
            for m in ty.members {
                if (ty.kind == .overlay and m.offset != 0) return error.invalid_type;
                o.uleb(9);
                o.cstr(m.name);
                o.put(u32, try type_ref(refs, m.type_index));
                o.uleb(m.offset);
            }
            o.byte(0);
        },
        .enumeration => {
            o.uleb(12);
            o.cstr(ty.name);
            o.uleb(ty.size);
            o.put(u32, try type_ref(refs, ty.target)); // 底层整数类型
            for e in ty.enumerators {
                o.uleb(13);
                o.cstr(e.name);
                o.sleb(e.value);
            }
            o.byte(0);
        },
        .array => {
            o.uleb(10);
            o.put(u32, try type_ref(refs, ty.target));
            o.uleb(11);
            o.uleb(ty.count);
            o.byte(0);
        },
    }
}

fn patch32(buf: []u8, at: usize, v: u32) void {
    buf[at] = #trunc(u8, v);
    buf[at + 1] = #trunc(u8, v >> 8);
    buf[at + 2] = #trunc(u8, v >> 16);
    buf[at + 3] = #trunc(u8, v >> 24);
}

fn address(o: *BytesWriter, a: mem.Allocator, fixups: ?*RawList(Fixup), section: Fixup.Section, value: u64) void {
    if (fixups != null) {
        fixups.push(a, .{ .section, .offset = o.data().len, .target = .text, .addend = value });
        o.put(u64, 0);
    } else o.put(u64, value);
}

// 行号程序（DWARF 5）：每个序列设一次地址，后续行和序列结束只记录增量。
fn line_program(o: *BytesWriter, a: mem.Allocator, u: *const Unit, fixups: ?*RawList(Fixup)) void {
    o.put(u32, 0); // 单元长度（回填）
    o.put(u16, 5);
    o.byte(8); // 地址宽度
    o.byte(0); // 段选择符宽度
    o.put(u32, 0); // 头长度（回填）
    const hdr_start = o.data().len;
    o.byte(1); // 最小指令长度
    o.byte(1); // 每条指令的操作数
    o.byte(1); // 默认 is_stmt
    o.byte(0xfb); // line_base = -5
    o.byte(14); // line_range
    o.byte(13); // 标准操作码 1..12，后面的特殊操作码从 13 起
    for n in ([_]u8{ 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 }) { (o.byte(n)); }
    o.byte(1); // 目录的格式：一对
    o.uleb(1); // DW_LNCT_path
    o.uleb(form_string);
    o.uleb(#max(u.dirs.len, 1));
    if (u.dirs.len == 0) (o.cstr(u.comp_dir)) else for d in u.dirs { (o.cstr(d)); }
    o.byte(2); // 文件的格式：路径、目录号
    o.uleb(1);
    o.uleb(form_string);
    o.uleb(2); // DW_LNCT_directory_index
    o.uleb(form_udata);
    o.uleb(#max(u.files.len, 1));
    if (u.files.len == 0) {
        o.cstr(u.name);
        o.uleb(0);
    } else {
        for f in u.files {
            o.cstr(f.name);
            o.uleb(f.dir);
        }
    }
    patch32(o.data(), 8, (o.data().len - hdr_start) as u32); // 头长度：从“最小指令长度”到头结束
    var cur_addr: u64 = 0;
    var cur_line: i64 = 1;
    var cur_file: u32 = 1; // DWARF 5 的默认文件号是 1
    var in_seq = false;
    for r in u.rows {
        if (!in_seq) { // 一个序列开头：设地址
            o.byte(0);
            o.uleb(9);
            o.byte(2); // DW_LNE_set_address
            address(o, a, fixups, .line, r.addr);
            cur_addr = r.addr;
            in_seq = true;
        } else if (r.addr != cur_addr) {
            o.byte(2); // DW_LNS_advance_pc
            o.uleb(r.addr - cur_addr);
            cur_addr = r.addr;
        }
        if (r.end_sequence) {
            o.byte(0);
            o.uleb(1);
            o.byte(1); // DW_LNE_end_sequence
            in_seq = false;
            cur_line = 1;
            cur_file = 1;
            continue;
        }
        if (r.file != cur_file) {
            o.byte(4); // DW_LNS_set_file
            o.uleb(r.file);
            cur_file = r.file;
        }
        if (r.line as i64 != cur_line) {
            o.byte(3); // DW_LNS_advance_line
            o.sleb(r.line as i64 - cur_line);
            cur_line = r.line as i64;
        }
        o.byte(1); // DW_LNS_copy：记一行
    }
    patch32(o.data(), 0, (o.data().len - 4) as u32);
}

// 把调试段包成 ELF64 可重定位目标文件（x86-64，小端）：工具（llvm-dwarfdump、llvm-symbolizer）能直接读。
// 段里的地址都是绝对的、没有重定位。返回的字节归调用方
pub fn to_elf(a: mem.Allocator, s: *const Sections) ![]u8 {
    const names = "\x00.debug_abbrev\x00.debug_info\x00.debug_line\x00.shstrtab\x00.debug_loclists\x00";
    const all = [_][]const u8{ s.abbrev, s.info, s.line, names, s.loclists };
    const bodies = all[0..if (s.loclists.len == 0) 4 else 5];
    const name_at = [_]u32{ 1, 15, 27, 39, 49 };
    var out = BytesWriter.init(a);
    errdefer out.list.deinit(a);
    // ELF 头（64 字节）
    for x in ([_]u8{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0 }) { (out.byte(x)); }
    out.put(u64, 0);
    out.put(u16, 1); // ET_REL
    out.put(u16, 62); // EM_X86_64
    out.put(u32, 1);
    out.put(u64, 0); // 入口
    out.put(u64, 0); // 程序头表
    const shoff_at = out.data().len;
    out.put(u64, 0); // 节表的偏移（回填）
    out.put(u32, 0);
    out.put(u16, 64);
    out.put(u16, 0);
    out.put(u16, 0);
    out.put(u16, 64);
    out.put(u16, (bodies.len + 1) as u16);
    out.put(u16, 4); // 节名表是第 4 节
    var offs: [5]u64 = undefined;
    for body, i in bodies, [0..) {
        offs[i] = out.data().len as u64;
        out.add(body);
    }
    while (out.data().len % 8 != 0) (out.byte(0));
    const sh = out.data().len;
    out.data()[shoff_at] = 0; // 回填节表偏移（文件不大：低 4 字节够）
    patch32(out.data(), shoff_at, sh as u32);
    for _ in [0..64) { (out.byte(0)); } // 第 0 节：空
    for body, i in bodies, [0..) {
        out.put(u32, name_at[i]);
        out.put(u32, if (i == 3) 3 else 1); // SHT_STRTAB / SHT_PROGBITS
        out.put(u64, 0); // 标志（调试段不加载）
        out.put(u64, 0);
        out.put(u64, offs[i]);
        out.put(u64, body.len as u64);
        out.put(u32, 0);
        out.put(u32, 0);
        out.put(u64, 1);
        out.put(u64, 0);
    }
    return out.list.to_owned_slice(a);
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .dwarf.{Dwarf};
import .frame.{Frame};
import std.core.io.{BytesWriter};

// 样例的形参、局部变量和基本类型
const sample_vars = [_]Var{
    .{ .name = "argc", .type_index = 0, .frame_offset = -20, .is_param = true },
    .{ .name = "total", .type_index = 1, .frame_offset = -32 },
    .{ .name = "head", .type_index = 3, .frame_offset = -40 },
    .{ .name = "grid", .type_index = 4, .frame_offset = -56 },
};
const sample_members = [_]Member{
    .{ .name = "x", .type_index = 0, .offset = 0 },
    .{ .name = "next", .type_index = 3, .offset = 8 }
};
const sample_colors = [_]Enumerator{
    .{ .name = "red", .value = 0 },
    .{ .name = "green", .value = 1 },
    .{ .name = "blue", .value = -2 }
};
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
        const files = [_]File{
            .{ .dir = 0, .name = "main.bsl" },
            .{ .dir = 0, .name = "main.bsl" },
            .{ .dir = 0, .name = "util.bsl" }
        };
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
    return .{
        .name = "main.bsl",
        .comp_dir = "/proj",
        .dirs = &F.dirs,
        .files = &F.files,
        .types = &sample_types,
        .funcs = &F.funcs,
        .rows = &F.rows
    };
}

fn expect_frame(a: mem.Allocator, d: *const Dwarf, addr: u64, func: []const u8, file: []const u8, line: u32) !void {
    var frames: RawList(Frame) = .{};
    defer frames.deinit(a);
    try #expect(try d.lookup(a, addr, &frames));
    try #expect(frames.items.len == 1);
    try #expect(frames.items[0].func == func);
    try #expect(frames.items[0].file == file);
    try #expect(frames.items[0].line == line);
}

test "DWARF 写出：拒绝悬空类型引用和带偏移的联合成员" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var members = [_]Member{.{ .name = "value", .type_index = 0, .offset = 1 }};
    const types = [_]Type{
        .{ .name = "u32", .size = 4 },
        .{ .kind = .overlay, .name = "Payload", .size = 4, .members = &members },
    };
    const u = Unit{ .name = "types.bsl", .types = &types };
    try #expect_error(error.invalid_type, encode(a, &u));
    members[0].offset = 0;
    members[0].type_index = 2;
    try #expect_error(error.invalid_type, encode(a, &u));
}

test "DWARF 写出：无参函数的结果类型必须指向有效条目" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var funcs = [_]Func{.{ .name = "answer", .low = 0x1000, .size = 16, .result_type = 0 }};
    const types = [_]Type{.{ .name = "i32", .size = 4, .encoding = enc_signed }};
    const unit = Unit{ .name = "answer.bsl", .funcs = &funcs, .types = &types };
    const sections = try encode(a, &unit);
    var reader = try Dwarf.open(a, .{ .info = sections.info, .abbrev = sections.abbrev, .line = sections.line });
    defer reader.deinit();
    try #expect((try reader.find_function("answer")).! == 0x1000);
    funcs[0].result_type = 1;
    try #expect_error(error.invalid_type, encode(a, &unit));
}

test "DWARF 写出：第二个函数的变量只在存活区间可见" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var vars = [_]Var{.{ .name = "v", .frame_offset = -24, .live = .{ .begin = 9, .end = 20 } }};
    const funcs = [_]Func{
        .{ .name = "first", .low = 0x1000, .size = 32 },
        .{ .name = "second", .low = 0x1100, .size = 32, .vars = &vars },
    };
    const unit = Unit{ .name = "vars.bsl", .funcs = &funcs, .types = &sample_types };
    const s = try encode(a, &unit);
    var d = try Dwarf.open(a, .{ .info = s.info, .abbrev = s.abbrev, .line = s.line, .loclists = s.loclists });
    defer d.deinit();
    for off in ([_]u64{ 8, 9, 19, 20 }) {
        const found = try d.locals_at(a, 0x1100 + off);
        try #expect(found.len == 1 and found[0].name == "v" and found[0].lost == !(off >= 9 and off < 20));
        if (!found[0].lost) (try #expect(found[0].frame_cfa and found[0].fbreg == -24));
    }
    vars[0].live = .{ .begin = 10, .end = 33 };
    try #expect_error(error.invalid_range, encode(a, &unit));
}

test "DWARF 写出：编出来的三个段用 dwarf.bsl 读回来，函数名、文件、行都对" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const u = sample();
    const s = try encode(a, &u);
    // 把 .text、缩写表、行表都放在偏移零，应用重定位后应该与直接编码逐字节一致。
    var fixups: RawList(Fixup) = .{};
    defer fixups.deinit(a);
    const obj = try encode_relocatable(a, &u, &fixups);
    try #expect(fixups.items.len == 6);
    for rel in fixups.items {
        const dest = if (rel.section == .line) obj.line else obj.info;
        if (rel.target == .text) {
            try #expect(mem.read(u64, dest[rel.offset..].ptr, .little) == 0);
            mem.write(u64, dest[rel.offset..].ptr, rel.addend, .little);
        }
    }
    try #expect(s.info == obj.info and s.line == obj.line and s.abbrev == obj.abbrev);
    var d = try Dwarf.open(a, .{ .info = s.info, .abbrev = s.abbrev, .line = s.line });
    defer d.deinit();
    const vars = try d.locals_at(a, 0x1000);
    try #expect(vars.len == sample_vars.len);
    const grid = try d.type_info(a, vars[3].type_ref);
    try #expect(grid.kind == .array and grid.size == 16);
    const item = try d.type_info(a, grid.target);
    try #expect(item.kind == .signed and item.size == 4 and item.name == "i32");
    try expect_frame(a, &d, 0x1000, "app.main", "/proj/main.bsl", 10);
    try expect_frame(a, &d, 0x1012, "app.main", "/proj/main.bsl", 11);
    try expect_frame(a, &d, 0x103f, "app.main", "/proj/main.bsl", 9);
    try expect_frame(a, &d, 0x1040, "app.util.helper", "/proj/util.bsl", 3);
    try expect_frame(a, &d, 0x106f, "app.util.helper", "/proj/util.bsl", 300);
    var frames: RawList(Frame) = .{};
    defer frames.deinit(a);
    try #expect(!(try d.lookup(a, 0x2000, &frames)));
}
