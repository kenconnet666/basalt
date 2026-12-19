// 一个模块整个由自己的后端出（debug 档默认；驱动不建 LLVM 模块）：这个模块定义的全局变量、函数（HIR → BIR → 机器码）、
// @naked 的函数、给 C 调的转接函数，入口模块再加 C 的 main（或测试构建的 main 和测试表）、调试器用的错误名表。
// 收不了的（哪个函数、哪个全局变量、多版本的分派……）整个模块给 error.unsupported、原因在 why，驱动照旧走 LLVM
//（llvm/emit.bsl：按函数混用，收得了的照样交给这里的 define / naked）
import std.core.mem;
import std.core.fmt;
import std.core.text.{LineIndex};
import std.core.collections.{ArenaMap, RawList};
import std.io;
import std.io.process;
import basalt.bir.ir;
import basalt.bir.lower as birlower;
import basalt.bir.verify as birverify;
import basalt.bir.inline as birinline;
import basalt.bir.cse as bircse;
import basalt.bir.fold as birfold;
import basalt.bir.narrow as birnarrow;
import basalt.bir.thread as birthread;
import basalt.front.hir;
import basalt.front.types.{Type};
import basalt.front.checker.{World, Span};
import basalt.platform.target as platform;
import .encode.{Asm};
import .assembler;
import basalt.mc.object.{Module, DataKind, DataReloc};
import .unwind.{NakedUnwind};
import .unwind;
import basalt.mc.env.{Env, Where};
import basalt.mc.data.{Cx, TestRow, debug_tables, define_global};

pub const Options = struct {
    checks: bool, // debug 档的检查
    debug: bool, // 调试信息（release 档只出行号：变量的家每次绑定都要存一份，release 档的指令里四分之一是这种存，2026-12-18 量过）
    platform: platform.Target,
    cpu: ?platform.Cpu = null,
    benches: bool = false, // 测试构建跑的是基准
    optimize: bool = false, // release 档：内联（bir/inline.bsl）；函数都是全局符号（别的模块抄进去的代码会调到这个模块里本来是内部的函数）
};

// 调一个函数用的符号名：export 的体是 名字.impl（名字本身是给 C 调的转接函数），裸函数、C 的函数就是名字
pub fn callee_symbol(a: mem.Allocator, f: *hir.Function) []const u8 {
    if (f.is_export and !f.naked and !f.is_extern) return fmt.alloc_print(a, $"{f.symbol}.impl");
    return f.symbol;
}

// 一个函数：HIR → BIR →（release 档内联）→ 机器码，编进 env.module（emit.define_x64 也用）。收不了的给 error.unsupported，原因在 why
pub fn define(arena: *mem.Arena, env: Env, w: *World, f: *hir.Function, cover: bool, why: *[]const u8) !void {
    const al = arena.allocator();
    const name = callee_symbol(al, f);
    if (!optimized(arena, env, w, f, cover, name)) { // 优化以后收不了的（抄进来的里面有收不了的指令）不优化再来
        var bf = try lowered(al, env, w, f, cover, why);
        var culprit: ?ir.Id = null;
        const order = birverify.verify(&bf, &culprit) catch {
            why.* = "BIR";
            return error.unsupported;
        };
        if (env.inline_body != null) bircse.run(&bf, order); // release 档（才设 inline_body）：局部的公共子表达式消除
        try function(arena, env, &bf, f, order, name, true, why);
    }
    // BASALT_X64_LIST=1：收了的打出来（先拼好再整行写：几个线程同时打时不交错）
    if ((process.env_var(al, "BASALT_X64_LIST") catch null) != null) io.eprintln(fmt.alloc_print(al, $"x64: {f.symbol}"));
}

fn lowered(al: mem.Allocator, env: Env, w: *World, f: *hir.Function, cover: bool, why: *[]const u8) !ir.Function {
    var note: []const u8 = "";
    return birlower.lower(al, f, w.types, env.checks, &note, cover) catch {
        why.* = "BIR";
        return error.unsupported;
    };
}

