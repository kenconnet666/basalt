//*
调试信息：Windows 出 CodeView、Linux 出 DWARF 5，位置都指向 .bsl。
编译单元一个模块一个；函数一个 DISubprogram，参数、局部变量各一个变量（栈槽上 dbg_declare），块是词法块；
贴进来的 fn 记成内联（作用域换成它自己的 DISubprogram、位置带 inlinedAt）；
位置不在这一层的文件里的（调用方写的实参、插值的洞）记在内联栈里同一个文件的那一层。
类型：结构体、联合（{ tag, payload: union }）、?T（{ value, has }，?*T 包一层叫 ?*T 的结构体）、!T（err 是 anyerror 的枚举：调试器直接显示 error.名字）、
切片（{ ptr, len }）、接口值 / Fn（两个指针）、向量、矩阵（[C][R] 的数组）、packed struct（位域）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap, RawList};
import std.io.process;
import basalt.front.hir;
import basalt.front.types;
import basalt.front.checker.{Span};
import .llvm;
import .emit.{Emitter};

const Type = types.Type;
const Md = llvm.Metadata;

// 调用方按编号保存在当前函数的表里。生成按嵌套顺序进出，要能回到完整的调用链，
// 不能只恢复最内层的词法作用域。编号 0 表示没有调用方。
pub const Saved = struct { scope: ?*Md = null, inlined_at: ?*Md = null, unit: u32 = 0, caller: usize = 0 };

// 生成一个函数的中间插进来造另一个（cabi.c_thunk）：连插入点的位置一起存、还原
pub const Interrupted = struct { saved: Saved, at: ?*Md };

pub fn interrupt(e: *Emitter) Interrupted {
    return .{ .saved = save(e), .at = if (e.dbg != null) e.api.get_current_debug_location2(e.b) else null };
}

pub fn resume(e: *Emitter, x: Interrupted) void {
    if (e.dbg == null) return;
    restore(e, x.saved);
    e.api.set_current_debug_location2(e.b, x.at);
}

@derive(.eq, .hash)
const FileScope = struct { scope: *Md, unit: u32 };

pub const Debug = struct {
    di: *llvm.DiBuilder,
    cu: *Md,
    files: HashMap(u32, *Md) = .{},
    types: HashMap(*Type, *Md) = .{},
    inline_sps: HashMap(*hir.Function, *Md) = .{}, // 贴进来的 fn 的 DISubprogram
    file_scopes: HashMap(FileScope, *Md) = .{}, // 作用域 + 文件 → DILexicalBlockFile
    // 正在生成的函数
    scope: ?*Md = null,
    inlined_at: ?*Md = null,
    unit: u32 = 0, // 这一层（函数或者贴进来的 fn）写在哪个文件
    parents: RawList(Saved) = .{},
    caller: usize = 0,
    call_count: usize = 0, // 一次初始化前后比对，识别期间发生的调用
};

const dw_ate_boolean: u32 = 0x02;
const dw_ate_float: u32 = 0x04;
const dw_ate_signed: u32 = 0x05;
const dw_ate_unsigned: u32 = 0x07; // 0x08 是 DW_ATE_unsigned_char：CodeView 认不出 8 字节的“字符”，切片的 len、u32 这些在调试器里没有类型
const dw_tag_structure_type: u32 = 0x13;
const flag_prototyped: i32 = 1 << 8; // DIFlagPrototyped
const flag_artificial: i32 = 1 << 6; // DIFlagArtificial

// 开一个模块的调试信息：编译单元（文件是 unit 的）、模块标记
pub fn begin(e: *Emitter, unit: u32) void {
    const api = e.api;
    const di = api.create_di_builder(e.m);
    const d = mem.create(e.names.allocator(), Debug);
    d.* = .{ .di, .cu = undefined };
    e.dbg = d;
    const producer = "basalt";
    d.cu = api.di_builder_create_compile_unit(
        di, .c11, file(e, unit), producer.ptr, producer.len, if (e.opts.optimized) 1 else 0, "", 0, 0, "", 0, .full, 0,
        0, 0, "", 0, "", 0
    );
    if (e.opts.platform.is_windows()) flag(e, "CodeView", 1) else flag(e, "Dwarf Version", 5);
    flag(e, "Debug Info Version", api.debug_metadata_version());
}

fn flag(e: *Emitter, key: []const u8, v: u32) void {
    e.api.add_module_flag(e.m, .warning, key.ptr, key.len, e.api.value_as_metadata(e.i32_const(v)));
}

pub fn finish(e: *Emitter) void {
    const d = e.dbg ?? return;
    e.api.di_builder_finalize(d.di);
    e.api.dispose_di_builder(d.di);
    d.files.deinit(e.a);
    d.types.deinit(e.a);
    d.inline_sps.deinit(e.a);
    d.file_scopes.deinit(e.a);
    d.parents.deinit(e.a);
    e.dbg = null;
}

// 没有出处的（切片、可选、数组这些类型，编译器补的函数）：文件写 <builtin>。不能写成 0 号模块——那是入口文件，
// 名字一进标准库模块的 IR，每个程序的这些模块就都不一样，缓存（按 IR 的内容）在程序之间共用不了
const nowhere: u32 = 0xffff_ffff;

pub fn file(e: *Emitter, unit: u32) *Md {
    const d = e.dbg.!;
    if (d.files.get(unit)) |f| return f;
    const units = e.w.prog.units.items;
    const path = if (unit < units.len) units[unit].path else "<builtin>";
    const dir = process.cwd(e.names.allocator()) catch "";
    const f = e.api.di_builder_create_file(d.di, path.ptr, path.len, dir.ptr, dir.len);
    d.files.put(e.a, unit, f);
    return f;
}

