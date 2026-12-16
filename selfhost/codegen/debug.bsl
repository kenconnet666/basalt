//*
调试信息（照 C++ emit_ir.cpp 的“调试信息”一节）：Windows 出 CodeView、Linux 出 DWARF 5，位置都指向 .bsl。
编译单元一个模块一个；函数一个 DISubprogram，参数、局部变量各一个变量（栈槽上 dbg_declare），块是词法块；
贴进来的 inline fn 记成内联（作用域换成它自己的 DISubprogram、位置带 inlinedAt），贴回来的尾随块回到调用方那一层；
位置不在这一层的文件里的（调用方写的实参、插值的洞）记在内联栈里同一个文件的那一层。
类型：结构体、联合（{ tag, payload: union }）、?T（{ value, has }，?*T 包一层叫 ?*T 的结构体）、E!T（err 是错误集的枚举：调试器直接显示 error.名字）、
切片（{ ptr, len }）、接口值 / Fn（两个指针）、向量、矩阵（[C][R] 的数组）、packed struct（位域）。
*//

import std.core.mem;
import std.diag.sym.frame.{coro_marker};
import std.core.fmt;
import std.core.collections.{List, HashMap};
import std.io.process;
import ..sema.hir;
import ..sema.types;
import ..sema.checker.{Span};
import .llvm;
import .emit.{Emitter};

const Type = types.Type;
const Md = llvm.Metadata;

// 内联栈的一层：进去之前的作用域、inlinedAt、这一层的文件
const InlineCtx = struct { scope: ?*Md, inlined_at: ?*Md, unit: u32 };

@derive(.eq, .hash)
const FileScope = struct { scope: *Md, unit: u32 };

// 协程中的槽要等活跃分析决定放在恢复函数栈上还是协程帧里。先固定源码作用域和行列。
const StateLabel = struct { store: ?*llvm.Value, variable: *Md, loc: *Md };
const Pending = struct { slot: *llvm.Value, variable: *Md, loc: *Md, block: *llvm.BasicBlock };

pub const Debug = struct {
    di: *llvm.DiBuilder,
    cu: *Md,
    files: HashMap(u32, *Md) = .{},
    types: HashMap(*Type, *Md) = .{},
    inline_sps: HashMap(*hir.Function, *Md) = .{}, // 贴进来的 inline fn 的 DISubprogram
    file_scopes: HashMap(FileScope, *Md) = .{}, // 作用域 + 文件 → DILexicalBlockFile
    // 正在生成的函数
    scope: ?*Md = null,
    inlined_at: ?*Md = null,
    unit: u32 = 0, // 这一层（函数或者贴进来的 inline fn）写在哪个文件
    stack: List(InlineCtx) = .{},
    pending: List(Pending) = .{},
    states: List(StateLabel) = .{},
    call_count: usize = 0, // 一次初始化前后比对，识别期间发生的调用
};

const dw_ate_boolean: u32 = 0x02;
const dw_ate_float: u32 = 0x04;
const dw_ate_signed: u32 = 0x05;
const dw_ate_unsigned: u32 = 0x07; // 0x08 是 DW_ATE_unsigned_char：CodeView 认不出 8 字节的“字符”，切片的 len、u32 这些在调试器里没有类型
const dw_tag_structure_type: u32 = 0x13;
const flag_prototyped: i32 = 1 << 8; // DIFlagPrototyped

// 开一个模块的调试信息：编译单元（文件是 unit 的）、模块标记
pub fn begin(e: *Emitter, unit: u32) void {
    const api = e.api;
    const di = api.create_di_builder(e.m);
    const d = mem.create(e.names.allocator(), Debug).!;
    d.* = .{ .di, .cu = undefined };
    e.dbg = d;
    const producer = "basalt";
    d.cu = api.di_builder_create_compile_unit(di, .c11, file(e, unit), producer.ptr, producer.len, if (e.opts.checks) 0 else 1, "", 0, 0, "", 0, .full, 0, 0, 0, "", 0, "", 0);
    if (e.opts.platform.is_windows()) flag(e, "CodeView", 1) else flag(e, "Dwarf Version", 5);
    flag(e, "Debug Info Version", api.debug_metadata_version());
}

fn flag(e: *Emitter, key: []const u8, v: u32) void {
    e.api.add_module_flag(e.m, .warning, key.ptr, key.len, e.api.value_as_metadata(e.i32_const(v)));
}

pub fn finish(e: *Emitter) void {
    const d = e.dbg orelse return;
    e.api.di_builder_finalize(d.di);
    e.api.dispose_di_builder(d.di);
    d.files.deinit(e.a);
    d.types.deinit(e.a);
    d.inline_sps.deinit(e.a);
    d.file_scopes.deinit(e.a);
    d.stack.deinit(e.a);
    d.pending.deinit(e.a);
    d.states.deinit(e.a);
    e.dbg = null;
}

