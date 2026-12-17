//*
覆盖率（--coverage；同 C++ 版 emit_ir 的“覆盖率”一节）：一段代码一个计数——函数入口、if / switch / 条件表达式的每一支、and / or 的右边、
循环体和 continue 的那段、lambda，还有跳出（return / break / continue / yield / unreachable）以后块里剩下的语句。
都是真的计数，不用映射里的表达式（多几次加法，换来跟着生成走、不用另算控制流；clang 用表达式省计数）。条件跳转的真、假两条边
各放一个小块插计数，映射里记分支区域（按分支的覆盖率）。

只插用户自己的包里的文件（Emitter.opts.coverage 按模块给）；贴进来的 fn 的代码在插计数的文件里时也记（区域记在它的文件里）。
一个模块的函数生成完，驱动把 Emitter.cov_fns 交给中间层（bs_llvm_coverage）写成 LLVM 的覆盖映射、把计数降成计数器；
跑完的报告也在中间层（bs_coverage_report，合并 profraw、读回 exe 里的映射）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.hash;
import std.core.collections.{RawList, HashMap};
import ..sema.hir;
import ..sema.checker.{Span};
import .llvm;
import .emit.{Emitter};

// 同 include/basalt.h 的 bs_cov_region / bs_cov_function（struct 的布局同 C）
pub const Region = struct {
    counter: u32,
    false_counter: u32 = 0xffffffff, // 不是它时是分支区域：counter 数真、false_counter 数假
    file: u32,
    line1: u32,
    col1: u32,
    line2: u32,
    col2: u32,
};

pub const Function = struct {
    name: [*]const u8,
    name_len: usize,
    hash: u64,
    file: u32,
    regions: [*]const Region,
    region_count: usize,
};

// 一个函数生成时的状态
pub const State = struct {
    name: []const u8, // LLVM 函数名（计数认它）
    file: u32,
    name_var: *llvm.Value, // __profn_<名字>
    ids: HashMap(*const anyopaque, u32) = .{}, // 一段代码（HIR 节点）→ 计数：同一段生成几次的（清理操作每个出口抄一份）用同一个
    regions: RawList(Region) = .{},
    incs: RawList(*llvm.Value) = .{}, // 插的 llvm.instrprof.increment：哈希和计数的个数生成完才知道
    counters: u32 = 0,
    exits: u32 = 0, // 跳出的次数（块里看一条语句前后变没变）
};

fn on(e: *Emitter, unit: u32) bool {
    return unit < e.opts.coverage.len and e.opts.coverage[unit];
}

// 函数开头：插计数的文件里、体也在这个文件里的（贴进来的另算）
pub fn begin(e: *Emitter, f: *hir.Function) void {
    const body = f.body ?? return;
    if (!on(e, f.unit) or body.span.unit != f.unit) return;
    const a = e.names.allocator();
    var len: usize = 0;
    const name = mem.dupe(a, u8, e.api.get_value_name2(e.func, &len).![0..len]);
    // 函数名的全局变量（同 LLVM 的 createPGOFuncNameVar：内部的、不跨编译单元）
    const init = e.api.const_string_in_context2(e.ctx, name.ptr, name.len, 1);
    const g = e.api.add_global(e.m, e.api.type_of(init), e.z(fmt.alloc_print(a, $"__profn_{name}")));
    e.api.set_initializer(g, init);
    e.api.set_global_constant(g, 1);
    e.api.set_linkage(g, .private);
    e.cov = .{ .name, .file = f.unit, .name_var = g };
}

// 这里开始一段代码，区域是 [from 的开头, to 的末尾)；走不到的（跳出以后的）只记区域不插计数：报告里是 0
pub fn count(e: *Emitter, key: *const anyopaque, from: Span, to: Span) void {
    const st = if (e.cov) |*s| s else return;
    if (!on(e, from.unit) or to.unit != from.unit) return;
    var id: u32 = undefined;
    if (st.ids.get(key)) |existing| id = existing else {
        const k = st.counters;
        st.counters += 1;
        st.ids.put(e.a, key, k);
        const p1 = pos(e, from.unit, from.begin);
        const p2 = pos(e, to.unit, to.end);
        st.regions.push(e.a, .{ .counter = k, .file = from.unit, .line1 = p1[0], .col1 = p1[1], .line2 = p2[0], .col2 = p2[1] });
        id = k;
    }
    if (e.terminated()) return;
    increment(e, st, id);
}

pub fn count_at(e: *Emitter, key: *const anyopaque, s: Span) void {
    count(e, key, s, s);
}