fn col(e: *Emitter, s: Span) u32 {
    if (s.unit >= e.w.prog.units.items.len) return 0;
    _ = e.line(s); // 行表
    return e.lines.get_ptr(s.unit).!.col_of(s.begin);
}

// 位置所在的文件和作用域的不一样时（内联进来的代码里的实参、贴回来的块）套一层 DILexicalBlockFile：不然行号记在作用域的文件上，是错的
fn scope_for(e: *Emitter, sc: *Md, unit: u32) *Md {
    const d = e.dbg.!;
    if (unit == d.unit and sc == d.scope) return sc;
    const key = FileScope{ .scope = sc, .unit };
    if (d.file_scopes.get(key)) |bf| return bf;
    const bf = e.api.di_builder_create_lexical_block_file(d.di, sc, file(e, unit), 0);
    d.file_scopes.put(e.a, key, bf);
    return bf;
}

// 当前位置：位置不在这一层的文件里时是调用方的代码（实参、fmt.Interp 的洞），记在内联栈里同一个文件的那一层
pub fn at(e: *Emitter, s: Span) void {
    const d = e.dbg ?? return;
    const sc0 = d.scope ?? return;
    if (s.unit >= e.w.prog.units.items.len) {
        // 编译器造的代码（span 没有位置）：沿用上一个位置；还没有时给第 0 行（同 clang 的人造位置）——内联得进去的调用必须带位置
        if (e.api.get_current_debug_location2(e.b) == null) artificial(e);
        return;
    }
    var sc = sc0;
    var ia = d.inlined_at;
    var layer_unit = d.unit;
    if (s.unit != d.unit) {
        var i = d.caller;
        while (i != 0) {
            const c = d.parents.items[i - 1];
            i = c.caller;
            if (c.unit == s.unit) {
                sc = c.scope.!;
                ia = c.inlined_at;
                layer_unit = c.unit;
                break;
            }
        }
    }
    const scope = if (s.unit == layer_unit) sc else scope_for(e, sc, s.unit);
    e.api.set_current_debug_location2(
        e.b, e.api.di_builder_create_debug_location(e.ctx, e.line(s), col(e, s), scope, ia)
    );
}

// 合流后的跳转不属于刚生成的分支。第 0 行仍保留内联链，避免断点错误命中另一条路径。
pub fn artificial(e: *Emitter) void {
    const d = e.dbg ?? return;
    const sc = d.scope ?? return;
    e.api.set_current_debug_location2(e.b, e.api.di_builder_create_debug_location(e.ctx, 0, 0, sc, d.inlined_at));
}

// 一个语句的几条路在这里合流：后面多半是一条跳转。DWARF 记第 0 行，单步不停；CodeView 没有第 0 行，不记的话算成紧挨着的
// 前一段代码的行——多半是没走的那一支里的，单步就显示一行没执行过的。所以 Windows 上记 site：if、循环是它们结尾的那一行（closing），
// 贴进来的调用是调用那一行
pub fn merged(e: *Emitter, site: Span) void {
    if (e.opts.platform.is_windows()) at(e, site) else artificial(e);
}

/// 一个语句的最后一个字（多半是 }）
pub fn closing(s: Span) Span {
    return if (s.end <= s.begin) s else .{ .unit = s.unit, .begin = s.end - 1, .end = s.end };
}

// 序言、栈槽这些不带位置（同 clang；daemon.md 第 2.2 节踩过）
pub fn no_location(e: *Emitter) void {
    if (e.dbg != null) e.api.set_current_debug_location2(e.b, null);
}

// ---------------------------------------------------------------- 函数、块、变量

// 函数的 DISubprogram（定义），之后的位置都在它里面
pub fn function(e: *Emitter, f: *hir.Function, external: bool) void {
    const d = e.dbg ?? return;
    const api = e.api;
    const df = file(e, f.unit);
    const sty = signature(e, f.ty.!, f.unit);
    const span = fn_span(e, f);
    const ln = e.line(span);
    // 换了叫法的不另记符号名（linkage name）：DWARF 的读者都先用它，调用栈里又是几百个字的那个
    const name = short_name(e, f.symbol, f.display);
    const sp = api.di_builder_create_function(
        d.di, df, name.ptr, name.len, "", 0, df, ln, sty, if (external) 0 else 1, 1, ln,
        flag_prototyped,
        if (e.opts.optimized) 1 else 0
    );
    api.set_subprogram(e.func.!, sp);
    d.scope = sp;
    d.inlined_at = null;
    d.unit = f.unit;
    d.caller = 0;
    d.parents.clear();
}

// 编译器自己造的函数（C 的入口、测试和模糊测试的入口、给 C 的转接）也要有 DISubprogram：LLVM 把带调试信息的函数内联进
// 不带的里面时把位置全抹掉——release 档整个程序内联进 main，panic、崩溃的调用栈就只剩一行 main。里面的指令都在第 0 行（没有对应的源码）
pub fn wrapper(e: *Emitter, func: *llvm.Value, name: []const u8) void {
    const d = e.dbg ?? return;
    const api = e.api;
    const df = file(e, nowhere);
    var sig = [_]?*Md{null};
    const sty = api.di_builder_create_subroutine_type(d.di, df, &sig, 1, 0);
    const sp = api.di_builder_create_function(
        d.di, df, name.ptr, name.len, "", 0, df, 0, sty, 0, 1, 0, flag_artificial, if (e.opts.optimized) 1 else 0
    );
    api.set_subprogram(func, sp);
    d.scope = sp;
    d.inlined_at = null;
    d.unit = nowhere;
    d.caller = 0; // parents 不清：可能在生成别的函数中间造（cabi.c_thunk）
    artificial(e);
}