pub fn file(e: *Emitter, unit: u32) *Md {
    const d = e.dbg.?;
    if (d.files.get(unit)) |f| return f;
    const units = e.w.prog.units.items;
    const path = if (unit < units.len) units[unit].path else "<builtin>";
    const dir = process.cwd(e.names.allocator()) catch "";
    const f = e.api.di_builder_create_file(d.di, path.ptr, path.len, dir.ptr, dir.len);
    d.files.put(e.a, unit, f).!;
    return f;
}

fn col(e: *Emitter, s: Span) u32 {
    if (s.unit >= e.w.prog.units.items.len) return 0;
    _ = e.line(s); // 行表
    return e.lines.get_ptr(s.unit).?.col_of(s.begin);
}

// 位置所在的文件和作用域的不一样时（内联进来的代码里的实参、贴回来的块）套一层 DILexicalBlockFile：不然行号记在作用域的文件上，是错的
fn scope_for(e: *Emitter, sc: *Md, unit: u32) *Md {
    const d = e.dbg.?;
    if (unit == d.unit and sc == d.scope) return sc;
    const key = FileScope{ .scope = sc, .unit };
    if (d.file_scopes.get(key)) |bf| return bf;
    const bf = e.api.di_builder_create_lexical_block_file(d.di, sc, file(e, unit), 0);
    d.file_scopes.put(e.a, key, bf).!;
    return bf;
}

// 当前位置：位置不在这一层的文件里时是调用方的代码（实参、fmt.Interp 的洞），记在内联栈里同一个文件的那一层
pub fn at(e: *Emitter, s: Span) void {
    const d = e.dbg orelse return;
    const sc0 = d.scope orelse return;
    if (s.unit >= e.w.prog.units.items.len) {
        // 编译器造的代码（span 没有位置）：沿用上一个位置；还没有时给第 0 行（同 clang 的人造位置）——内联得进去的调用必须带位置
        if (e.api.get_current_debug_location2(e.b) == null) artificial(e);
        return;
    }
    var sc = sc0;
    var ia = d.inlined_at;
    var layer_unit = d.unit;
    if (s.unit != d.unit) {
        var i = d.stack.items.len;
        while (i > 0) {
            i -= 1;
            const c = d.stack.items[i];
            if (c.unit == s.unit) {
                sc = c.scope.?;
                ia = c.inlined_at;
                layer_unit = c.unit;
                break;
            }
        }
    }
    const scope = if (s.unit == layer_unit) sc else scope_for(e, sc, s.unit);
    e.api.set_current_debug_location2(e.b, e.api.di_builder_create_debug_location(e.ctx, e.line(s), col(e, s), scope, ia));
}

// 合流后的跳转不属于刚生成的分支。第 0 行仍保留内联链，避免断点错误命中另一条路径。
pub fn artificial(e: *Emitter) void {
    const d = e.dbg orelse return;
    const sc = d.scope orelse return;
    e.api.set_current_debug_location2(e.b, e.api.di_builder_create_debug_location(e.ctx, 0, 0, sc, d.inlined_at));
}

// 序言、栈槽这些不带位置（同 clang；daemon.md 第 2.2 节踩过）
pub fn no_location(e: *Emitter) void {
    if (e.dbg != null) e.api.set_current_debug_location2(e.b, null);
}

// ---------------------------------------------------------------- 函数、块、变量

// 函数的 DISubprogram（定义），之后的位置都在它里面
pub fn function(e: *Emitter, f: *hir.Function, external: bool) void {
    const d = e.dbg orelse return;
    const api = e.api;
    const ft = f.ty.?.data.function;
    var sig: List(?*Md) = .{};
    defer sig.deinit(e.a);
    sig.push(e.a, if (e.cat(ft.ret) == .none) null else di_type(e, ft.ret)).!;
    for (ft.params) |p| sig.push(e.a, di_type(e, p)).!;
    const df = file(e, f.unit);
    const sty = api.di_builder_create_subroutine_type(d.di, df, sig.items.ptr, sig.items.len as u32, 0);
    const span = fn_span(e, f);
    const ln = e.line(span);
    const sp = api.di_builder_create_function(d.di, df, f.symbol.ptr, f.symbol.len, "", 0, df, ln, sty, if (external) 0 else 1, 1, ln, flag_prototyped, if (e.opts.checks) 0 else 1);
    api.set_subprogram(e.func.?, sp);
    d.scope = sp;
    d.inlined_at = null;
    d.unit = f.unit;
    d.stack.clear();
}

pub fn end_function(e: *Emitter) void {
    const d = e.dbg orelse return;
    if (d.scope) |sp| e.api.di_builder_finalize_subprogram(d.di, sp);
    d.scope = null;
}

// 函数名的位置（报错、调试信息都指到这里）
fn fn_span(e: *Emitter, f: *hir.Function) Span {
    _ = e;
    const s = f.decl.name_span;
    return .{ .unit = f.unit, .begin = s.begin, .end = s.end };
}