// 条件跳转：开了覆盖率时真、假两条边各放一个小块插计数，映射里记分支区域。返回两条边最后跳出的块（汇合处的 phi 按它们记来处）
pub fn cond_br(e: *Emitter, c: *llvm.Value, yes: *llvm.BasicBlock, no: *llvm.BasicBlock, cond: ?*hir.Expr) [2]*llvm.BasicBlock {
    const st = if (e.cov) |*s| s else null;
    const span = if (cond != null) cond.span else Span{};
    if (st == null or !on(e, span.unit)) {
        hint(e, e.cond_br(c, yes, no), cond);
        const bb = e.api.get_insert_block(e.b).!;
        return .{ bb, bb };
    }
    const tc = st.counters;
    st.counters += 2;
    const p1 = pos(e, span.unit, span.begin);
    const p2 = pos(e, span.unit, span.end);
    st.regions.push(e.a, .{ .counter = tc, .false_counter = tc + 1, .file = span.unit, .line1 = p1[0], .col1 = p1[1], .line2 = p2[0], .col2 = p2[1] });
    const bt = e.new_block("cov.true");
    const bf = e.new_block("cov.false");
    hint(e, e.cond_br(c, bt, bf), cond);
    e.at_end(bt);
    increment(e, st, tc);
    e.br(yes);
    e.at_end(bf);
    increment(e, st, tc + 1);
    e.br(no);
    return .{ bt, bf };
}

// BIR 的条件跳转：开了覆盖率时同 cond_br 跳到两个插了计数的块、返回它们（调用方在里面跳到各自的去处，块参数按它们记来处）；
// 没开的什么都不生成、返回 null（调用方自己跳，hint 标 #unpredictable）
pub fn split(e: *Emitter, c: *llvm.Value, cond: ?*hir.Expr) ?[2]*llvm.BasicBlock {
    const st = if (e.cov) |*s| s else null;
    const span = if (cond != null) cond.span else Span{};
    if (st == null or !on(e, span.unit)) return null;
    const tc = st.counters;
    st.counters += 2;
    const p1 = pos(e, span.unit, span.begin);
    const p2 = pos(e, span.unit, span.end);
    st.regions.push(e.a, .{ .counter = tc, .false_counter = tc + 1, .file = span.unit, .line1 = p1[0], .col1 = p1[1], .line2 = p2[0], .col2 = p2[1] });
    const bt = e.new_block("cov.true");
    const bf = e.new_block("cov.false");
    hint(e, e.cond_br(c, bt, bf), cond);
    e.at_end(bt);
    increment(e, st, tc);
    e.at_end(bf);
    increment(e, st, tc + 1);
    return .{ bt, bf };
}

// 条件是 #unpredictable(c)（或者分支体里 #branch_hint(.unpredictable) 换算来的）：跳转标 !unpredictable
pub fn hint(e: *Emitter, br: *llvm.Value, cond: ?*hir.Expr) void {
    const x = cond ?? return;
    if (x.data == .intrinsic and x.data.intrinsic.op == .unpredictable) e.mark_unpredictable(br);
}

// return / break / continue / yield / unreachable：块里这条以后剩下的另算一个计数
pub fn exit(e: *Emitter) void {
    if (e.cov) |*s| s.exits += 1;
}

pub fn exits(e: *Emitter) u32 {
    return if (e.cov) |s| s.exits else 0;
}

// 函数生成完：按区域算哈希（改了代码对不上旧的计数；0 留给没生成的函数），填进插的计数里，记下这个函数
pub fn end(e: *Emitter) void {
    var st = e.cov ?? return;
    e.cov = null;
    defer {
        st.ids.deinit(e.a);
        st.regions.deinit(e.a);
        st.incs.deinit(e.a);
    }
    if (st.regions.items.len == 0) return;
    const items = st.regions.items;
    const digest = hash.xxh64((items.ptr as [*]const u8)[0 .. items.len * #size_of(Region)], 0) | 1; // Region 全是 u32，没有空隙
    for call in st.incs.items {
        e.api.set_operand(call, 1, e.api.const_int(e.int_t(64), digest, 0)); // 哈希是 i64（和目标无关）
        e.api.set_operand(call, 2, e.i32_const(st.counters));
    }
    const a = e.names.allocator();
    const regions = mem.dupe(a, Region, st.regions.items);
    e.cov_fns.push(e.a, .{ .name = st.name.ptr, .name_len = st.name.len, .hash = digest, .file = st.file, .regions = regions.ptr, .region_count = regions.len });
}

fn increment(e: *Emitter, st: *State, id: u32) void {
    // 计数的个数、函数的哈希生成完才知道：先写 0，end 填
    const call = e.call_intrinsic("llvm.instrprof.increment", &.{}, &.{ st.name_var, e.api.const_int(e.int_t(64), 0, 0), e.i32_const(0), e.i32_const(id) });
    st.incs.push(e.a, call);
}

// 偏移所在的行、列（从 1 数）
fn pos(e: *Emitter, unit: u32, offset: u32) [2]u32 {
    _ = e.line(.{ .unit, .begin = offset, .end = offset }); // 行表
    const ls = e.lines.get_ptr(unit).!;
    return .{ ls.line_of(offset), ls.col_of(offset) };
}