pub fn end_function(e: *Emitter) void {
    const d = e.dbg ?? return;
    if (d.scope) |sp| e.api.di_builder_finalize_subprogram(d.di, sp);
    d.scope = null;
}

// 函数名的位置（报错、调试信息都指到这里）
fn fn_span(e: *Emitter, f: *hir.Function) Span {
    _ = e;
    const s = f.decl.name_span;
    return .{ .unit = f.unit, .begin = s.begin, .end = s.end };
}

pub fn lexical(e: *Emitter, parent: *Md, span: Span) *Md {
    if (span.unit >= e.w.prog.units.items.len) return parent;
    return e.api.di_builder_create_lexical_block(
        e.dbg.!.di, scope_for(e, parent, span.unit), file(e, span.unit), e.line(span), col(e, span)
    );
}

// dbg_declare 本身没有生效起点。初始化期间执行函数时，用初始化之后的词法范围
// 描述接收结果的变量，防止在被调函数里停下时读到调用者尚未写入的帧槽。
pub fn initialized(e: *Emitter, l: *hir.Local, slot: *llvm.Value, before: usize) void {
    const d = e.dbg ?? return;
    const called = before != d.call_count;
    const sc = d.scope ?? return;
    if (l.hidden or l.name == "_" or e.terminated()) return;
    if (called) d.scope = lexical(e, sc, l.span);
    variable(e, l, slot, 0);
}

// 参数（arg 从 1 数）或局部变量：栈槽上 dbg_declare
pub fn variable(e: *Emitter, l: *hir.Local, slot: *llvm.Value, arg: u32) void {
    const d = e.dbg ?? return;
    const sc = d.scope ?? return;
    if (l.hidden or l.name == "_") return;
    const api = e.api;
    const f = file(e, l.span.unit);
    const ln = e.line(l.span);
    const ty = di_type(e, l.ty);
    // Windows（CodeView）上：放在栈槽里、大小不是 1 / 2 / 4 / 8 字节的参数记成普通的局部变量（照 MSVC 的约定调试器会多解一层引用）
    const by_ref = e.opts.platform.is_windows()
        and arg != 0
        and api.get_value_kind(slot) == .instruction
        and !small(e.size_of(l.ty));
    const v = if (arg != 0 and !by_ref)
        api.di_builder_create_parameter_variable(d.di, sc, l.name.ptr, l.name.len, arg, f, ln, ty, 1, 0)
    else
        api.di_builder_create_auto_variable(d.di, sc, l.name.ptr, l.name.len, f, ln, ty, 1, 0, 0);
    const loc = api.di_builder_create_debug_location(e.ctx, ln, col(e, l.span), sc, d.inlined_at);
    _ = api.di_builder_insert_declare_record_at_end(
        d.di, slot, v, api.di_builder_create_expression(d.di, null, 0), loc, api.get_insert_block(e.b)
    );
}

/// 调用方按地址给的参数（结构体、数组）。没优化时把地址存进栈里：只留在寄存器里的话，后面不再用到它就看不到了
pub fn by_address(e: *Emitter, l: *hir.Local, addr: *llvm.Value, arg: u32) void {
    if (e.dbg == null or e.opts.optimized or l.hidden or l.name == "_") return variable(e, l, addr, arg);
    behind(e, l, addr, l.span, arg);
}

// 变量在 addr 指着的地方：地址存进一个栈槽，变量记成“在这个地址指着的地方”——DWARF 是 DW_OP_deref，CodeView 是引用
// （CodeView 对栈上的变量只认一层 deref 或一个偏移；老的调试器不认 S_DEFRANGE_REGISTER_REL_INDIR，引用谁都认）
fn behind(e: *Emitter, l: *hir.Local, addr: *llvm.Value, site: Span, arg: u32) void {
    const d = e.dbg ?? return;
    const sc = d.scope ?? return;
    const api = e.api;
    const slot = e.new_slot_of(e.ptr_t(), fmt.alloc_print(e.names.allocator(), $"{l.name}.ref"));
    _ = api.build_store(e.b, addr, slot);
    const f = file(e, l.span.unit);
    const windows = e.opts.platform.is_windows();
    const ty = if (windows) api.di_builder_create_reference_type(d.di, 0x10, di_type(e, l.ty)) // DW_TAG_reference_type
        else di_type(e, l.ty);
    const v = if (arg != 0)
        api.di_builder_create_parameter_variable(d.di, sc, l.name.ptr, l.name.len, arg, f, e.line(l.span), ty, 1, 0)
        else api.di_builder_create_auto_variable(d.di, sc, l.name.ptr, l.name.len, f, e.line(l.span), ty, 1, 0, 0);
    var deref = [_]u64{0x06}; // DW_OP_deref
    const expr = if (windows) api.di_builder_create_expression(d.di, null, 0)
        else api.di_builder_create_expression(d.di, &deref, 1);
    const loc = api.di_builder_create_debug_location(e.ctx, e.line(site), col(e, site), sc, d.inlined_at);
    _ = api.di_builder_insert_declare_record_at_end(d.di, slot, v, expr, loc, api.get_insert_block(e.b));
}