// release 档：小的直接调用抄进来（bir/inline.bsl）、常量折叠（bir/fold.bsl）、跳转穿透（bir/thread.bsl）、读窄（bir/narrow.bsl）再选指令；没开、什么都没改、改完收不了的给 false
fn optimized(arena: *mem.Arena, env: Env, w: *World, f: *hir.Function, cover: bool, name: []const u8) bool {
    const body = env.inline_body ?? return false;
    const al = arena.allocator();
    var why: []const u8 = "";
    var bf = lowered(al, env, w, f, cover, &why) catch return false;
    note_refs(env, &bf, f);
    const inlined = birinline.run(&bf, |c| => body(env.ctx, c), .{});
    const folded = birfold.run(&bf);
    const threaded = birthread.run(&bf); // 先去掉 bind（读窄要看到取字段的直接用着整块读）
    const narrowed = birnarrow.run(&bf);
    if (!inlined and !folded and !narrowed and !threaded) return false;
    var culprit: ?ir.Id = null;
    const order = birverify.verify(&bf, &culprit) catch |e| {
        if ((process.env_var(al, "BASALT_X64_LIST") catch null) != null) io.eprintln(fmt.alloc_print(al, $"x64-inline-unverified: {f.symbol}: {#error_name(e)} at {culprit ?? 0}"));
        return false;
    };
    bircse.run(&bf, order); // 校验以后（只看走得到的块）：抄进来的和调用方的之间也有重复的
    function(arena, env, &bf, f, order, name, true, &why) catch {
        if ((process.env_var(al, "BASALT_X64_LIST") catch null) != null) io.eprintln(fmt.alloc_print(al, $"x64-inline-failed: {f.symbol}: {why}"));
        return false;
    };
    if ((process.env_var(al, "BASALT_X64_LIST") catch null) != null) io.eprintln(fmt.alloc_print(al, $"x64-inlined: {f.symbol}"));
    return true;
}

// release 档：内联以前的 BIR 直接调的、取地址的函数记进模块（Module.add_refs）：只在别的平台的分支里用到的函数
// 由 finish 去掉（链接时不找它们调的别的平台的函数），别的模块内联进去会调到的照样留着
fn note_refs(env: Env, f: *const ir.Function, hf: *hir.Function) void {
    const al = env.module.arena.allocator();
    var refs = RawList(u32){};
    defer refs.deinit(al);
    for v in f.values.items {
        switch (v.op) {
            .call => |c| if (c.target is .direct d) refs.push(al, env.module.symbol(callee_symbol(al, d))),
            .fn_ref => |fd| if (ir.callback(v.ty)) |sig| {
                refs.push(al, env.module.symbol(env.fn_pointer(env.ctx, fd, sig)));
            },
            else => {},
        }
    }
    for b in f.blocks.items {
        switch (b.end) {
            .tail, .call_exit => |c| if (c.target is .direct d) refs.push(al, env.module.symbol(callee_symbol(al, d))),
            else => {},
        }
    }
    env.module.add_refs(env.module.symbol(callee_symbol(al, hf)), refs.items);
}

// @naked 的函数（同 LLVM 的 naked）：体就是 #asm 的模板，自己的汇编器编（assembler.bsl 的整段汇编：.seh_*、.cfi_undefined、.pushsection 这些伪指令），
// 没有序言尾声；操作数只认函数（{0:P} 打出它的符号名）
pub fn naked(arena: *mem.Arena, env: Env, f: *hir.Function, why: *[]const u8) !void {
    const al = arena.allocator();
    const m = env.module;
    var code = Asm.init(arena);
    var whole = assembler.Whole.init(arena);
    var assembly = assembler.Assembler.init(arena, &code, |name| => m.symbol(name));
    assembly.whole = &whole;
    const body = f.body ?? return error.unsupported;
    for st in body.stmts.items {
        if (st.data != .expr or st.data.expr.data != .asm) {
            why.* = "naked: a statement that isn't #asm";
            return error.unsupported;
        }
        const text = naked_template(al, st.data.expr.data.asm) ?? {
            why.* = "naked: asm operand";
            return error.unsupported;
        };
        assembly.text(text) catch {
            why.* = assembly.reason;
            return error.unsupported;
        };
    }
    code.finish() catch {
        why.* = "naked: label";
        return error.unsupported;
    };
    const decl = env.where (env.ctx, .{ .unit = f.unit, .begin = f.decl.name_span.begin, .end = f.decl.name_span.end });
    // .pushsection 的数据块：照节名、标志定种类（.tls 开头的是线程局部的、带 w 的可写），标签定义成符号（.globl 的是全局的）
    for b, k in whole.blocks.items(), [0..) {
        const kind: DataKind = if (b.name.starts_with(".tls")) .tdata else if (b.flags.index_of_byte('w') != null) .data else if (b.addrs.len() != 0) .relro else .rodata;
        const sec = m.data_section(kind, b.name, null);
        var relocs = arena.list(DataReloc);
        for r in b.addrs.items() { relocs.push(.{ .offset = r.offset, .symbol = m.symbol(r.name) }); }
        const blk = m.define_data(fmt.alloc_print(al, $"{f.symbol}.data.{k}"), false, sec, b.bytes.items(), b.bytes.len() as u64, 8, relocs.items());
        const base = m.symbols.items()[blk].value;
        for l in b.labels.items() { _ = m.define_label(l.name, whole.globals.get(l.name) != null, sec, base + l.offset); }
    }
    var nu = NakedUnwind{ .seh = whole.seh, .prolog_end = whole.prolog_end, .cfi_undefined_rip = whole.cfi_undefined_rip, .allocs = whole.allocs.items() };
    if (whole.handler) |h| nu.handler = m.symbol(h);
    m.add_naked(f.symbol, true, code.bytes(), code.relocs.items(), unwind.naked_frame(arena.allocator(), nu, m.windows), decl.file, decl.line);
}