// dbg_declare 本身没有生效起点。初始化期间执行函数时，用初始化之后的词法范围
// 描述接收结果的变量，防止在被调函数里停下时读到调用者尚未写入的帧槽。
pub fn initialized(e: *Emitter, l: *hir.Local, slot: *llvm.Value, before: usize) void {
    const d = e.dbg orelse return;
    initialized_after(e, l, slot, before != d.call_count);
}

pub fn initialized_after(e: *Emitter, l: *hir.Local, slot: *llvm.Value, called: bool) void {
    const d = e.dbg orelse return;
    const sc = d.scope orelse return;
    if (l.hidden or l.name == "_" or e.terminated()) return;
    // 协程的挂起点按词法范围筛选帧变量，哪怕初始化没有调用也要排除后面才声明的量。
    if ((called or (e.coro != null and e.opts.checks)) and l.span.unit < e.w.prog.units.items.len) {
        d.scope = e.api.di_builder_create_lexical_block(d.di, scope_for(e, sc, l.span.unit), file(e, l.span.unit), e.line(l.span), col(e, l.span));
    }
    variable(e, l, slot, 0);
}

// 参数（arg 从 1 数）或局部变量：栈槽上 dbg_declare
pub fn variable(e: *Emitter, l: *hir.Local, slot: *llvm.Value, arg: u32) void {
    const d = e.dbg orelse return;
    const sc = d.scope orelse return;
    if (l.hidden or l.name == "_") return;
    const api = e.api;
    const f = file(e, l.span.unit);
    const ln = e.line(l.span);
    const ty = di_type(e, l.ty);
    // Windows（CodeView）上：放在栈槽里、大小不是 1 / 2 / 4 / 8 字节的参数记成普通的局部变量（照 MSVC 的约定调试器会多解一层引用）
    // 协程形参是帧里的字段，不经过恢复函数的 C 参数传递。
    const by_ref = e.coro == null and e.opts.platform.is_windows() and arg != 0 and api.get_value_kind(slot) == .instruction and !small(e.size_of(l.ty));
    const v = if (arg != 0 and !by_ref)
        api.di_builder_create_parameter_variable(d.di, sc, l.name.ptr, l.name.len, arg, f, ln, ty, 1, 0)
    else
        api.di_builder_create_auto_variable(d.di, sc, l.name.ptr, l.name.len, f, ln, ty, 1, 0, 0);
    const loc = api.di_builder_create_debug_location(e.ctx, ln, col(e, l.span), sc, d.inlined_at);
    if (e.coro != null) {
        d.pending.push(e.a, .{ .slot, .variable = v, .loc, .block = api.get_insert_block(e.b).? }).!;
    } else {
        _ = api.di_builder_insert_declare_record_at_end(d.di, slot, v, api.di_builder_create_expression(d.di, null, 0), loc, api.get_insert_block(e.b));
    }
}

// DWARF 用命名标签。LLVM 的 CodeView 后端不保留 DILabel 的名字，
// 用帧头状态字段的调试别名标记挂起语句，依靠词法块限定地址范围。
pub fn coro_state(e: *Emitter, state: u32, store: ?*llvm.Value) void {
    const d = e.dbg orelse return;
    if (!e.opts.checks) return;
    const f = e.cur orelse return;
    const scope = d.scope orelse return;
    const api = e.api;
    const loc = api.get_current_debug_location2(e.b) orelse api.di_builder_create_debug_location(e.ctx, e.line(fn_span(e, f)), 0, scope, d.inlined_at);
    const name = fmt.alloc_print(e.names.allocator(), $"{coro_marker}{state}").!;
    const origin = api.di_location_get_scope(loc);
    const src = file(e, d.unit);
    const line = api.di_location_get_line(loc);
    if (e.opts.platform.is_windows()) {
        var block = origin;
        var at_loc = loc;
        if (store) |inst| {
            const column = api.di_location_get_column(loc);
            block = api.di_builder_create_lexical_block(d.di, origin, src, line, column);
            at_loc = api.di_builder_create_debug_location(e.ctx, line, column, block, d.inlined_at);
            // 同一条 yield 的取值、状态写入和返回要共用位置，避免 LLDB 产生额外断点。
            var scan: ?*llvm.Value = inst;
            while (scan) |instruction| : (scan = api.get_previous_instruction(instruction)) {
                if (api.instruction_get_debug_loc(instruction) != loc) break;
                api.instruction_set_debug_loc(instruction, at_loc);
            }
            api.set_current_debug_location2(e.b, at_loc);
        }
        const v = api.di_builder_create_auto_variable(d.di, block, name.ptr, name.len, src, line, basic(e, "u32", 32, dw_ate_unsigned), 1, 1 << 6, 0);
        d.states.push(e.a, .{ .store, .variable = v, .loc = at_loc }).!;
    } else {
        const label = api.di_builder_create_label(d.di, origin, name.ptr, name.len, src, line, 1);
        if (store) |inst| {
            _ = api.di_builder_insert_label_before(d.di, label, loc, inst);
        } else {
            _ = api.di_builder_insert_label_at_end(d.di, label, loc, api.get_insert_block(e.b));
        }
    }
}