// lambda 抓到的外层变量在调试器里按原名看：上下文的字段是地址就拿出来，#fn_box 的字段就是值就取字段的地址
pub fn captured_vars(e: *Emitter, f: *hir.Function) void {
    if (e.dbg == null or f.params.len == 0) return;
    const cp = f.params[0];
    if (cp.ty.data != .pointer) return; // 查询当值的生成器：上下文按值传，不管
    const ct = cp.ty.data.pointer.elem;
    if (ct.data != .struct_) return;
    const cslot = e.locals.get(cp) ?? return;
    const api = e.api;
    const ctx = api.build_load2(e.b, e.ptr_t(), cslot, "");
    const lt = e.struct_type(ct);
    const fields = ct.data.struct_.fields.items.len;
    for l, j in f.captured, [0..) {
        if (j >= fields or l.hidden or l.name == "_") continue;
        const field = api.build_struct_gep2(e.b, lt, ctx, e.field_slot(ct, j), "");
        const addr = if (f.captured_by_value) field else api.build_load2(e.b, e.ptr_t(), field, "");
        const name = f.decl.name_span;
        behind(e, l, addr, .{ .unit = f.unit, .begin = name.begin, .end = name.end }, 0);
    }
}

fn small(n: u64) bool {
    return n == 1 or n == 2 or n == 4 or n == 8;
}

pub fn save(e: *Emitter) Saved {
    const d = e.dbg ?? return .{};
    return .{ .scope = d.scope, .inlined_at = d.inlined_at, .unit = d.unit, .caller = d.caller };
}

pub fn restore(e: *Emitter, saved: Saved) void {
    const d = e.dbg ?? return;
    d.scope = saved.scope;
    d.inlined_at = saved.inlined_at;
    d.unit = saved.unit;
    d.caller = saved.caller;
}

pub fn nested(e: *Emitter, parent: Saved, f: *hir.Function, site: Span) Saved {
    const d = e.dbg.!;
    const sc = parent.scope.!;
    const caller = if (site.unit == parent.unit) sc else scope_for(e, sc, site.unit);
    const loc = e.api.di_builder_create_debug_location(e.ctx, e.line(site), col(e, site), caller, parent.inlined_at);
    d.parents.push(e.a, parent);
    return .{ .scope = inline_subprogram(e, f), .inlined_at = loc, .unit = f.unit, .caller = d.parents.items.len };
}

pub fn enter_block(e: *Emitter, blk: *hir.Block, is_body: bool) Saved {
    const saved = save(e);
    const sc = saved.scope ?? return saved;
    const d = e.dbg.!;
    if (blk.inlined) |inl| {
        d.call_count += 1;
        restore(e, nested(e, saved, inl, blk.call_site));
    } else if (!is_body and blk.span.unit < e.w.prog.units.items.len) {
        d.scope = lexical(e, sc, blk.span);
        d.unit = blk.span.unit;
    }
    return saved;
}

// 贴进来的 fn 在调试信息里的函数（不对应哪个生成的函数，只给内联的位置当作用域）
fn inline_subprogram(e: *Emitter, f: *hir.Function) *Md {
    const d = e.dbg.!;
    if (d.inline_sps.get(f)) |sp| return sp;
    const df = file(e, f.unit);
    const sty = e.api.di_builder_create_subroutine_type(d.di, df, null, 0, 0);
    const ln = e.line(fn_span(e, f));
    const name = if (f.symbol.len != 0) short_name(e, f.symbol, f.display) else f.display; // 带着模块，同别的函数：调用栈、剖析里看得出是哪的
    const sp = e.api.di_builder_create_function(
        d.di, df, name.ptr, name.len, "", 0, df, ln, sty, 1, 1, ln, flag_prototyped,
        if (e.opts.optimized) 1 else 0
    );
    d.inline_sps.put(e.a, f, sp);
    return sp;
}

pub fn global(e: *Emitter, g: *hir.Global, gv: *llvm.Value) void {
    const d = e.dbg ?? return;
    const f = file(e, g.unit);
    const span = Span{ .unit = g.unit, .begin = g.span.begin, .end = g.span.end };
    const ge = e.api.di_builder_create_global_variable_expression(
        d.di, d.cu, g.symbol.ptr, g.symbol.len, g.symbol.ptr, g.symbol.len, f, e.line(span), di_type(e, g.ty.!),
        if (g.is_export) 0 else 1, e.api.di_builder_create_expression(d.di, null, 0), null, 0
    );
    e.api.global_add_debug_info(gv, ge);
}

// ---------------------------------------------------------------- 类型

fn basic(e: *Emitter, name: []const u8, bits: u64, enc: u32) *Md {
    return e.api.di_builder_create_basic_type(e.dbg.!.di, name.ptr, name.len, bits, enc, 0);
}

// 十进制：叫 d64 … d512 的结构体，按 64 位一段 { w0, w1, … }（256 / 512 位的整数两种调试信息都显示不了），
// 值由 runtime/basalt_lldb.py 解开（系数、小数位数、符号，同 std/core/math/decimal.bsl）
fn decimal_md(e: *Emitter, t: *Type) *Md {
    const f = file(e, nowhere);
    const k = t.data.decimal;
    const name = k.name();
    const bits = k.bits();
    const fwd = e.api.di_builder_create_replaceable_composite_type(
        e.dbg.!.di, dw_tag_structure_type, name.ptr, name.len, f, f, 0, 0, bits, 64, 0, "", 0
    );
    const word = basic(e, "u64", 64, dw_ate_unsigned);
    var els: [8]?*Md = undefined;
    const n = bits / 64;
    const names = [8][]const u8{ "w0", "w1", "w2", "w3", "w4", "w5", "w6", "w7" };
    for i in [0..n) { els[i] = member(e, fwd, names[i], 64, 64, (i as u64) * 64, word); }
    const md = struct_md(e, name, nowhere, 0, t, els[0..n]);
    e.api.metadata_replace_all_uses_with(fwd, md);
    return md;
}