// 裸函数的 #asm 模板：$$ 是 $；$N、${N:P} 换成第 N 个操作数（函数：它的符号名）
fn naked_template(al: mem.Allocator, a: hir.Asm) ?[]const u8 {
    var out = RawList(u8){};
    var i: usize = 0;
    const t = a.template;
    while (i < t.len) {
        if (t[i] != '$') {
            out.push(al, t[i]);
            i += 1;
            continue;
        }
        if (i + 1 < t.len and t[i + 1] == '$') {
            out.push(al, '$');
            i += 2;
            continue;
        }
        var j = i + 1;
        var num: []const u8 = "";
        if (j < t.len and t[j] == '{') {
            const close = t[j..].index_of_byte('}') ?? return null;
            const inside = t[j + 1 .. j + close];
            num = if (inside.index_of_byte(':')) |colon| inside[0..colon] else inside;
            j += close + 1;
        } else {
            const start = j;
            while (j < t.len and t[j] >= '0' and t[j] <= '9') j += 1;
            num = t[start..j];
        }
        const k = fmt.parse_int(usize, num, 10) catch return null;
        if (k >= a.args.len or a.args[k].data != .fn_ref) return null;
        out.append_slice(al, callee_symbol(al, a.args[k].data.fn_ref));
        i = j;
    }
    return out.to_owned_slice(al);
}

// 测试表的行（两个后端共用，同 emit.test_main）：这一档（测试 / 基准）的测试块，按出现的先后
pub fn test_rows(arena: *mem.Arena, w: *World, benches: bool, ctx: *anyopaque, where_of: *fn (*anyopaque, Span) Where) []const TestRow {
    var rows = arena.list(TestRow);
    for f in w.functions.items {
        const t = f.test_decl ?? continue;
        if (t.is_bench != benches) continue;
        const plain = t.table == null and !t.is_fuzz;
        var tags = arena.list(u8); // @tag 的名字，逗号分开
        for at in t.attrs {
            if (at.name != "tag") continue;
            for x in at.args {
                if (x.data != .enum_lit) continue;
                if (tags.len() > 0) tags.push(',');
                tags.append_slice(x.data.enum_lit);
            }
        }
        const where = where_of(ctx, .{ .unit = f.unit, .begin = t.name_span.begin, .end = t.name_span.end });
        const corpus = if (t.is_fuzz) w.prog.corpus_dir(arena.allocator(), f.unit, t.name) else null;
        rows.push(.{ .name = t.name, .plain = if (plain) f else null, .file = where.file, .line = where.line, .table = if (t.table != null) f else null, .cases = f.test_cases, .fuzz = if (t.is_fuzz) f else null, .corpus, .tags = tags.items() });
    }
    return rows.items();
}

// ---------------------------------------------------------------- 整个模块