fn save_frame(e: *Emitter, frame: *llvm.Value) *llvm.Value {
    no_location(e);
    const base = e.api.build_alloca(e.b, e.ptr_t(), "coro.base");
    _ = e.api.build_store(e.b, frame, base);
    return base;
}

// 被挪走的 alloca 只作为偏移表的键，不能再交给 LLVM。调试档每次进入恢复函数只保存
// 一份帧指针，所有跨挂起点的变量共用它。优化档直接描述参数地址，不为调试增加栈槽。
pub fn bind_coro(e: *Emitter, frame: *llvm.Value, offsets: *HashMap(*llvm.Value, u64), dispatch: *llvm.Value, state_offset: u64) void {
    const d = e.dbg orelse return;
    defer d.pending.clear();
    defer d.states.clear();
    const api = e.api;
    var saved: ?*llvm.Value = null;
    if (d.states.items.len != 0) {
        saved = save_frame(e, frame);
        var ops = [_]u64{ 0x06, 0x23, state_offset };
        const expr = api.di_builder_create_expression(d.di, &ops, ops.len);
        for (d.states.items) |s| {
            _ = api.di_builder_insert_declare_record_before(d.di, saved.?, s.variable, expr, s.loc, s.store orelse dispatch);
        }
    }
    for (d.pending.items) |item| {
        var slot = item.slot;
        var ops = [_]u64{ 0x06, 0x23, 0 }; // DW_OP_deref、DW_OP_plus_uconst、字段偏移
        var expr = ops[0..0];
        if (offsets.get(slot)) |off| {
            ops[2] = off;
            if (e.opts.checks) {
                if (saved == null) saved = save_frame(e, frame);
                slot = saved.?;
                expr = ops[0..];
            } else {
                slot = frame;
                expr = ops[1..];
            }
        }
        const loc = api.di_builder_create_expression(d.di, expr.ptr, expr.len);
        // 对称转移的 musttail 与 ret 之间不放调试记录，ARM64 会把跳转后的记录丢掉。
        var before = api.get_basic_block_terminator(item.block).?;
        if (api.get_previous_instruction(before)) |prev| {
            if (api.get_instruction_opcode(prev) == .call and api.get_tail_call_kind(prev) == .must_tail) before = prev;
        }
        _ = api.di_builder_insert_declare_record_before(d.di, slot, item.variable, loc, item.loc, before);
    }
}

// lambda 抓到的外层变量在调试器里按原名看（同 C++ 版的 captured_vars）：每个一个放它地址的栈槽（上下文的字段是地址就拿出来，
// #fn_box 的字段就是值就取字段的地址），变量记成“在这个地址指着的地方”——DWARF 是 DW_OP_deref，CodeView 是引用
// （CodeView 对栈上的变量只认一层 deref 或一个偏移；老的调试器不认 S_DEFRANGE_REGISTER_REL_INDIR，引用谁都认）
pub fn captured_vars(e: *Emitter, f: *hir.Function) void {
    const d = e.dbg orelse return;
    const sc = d.scope orelse return;
    if (f.params.len == 0) return;
    const cp = f.params[0];
    if (cp.ty.data != .pointer) return; // 查询当值的生成器：上下文按值传，不管
    const ct = cp.ty.data.pointer.elem;
    if (ct.data != .struct_) return;
    const cslot = e.locals.get(cp) orelse return;
    const api = e.api;
    const ctx = api.build_load2(e.b, e.ptr_t(), cslot, "");
    const lt = e.struct_type(ct);
    const fields = ct.data.struct_.fields.items.len;
    for (f.captured, 0..) |l, j| {
        if (j >= fields or l.hidden or l.name == "_") continue;
        const field = api.build_struct_gep2(e.b, lt, ctx, e.field_slot(ct, j), "");
        const addr = if (f.captured_by_value) field else api.build_load2(e.b, e.ptr_t(), field, "");
        const slot = e.new_slot(cp.ty, fmt.alloc_print(e.names.allocator(), $"{l.name}.ref").!);
        _ = api.build_store(e.b, addr, slot);
        const fl = file(e, l.span.unit);
        const ty = if (e.opts.platform.is_windows()) api.di_builder_create_reference_type(d.di, 0x10, di_type(e, l.ty)) else di_type(e, l.ty); // DW_TAG_reference_type
        const v = api.di_builder_create_auto_variable(d.di, sc, l.name.ptr, l.name.len, fl, e.line(l.span), ty, 1, 0, 0);
        var deref = [_]u64{0x06}; // DW_OP_deref
        const expr = if (e.opts.platform.is_windows()) api.di_builder_create_expression(d.di, null, 0) else api.di_builder_create_expression(d.di, &deref, 1);
        const loc = api.di_builder_create_debug_location(e.ctx, e.line(.{ .unit = f.unit, .begin = f.decl.name_span.begin, .end = f.decl.name_span.end }), col(e, .{ .unit = f.unit, .begin = f.decl.name_span.begin, .end = f.decl.name_span.end }), sc, d.inlined_at);
        _ = api.di_builder_insert_declare_record_at_end(d.di, slot, v, expr, loc, api.get_insert_block(e.b));
    }
}