// 定点：叫 #Fixed(i32, 16) 的结构体 { raw }（类型名里有小数的位数），值由 runtime/basalt_lldb.py 写成十进制
fn fixed_md(e: *Emitter, t: *Type, name: []const u8, int: *Type) *Md {
    const f = file(e, nowhere);
    const bits = e.size_of(t) * 8;
    const fwd = e.api.di_builder_create_replaceable_composite_type(
        e.dbg.!.di, dw_tag_structure_type, name.ptr, name.len, f, f, 0, 0, bits, e.align_of(t) * 8, 0, "", 0
    );
    var els = [1]?*Md{member(e, fwd, "raw", bits, e.align_of(t) * 8, 0, di_type(e, int))};
    const md = struct_md(e, name, nowhere, 0, t, &els);
    e.api.metadata_replace_all_uses_with(fwd, md);
    return md;
}

fn bf16_codeview(e: *Emitter, t: *Type) *Md {
    const f = file(e, nowhere);
    const fwd = e.api.di_builder_create_replaceable_composite_type(
        e.dbg.!.di, dw_tag_structure_type, "bf16".ptr, 4, f, f, 0, 0, 16, 16, 0, "", 0
    );
    var els = [1]?*Md{member(e, fwd, "bits", 16, 16, 0, basic(e, "u16", 16, dw_ate_unsigned))};
    const md = struct_md(e, "bf16", nowhere, 0, t, &els);
    e.api.metadata_replace_all_uses_with(fwd, md);
    return md;
}

fn typedef(e: *Emitter, name: []const u8, to: *Md) *Md {
    const f = file(e, nowhere);
    return e.api.di_builder_create_typedef(e.dbg.!.di, to, name.ptr, name.len, f, 0, f, 0);
}

fn member(e: *Emitter, scope: *Md, name: []const u8, bits: u64, align: u64, off: u64, ty: *Md) ?*Md {
    const f = file(e, nowhere);
    return e.api.di_builder_create_member_type(
        e.dbg.!.di, scope, name.ptr, name.len, f, 0, bits, align as u32, off, 0, ty
    );
}

// 函数、结构体、联合在调试器（调用栈、剖析、值的类型）里叫什么：符号里的名字。那个名字太长时（泛型的实参整段抄在里面，
// 几百个字；里面有整个的常量，slide([]const usize([4]usize{usize:1,…}))）照报错里的说法，前面带上模块：std.core.collections.list.List(Product)、query.run.adapter.SessionOf(App).from(Product)
fn short_name(e: *Emitter, full: []const u8, display: []const u8) []const u8 {
    if (is_plain(full) or display.len == 0) return full;
    const a = e.names.allocator();
    const short = types.brief(a, display);
    const head = display[0 .. display.index_of_byte('(') ?? display.len];
    const base = full[0 .. full.index_of_byte('(') ?? return full];
    return if (base.ends_with(head)) fmt.alloc_print(a, $"{base[0 .. base.len - head.len]}{short}") else short;
}

// 类型：起过别名的叫别名（store.Product）；标准库的开头不能变——调试器按它认 List、HashMap、Date 这些
fn shown_name(e: *Emitter, nd: *const types.Named) []const u8 {
    // 没有名字的写成代码里的样子：.{ u32, f64 }、u32 | []const u8（符号里是 tuple(u32,f64)、choice(3:u3210:[]const u8)）
    if (nd.name.starts_with("tuple(") or nd.name.starts_with("choice("))
        return types.brief(e.names.allocator(), nd.display);
    if (is_plain(nd.name)) return nd.name;
    if (nd.name.starts_with("std.")) {
        const short = short_name(e, nd.name, nd.display);
        return if (short.starts_with("std.")) short else nd.name;
    }
    return if (nd.known_as.len != 0) nd.known_as else short_name(e, nd.name, nd.display);
}

const max_plain_name = 80; // 不超过这么长的名字原样写

// 里面有元组、联合、回调参数的，符号里的写法（tuple(u32,f64)、Fn(std.io.fs.Io)!void）不是代码里的样子：也照报错里的说
fn is_plain(name: []const u8) bool {
    return name.len <= max_plain_name and !name.contains("{") and !name.contains("tuple(") and !name.contains("choice(")
        and !name.contains("Fn(");
}

fn struct_md(e: *Emitter, name: []const u8, unit: u32, line: u32, t: *Type, els: []?*Md) *Md {
    const f = file(e, unit);
    // 切片、可空、错误联合的名字只写到里面那个类型的短名字（[]Problem）：两个模块各有一个 Problem 时名字一样、内容不同。
    // CodeView 的前向声明靠名字找完整的定义，同名的认不出是哪个（调试器里读成 0 字节）：给一个不会撞的唯一名字
    var id: []const u8 = "";
    const nd = t.named();
    if ((name.len != 0 and (name[0] == '[' or name[0] == '?' or name[0] == '!'))
            or (nd != null and nd.name != name)) // 换了叫法的：两个不一样的类型可能叫得一样
        id = types.type_key(e.names.allocator(), t);
    return e.api.di_builder_create_struct_type(
        e.dbg.!.di, f, name.ptr, name.len, f, line, e.size_of(t) * 8, e.align_of(t) * 8, 0, null, els.ptr,
        els.len as u32, 0, null, id.ptr, id.len
    );
}

// 函数类型的签名：返回值在前、参数在后
fn signature(e: *Emitter, t: *Type, unit: u32) *Md {
    const ft = t.data.function;
    var sig = List(?*Md).init(e.a);
    defer sig.deinit();
    sig.push(if (e.cat(ft.ret) == .none) null else di_type(e, ft.ret));
    for p in ft.params { sig.push(di_type(e, p)); }
    return e.api.di_builder_create_subroutine_type(e.dbg.!.di, file(e, unit), sig.items.ptr, sig.items.len as u32, 0);
}