// 生成一个模块时的上下文：Env 的回调经它问（不碰 LLVM）
const Unit = struct {
    arena: *mem.Arena,
    w: *World,
    unit: u32,
    opts: Options,
    errors: []const []const u8,
    codes: ArenaMap([]const u8, u16),
    lines: ArenaMap(u32, LineIndex),
    bodies: ArenaMap(*hir.Function, *ir.Function), // 内联：被调的 BIR（抄不了的记在 rejected）
    rejected: ArenaMap(*hir.Function, bool),
    env: Env = undefined,
    failed: ?[]const u8 = null, // 收不了的原因（第一个）

    fn fail(self: *Unit, why: []const u8) void {
        if (self.failed == null) self.failed = why;
    }

    fn cx(self: *Unit) Cx {
        return .{ .env = &self.env, .arena = self.arena };
    }

    // 外面要的函数（finish 的 roots）：同 emit.external
    fn external(self: *const Unit, f: *hir.Function) bool {
        return f.is_extern or f.is_export or hir.emit_unit(f) != self.unit or f.used_outside or f.test_decl != null;
    }
};

// 内联：被调的 BIR（抄得了的才给；按被调缓存）。别的模块的函数也行：release 档的函数都是全局符号
fn unit_inline_body(ctx: *anyopaque, c: *hir.Function) ?*const ir.Function {
    const u = ctx as *Unit;
    if (u.bodies.get(c)) |g| return g;
    if (u.rejected.contains(c)) return null;
    const g = inline_candidate(u, c);
    if (g) |x| u.bodies.put(c, x) else u.rejected.put(c, true);
    return g;
}

fn inline_candidate(u: *Unit, c: *hir.Function) ?*ir.Function {
    if (c.body == null or c.is_extern or c.naked or c.inline_never or c.comptime_only or c.body_pending or c.has_errors or c.variadic or c.kernel != null or c.versions.items.len != 0) return null;
    const al = u.arena.allocator();
    var note: []const u8 = "";
    var g = birlower.lower(al, c, u.w.types, u.opts.checks, &note, false) catch return null;
    var culprit: ?ir.Id = null;
    _ = birverify.verify(&g, &culprit) catch return null;
    // @inline(.always) 的不管大小（同 LLVM 的 alwaysinline；mem.read 这类按字节拼的展开以后不小）
    const max = ~(0 as usize);
    const limits: birinline.Limits = if (c.inline_always) .{ .values = max, .blocks = max } else .{};
    if (birinline.why_not(&g, limits)) |why| {
        if ((process.env_var(al, "BASALT_X64_LIST") catch null) != null) io.eprintln(fmt.alloc_print(al, $"x64-inline-reject: {why}: {c.symbol}"));
        return null;
    }
    const p = mem.create(al, ir.Function);
    p.* = g;
    return p;
}

fn unit_callee(ctx: *anyopaque, f: *hir.Function) []const u8 {
    return callee_symbol((ctx as *Unit).arena.allocator(), f);
}

fn unit_global(ctx: *anyopaque, g: *hir.Global) []const u8 {
    _ = ctx;
    return g.symbol; // 这个模块的先定义好了（emit 的第一步）；别的模块的、C 的按名字链
}

fn unit_error_code(ctx: *anyopaque, name: []const u8) u16 {
    return (ctx as *Unit).codes.get(name) ?? 0;
}

fn unit_error_names(ctx: *anyopaque) []const []const u8 {
    return (ctx as *Unit).errors;
}

// 常量数组 data.const_array 收不了的（packed 结构体、要换算的浮点）：混用时请 LLVM 建，这里整个模块退回
fn unit_const_array(ctx: *anyopaque, arr: *hir.Expr) []const u8 {
    _ = arr;
    const u = ctx as *Unit;
    u.fail("constant array");
    return "bs.x64.missing";
}

// 函数当 *fn 的值：两边传法一样的给函数本身，不一样的给这个模块自己的 名字.cfn 转接函数（centry.needs_thunk）
fn unit_fn_pointer(ctx: *anyopaque, f: *hir.Function, sig: *Type) []const u8 {
    const u = ctx as *Unit;
    const al = u.arena.allocator();
    if (!needs_thunk(u.arena, u.env, f, sig)) return callee_symbol(al, f);
    const name = fmt.alloc_print(al, $"{f.symbol}.cfn");
    const m = u.env.module;
    if (m.by_name.get(name)) |s| if (m.symbols.items()[s].defined) return name;
    var why: []const u8 = "";
    c_thunk(u.arena, u.env, f, name, false, &why) catch u.fail(fmt.alloc_print(al, $"C thunk: {why}"));
    return name;
}