fn small(n: u64) bool {
    return n == 1 or n == 2 or n == 4 or n == 8;
}

// 进一个块：贴进来的 inline fn 换成它的 DISubprogram（位置带 inlinedAt），贴回来的尾随块回到调用方那一层，别的开一个词法块。
// 返回出块时要恢复的
pub const Saved = struct { scope: ?*Md = null, inlined_at: ?*Md = null, unit: u32 = 0, pushed: bool = false, popped: ?InlineCtx = null };

pub fn enter_block(e: *Emitter, blk: *hir.Block, is_body: bool) Saved {
    const d = e.dbg orelse return .{};
    const sc = d.scope orelse return .{};
    var saved = Saved{ .scope = d.scope, .inlined_at = d.inlined_at, .unit = d.unit };
    const api = e.api;
    if (blk.inlined) |inl| {
        d.stack.push(e.a, .{ .scope = d.scope, .inlined_at = d.inlined_at, .unit = d.unit }).!;
        saved.pushed = true;
        d.call_count += 1;
        const site = blk.call_site;
        d.inlined_at = api.di_builder_create_debug_location(e.ctx, e.line(site), col(e, site), scope_for(e, sc, site.unit), d.inlined_at);
        d.scope = inline_subprogram(e, inl);
        d.unit = inl.unit;
    } else if (blk.back_to_caller and d.stack.items.len != 0) {
        const c = d.stack.pop().?;
        saved.popped = c;
        d.scope = c.scope;
        d.inlined_at = c.inlined_at;
        d.unit = c.unit;
    }
    if (blk.inlined == null and !is_body and blk.span.unit < e.w.prog.units.items.len) {
        d.scope = api.di_builder_create_lexical_block(d.di, scope_for(e, d.scope.?, blk.span.unit), file(e, blk.span.unit), e.line(blk.span), col(e, blk.span));
        if (blk.span.unit != d.unit) d.unit = blk.span.unit;
    }
    return saved;
}

pub fn leave_block(e: *Emitter, saved: Saved) void {
    const d = e.dbg orelse return;
    if (saved.scope == null) return;
    if (saved.pushed) _ = d.stack.pop();
    if (saved.popped) |c| d.stack.push(e.a, c).!;
    d.scope = saved.scope;
    d.inlined_at = saved.inlined_at;
    d.unit = saved.unit;
}

// 贴进来的 inline fn 在调试信息里的函数（不对应哪个生成的函数，只给内联的位置当作用域）
fn inline_subprogram(e: *Emitter, f: *hir.Function) *Md {
    const d = e.dbg.?;
    if (d.inline_sps.get(f)) |sp| return sp;
    const df = file(e, f.unit);
    const sty = e.api.di_builder_create_subroutine_type(d.di, df, null, 0, 0);
    const ln = e.line(fn_span(e, f));
    const sp = e.api.di_builder_create_function(d.di, df, f.display.ptr, f.display.len, "", 0, df, ln, sty, 1, 1, ln, flag_prototyped, if (e.opts.checks) 0 else 1);
    d.inline_sps.put(e.a, f, sp).!;
    return sp;
}

pub fn global(e: *Emitter, g: *hir.Global, gv: *llvm.Value) void {
    const d = e.dbg orelse return;
    const f = file(e, g.unit);
    const span = Span{ .unit = g.unit, .begin = g.span.begin, .end = g.span.end };
    const ge = e.api.di_builder_create_global_variable_expression(d.di, d.cu, g.symbol.ptr, g.symbol.len, g.symbol.ptr, g.symbol.len, f, e.line(span), di_type(e, g.ty.?), if (g.is_export) 0 else 1, e.api.di_builder_create_expression(d.di, null, 0), null, 0);
    e.api.global_add_debug_info(gv, ge);
}

// ---------------------------------------------------------------- 类型

fn basic(e: *Emitter, name: []const u8, bits: u64, enc: u32) *Md {
    return e.api.di_builder_create_basic_type(e.dbg.?.di, name.ptr, name.len, bits, enc, 0);
}

// 十进制：叫 d64 … d512 的结构体，按 64 位一段 { w0, w1, … }（256 / 512 位的整数两种调试信息都显示不了），
// 值由 runtime/basalt_lldb.py 解开（系数、小数位数、符号，同 std/core/math/decimal.bsl）
fn decimal_md(e: *Emitter, t: *Type) *Md {
    const f = file(e, 0);
    const k = t.data.decimal;
    const name = k.name();
    const bits = k.bits();
    const fwd = e.api.di_builder_create_replaceable_composite_type(e.dbg.?.di, dw_tag_structure_type, name.ptr, name.len, f, f, 0, 0, bits, 64, 0, "", 0);
    const word = basic(e, "u64", 64, dw_ate_unsigned);
    var els: [8]?*Md = undefined;
    const n = bits / 64;
    const names = [8][]const u8{ "w0", "w1", "w2", "w3", "w4", "w5", "w6", "w7" };
    for (0..n) |i| els[i] = member(e, fwd, names[i], 64, 64, (i as u64) * 64, word);
    const md = struct_md(e, name, 0, 0, t, els[0..n]);
    e.api.metadata_replace_all_uses_with(fwd, md);
    return md;
}