// 指针指着什么：函数是它的签名（调试器认得出这是函数指针；不然和 *anyopaque 一样只是个地址），void / anyopaque 没有
fn pointee_md(e: *Emitter, elem: *Type) ?*Md {
    if (elem.data == .function) return signature(e, elem, 0);
    return if (e.cat(elem) == .none) null else di_type(e, elem);
}

fn ptr_md(e: *Emitter, to: ?*Md, name: []const u8) *Md {
    return e.api.di_builder_create_pointer_type(e.dbg.!.di, to, 64, 64, 0, name.ptr, name.len);
}

pub fn di_type(e: *Emitter, t: *Type) *Md {
    const d = e.dbg.!;
    if (d.types.get(t)) |x| return x;
    const api = e.api;
    const name = types.type_name(e.names.allocator(), t);
    const f0 = file(e, nowhere);
    var md: *Md = undefined;
    switch (t.data) {
        .bool_ => md = basic(e, "bool", 8, dw_ate_boolean),
        .int => |it| {
            const wide = api.get_int_type_width(e.mem_type(t));
            const enc: u32 = if (it.is_signed) dw_ate_signed else dw_ate_unsigned;
            // CodeView 的基本类型只有整字节的几种，别名会丢：u4 在调试器里成了 u8。记成叫 u4、底下是 u8、没有成员的枚举，
            // 我们的调试器认回整数（std/diag/sym/pdb.bsl），别的当枚举打出来也是那个数
            md = if (e.opts.platform.is_windows() and it.bits < 64 and it.bits not in .{ 8, 16, 32 })
                api.di_builder_create_enumeration_type(
                    d.di, f0, name.ptr, name.len, f0, 0, wide as u64, wide as u32, null, 0,
                    basic(e, fmt.alloc_print(e.names.allocator(), $"{if (it.is_signed) "i" else "u"}{wide}"), wide, enc)
                )
                else basic(e, name, wide, enc);
        },
        .float => |k| md = switch (k) {
            // DWARF：lldb 只按名字认 bfloat 和 x87 的格式（__bf16、long double），别的按大小当 half / float / double / f128，
            // bf16、f80 写成指向它们的 typedef（调试器里显示的还是 basalt 的名字；__bf16 的值 lldb 只会打成十六进制，靠格式化器）。
            // CodeView 只按字节数分浮点（没有 bfloat）：
            // f80 记 10 个字节（Float80），bf16 记成叫 bf16 的结构体 { bits: u16 }（typedef 到简单类型的名字 lldb 读 PDB 时丢了），
            // runtime/basalt_lldb.py 按名字解开
            .bf16 => if (e.opts.platform.is_windows()) bf16_codeview(e, t)
                else typedef(e, name, basic(e, "__bf16", 16, dw_ate_float)),
            .f80 => if (e.opts.platform.is_windows()) basic(e, name, 80, dw_ate_float)
                else typedef(e, name, basic(e, "long double", 128, dw_ate_float)),
            else => basic(e, name, k.bits(), dw_ate_float),
        },
        .decimal => md = decimal_md(e, t),
        .fixed => |fx| md = fixed_md(e, t, name, fx.int),
        .pointer => |p| {
            // 指着换了叫法的类型：指针也照那个叫（*store.Db）。CodeView 不看这个名字，DWARF 的读者直接拿它显示
            var own = name as []const u8;
            if (p.elem.named()) |nd| {
                const shown = shown_name(e, nd);
                if (shown != nd.name) own = fmt.alloc_print(
                    e.names.allocator(),
                    $"{if (p.zero_end) "[*:0]" else if (p.many) "[*]" else "*"}{if (p.is_const) "const " else ""}{shown}"
                );
            }
            md = ptr_md(e, pointee_md(e, p.elem), own);
        },
        .error_set => {
            // 枚举类型：成员是 error.名字 = 全程序的编号（anyerror 列出程序里所有的错误），调试器不用格式化器就显示名字
            var els = List(?*Md).init(e.a);
            for en, code in e.error_list[1..], [1..) { // 按编号的顺序（哈希表的顺序每次跑不一样，目标文件按内容缓存要每次一样）
                const n = fmt.alloc_print(e.names.allocator(), $"error.{en}");
                els.push(api.di_builder_create_enumerator(d.di, n.ptr, n.len, code as i64, 1));
            }
            md = api.di_builder_create_enumeration_type(
                d.di, f0, name.ptr, name.len, f0, 0, 16, 16, els.items.ptr, els.items.len as u32,
                basic(e, "u16", 16, dw_ate_unsigned)
            );
            els.deinit();
        },
        .error_union => |u| {
            if (u.payload.data in .{ .void_, .noreturn }) { // 只有 err：调试器按名字开头的 ! 认，显示 ok 或者错误的名字
                var els = [_]?*Md{member(e, f0, "err", 16, 16, 0, di_type(e, e.w.types.any_error()))};
                md = struct_md(e, name, nowhere, 0, t, &els);
            } else {
                var els = [_]?*Md{
                    member(
                        e, f0, "value", e.size_of(u.payload) * 8, e.align_of(u.payload) * 8, 0, di_type(e, u.payload)
                    ),
                    member(
                        e, f0, "err", 16, 16, api.offset_of_element(e.dl, e.mem_type(t), 1) * 8,
                        di_type(e, e.w.types.any_error())
                    )
                };
                md = struct_md(e, name, nowhere, 0, t, &els);
            }
        },
        .optional => |o| {
            if (o.data == .pointer) {
                // 调试器按类型名认不出可以为空的指针：包一层叫 ?*T 的结构体、里面一个 ptr（同样 8 字节），格式化器按名字认
                const pe = o.data.pointer.elem;
                var els = [_]?*Md{member(
                    e, f0, "ptr", 64, 64, 0, ptr_md(e, pointee_md(e, pe), "")
                )};
                md = struct_md(e, name, nowhere, 0, t, &els);
            } else {
                var els = [_]?*Md{
                    member(e, f0, "value", e.size_of(o) * 8, e.align_of(o) * 8, 0, di_type(e, o)),
                    member(
                        e, f0, "has", 8, 8, api.offset_of_element(e.dl, e.mem_type(t), 1) * 8,
                        basic(e, "bool", 8, dw_ate_boolean)
                    )
                };
                md = struct_md(e, name, nowhere, 0, t, &els);
            }
        },
        .enum_ => |et| {
            var els = List(?*Md).init(e.a);
            const tag = et.tag.!.data.int;
            for m in et.members.items {
                els.push(api.di_builder_create_enumerator(
                    d.di, m.name.ptr, m.name.len, #trunc(i64, m.value), if (tag.is_signed) 0 else 1
                ));
            }
            const span = named_span(et.named);
            const f = file(e, span.unit);
            md = api.di_builder_create_enumeration_type(
                d.di, f, et.named.name.ptr, et.named.name.len, f, e.line(span), e.size_of(t) * 8, e.align_of(t) * 8,
                els.items.ptr, els.items.len as u32, di_type(e, et.tag.!)
            );
            els.deinit();
        },
        .union_ => md = union_md(e, t),
        .interface_, .closure => {
            const iface = t.data == .interface_;
            const p = ptr_md(e, null, "");
            var els = [_]?*Md{
                member(e, f0, if (iface) "ctx" else "fn", 64, 64, 0, p),
                member(e, f0, if (iface) "vtable" else "ctx", 64, 64, 64, p)
            };
            md = struct_md(e, name, nowhere, 0, t, &els);
        },
        .slice => |s| {
            var els = [_]?*Md{
                member(e, f0, "ptr", 64, 64, 0, ptr_md(e, di_type(e, s.elem), "")),
                member(e, f0, "len", 64, 64, 64, basic(e, "usize", 64, dw_ate_unsigned))
            };
            md = struct_md(e, name, nowhere, 0, t, &els);
        },
        .array => |a| {
            var sub = [_]?*Md{api.di_builder_get_or_create_subrange(d.di, 0, a.len as i64)};
            md = api.di_builder_create_array_type(
                d.di, e.size_of(t) * 8, e.align_of(t) * 8, di_type(e, a.elem), &sub, 1
            );
        },
        .vector => |v| {
            if (v.rows > 0) { // 按列：调试器里是 [C][R] 的数组（m[c][r] 是第 r 行第 c 列）
                var sub = [_]?*Md{
                    api.di_builder_get_or_create_subrange(d.di, 0, (v.len / v.rows) as i64),
                    api.di_builder_get_or_create_subrange(d.di, 0, v.rows as i64)
                };
                md = api.di_builder_create_array_type(
                    d.di, e.size_of(t) * 8, e.align_of(t) * 8, di_type(e, v.elem), &sub, 2
                );
            } else {
                var sub = [_]?*Md{api.di_builder_get_or_create_subrange(d.di, 0, v.len as i64)};
                md = api.di_builder_create_vector_type(
                    d.di, e.size_of(t) * 8, e.align_of(t) * 8, di_type(e, v.elem), &sub, 1
                );
            }
        },
        .struct_ => md = struct_type_md(e, t),
        else => md = api.di_builder_create_unspecified_type(d.di, name.ptr, name.len),
    }
    d.types.put(e.a, t, md);
    return md;
}