fn unit_where(ctx: *anyopaque, s: Span) Where {
    const u = ctx as *Unit;
    const units = u.w.prog.units.items;
    if (s.unit >= units.len) return .{ .file = "?", .line = 0 };
    if (u.lines.get(s.unit) == null) u.lines.put(s.unit, LineIndex.init(u.arena.allocator(), units[s.unit].text));
    return .{ .file = units[s.unit].path, .line = u.lines.get(s.unit).!.line_of(s.begin) };
}

fn unit_todo(ctx: *anyopaque, what: []const u8) void {
    (ctx as *Unit).fail(what);
}

// 生成模块 unit：收不了的给 error.unsupported，原因在 why（驱动打出来，照旧走 LLVM）。count：收了的函数
pub fn emit(arena: *mem.Arena, w: *World, unit: u32, opts: Options, m: *Module, count: *u32, why: *[]const u8) !void {
    const al = arena.allocator();
    var u = Unit{ .arena, .w, .unit, .opts, .errors = w.numbered_errors(al), .codes = arena.map([]const u8, u16), .lines = arena.map(u32, LineIndex), .bodies = arena.map(*hir.Function, *ir.Function), .rejected = arena.map(*hir.Function, bool) };
    for n, i in u.errors, [0..) {
        if (i != 0) u.codes.put(n, i as u16);
    }
    u.env = Env{ .module = m, .windows = opts.platform.os == .windows, .checks = opts.checks, .debug = opts.debug and !opts.optimize, .layout = &w.types.layout, .ctx = &u, .callee_name = unit_callee, .global_name = unit_global, .error_code = unit_error_code, .const_array = unit_const_array, .fn_pointer = unit_fn_pointer, .where = unit_where, .error_names = unit_error_names, .cconv = .{ .a = al, .keep = al, .platform = opts.platform, .cpu = opts.cpu, .ctx = &u, .on_todo = unit_todo }, .cpu_features = (opts.cpu ?? platform.default_cpu(opts.platform)).features };
    if (opts.optimize) u.env.inline_body = unit_inline_body;
    // 全局变量：这个模块定义的（没写类型的数常量不生成变量：读到的地方直接是它的值）
    for g in w.globals.items {
        if (g.unit != unit or g.is_extern or g.ty == null or g.ty.!.is_untyped()) continue;
        if (!define_global(u.cx(), g, true)) {
            why.* = fmt.alloc_print(al, $"global {g.symbol}");
            return error.unsupported;
        }
    }
    var roots = arena.list(u32);
    var shared = arena.list(u32); // release 档：这个模块自己的函数（要的话是全局符号，Module.finish）
    for f in w.functions.items {
        if (hir.emit_unit(f) != unit) continue;
        if (f.versions.items.len != 0) { // @target 的多版本：分派照旧 LLVM
            why.* = "multiversioned function";
            return error.unsupported;
        }
        if (f.body == null or f.comptime_only or f.body_pending) continue;
        if (f.has_errors or f.kernel != null) {
            why.* = "function with errors or a GPU kernel";
            return error.unsupported;
        }
        if (f.naked) try naked(arena, u.env, f, why) else try define(arena, u.env, w, f, false, why);
        count.* += 1;
        const sym = m.symbol(callee_symbol(al, f));
        if (u.external(f)) roots.push(sym) else if (opts.optimize) shared.push(sym);
        if (f.is_export and !f.naked) try c_thunk(arena, u.env, f, f.symbol, true, why); // 导出的名字：按 C 约定的转接函数
        if (u.failed) |x| {
            why.* = x;
            return error.unsupported;
        }
    }
    if (unit == 0) try entry(&u, why);
    if (u.failed) |x| {
        why.* = x;
        return error.unsupported;
    }
    m.finish(roots.items(), shared.items());
}

// 入口模块：C 的 main（测试构建的 main 和测试表）、debug 档的调试表（同 emit.entry）
fn entry(u: *Unit, why: *[]const u8) !void {
    const w = u.w;
    const where = unit_where(u, .{ .unit = 0 });
    if (w.opts.tests) {
        try c_test_main(u.cx(), test_rows(u.arena, w, u.opts.benches, u, unit_where), u.opts.benches, where);
    } else if (w.main) |main| {
        if (u.opts.platform.is_bare()) {
            why.* = "bare-metal entry";
            return error.unsupported;
        }
        try c_main(u.cx(), main);
    }
    if (u.opts.debug and u.opts.checks and !w.prog.object_library) debug_tables(u.cx());
}