// 定点：叫 #Fixed(i32, 16) 的结构体 { raw }（类型名里有小数的位数），值由 runtime/basalt_lldb.py 写成十进制
fn fixed_md(e: *Emitter, t: *Type, name: []const u8, int: *Type) *Md {
    const f = file(e, 0);
    const bits = e.size_of(t) * 8;
    const fwd = e.api.di_builder_create_replaceable_composite_type(e.dbg.?.di, dw_tag_structure_type, name.ptr, name.len, f, f, 0, 0, bits, e.align_of(t) * 8, 0, "", 0);
    var els = [1]?*Md{member(e, fwd, "raw", bits, e.align_of(t) * 8, 0, di_type(e, int))};
    const md = struct_md(e, name, 0, 0, t, &els);
    e.api.metadata_replace_all_uses_with(fwd, md);
    return md;
}

fn bf16_codeview(e: *Emitter, t: *Type) *Md {
    const f = file(e, 0);
    const fwd = e.api.di_builder_create_replaceable_composite_type(e.dbg.?.di, dw_tag_structure_type, "bf16".ptr, 4, f, f, 0, 0, 16, 16, 0, "", 0);
    var els = [1]?*Md{member(e, fwd, "bits", 16, 16, 0, basic(e, "u16", 16, dw_ate_unsigned))};
    const md = struct_md(e, "bf16", 0, 0, t, &els);
    e.api.metadata_replace_all_uses_with(fwd, md);
    return md;
}

fn typedef(e: *Emitter, name: []const u8, to: *Md) *Md {
    const f = file(e, 0);
    return e.api.di_builder_create_typedef(e.dbg.?.di, to, name.ptr, name.len, f, 0, f, 0);
}

fn member(e: *Emitter, scope: *Md, name: []const u8, bits: u64, align: u64, off: u64, ty: *Md) ?*Md {
    const f = file(e, 0);
    return e.api.di_builder_create_member_type(e.dbg.?.di, scope, name.ptr, name.len, f, 0, bits, align as u32, off, 0, ty);
}

fn struct_md(e: *Emitter, name: []const u8, unit: u32, line: u32, t: *Type, els: []?*Md) *Md {
    const f = file(e, unit);
    return e.api.di_builder_create_struct_type(e.dbg.?.di, f, name.ptr, name.len, f, line, e.size_of(t) * 8, e.align_of(t) * 8, 0, null, els.ptr, els.len as u32, 0, null, "", 0);
}

fn ptr_md(e: *Emitter, to: ?*Md, name: []const u8) *Md {
    return e.api.di_builder_create_pointer_type(e.dbg.?.di, to, 64, 64, 0, name.ptr, name.len);
}