// 内建的（anyopaque）没有写在哪
fn named_span(n: types.Named) Span {
    return .{ .unit = if (n.span.end == 0) nowhere else n.unit, .begin = n.span.begin, .end = n.span.end };
}

fn struct_type_md(e: *Emitter, t: *Type) *Md {
    const d = e.dbg.!;
    const api = e.api;
    const st = t.data.struct_;
    const span = named_span(st.named);
    const f = file(e, span.unit);
    const ln = e.line(span);
    var els = List(?*Md).init(e.a);
    defer els.deinit();
    if (st.backing) |bt| { // packed struct：位域（同 C 的位域记录，调试器里按字段看）
        for fd, i in st.fields.items, [0..) {
            const n: u64 = switch (fd.ty.data) {
                .bool_ => 1,
                .int => |it| it.bits,
                .enum_ => |et| et.tag.!.data.int.bits,
                .struct_ => |ps| if (ps.backing) |pb| pb.data.int.bits else e.size_of(fd.ty) * 8,
                else => e.size_of(fd.ty) * 8,
            };
            const fs = Span{ .unit = span.unit, .begin = fd.span.begin, .end = fd.span.end };
            els.push(api.di_builder_create_bit_field_member_type(
                d.di, f, fd.name.ptr, fd.name.len, f, e.line(fs), n, st.bit_offset.items[i], 0, 0, di_type(e, fd.ty)
            ));
        }
        _ = bt;
        return struct_md(e, shown_name(e, &st.named), span.unit, ln, t, els.items);
    }
    // 先放一个占位（字段可能经指针指回自己），字段排好再换掉
    const name = shown_name(e, &st.named);
    const fwd = api.di_builder_create_replaceable_composite_type(
        d.di, dw_tag_structure_type, name.ptr, name.len, f, f, ln, 0, 0, 0, 0, "", 0
    );
    d.types.put(e.a, t, fwd);
    const lt = e.struct_type(t);
    for fd, i in st.fields.items, [0..) {
        const fs = Span{ .unit = span.unit, .begin = fd.span.begin, .end = fd.span.end };
        const off = api.offset_of_element(e.dl, lt, e.field_slot(t, i)) * 8;
        els.push(api.di_builder_create_member_type(
            d.di, f, fd.name.ptr, fd.name.len, f, e.line(fs), e.size_of(fd.ty) * 8, e.align_of(fd.ty) * 8, off, 0,
            by_member(e, t, fd.name, fd.ty) ?? di_type(e, fd.ty)
        ));
    }
    const md = struct_md(e, name, span.unit, ln, t, els.items);
    api.metadata_replace_all_uses_with(fwd, md);
    return md;
}

// 标准库照枚举的成员排的两种：EnumArray(Side, u32) 的 items 记成 { left, right } 的结构体，EnumSet(Side) 的 bits 记成一位一个名字的标志——
// 照实记的话哪个调试器里都是 [2, 2]、2，看不出是谁的。别的字段、别的类型给 null
fn by_member(e: *Emitter, t: *Type, field: []const u8, ty: *Type) ?*Md {
    const set = field == "bits" and types.made_by(t, &.{"EnumSet("});
    if (!set and !(field == "items" and types.made_by(t, &.{"EnumArray("}))) return null;
    const nd = t.named().!;
    if (!nd.name.starts_with("std.core.collections.")) return null;
    const of = if (((nd.env ?? return null).get("E") ?? return null) is .ty x) x else return null;
    if (of.data != .enum_ or set and e.size_of(ty) > 8) return null; // 成员多于 64 个的集合：LLVM 的枚举值只到 64 位
    const api = e.api;
    const d = e.dbg.!;
    const f = file(e, nowhere);
    var els = List(?*Md).init(e.a);
    defer els.deinit();
    if (set) {
        const name = fmt.alloc_print(e.names.allocator(), $"{of.named().!.name} members");
        for m, i in of.data.enum_.members.items, [0..) {
            els.push(api.di_builder_create_enumerator(d.di, m.name.ptr, m.name.len, (1 as i64) << (i as u6), 1));
        }
        return api.di_builder_create_enumeration_type(
            d.di, f, name.ptr, name.len, f, 0, e.size_of(ty) * 8, e.align_of(ty) * 8, els.items.ptr,
            els.items.len as u32,
            di_type(e, ty)
        );
    }
    const each = ty.data.array.elem;
    const name = fmt.alloc_print(
        e.names.allocator(),
        $"[{of.named().!.name}]{types.brief(e.names.allocator(), types.type_name(e.names.allocator(), each))}"
    );
    const id = fmt.alloc_print(e.names.allocator(), $"{types.type_key(e.names.allocator(), t)}.items");
    const size = e.size_of(each);
    for m, i in of.data.enum_.members.items, [0..) {
        els.push(member(e, f, m.name, size * 8, e.align_of(each) * 8, i as u64 * size * 8, di_type(e, each)));
    }
    return api.di_builder_create_struct_type(
        d.di, f, name.ptr, name.len, f, 0, e.size_of(ty) * 8, e.align_of(ty) * 8, 0, null, els.items.ptr,
        els.items.len as u32, 0, null, id.ptr, id.len
    );
}

// { tag: 标签枚举, payload: 各个变体的 union }（CodeView 没有 DWARF 的 variant part，两个平台都用普通的 union）
fn union_md(e: *Emitter, t: *Type) *Md {
    const d = e.dbg.!;
    const api = e.api;
    const ut = t.data.union_;
    const span = named_span(ut.named);
    const f = file(e, span.unit);
    const ln = e.line(span);
    const name = shown_name(e, &ut.named);
    const fwd = api.di_builder_create_replaceable_composite_type(
        d.di, dw_tag_structure_type, name.ptr, name.len, f, f, ln, 0, 0, 0, 0, "", 0
    );
    d.types.put(e.a, t, fwd);
    const lt = e.union_type(t);
    var vars = List(?*Md).init(e.a);
    defer vars.deinit();
    var bits: u64 = 0;
    var align: u64 = 8;
    for v in ut.variants.items {
        if (v.payload.data == .void_ or v.payload.data == .error_) continue;
        bits = #max(bits, e.size_of(v.payload) * 8);
        align = #max(align, e.align_of(v.payload) * 8);
        const vs = Span{ .unit = span.unit, .begin = v.span.begin, .end = v.span.end };
        vars.push(api.di_builder_create_member_type(
            d.di, f, v.name.ptr, v.name.len, f, e.line(vs), e.size_of(v.payload) * 8, e.align_of(v.payload) * 8, 0, 0,
            di_type(e, v.payload)
        ));
    }
    const tag = ut.tag.!;
    var els = List(?*Md).init(e.a);
    defer els.deinit();
    els.push(api.di_builder_create_member_type(
        d.di, f, "tag", 3, f, ln, e.size_of(tag) * 8, e.align_of(tag) * 8, 0, 0, di_type(e, tag)
    ));
    if (vars.items.len != 0) {
        const pn = fmt.alloc_print(e.names.allocator(), $"{ut.named.name}.payload");
        const pu = api.di_builder_create_union_type(
            d.di, f, pn.ptr, pn.len, f, ln, bits, align as u32, 0, vars.items.ptr, vars.items.len as u32, 0, "", 0
        );
        els.push(api.di_builder_create_member_type(
            d.di, f, "payload", 7, f, ln, bits, align as u32, api.offset_of_element(e.dl, lt, 1) * 8, 0, pu
        ));
    }
    const md = struct_md(e, name, span.unit, ln, t, els.items);
    api.metadata_replace_all_uses_with(fwd, md);
    return md;
}