pub fn di_type(e: *Emitter, t: *Type) *Md {
    const d = e.dbg.?;
    if (d.types.get(t)) |x| return x;
    const api = e.api;
    const name = types.type_name(e.names.allocator(), t);
    const f0 = file(e, 0);
    var md: *Md = undefined;
    switch (t.data) {
        .bool_ => md = basic(e, "bool", 8, dw_ate_boolean),
        .int => |it| md = basic(e, name, api.get_int_type_width(e.mem_type(t)), if (it.is_signed) dw_ate_signed else dw_ate_unsigned),
        .float => |k| md = switch (k) {
            // DWARF：lldb 只按名字认 bfloat 和 x87 的格式（__bf16、long double），别的按大小当 half / float / double / f128，
            // bf16、f80 写成指向它们的 typedef（调试器里显示的还是 basalt 的名字；__bf16 的值 lldb 只会打成十六进制，靠格式化器）。
            // CodeView 只按字节数分浮点（没有 bfloat）：
            // f80 记 10 个字节（Float80），bf16 记成叫 bf16 的结构体 { bits: u16 }（typedef 到简单类型的名字 lldb 读 PDB 时丢了），
            // runtime/basalt_lldb.py 按名字解开
            .bf16 => if (e.opts.platform.is_windows()) bf16_codeview(e, t) else typedef(e, name, basic(e, "__bf16", 16, dw_ate_float)),
            .f80 => if (e.opts.platform.is_windows()) basic(e, name, 80, dw_ate_float) else typedef(e, name, basic(e, "long double", 128, dw_ate_float)),
            else => basic(e, name, k.bits(), dw_ate_float),
        },
        .decimal => md = decimal_md(e, t),
        .fixed => |fx| md = fixed_md(e, t, name, fx.int),
        .pointer => |p| md = ptr_md(e, if (e.cat(p.elem) == .none) null else di_type(e, p.elem), name),
        .error_set => |es| {
            // 枚举类型：成员是 error.名字 = 全程序的编号（anyerror 列出程序里所有的错误），调试器不用格式化器就显示名字
            var els: List(?*Md) = .{};
            defer els.deinit(e.a);
            for (e.error_list[1..], 1..) |en, code| { // 按编号的顺序（哈希表的顺序每次跑不一样，目标文件按内容缓存要每次一样）
                if (!es.any and !es.has(en)) continue;
                const n = fmt.alloc_print(e.names.allocator(), $"error.{en}").!;
                els.push(e.a, api.di_builder_create_enumerator(d.di, n.ptr, n.len, code as i64, 1)).!;
            }
            md = api.di_builder_create_enumeration_type(d.di, f0, name.ptr, name.len, f0, 0, 16, 16, els.items.ptr, els.items.len as u32, basic(e, "u16", 16, dw_ate_unsigned));
        },
        .error_union => |u| {
            if (u.payload.data == .void_) {
                md = basic(e, name, 16, dw_ate_unsigned);
            } else {
                var els = [_]?*Md{ member(e, f0, "value", e.size_of(u.payload) * 8, e.align_of(u.payload) * 8, 0, di_type(e, u.payload)), member(e, f0, "err", 16, 16, api.offset_of_element(e.dl, e.mem_type(t), 1) * 8, di_type(e, u.set)) };
                md = struct_md(e, name, 0, 0, t, &els);
            }
        },
        .optional => |o| {
            if (o.data == .pointer) {
                // 调试器按类型名认不出可以为空的指针：包一层叫 ?*T 的结构体、里面一个 ptr（同样 8 字节），格式化器按名字认
                const pe = o.data.pointer.elem;
                var els = [_]?*Md{member(e, f0, "ptr", 64, 64, 0, ptr_md(e, if (e.cat(pe) == .none) null else di_type(e, pe), ""))};
                md = struct_md(e, name, 0, 0, t, &els);
            } else {
                var els = [_]?*Md{ member(e, f0, "value", e.size_of(o) * 8, e.align_of(o) * 8, 0, di_type(e, o)), member(e, f0, "has", 8, 8, api.offset_of_element(e.dl, e.mem_type(t), 1) * 8, basic(e, "bool", 8, dw_ate_boolean)) };
                md = struct_md(e, name, 0, 0, t, &els);
            }
        },
        .enum_ => |et| {
            var els: List(?*Md) = .{};
            defer els.deinit(e.a);
            const tag = et.tag.?.data.int;
            for (et.members.items) |m| els.push(e.a, api.di_builder_create_enumerator(d.di, m.name.ptr, m.name.len, #trunc(i64, m.value), if (tag.is_signed) 0 else 1)).!;
            const span = named_span(et.named);
            const f = file(e, span.unit);
            md = api.di_builder_create_enumeration_type(d.di, f, et.named.name.ptr, et.named.name.len, f, e.line(span), e.size_of(t) * 8, e.align_of(t) * 8, els.items.ptr, els.items.len as u32, di_type(e, et.tag.?));
        },
        .union_ => md = union_md(e, t),
        .interface_, .closure => {
            const iface = t.data == .interface_;
            const p = ptr_md(e, null, "");
            var els = [_]?*Md{ member(e, f0, if (iface) "ctx" else "fn", 64, 64, 0, p), member(e, f0, if (iface) "vtable" else "ctx", 64, 64, 64, p) };
            md = struct_md(e, name, 0, 0, t, &els);
        },
        .slice => |s| {
            var els = [_]?*Md{ member(e, f0, "ptr", 64, 64, 0, ptr_md(e, di_type(e, s.elem), "")), member(e, f0, "len", 64, 64, 64, basic(e, "usize", 64, dw_ate_unsigned)) };
            md = struct_md(e, name, 0, 0, t, &els);
        },
        .array => |a| {
            var sub = [_]?*Md{api.di_builder_get_or_create_subrange(d.di, 0, a.len as i64)};
            md = api.di_builder_create_array_type(d.di, e.size_of(t) * 8, e.align_of(t) * 8, di_type(e, a.elem), &sub, 1);
        },
        .vector => |v| {
            if (v.rows > 0) { // 按列：调试器里是 [C][R] 的数组（m[c][r] 是第 r 行第 c 列）
                var sub = [_]?*Md{ api.di_builder_get_or_create_subrange(d.di, 0, (v.len / v.rows) as i64), api.di_builder_get_or_create_subrange(d.di, 0, v.rows as i64) };
                md = api.di_builder_create_array_type(d.di, e.size_of(t) * 8, e.align_of(t) * 8, di_type(e, v.elem), &sub, 2);
            } else {
                var sub = [_]?*Md{api.di_builder_get_or_create_subrange(d.di, 0, v.len as i64)};
                md = api.di_builder_create_vector_type(d.di, e.size_of(t) * 8, e.align_of(t) * 8, di_type(e, v.elem), &sub, 1);
            }
        },
        .struct_ => md = struct_type_md(e, t),
        else => md = api.di_builder_create_unspecified_type(d.di, name.ptr, name.len),
    }
    d.types.put(e.a, t, md).!;
    return md;
}

fn named_span(n: types.Named) Span {
    return .{ .unit = n.unit, .begin = n.span.begin, .end = n.span.end };
}

fn struct_type_md(e: *Emitter, t: *Type) *Md {
    const d = e.dbg.?;
    const api = e.api;
    const st = t.data.struct_;
    const span = named_span(st.named);
    const f = file(e, span.unit);
    const ln = e.line(span);
    var els: List(?*Md) = .{};
    defer els.deinit(e.a);
    if (st.backing) |bt| { // packed struct：位域（同 C 的位域记录，调试器里按字段看）
        for (st.fields.items, 0..) |fd, i| {
            const n: u64 = switch (fd.ty.data) {
                .bool_ => 1,
                .int => |it| it.bits,
                .enum_ => |et| et.tag.?.data.int.bits,
                .struct_ => |ps| if (ps.backing) |pb| pb.data.int.bits else e.size_of(fd.ty) * 8,
                else => e.size_of(fd.ty) * 8,
            };
            const fs = Span{ .unit = span.unit, .begin = fd.span.begin, .end = fd.span.end };
            els.push(e.a, api.di_builder_create_bit_field_member_type(d.di, f, fd.name.ptr, fd.name.len, f, e.line(fs), n, st.bit_offset.items[i], 0, 0, di_type(e, fd.ty))).!;
        }
        _ = bt;
        return struct_md(e, st.named.name, span.unit, ln, t, els.items);
    }
    // 先放一个占位（字段可能经指针指回自己），字段排好再换掉
    const name = st.named.name;
    const fwd = api.di_builder_create_replaceable_composite_type(d.di, dw_tag_structure_type, name.ptr, name.len, f, f, ln, 0, 0, 0, 0, "", 0);
    d.types.put(e.a, t, fwd).!;
    const lt = e.struct_type(t);
    for (st.fields.items, 0..) |fd, i| {
        const fs = Span{ .unit = span.unit, .begin = fd.span.begin, .end = fd.span.end };
        const off = api.offset_of_element(e.dl, lt, e.field_slot(t, i)) * 8;
        els.push(e.a, api.di_builder_create_member_type(d.di, f, fd.name.ptr, fd.name.len, f, e.line(fs), e.size_of(fd.ty) * 8, e.align_of(fd.ty) * 8, off, 0, di_type(e, fd.ty))).!;
    }
    const md = struct_md(e, name, span.unit, ln, t, els.items);
    api.metadata_replace_all_uses_with(fwd, md);
    return md;
}

// { tag: 标签枚举, payload: 各个变体的 union }（CodeView 没有 DWARF 的 variant part，两个平台都用普通的 union）
fn union_md(e: *Emitter, t: *Type) *Md {
    const d = e.dbg.?;
    const api = e.api;
    const ut = t.data.union_;
    const span = named_span(ut.named);
    const f = file(e, span.unit);
    const ln = e.line(span);
    const name = ut.named.name;
    const fwd = api.di_builder_create_replaceable_composite_type(d.di, dw_tag_structure_type, name.ptr, name.len, f, f, ln, 0, 0, 0, 0, "", 0);
    d.types.put(e.a, t, fwd).!;
    const lt = e.union_type(t);
    var vars: List(?*Md) = .{};
    defer vars.deinit(e.a);
    var bits: u64 = 0;
    var align: u64 = 8;
    for (ut.variants.items) |v| {
        if (v.payload.data == .void_ or v.payload.data == .error_) continue;
        bits = #max(bits, e.size_of(v.payload) * 8);
        align = #max(align, e.align_of(v.payload) * 8);
        const vs = Span{ .unit = span.unit, .begin = v.span.begin, .end = v.span.end };
        vars.push(e.a, api.di_builder_create_member_type(d.di, f, v.name.ptr, v.name.len, f, e.line(vs), e.size_of(v.payload) * 8, e.align_of(v.payload) * 8, 0, 0, di_type(e, v.payload))).!;
    }
    const tag = ut.tag.?;
    var els: List(?*Md) = .{};
    defer els.deinit(e.a);
    els.push(e.a, api.di_builder_create_member_type(d.di, f, "tag", 3, f, ln, e.size_of(tag) * 8, e.align_of(tag) * 8, 0, 0, di_type(e, tag))).!;
    if (vars.items.len != 0) {
        const pn = fmt.alloc_print(e.names.allocator(), $"{name}.payload").!;
        const pu = api.di_builder_create_union_type(d.di, f, pn.ptr, pn.len, f, ln, bits, align as u32, 0, vars.items.ptr, vars.items.len as u32, 0, "", 0);
        els.push(e.a, api.di_builder_create_member_type(d.di, f, "payload", 7, f, ln, bits, align as u32, api.offset_of_element(e.dl, lt, 1) * 8, 0, pu)).!;
    }
    const md = struct_md(e, name, span.unit, ln, t, els.items);
    api.metadata_replace_all_uses_with(fwd, md);
    return md;
}
