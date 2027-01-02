//*
函数体：HIR → LLVM IR（emit.define 调；用户 2026-12-19 定去掉 BIR 中间层，同 clang 的 CodeGen：局部变量放栈槽，SSA 交给 LLVM 的 mem2reg / SROA）。
局部变量（形参的槽在序言里放好）都是栈槽：debug 档的栈槽就是调试器看的变量。三个入口：
- value：标量、成对的值；
- place：位置的地址（本来不是位置的值算进临时的）；
- into：把值写进 dst（结构体、数组、联合、可选值、错误联合按部分写，不经临时）。emit 按类别挑：放在内存里的给地址。
控制流：作用域清理（defer / errdefer、迭代器的释放，每个出口各抄一份）、if / while / switch、break / continue / return。
走不到的代码（return、break 以后，noreturn 的调用以后）不生成：里面调的函数也是链接的依赖，`if (builtin.os == .windows) return …;`
后面的 Linux 调用在 Windows 上会链接不过。运算的辅助在 ops.bsl，内建在 intrinsics.bsl，C 的调用约定在 cabi.bsl。
*//

import std.core.mem;
import std.core.collections.{List, RawList};
import basalt.front.hir;
import basalt.front.types;
import basalt.front.types.{Type, float_bits};
import basalt.front.checker.{Span};
import .llvm;
import .emit.{Emitter, Val, fn_sig};
import .cabi;
import .debug;
import .ops;
import .intrinsics;
import .coverage;
import .home;

// 这个地址进函数就有：说的是一个栈槽、一个参数，或者从外一层 lambda 的上下文里拿的（loaded：经指针读出来的，
// 只认那个上下文，别的指针变量每一转可能不一样）
fn from_start(e: *Emitter, x: *const hir.Expr, loaded: bool = false) bool {
    return switch (x.data) {
        .addr_of => |a| from_start(e, a, loaded),
        .deref => |p| from_start(e, p, true),
        .cast => |c| from_start(e, c.value, loaded),
        .field => |f| from_start(e, f.base, loaded),
        .local => |l| {
            if (loaded and !(l.is_param and l.name == "__ctx")) return false;
            const slot = e.locals.get(l) ?? return false;
            return switch (e.api.get_value_kind(slot)) {
                .argument => true,
                .instruction => e.api.get_instruction_opcode(slot) == .alloca,
                else => false
            };
        },
        else => false
    };
}

// 一个函数的体
pub fn generate(e: *Emitter, f: *hir.Function) void {
    var b = Body{ .e = e, .home = home.of(e, f) };
    defer b.deinit();
    b.block(f.body.!, true);
}

// break / continue 跳到哪；depth 是进循环时的作用域层数（跳出时跑它里面登记的清理）
const Loop = struct {
    w: *hir.While,
    brk: *llvm.BasicBlock,
    cont: *llvm.BasicBlock,
    depth: usize,
    prongs: ?Prongs = null, // 带标签的 switch 外面包的那个：里面各分支的块
};
const Prongs = struct {
    cases: []const hir.SwitchCase,
    targets: []const *llvm.BasicBlock,
    other: *llvm.BasicBlock,

    // 值是 v 时进哪个分支
    fn of(self: *const Prongs, v: i512) *llvm.BasicBlock {
        for c, i in self.cases, [0..) {
            if (c.values.contains(v)) return self.targets[i];
            for r in c.ranges { if (r.lo <= v and v <= r.hi) return self.targets[i]; }
        }
        return self.other;
    }
};

const Body = struct {
    e: *Emitter,
    home: ?*hir.Local = null, // 就住在返回值那儿的局部变量（home.bsl）
    loops: RawList(Loop) = .{},
    cleanups: RawList(hir.ScopeExit) = .{}, // 登记了的清理（按作用域排；scopes 是每层作用域的第一个）
    scopes: RawList(usize) = .{},
    exits: u32 = 0, // 跳出（return / break / continue / unreachable）的次数：块里一条语句前后变了，后面剩下的语句另算一段覆盖率
    materializing: ?*hir.Expr = null, // place 正把哪个不是位置的值算进临时的（查互相递归）

    fn deinit(self: *Body) void {
        self.loops.deinit(self.e.a);
        self.cleanups.deinit(self.e.a);
        self.scopes.deinit(self.e.a);
    }

    // ------------------------------------------------------------ 走得到吗

    // 当前的块走得到：没结束，也不是没有前驱的块（noreturn 的调用以后开的、两支都跳出了的汇合处）
    fn open(self: *Body) bool {
        const e = self.e;
        const bb = e.api.get_insert_block(e.b) ?? return false;
        if (e.api.get_basic_block_terminator(bb) != null) return false;
        if (bb == e.api.get_entry_basic_block(e.api.get_basic_block_parent(bb))) return true;
        return e.api.get_first_use(e.api.basic_block_as_value(bb)) != null;
    }

    // 表达式中间结束了块（noreturn 的调用、#panic）：开一个没有前驱的块接着生成，LLVM 会删掉
    fn dead(self: *Body) void {
        const e = self.e;
        if (!e.terminated()) _ = e.api.build_unreachable(e.b); // 当前的块走不到但还没结尾（各支都跳出了的汇合处）：块都得有结尾
        e.at_end(e.new_block("dead"));
    }

    // 接着走到 to：走不到的块只放 unreachable（块都得有结尾），不给 to 多一个前驱
    fn go(self: *Body, to: *llvm.BasicBlock) void {
        const e = self.e;
        if (e.terminated()) return;
        if (!self.open()) {
            _ = e.api.build_unreachable(e.b);
            return;
        }
        e.br(to);
    }

    // 条件跳转：开了覆盖率时两条边各插计数（coverage.split）；给出两条边最后跳出的块（汇合处的 phi 按它们记来处）
    fn cond_br(
        self: *Body, c: *llvm.Value, yes: *llvm.BasicBlock, no: *llvm.BasicBlock, cover: ?*hir.Expr
    ) [2]*llvm.BasicBlock {
        const e = self.e;
        if (coverage.split(e, c, cover)) |counted| {
            e.at_end(counted[0]);
            e.br(yes);
            e.at_end(counted[1]);
            e.br(no);
            return counted;
        }
        coverage.hint(e, e.cond_br(c, yes, no), cover);
        const bb = e.api.get_insert_block(e.b).!;
        return .{ bb, bb };
    }

    // ------------------------------------------------------------ 块和作用域

    // keep：里面的栈槽离开块以后还用着（函数体；{ …; 值 } 的值在块结束以后才取）
    fn block(self: *Body, blk: *hir.Block, keep: bool) void {
        const e = self.e;
        const from = e.live.items.len;
        if (!keep) e.nested += 1;
        if (blk.inlined != null and e.dbg != null and !e.opts.optimized) {
            // 贴进来的函数前面留一条记在调用那一行、算在调用者里的指令：断点、步过先落在这儿。没有它，那一行的头一条就在函数里面了，
            // LLDB 显示的是被调的那层、看不到自己的变量
            debug.at(e, blk.call_site);
            const next = e.new_block("call");
            e.br(next);
            e.at_end(next);
        }
        const saved = debug.enter_block(e, blk, blk == e.cur.!.body.!);
        self.push_scope();
        const items = blk.stmts.items;
        for s, i in items, [0..) {
            if (!self.open()) break;
            const before = self.exits;
            self.stmt(s);
            // 这条语句里有跳出：后面剩下的语句另一个计数，区域从这条的末尾开始（同 clang 的间隙区域）
            if (self.exits != before and i + 1 < items.len)
                coverage.count(
                    e,
                    &items[i + 1],
                    .{ .unit = s.span.unit, .begin = s.span.end, .end = s.span.end },
                    blk.span
                );
        }
        if (self.open()) self.run_cleanups(self.scopes.items.len - 1, .no);
        self.pop_scope();
        if (!keep) {
            e.nested -= 1;
            e.end_life(from, self.open());
        }
        debug.restore(e, saved);
    }

    fn push_scope(self: *Body) void {
        self.scopes.push(self.e.a, self.cleanups.items.len);
    }

    fn pop_scope(self: *Body) void {
        self.cleanups.items = self.cleanups.items[0..self.scopes.pop().!];
    }

    // if / switch 的一支：自己一层作用域。不带花括号的一条语句，里面的临时值（&.{ … }）照语言规定活到外面那个 }：
    // if (c) p = &.{ … }; 之后还用得着 p，栈槽不在这里交还（2026-12-28 以前交还了，release 档读到的是别的东西）
    fn scoped(self: *Body, s: *hir.Stmt) void {
        if (s.data == .block) {
            self.stmt(s);
            return;
        }
        self.push_scope();
        self.stmt(s);
        if (self.open()) self.run_cleanups(self.scopes.items.len - 1, .no);
        self.pop_scope();
    }

    // 按离开作用域的次序倒着做 defer / errdefer（每个出口各抄一份）；errdefer 只在出错返回时做
    fn run_cleanups(self: *Body, from: usize, errors: hir.ErrExit) void {
        if (from >= self.scopes.items.len) return;
        const e = self.e;
        const start = self.scopes.items[from];
        var i = self.cleanups.items.len;
        while (i > start and self.open()) {
            i -= 1;
            const item = self.cleanups.items[i];
            if (item.on_error and errors == .no) continue;
            const action = item.action;
            coverage.count_at(e, action, action.span);
            if (item.on_error and errors == .when) {
                var guard = hir.Stmt{
                    .span = action.span,
                    .data = .{ .if_ = .{ .cond = errors.when, .then = action, .otherwise = null } }
                };
                self.stmt(&guard);
            } else self.stmt(action);
        }
    }

    // ------------------------------------------------------------ 语句

    // lambda 的上下文（Local.early）在进函数时填：里面都是这一帧里不变的地址。有一个不是进函数就有的（放在别的临时
    // 变量里的）就还在原处填
    fn fill_early(self: *Body, x: *hir.Expr, slot: *llvm.Value) bool {
        const e = self.e;
        const point = e.frame_point ?? return false;
        if (x.data != .struct_init or !x.data.struct_init.all(|a| => from_start(e, a))) return false;
        const here = e.api.get_insert_block(e.b);
        const loc = if (e.dbg != null) e.api.get_current_debug_location2(e.b) else null;
        debug.no_location(e);
        e.api.position_builder_before(e.b, point);
        // 逐个存：开头那一块可能已经有跳转了，into 看着像是走不到的
        const lt = e.struct_type(x.ty);
        for a, j in x.data.struct_init, [0..) {
            const field = e.api.build_struct_gep2(e.b, lt, slot, e.field_slot(x.ty, j), "");
            _ = e.api.build_store(e.b, self.value(a).a.!, field);
        }
        e.api.position_builder_at_end(e.b, here);
        if (loc != null) e.api.set_current_debug_location2(e.b, loc);
        return true;
    }

    fn stmt(self: *Body, s: *hir.Stmt) void {
        const e = self.e;
        debug.at(e, s.span);
        switch (s.data) {
            .expr => |x| _ = self.emit(x),
            .var_ => |v| {
                const l = v.local;
                if (v.init) |x| if (l != self.home) if (home.kept_in(e, l, x)) |t| {
                    const before = if (e.dbg) |d| d.call_count else 0;
                    e.locals.put(e.a, l, self.place(x));
                    if (self.open()) debug.initialized(e, l, e.locals.get(t).!, before); // 值在临时变量的开头
                    return;
                };
                const nested = e.nested;
                if (l.long or l.framed) e.nested = 0; // 活到函数结束：不标生存期，槽不给别人用
                const slot = if (l == self.home) e.sret.! else e.new_slot(l.ty, l.name);
                e.nested = nested;
                if (l.align > e.align_of(l.ty)) e.api.set_alignment(slot, l.align); // @align(64)
                e.locals.put(e.a, l, slot);
                if (l.early and self.fill_early(v.init.!, slot)) return; // 隐藏的变量：没有调试信息要登记
                const before = if (e.dbg) |d| d.call_count else 0;
                if (v.init) |x| self.into(x, slot) else if (e.opts.checks) e.fill(slot, 0xAA, l.ty); // undefined：debug 档填 0xAA
                if (self.open()) debug.initialized(e, l, slot, before);
            },
            .assign => |x| {
                const dst = self.place(x.lhs);
                if (x.rhs.data == .undef) return; // = undefined：不写（内存里是什么就是什么）
                const vol = hir.is_volatile(x.lhs);
                if (e.cat(x.lhs.ty) == .aggregate) {
                    // 右边可能读左边（v = .{ .x = v.y, .y = v.x }）：先算进临时的，再拷过去
                    const tmp = e.new_slot(x.lhs.ty, "tmp");
                    self.into(x.rhs, tmp);
                    if (self.open()) e.store_as(dst, x.lhs.ty, .{ .a = tmp }, vol);
                    e.end_temp(tmp, self.open());
                } else {
                    const v = self.value(x.rhs);
                    if (self.open()) e.store_as(dst, x.lhs.ty, v, vol);
                }
            },
            .compound_assign => |x| { // 经 *volatile 的：一次 volatile 的读、一次 volatile 的写（同 C 的 v |= m）
                const dst = self.place(x.lhs);
                const vol = hir.is_volatile(x.lhs);
                const cur = e.load_as(dst, x.lhs.ty, vol);
                const rhs = self.value(x.rhs);
                if (!self.open()) return;
                e.store_as(
                    dst,
                    x.lhs.ty,
                    .{ .a = ops.binop(e, x.op, x.lhs.ty, cur.a.!, rhs.a.!, x.rhs.ty, s.span) },
                    vol
                );
            },
            .block => |blk| {
                if (blk.flat) { // 解构声明拆成的几条：变量属于外面那层
                    for x in blk.stmts.items {
                        if (!self.open()) break;
                        self.stmt(x);
                    }
                    return;
                }
                self.block(blk, blk.keeps);
            },
            .if_ => |x| self.if_stmt(s.span, x),
            .while_ => |w| self.while_stmt(s.span, w),
            .break_ => |x| self.jump(x.target, true),
            .continue_ => |c| self.jump(c.target, false, c.to),
            .return_ => |r| self.return_stmt(r),
            .scope_exit => |x| {
                if (x.failure) |l| {
                    const nested = e.nested;
                    e.nested = 0; // 活到函数结束
                    e.locals.put(e.a, l, e.new_slot(l.ty, l.name));
                    e.nested = nested;
                }
                self.cleanups.push(e.a, x);
            },
            .unreachable_ => {
                self.exits += 1;
                if (e.opts.checks and !e.cur.!.naked) e.panic("reached unreachable code", s.span); // 裸函数没有栈帧：不调 panic
                _ = e.api.build_unreachable(e.b);
            },
            .switch_ => |sw| self.switch_stmt(s.span, sw),
            .same_len => |x| {
                if (!e.opts.checks) return; // 不检查时不算额外的长度表达式
                const a = self.value(x.a).a.!;
                const b = self.value(x.b).a.!;
                same_len(e, a, b, s.span);
            },
            .err_trace => |t| err_trace(e, t, s.span),
        }
    }

    fn if_stmt(self: *Body, span: Span, x: hir.If) void {
        const e = self.e;
        // 编译期折叠的 switch 在 HIR 里只留选中的体，包在 if (true) 里：只生成那一支（别的平台的分支不生成、不成链接的依赖）
        if (x.cond.data == .bool_) {
            if (x.cond.data.bool_) self.scoped(x.then) else if (x.otherwise) |o| self.scoped(o);
            return;
        }
        const cv = self.value(x.cond).a.!;
        const then = e.new_block("if.then");
        const end = e.new_block("if.end");
        const els = if (x.otherwise != null) e.new_block("if.else") else end;
        _ = self.cond_br(cv, then, els, x.cond);
        e.at_end(then);
        coverage.count_at(e, x.then, x.then.span);
        self.scoped(x.then);
        self.go(end);
        if (x.otherwise) |o| {
            e.at_end(els);
            coverage.count_at(e, o, o.span);
            self.scoped(o);
            self.go(end);
        }
        e.at_end(end);
        debug.merged(e, debug.closing(span));
    }

    // 只跑一次、能从中间跳到后面的一段（贴进来的函数的体，return 是跳出）：接着写，不另起块、不多跳——
    // 函数中间的跳转记在调用那一行上的话，单步到那里会以为已经从函数里出来了
    fn once(self: *Body, span: Span, w: *hir.While) void {
        const e = self.e;
        const end = e.new_block("block.end");
        self.loops.push(e.a, .{ .w, .brk = end, .cont = end, .depth = self.scopes.items.len });
        if (w.body) |b| {
            coverage.count_at(e, b, b.span);
            self.scoped(b);
        }
        self.go(end);
        self.loops.pop();
        e.at_end(end);
        debug.merged(e, span);
    }

    // span：整个循环（回到开头的跳转记在它的头那一行）
    fn while_stmt(self: *Body, span: Span, w: *hir.While) void {
        if (w.once) return self.once(span, w);
        const e = self.e;
        // @float_mode 写在循环上：只管这个循环里的浮点运算（出来以后照函数的）
        const outer = .{ e.fast, e.strict };
        defer .{ e.fast, e.strict } = outer;
        if (w.float_mode != 0) {
            e.fast = w.float_mode == 1;
            e.strict = w.float_mode == 2;
        }
        const group = if (w.independent) access_group(e) else null;
        const md = loop_md(e, w, group);
        const head = e.new_block("while.cond");
        const body = e.new_block("while.body");
        const cont = if (w.cont != null) e.new_block("while.cont") else head;
        const end = e.new_block("while.end");
        e.br(head);
        e.at_end(head);
        if (w.cond) |cx| {
            _ = self.cond_br(self.value(cx).a.!, body, end, cx);
        } else e.br(body);
        e.at_end(body);
        self.loops.push(e.a, .{ .w, .brk = end, .cont, .depth = self.scopes.items.len });
        if (w.body) |b| {
            coverage.count_at(e, b, b.span);
            self.scoped(b);
        }
        if (self.open()) {
            debug.at(e, span); // 体的最后是个 if、switch 时，它们合流以后没有行号，Windows 上会算成某一支里的
            const back = e.api.build_br(e.b, cont);
            if (md != null and w.cont == null) set_loop(e, back, md); // 回到开头的那条边
        } else self.go(end);
        if (w.cont) |cs| {
            e.at_end(cont);
            coverage.count_at(e, cs, cs.span);
            self.scoped(cs);
            if (self.open()) {
                const back = e.api.build_br(e.b, head);
                if (md) |m| set_loop(e, back, m);
            } else self.go(head);
        }
        if (group) |g| mark_accesses(e, g, head, end);
        self.loops.pop();
        e.at_end(end);
        debug.merged(e, debug.closing(span));
    }

    // to：continue :sw 常数——直接进那个分支。回到开头再分派的话，优化器看见的是几层套着的循环，把各个分支都算的
    // 提到最外面（翻成 basalt 的 Lua 每条指令多二十来步、慢一倍，2026-12-30）。GPU 要规整的控制流，照旧回到开头
    fn jump(self: *Body, target: *hir.While, is_break: bool, to: ?i512 = null) void {
        self.exits += 1;
        var i = self.loops.items.len;
        while (i > 0) {
            i -= 1;
            const l = self.loops.items[i];
            if (l.w != target) continue;
            self.run_cleanups(l.depth, .no);
            const direct = if (to != null and l.prongs != null) l.prongs.of(to) else null;
            self.go(direct ?? if (is_break) l.brk else l.cont);
            return;
        }
    }

    // 每个元素都是 el（#zero、#splat 造的）：全 0、同一个字节的一次 memset，别的先算好一份、循环着放
    fn fill_array(self: *Body, t: *Type, el: *hir.Expr, dst: *llvm.Value) void {
        const e = self.e;
        const elem = t.data.array.elem;
        if (el.data == .undef) return;
        if (zero_bits(el)) return e.fill(dst, 0, t);
        if (elem.data == .int and elem.data.int.bits == 8)
            if (hir.const_int(el)) |v| return e.fill(dst, #trunc(u8, v), t);
        var one: Val = .{};
        if (e.cat(elem) == .aggregate) {
            const tmp = e.new_slot(elem, "fill");
            self.into(el, tmp);
            one.a = tmp;
        } else one = self.emit(el);
        if (!self.open()) return;
        const before = e.api.get_insert_block(e.b);
        const loop = e.new_block("fill");
        const done = e.new_block("filled");
        e.br(loop);
        e.at_end(loop);
        const i = e.phi(e.usize_t(), &.{e.usize_const(0)}, &.{before});
        e.store(ops.array_element(e, t, dst, i, false, el.span), elem, one);
        const next = e.api.build_nuw_add(e.b, i, e.usize_const(1), "");
        const back = e.api.get_insert_block(e.b);
        _ = e.cond_br(e.api.build_i_cmp(e.b, .ult, next, e.usize_const(t.data.array.len as usize), ""), loop, done);
        e.add_incoming(i, next, back);
        e.at_end(done);
    }

    fn return_stmt(self: *Body, r: hir.Return) void {
        const e = self.e;
        self.exits += 1;
        if (r.value) |x| {
            // return #tail f(…)：调用就是最后一件事（检查器查过：签名一样、没有要跑的清理）
            const tail = switch (x.data) {
                .call => |c| c.tail,
                .call_value => |c| c.tail,
                else => false,
            };
            if (tail) {
                e.last_call = null;
                _ = self.emit(x);
                finish_tail(e);
                return;
            }
        }
        // 返回值先算好，再跑清理。放在内存里的结果直接写进调用方给的地方（sret）
        var v: Val = .{};
        if (r.value) |x| {
            if (e.cat(x.ty) == .aggregate) self.into(x, e.sret.!, self.home != null) else v = self.emit(x);
        }
        if (!self.open()) return;
        const held = self.hold_trace(r.errors);
        self.run_cleanups(0, r.errors);
        if (!self.open()) return;
        if (held) |was| self.release_trace(r.errors, was);
        const rt = e.cur.!.ty.!.data.function.ret;
        if (v.a == null and (e.cat(rt) == .scalar or e.cat(rt) == .pair)) v = ops.poison(e, rt);
        // 按地址返回的标量、成对的值（宽整数、Windows 上的 128 位整数和它们的可选值）：写进调用方给的 sret
        if (e.sret) |dst| if (e.cat(rt) != .aggregate and v.a != null) e.store(dst, rt, v);
        return_value(e, rt, v);
    }

    // 出错返回、有清理要跑：清理里处理掉的错误不混进这次的来路（std.diag.runtime.trace 的 bs_trace_hold）。给的是跑完要还回去的；
    // 运行时才知道是不是出错的，不是就不叫
    fn hold_trace(self: *Body, errors: hir.ErrExit) ?*llvm.Value {
        const e = self.e;
        if (errors == .no or self.cleanups.items.len == 0 or !e.opts.err_trace) return null;
        const f = e.runtime("bs_trace_hold", e.int_t(64), &.{}, false);
        if (errors == .yes) return e.call_rt(f, &.{});
        const failed = self.value(errors.when).a.!;
        const from = e.api.get_insert_block(e.b);
        const bad = e.new_block("trace.hold");
        const next = e.new_block("trace.held");
        _ = e.cond_br(failed, bad, next);
        e.at_end(bad);
        const was = e.call_rt(f, &.{});
        self.go(next);
        e.at_end(next);
        return e.phi(e.int_t(64), &.{ e.int_const(e.int_t(64), 0), was }, &.{ from, bad });
    }

    fn release_trace(self: *Body, errors: hir.ErrExit, was: *llvm.Value) void {
        const e = self.e;
        const f = e.runtime("bs_trace_release", e.void_t(), &.{e.int_t(64)}, false);
        if (errors == .yes) {
            _ = e.call_rt(f, &.{was});
            return;
        }
        const bad = e.new_block("trace.release");
        const next = e.new_block("trace.released");
        _ = e.cond_br(self.value(errors.when).a.!, bad, next);
        e.at_end(bad);
        _ = e.call_rt(f, &.{was});
        self.go(next);
        e.at_end(next);
    }

    fn switch_stmt(self: *Body, span: Span, sw: hir.Switch) void {
        const e = self.e;
        const key = self.value(sw.subject).a.!;
        const dflt = e.new_block("switch.default");
        const end = e.new_block("switch.end");
        const targets = mem.alloc(e.a, *llvm.BasicBlock, sw.cases.len);
        defer mem.free(e.a, targets);
        for *bb in targets { bb.* = e.new_block("switch.case"); }
        if (sw.labeled != null and !e.opts.platform.is_gpu()) {
            for *l in self.loops.items {
                if (l.w == sw.labeled) l.prongs = .{ .cases = sw.cases, .targets, .other = dflt };
            }
        }
        if (!(sw.threaded and e.opts.optimized and jump_through_table(e, key, sw, targets, dflt)))
            switch_dispatch(e, key, sw.subject.ty, sw.cases, targets, dflt, sw.otherwise != null, sw.otherwise_hint);
        for cs, i in sw.cases, [0..) {
            e.at_end(targets[i]);
            if (cs.body) |b| {
                coverage.count_at(e, b, b.span);
                self.scoped(b);
            }
            self.go(end);
        }
        e.at_end(dflt);
        if (sw.otherwise) |o| {
            coverage.count_at(e, o, o.span);
            self.scoped(o);
            self.go(end);
        } else missing_case(e, span);
        e.at_end(end);
        debug.merged(e, debug.closing(span));
    }

    // ------------------------------------------------------------ 表达式

    // 表达式的值：放在内存里的给地址（本来是位置的直接给位置，别改它；不是的算进临时的）
    fn emit(self: *Body, x: *hir.Expr) Val {
        const e = self.e;
        return switch (e.cat(x.ty)) {
            .aggregate => .{ .a = self.place_or_temp(x) },
            .none => {
                if (x.data != .undef) _ = self.value(x);
                return .{};
            },
            else => self.value(x),
        };
    }

    // 把 x 的值写进 dst（结构体、数组按字段写，不经临时）。leaving：dst 是返回值那儿，住在那里的 home 不用再拷
    fn into(self: *Body, x: *hir.Expr, dst: *llvm.Value, leaving: bool = false) void {
        const e = self.e;
        if (leaving and x.data is .local l and l == self.home) return;
        if (e.cat(x.ty) != .aggregate) {
            const v = self.emit(x);
            if (self.open() and e.cat(x.ty) != .none) e.store(dst, x.ty, v);
            return;
        }
        switch (x.data) {
            .struct_init => |fields| {
                const decl = x.ty.data.struct_.fields.items;
                for f, i in fields, [0..) {
                    // 编译期才有的字段（type、anyval：#fields / #params 的项）运行时没有内容：不写（只占位置）
                    if (decl[i].ty.data == .anyval or decl[i].ty.data == .meta) continue;
                    if (f.data == .undef) { // .x = undefined：同整个变量，debug 档填 0xAA；缓冲不填（写 undefined 就是不想一次次抹）
                        if (e.opts.checks and e.size_of(decl[i].ty) != 0 and e.size_of(decl[i].ty) <= 256)
                            e.fill(e.field_addr(x.ty, dst, i), 0xAA, decl[i].ty);
                        continue;
                    }
                    self.into(f, e.field_addr(x.ty, dst, i));
                }
            },
            .array_init => |elems| {
                if (all_same(elems)) return self.fill_array(x.ty, elems[0], dst);
                for el, i in elems, [0..) {
                    if (el.data == .undef) continue;
                    self.into(el, ops.array_element(e, x.ty, dst, e.usize_const(i), false, x.span));
                }
            },
            .call, .iface_call, .call_value => _ = self.call(x, dst),
            .union_init => |u| {
                ops.init_variant(e, x.ty, dst, u.variant);
                if (u.payload) |p| self.into(p, ops.variant_addr(e, x.ty, dst, u.variant, false, x.span));
            },
            .stmt_expr => |se| {
                self.block(se.body, true);
                if (!self.open()) return;
                self.into(se.value.!, dst, leaving);
            },
            .opt_wrap => |v| {
                self.into(v, e.part_addr(x.ty, dst, 0), leaving);
                if (self.open()) e.write_status(x.ty, dst, e.bool_const(true));
            },
            .opt_none => if (!self.leave_blank(x.ty)) e.fill(dst, 0, x.ty)
                else e.write_status(x.ty, dst, e.bool_const(false)),
            .err_wrap_ok => |v| {
                if (v) |item| self.into(item, e.part_addr(x.ty, dst, 0), leaving) else e.fill(dst, 0, x.ty);
                if (self.open()) e.write_status(x.ty, dst, e.api.const_int(e.int_t(16), 0, 0));
            },
            .err_wrap_err => |code| {
                const cv = self.value(code).a.!;
                if (!self.leave_blank(x.ty)) e.fill(dst, 0, x.ty);
                e.write_status(x.ty, dst, cv);
            },
            .if_expr => |i| {
                const then = e.new_block("if.then");
                const els = e.new_block("if.else");
                const end = e.new_block("if.end");
                _ = self.cond_br(self.value(i.cond).a.!, then, els, i.cond);
                e.at_end(then);
                coverage.count_at(e, i.then, i.then.span);
                self.into(i.then, dst, leaving);
                self.go(end);
                e.at_end(els);
                coverage.count_at(e, i.otherwise, i.otherwise.span);
                self.into(i.otherwise, dst, leaving);
                self.go(end);
                e.at_end(end);
            },
            .cast => |c| {
                // 向量写进数组：内容一样，对齐照数组的（32 位的机器上 [2]f64 只有 4 字节对齐，按向量的 16 写会崩）
                if (c.kind == .array_vector) {
                    const v = self.value(c.value);
                    if (self.open()) e.store_vector(dst, c.value.ty, v.a.!, e.align_at(dst, x.ty));
                    return;
                }
                self.into(c.value, dst); // 放在内存里的值换个类型（![]u8 → ![]const u8、!T → !T……）：表示一样，照写进去
            },
            .undef => {}, // 不写：内存里是什么就是什么
            .intrinsic => |it| { // 放在内存里的结果（#bit_cast 成结构体、#checked_add 的 ?i128）
                if (it.op == .join) { // 两个数组接成一个：各写在自己那一段
                    self.into(it.args[0], dst);
                    if (!self.open()) return;
                    const at = e.usize_const(it.args[0].ty.data.array.len as usize);
                    return self.into(it.args[1], ops.array_element(e, x.ty, dst, at, false, x.span));
                }
                const v = self.intrinsic(x, it);
                if (self.open()) e.store(dst, x.ty, v);
            },
            // 剩下的都是位置一类（变量、字段、下标、载荷、可选的值）：place 自己会把不是位置的底下算进临时的
            else => {
                const src = self.place(x);
                if (!self.open()) return;
                if (hir.is_volatile(x)) { // 读经 *volatile 的结构体、数组：volatile 的 memcpy
                    e.vol = true;
                    e.copy(dst, src, x.ty);
                    e.vol = false;
                } else e.store(dst, x.ty, .{ .a = src });
            },
        }
    }

    // “没有”、出错了的可选值、错误联合：里头那份没人看，release 档大的不清零（一个棋盘一百多字节，白写一遍）
    fn leave_blank(self: *const Body, t: *Type) bool {
        return self.e.opts.optimized and self.e.size_of(t) > 32;
    }

    // 结构体 / 数组的值的地址：位置直接给，别的算进临时的
    fn place_or_temp(self: *Body, x: *hir.Expr) *llvm.Value {
        if (is_place(x)) return self.place(x);
        const tmp = self.e.new_slot(x.ty, "tmp");
        self.into(x, tmp);
        return tmp;
    }

    // 位置的地址
    fn place(self: *Body, x: *hir.Expr) *llvm.Value {
        const e = self.e;
        switch (x.data) {
            .local => |l| return e.locals.get(l).!,
            .global => |g| return ops.global_address(e, g),
            .deref => |p| return self.value(p).a.!,
            .field => |f| return e.field_addr(f.base.ty, self.place_or_temp(f.base), f.index),
            .payload => |p| return ops.variant_addr(
                e, p.base.ty, self.place_or_temp(p.base), p.variant, p.checked, x.span
            ),
            .err_value => |eu| return e.part_addr(eu.ty, self.place_or_temp(eu), 0),
            .opt_value => |o| return ops.optional_addr(
                e, o.opt.ty, self.place_or_temp(o.opt), o, hir.is_volatile(o.opt), x.span
            ),
            .index => |ix| return self.index_place(x, ix),
            .stmt_expr => |se| {
                self.block(se.body, true);
                if (!self.open()) self.dead();
                return self.place(se.value.!);
            },
            .intrinsic => |it| { // 放在内存里的结果：临时的地址
                const v = self.intrinsic(x, it);
                if (e.cat(x.ty) == .aggregate) return v.a.!;
                const tmp = e.new_slot(x.ty, "tmp");
                if (self.open()) e.store(tmp, x.ty, v);
                return tmp;
            },
            else => {
                // 不是位置的值（结构体的临时值上取字段时走到这里）；同一个表达式又回到这里说明 into 和 place 都不认它：编译器的错
                if (self.materializing == x)
                    #panic("internal error: no way to emit this aggregate expression (a compiler bug)");
                const outer = self.materializing;
                self.materializing = x;
                defer self.materializing = outer;
                const tmp = e.new_slot(x.ty, "tmp");
                if (e.cat(x.ty) == .aggregate) self.into(x, tmp) else {
                    const v = self.value(x);
                    if (self.open()) e.store(tmp, x.ty, v);
                }
                return tmp;
            },
        }
    }

    fn index_place(self: *Body, x: *hir.Expr, ix: hir.Index) *llvm.Value {
        const e = self.e;
        const bt = ix.base.ty;
        switch (bt.data) {
            .gpu_buffer => |g| {
                const h = self.value(ix.base).a.!;
                const i = self.value(ix.index).a.!;
                if (e.opts.platform.arch != .spirv) return ops.gep1(e, e.mem_type(g.elem), h, i); // AMD：global 里的地址，照普通的指针算
                // SPIR-V：llvm.spv.resource.getpointer 给 StorageBuffer（addrspace(11)）、uniform 块（addrspace(12)）里的地址，下标是 i32
                const i32_index = e.api.build_int_cast2(e.b, i, e.int_t(32), 0, "");
                const space: u32 = if (g.uniform) 12 else 11;
                const ps = e.api.pointer_type_in_context(e.ctx, space);
                return e.call_intrinsic("llvm.spv.resource.getpointer", &.{ ps, e.api.type_of(h), e.int_t(32) }, &.{
                    h, i32_index
                });
            },
            .vector => |v| {
                // 向量的一个分量：第 i 个在 i 倍分量大小的地方；底下不是变量的先放进临时的，SROA 换成 extractelement / insertelement
                const base = self.place_or_temp(ix.base);
                const i = self.value(ix.index).a.!;
                if (ix.checked and e.opts.checks) ops.bounds(e, i, e.usize_const(v.len), x.span);
                return ops.gep1(e, e.mem_type(v.elem), base, i);
            },
            .array => {
                const base = self.place_or_temp(ix.base);
                return ops.array_element(e, bt, base, self.value(ix.index).a.!, ix.checked, x.span);
            },
            .slice => {
                const s = self.value(ix.base);
                const i = self.value(ix.index).a.!;
                if (ix.checked and e.opts.checks) ops.bounds(e, i, s.b.!, x.span);
                return ops.gep1(e, e.mem_type(x.ty), s.a.!, i);
            },
            else => { // [*]T
                const p = self.value(ix.base).a.!;
                return ops.gep1(e, e.mem_type(x.ty), p, self.value(ix.index).a.!);
            },
        }
    }

    // !T 的错误编号（0 是没错）
    fn err_code_of(self: *Body, eu: *hir.Expr) *llvm.Value {
        const e = self.e;
        return switch (e.cat(eu.ty)) {
            .scalar => self.value(eu).a.!,
            .pair => self.value(eu).b.!,
            else => e.read_status(eu.ty, self.place_or_temp(eu), hir.is_volatile(eu)),
        };
    }

    // 标量、成对的值（放在内存里的类型给地址，同 emit）
    fn value(self: *Body, x: *hir.Expr) Val {
        const e = self.e;
        switch (x.data) {
            .int => |v| return .{ .a = e.int_const(e.value_type(x.ty), v) },
            .float => |v| return .{ .a = float_const(e, x.ty, float_bits(v, x.ty.data.float)) },
            .float_bits => |bits| return .{ .a = float_const(e, x.ty, bits) },
            .rat => |r| return .{ .a = e.api.const_real(e.value_type(x.ty), Emitter.rat_to_f64(r)) },
            .bool_ => |v| return .{ .a = e.bool_const(v) },
            .str => |s| return .{ .a = e.string_global(s), .b = e.usize_const(s.len) },
            .const_slice => |arr| return .{ .a = e.const_array(arr), .b = e.usize_const(arr.ty.data.array.len) },
            .undef => return if (e.cat(x.ty) == .aggregate) .{ .a = e.new_slot(x.ty, "undef") }
                else ops.poison(e, x.ty),
            .global => |g| {
                if (g.binding != null) return .{ .a = e.resource_handle(g) }; // 着色器的资源（@group @binding）：用到的地方按绑定取句柄
                // 常量在用的地方落地
                if (g.literal(x.ty)) |init| return self.value(init);
                return self.load(x);
            },
            .local, .field, .deref, .payload, .err_value => return self.load(x),
            .index => |ix| {
                // 向量值的一个分量：debug 档查下标，取出来。SPIR-V 上向量在变量里时也整个读出来再取：
                // 运行时的下标走地址的话（分量的地址 + load）SROA 换不掉，LLVM 23 的 SPIR-V 后端翻这个 load 时崩
                if (ix.base.ty.data == .vector and (!is_place(ix.base) or e.opts.platform.arch == .spirv)) {
                    const vec = self.value(ix.base).a;
                    const i = self.value(ix.index).a.!;
                    if (ix.checked and e.opts.checks)
                        ops.bounds(e, i, e.usize_const(ix.base.ty.data.vector.len), x.span);
                    // SPIR-V 上下标用 32 位的：下标是 usize（64 位），优化把它和前面的选择、汇合并在一起以后模块里就有了 64 位的整数，
                    // 要设备开 shaderInt64 才收
                    const at = if (e.opts.platform.arch == .spirv)
                        e.api.build_int_cast2(e.b, i, e.api.int32_type_in_context(e.ctx), 0, "")
                        else i;
                    return .{ .a = e.api.build_extract_element(e.b, vec, at, "") };
                }
                return self.load(x);
            },
            .tag_of => |b| return ops.union_tag(e, b.ty, self.place_or_temp(b)),
            .stmt_expr => |se| {
                self.block(se.body, true);
                if (!self.open()) {
                    self.dead(); // return / break / continue 当表达式：后面的走不到
                    return ops.poison(e, x.ty);
                }
                if (se.value) |v| return self.emit(v);
                return .{};
            },
            .union_init, .struct_init => return .{ .a = self.place_or_temp(x) },
            .array_init => |elems| {
                if (x.ty.data == .vector) return .{ .a = self.vector_init(x, elems) };
                return .{ .a = self.place_or_temp(x) };
            },
            .opt_wrap => |inner| {
                if (x.ty.data.optional.data == .pointer) return self.value(inner);
                if (e.cat(x.ty) == .pair) return .{ .a = self.value(inner).a, .b = e.bool_const(true) };
                return .{ .a = self.place_or_temp(x) };
            },
            .opt_none => {
                if (x.ty.data.optional.data == .pointer) return .{ .a = e.null_ptr() };
                if (e.cat(x.ty) == .pair)
                    return .{ .a = e.api.const_null(e.pair_parts(x.ty)[0].val), .b = e.bool_const(false) };
                return .{ .a = self.place_or_temp(x) };
            },
            .opt_has => |o| {
                if (o.ty.data.optional.data != .pointer and is_place(o))
                    return .{ .a = e.read_status(o.ty, self.place(o), hir.is_volatile(o)) };
                return switch (e.cat(o.ty)) {
                    .scalar => .{ .a = e.api.build_is_not_null(e.b, self.value(o).a, "") },
                    .pair => .{ .a = self.value(o).b },
                    else => .{ .a = e.read_status(o.ty, self.place_or_temp(o), hir.is_volatile(o)) },
                };
            },
            .opt_value => |o| {
                if (e.cat(o.opt.ty) == .aggregate or is_place(x)) return self.load(x);
                return ops.optional_value(e, self.value(o.opt), o, x.span);
            },
            .error_const => |name| return .{ .a = e.api.const_int(e.int_t(16), e.error_code(name), 0) },
            .err_wrap_ok => |v| {
                if (x.ty.data.error_union.payload.data in .{ .void_, .noreturn }) {
                    if (v) |item| _ = self.emit(item);
                    return .{ .a = e.api.const_int(e.int_t(16), 0, 0) };
                }
                if (e.cat(x.ty) == .pair) return .{ .a = self.value(v.!).a, .b = e.api.const_int(e.int_t(16), 0, 0) };
                return .{ .a = self.place_or_temp(x) };
            },
            .err_wrap_err => |code| {
                if (x.ty.data.error_union.payload.data in .{ .void_, .noreturn }) return self.value(code);
                if (e.cat(x.ty) == .pair)
                    return .{ .a = e.api.const_null(e.pair_parts(x.ty)[0].val), .b = self.value(code).a };
                return .{ .a = self.place_or_temp(x) };
            },
            .err_is_err => |eu| return .{ .a = e.api.build_i_cmp(
                e.b, .ne, self.err_code_of(eu), e.api.const_int(e.int_t(16), 0, 0), ""
            ) },
            .err_code => |eu| return .{ .a = self.err_code_of(eu) },
            .addr_of => |p| return .{ .a = self.place(p) },
            .len => |b| {
                if (b.ty.data == .array) {
                    _ = self.place_or_temp(b); // 要算出下标和地址，但不能为了取长度读整个数组
                    return .{ .a = e.usize_const(b.ty.data.array.len) };
                }
                return .{ .a = self.value(b).b };
            },
            .slice => |s| return self.slice(x, s),
            .call, .iface_call, .call_value => return self.call(x, null),
            .binary => |bi| {
                const a = self.value(bi.lhs).a.!;
                const c = self.value(bi.rhs).a.!;
                if (bi.from_end) return .{ .a = ops.from_end(e, a, c, x.span) };
                return .{ .a = ops.binop(e, bi.op, x.ty, a, c, bi.rhs.ty, x.span) };
            },
            .unary => |u| return .{ .a = ops.unary(e, u.op, x.ty, self.value(u.operand).a.!, x.span) },
            .compare => |c| {
                const t = types.scalar_of(c.lhs.ty); // 向量逐个分量比，得 <N x i1>
                const lhs = self.value(c.lhs);
                const rhs = self.value(c.rhs);
                if (t.data == .slice) return .{ .a = ops.str_equal(e, c.op, lhs, rhs) };
                return .{ .a = ops.scalar_compare(e, c.op, t, lhs.a.!, rhs.a.!) };
            },
            .logical => |l| return .{ .a = self.logical(l) },
            .if_expr => |i| return self.if_value(x, i),
            .cast => |c| return self.cast(x, c),
            .make_closure => |m| return .{
                .a = e.declare(m.func).func,
                .b = if (m.ctx) |cx| self.value(cx).a else e.null_ptr()
            },
            .fn_ref => |f| { // *fn 按 C 的约定：basalt 的函数取转接函数的地址
                if (x.ty.data == .closure) return .{ .a = e.declare(f).func, .b = e.null_ptr() }; // 编译期算出来的 Fn：没有上下文
                if (fn_sig(x.ty)) |sig| return .{ .a = cabi.c_fn_ptr(e, f, sig) };
                return .{ .a = e.declare(f).func };
            },
            .make_iface => |m| return ops.iface_value(e, self.value(m.ptr).a, m.table, m.slots),
            .size_of => |s| return ops.layout_value(e, s),
            .enum_name => |v| return ops.enum_name(e, v.ty, self.value(v).a.!),
            .error_name => |code| return ops.error_text(e, x.ty, self.value(code).a.!),
            .intrinsic => |it| return self.intrinsic(x, it),
            .asm => |a| {
                const al = e.names.allocator();
                const tys = mem.alloc(al, *Type, a.args.len);
                const vs = mem.alloc(al, Val, a.args.len);
                for arg, i in a.args, [0..) {
                    vs[i] = self.emit(arg);
                    tys[i] = arg.ty;
                }
                return ops.emit_asm(e, a.template, a.constraints, a.side_effects, x.ty, tys, vs);
            },
            .expect => |ex| {
                // 比较的两边检查器存进了隐藏的变量：ok 读它们比，lhs / rhs 再读一遍给失败时打印（不重算子表达式）
                const ok = self.value(ex.ok).a.!;
                const lhs: Val = if (ex.lhs) |l| self.value(l) else .{};
                const rhs: Val = if (ex.rhs) |r| self.value(r) else .{};
                return .{ .a = ops.emit_assertion(e, x.span, ex.text, ex.kind, ex.op, ok, lhs, rhs) };
            },
            .hash => |h| {
                const input = self.emit(h.a);
                const other = if (h.b) |rhs| self.value(rhs).a else null;
                debug.at(e, x.span);
                return .{ .a = ops.hash_value(e, h.kind, input, other) };
            },
            .type_value, .make_type => return ops.poison(e, x.ty), // 只在编译期有：检查挡住了，走不到这里
        }
    }

    // 读一个位置（放在内存里的类型给它的地址）
    fn load(self: *Body, x: *hir.Expr) Val {
        if (self.e.cat(x.ty) == .none) { // void 的变量、字段：没有内容，没给它留地方
            if (x.data is .field f and !is_place(f.base)) _ = self.emit(f.base);
            return .{};
        }
        const e = self.e;
        const addr = self.place(x);
        if (e.cat(x.ty) == .aggregate) return .{ .a = addr };
        return e.load_as(addr, x.ty, hir.is_volatile(x));
    }

    // .{ … } 当向量：全是常量就是一个常量向量，别的一个个 insertelement
    fn vector_init(self: *Body, x: *hir.Expr, elems: []*hir.Expr) *llvm.Value {
        const e = self.e;
        const xs = mem.alloc(e.names.allocator(), ?*llvm.Value, elems.len);
        var all_const = true;
        for el, i in elems, [0..) {
            xs[i] = self.value(el).a;
            all_const = all_const and e.api.is_constant(xs[i]) != 0;
        }
        if (all_const) return e.api.const_vector(xs.ptr, xs.len as u32);
        var v = e.api.get_poison(e.value_type(x.ty));
        for el, i in xs, [0..) { v = e.api.build_insert_element(e.b, v, el, e.usize_const(i), ""); }
        return v;
    }

    fn if_value(self: *Body, x: *hir.Expr, i: hir.IfExpr) Val {
        const e = self.e;
        if (e.cat(x.ty) == .aggregate) return .{ .a = self.place_or_temp(x) };
        const cv = self.value(i.cond).a.!;
        const then = e.new_block("if.then");
        const els = e.new_block("if.else");
        const end = e.new_block("if.end");
        _ = self.cond_br(cv, then, els, i.cond);
        var from: [2]?*llvm.BasicBlock = .{ null, null };
        var vals: [2]Val = .{ .{}, .{} };
        var n: usize = 0;
        for side, bb in ([_]*hir.Expr{ i.then, i.otherwise }), ([_]*llvm.BasicBlock{ then, els }) {
            e.at_end(bb);
            coverage.count_at(e, side, side.span);
            const v = self.emit(side);
            if (!self.open()) { // 走不到后面的一支（return / continue 当表达式）不给值
                self.go(end);
                continue;
            }
            from[n] = e.api.get_insert_block(e.b);
            vals[n] = v;
            n += 1;
            e.br(end);
        }
        e.at_end(end);
        if (n == 0 or vals[0].a == null) return .{};
        if (n == 1) return vals[0];
        var out = Val{ .a = e.phi(e.api.type_of(vals[0].a), &.{ vals[0].a, vals[1].a }, &from) };
        if (vals[0].b != null) out.b = e.phi(e.api.type_of(vals[0].b), &.{ vals[0].b, vals[1].b }, &from);
        return out;
    }

    // and / or：短路
    fn logical(self: *Body, l: hir.Logical) *llvm.Value {
        const e = self.e;
        const a = self.value(l.lhs).a.!;
        const rhs = e.new_block(if (l.is_and) "and.rhs" else "or.rhs");
        const end = e.new_block("logic.end");
        // 短路的那条边（and 的假、or 的真）直接到 end：phi 的来处是它最后跳出的块（开了覆盖率时是插计数的小块）
        const from = if (l.is_and) self.cond_br(a, rhs, end, l.lhs)[1] else self.cond_br(a, end, rhs, l.lhs)[0];
        e.at_end(rhs);
        coverage.count_at(e, l.rhs, l.rhs.span);
        const c = self.value(l.rhs).a;
        if (!self.open()) {
            self.go(end);
            e.at_end(end);
            return e.bool_const(!l.is_and);
        }
        const rhs_end = e.api.get_insert_block(e.b);
        e.br(end);
        e.at_end(end);
        return e.phi(e.int_t(1), &.{ e.bool_const(!l.is_and), c }, &.{ from, rhs_end });
    }

    fn slice(self: *Body, x: *hir.Expr, s: hir.SliceOf) Val {
        const e = self.e;
        var ptr: *llvm.Value = undefined;
        var len: ?*llvm.Value = null;
        var elem: *llvm.Type = undefined;
        switch (s.base.ty.data) {
            .array => |a| {
                ptr = self.place_or_temp(s.base);
                len = e.usize_const(a.len);
                elem = e.mem_type(a.elem);
            },
            .pointer => |p| { // [*]T：长度不知道，只查 lo <= hi
                ptr = self.value(s.base).a.!;
                elem = e.mem_type(p.elem);
            },
            else => {
                const v = self.value(s.base);
                ptr = v.a.!;
                len = v.b;
                elem = e.mem_type(s.base.ty.data.slice.elem);
            },
        }
        const lo = self.value(s.lo).a.!;
        const hi = if (s.hi) |h| self.value(h).a.! else len.!;
        return ops.slice_value(e, elem, ptr, len, lo, hi, x.span);
    }

    fn cast(self: *Body, x: *hir.Expr, c: hir.Cast) Val {
        const e = self.e;
        if (e.cat(x.ty) == .aggregate and c.kind != .array_vector) return .{ .a = self.place_or_temp(x) };
        const v = self.emit(c.value);
        const from = types.scalar_of(c.value.ty); // 向量按分量的类型转（转换指令逐个分量）
        const to = types.scalar_of(x.ty);
        const tt = e.value_type(x.ty);
        const api = e.api;
        switch (c.kind) {
            .int_resize => return ops.resize(e, v, from, to, tt, c.checked, x.span),
            .int_to_float, .float_to_int, .float_resize => return ops.float_cast(e, v, from, to, tt),
            .bool_to_int => return .{ .a = api.build_z_ext(e.b, v.a, tt, "") },
            .int_to_enum => return ops.enum_cast(e, v.a.!, from, to, c.checked, x.span),
            .array_ptr_to_slice => return .{
                .a = v.a,
                .b = e.usize_const(c.value.ty.data.pointer.elem.data.array.len)
            },
            .slice_ptr => return .{ .a = v.a },
            .closure_ctx => return .{ .a = v.b },
            .reinterpret => { // decimal / fixed ⇄ 同宽的整数、错误集 → 整数：位一样，LLVM 的类型不一样时 bitcast
                if (e.cat(x.ty) == .scalar and v.a != null and api.type_of(v.a) != tt)
                    return .{ .a = api.build_bit_cast(e.b, v.a, tt, "") };
                return v;
            },
            .array_vector => { // 按内存里的样子：数组的地址上按元素的对齐读整个向量，或者写进一个数组的栈槽
                if (x.ty.data == .vector)
                    return .{ .a = e.load_vector(v.a.!, x.ty, e.align_of(x.ty.data.vector.elem)) };
                const vf = c.value.ty;
                const slot = e.new_slot(x.ty, "arr");
                e.store_vector(slot, vf, v.a.!, e.align_of(vf.data.vector.elem));
                return .{ .a = slot };
            },
            else => return v, // slice_to_const、ptr_cast、const_cast、error_set：表示一样
        }
    }

    // ------------------------------------------------------------ 内建

    fn intrinsic(self: *Body, x: *hir.Expr, i: hir.Intrinsic) Val {
        const e = self.e;
        if (i.atomic_op()) |op| { // 运行时的实参排在前面，内存序是编译期常量
            const n = op.arity();
            var args: [3]Val = undefined;
            for k in [0..n) { args[k] = self.value(i.args[k]); }
            return intrinsics.emit_atomic(e, x.span, x.ty, if (n == 0) null else i.args[0].ty, op, args[0..n]);
        }
        switch (i.op) {
            .join => {
                const tmp = e.new_slot(x.ty, "join");
                self.into(x, tmp);
                return .{ .a = tmp };
            },
            .trap => {
                intrinsics.trap(e);
                self.dead();
                return ops.poison(e, x.ty);
            },
            .panic, .panic_error => {
                const message = self.value(i.args[0]);
                intrinsics.stop(e, message, i.op == .panic_error, x.span);
                self.dead();
                return ops.poison(e, x.ty);
            },
            else => {},
        }
        const al = e.names.allocator();
        var n: usize = 0;
        for k in [0..i.args.len) {
            if (hir.evaluated_arg(i.op, k, i.args.len)) n += 1;
        }
        const vals = mem.alloc(al, Val, n);
        const tys = mem.alloc(al, *Type, n);
        const consts = mem.alloc(al, ?i512, n);
        var j: usize = 0;
        for arg, k in i.args, [0..) {
            if (!hir.evaluated_arg(i.op, k, i.args.len)) continue;
            consts[j] = if (arg.data == .int) arg.data.int else null;
            vals[j] = self.emit(arg);
            tys[j] = arg.ty;
            j += 1;
        }
        var call = intrinsics.Call{ .op = i.op, .ty = x.ty, .args = tys, .consts = consts, .span = x.span };
        if (i.op == .shuffle) {
            const lanes = i.args[^1].data.array_init;
            const mask = mem.alloc(al, u32, lanes.len);
            for l, k in lanes, [0..) { mask[k] = #trunc(u32, l.data.int); }
            call.mask = mask;
        }
        if (i.op == .cpu_supports) call.text = i.args[0].data.str;
        return intrinsics.emit(e, call, vals);
    }

    // ------------------------------------------------------------ 调用

    // 直接调、经接口调、调一个值（Fn：函数指针是前一半，上下文是后一半、排在实参前面；*fn 就是函数指针，按 C 的约定调）
    fn call(self: *Body, x: *hir.Expr, dst: ?*llvm.Value) Val {
        const e = self.e;
        debug.at(e, x.span);
        if (e.dbg) |d| d.call_count += 1;
        switch (x.data) {
            .call => |c| {
                const info = e.declare(c.callee).*; // 拷一份：生成实参时会声明别的函数，表长了就挪地方
                const ft = c.callee.ty.!.data.function;
                if (info.c) |l| return self.c_call(l, ft, info.func, c.args, dst);
                e.last_call = null;
                const r = self.call_with(info.ty, info.func, info.sret, ft.ret, c.args, null, dst);
                if (e.last_call) |ci| e.param_attrs(ci, true, c.callee, info.sret, info.first); // 调用上带着函数的属性
                return r;
            },
            .iface_call => |c| {
                const v = self.value(c.iface);
                var sret = false;
                const fty = e.lower_fn(c.sig.data.function, &sret, null);
                const fp = ops.iface_method(e, v.b.!, c.slot);
                return self.call_with(fty, fp, sret, c.sig.data.function.ret, c.args, v.a, dst);
            },
            .call_value => |c| {
                const v = self.value(c.callee);
                if (!c.closure) { // *fn：按 C 的约定调（签名 C 里写不出来的照 basalt 之间的）
                    if (cabi.lower(e, c.lowered)) |l|
                        return self.c_call(l, c.lowered.data.function, v.a.!, c.args, dst);
                }
                var sret = false;
                const fty = e.lower_fn(c.lowered.data.function, &sret, null);
                return self.call_with(
                    fty, v.a.!, sret, c.lowered.data.function.ret, c.args, if (c.closure) v.b else null, dst
                );
            },
            else => unreachable,
        }
    }

    fn c_call(
        self: *Body, l: *const cabi.Lower, ft: types.FnInfo, callee: *llvm.Value, args: []*hir.Expr, dst: ?*llvm.Value
    ) Val {
        const e = self.e;
        const vals = mem.alloc(e.names.allocator(), Val, args.len);
        for a, i in args, [0..) { vals[i] = self.emit(a); }
        const r = cabi.c_call(e, l, ft, callee, vals, dst);
        if (ft.ret.data == .noreturn) self.dead();
        return r;
    }

    // 照调用约定排实参、调用、取结果；leading 是排在实参前面的一个（接口值、Fn 的上下文）
    fn call_with(
        self: *Body, fty: *llvm.Type, callee: *llvm.Value, has_sret: bool, ret: *Type, call_args: []*hir.Expr,
        leading: ?*llvm.Value, dst: ?*llvm.Value
    ) Val {
        const e = self.e;
        var args = List(?*llvm.Value).init(e.a);
        defer args.deinit();
        var sret: ?*llvm.Value = null;
        if (has_sret) {
            sret = dst ?? e.new_slot(ret, "ret");
            args.push(sret);
        }
        if (leading != null) args.push(leading);
        for a in call_args {
            switch (e.abi_cat(a.ty)) {
                .scalar => args.push(self.value(a).a),
                .pair => {
                    const v = self.value(a);
                    args.push(v.a);
                    args.push(v.b);
                },
                .aggregate => { // 参数有 noalias 的约定：调用方拷一份传地址（LLVM 能证明原值没变时去掉拷贝）；成对的值（?i512 这些）整个拷进去
                    const tmp = e.new_slot(a.ty, "arg");
                    self.into(a, tmp);
                    args.push(tmp);
                },
                .none => _ = self.emit(a),
            }
        }
        const r = ops.call_ready(e, fty, callee, ret, args.items, sret, dst);
        if (ret.data == .noreturn) self.dead();
        return r;
    }
};

// 元素就在值里的（数组、向量）：下标取的位置跟着底下的值走；切片、[*]T 的元素在别处，下标总是一个位置
fn elems_inline(t: *Type) bool {
    return t.data == .array or t.data == .vector;
}

// 本来就是一个位置的表达式（读它不用先算进临时的）
fn is_place(x: *hir.Expr) bool {
    return switch (x.data) {
        .local, .global, .deref => true,
        .field => |f| is_place(f.base),
        .payload => |p| is_place(p.base),
        .opt_value => |o| o.opt.ty.data.optional.data != .pointer and is_place(o.opt),
        .err_value => |eu| is_place(eu),
        .index => |i| !elems_inline(i.base.ty) or is_place(i.base),
        else => false,
    };
}

// 浮点常量按位模式落地（f16 / bf16 的舍入检查器算好了；f80 / f128 的超出 f64）
fn float_const(e: *Emitter, t: *Type, bits: u128) *llvm.Value {
    const width = t.data.float.bits();
    const ty = e.value_type(t);
    if (width > 64) return e.const_float_bits(ty, bits);
    return e.api.const_bit_cast(e.api.const_int(e.int_t(width), bits as u64, 0), ty);
}

// ---------------------------------------------------------------- 控制流的辅助

fn same_len(e: *Emitter, a: *llvm.Value, b: *llvm.Value, span: Span) void {
    e.require(e.api.build_i_cmp(e.b, .eq, a, b, ""), || => {
        const p = e.ptr_t();
        const f = e.runtime("bs_panic_same_len", e.void_t(), &.{ e.usize_t(), e.usize_t(), p, e.int_t(32) }, true);
        _ = e.call_rt(f, &.{ a, b, e.file_name(span), e.i32_const(e.line(span)) });
    });
}

// 都是同一个节点，而且多到一条条放不划算
fn all_same(xs: []const *hir.Expr) bool {
    if (xs.len < 9) return false;
    for x in xs { if (x != xs[0]) return false; }
    return true;
}

// 每一位都是 0 的常量
fn zero_bits(x: *const hir.Expr) bool {
    return switch (x.data) {
        .int => |v| v == 0,
        .float => |v| #bit_cast(u64, v) == 0,
        .bool_ => |v| !v,
        .opt_none => true,
        .struct_init, .array_init => |xs| {
            for i in xs { if (!zero_bits(i)) return false; }
            return true;
        },
        else => false,
    };
}

fn err_trace(e: *Emitter, t: hir.Trace, span: Span) void {
    // 错误返回追踪：bs_err_trace(begin, 文件, 行, 函数名)
    if (!e.opts.err_trace) return;
    if (t == .handled) {
        _ = e.call_rt(e.runtime("bs_trace_handled", e.void_t(), &.{}, false), &.{});
        return;
    }
    const p = e.ptr_t();
    const f = e.runtime("bs_err_trace", e.void_t(), &.{ e.int_t(1), p, e.int_t(32), p }, false);
    e.zext_param(f.func, 0);
    const call = e.call_rt(f, &.{
        e.bool_const(t == .begin), e.file_name(span), e.i32_const(e.line(span)), e.string_global(e.cur.!.display)
    });
    e.zext_arg(call, 0);
}

fn set_loop(e: *Emitter, br: *llvm.Value, md: *llvm.Metadata) void {
    const kind = "llvm.loop";
    e.api.set_metadata(
        br, e.api.get_md_kind_id_in_context(e.ctx, kind.ptr, kind.len as u32), e.api.metadata_as_value(e.ctx, md)
    );
}

// 循环属性的 llvm.loop 元数据（同 clang 的 #pragma clang loop）；没写属性是空。第 0 个操作数指回自己（先放一个临时的，造好再换）
fn loop_md(e: *Emitter, w: *hir.While, group: ?*llvm.Metadata) ?*llvm.Metadata {
    if (w.unroll == 0 and w.vectorize < 0) return null;
    const api = e.api;
    var nodes: [6]?*llvm.Metadata = undefined;
    var n: usize = 1;
    if (w.unroll == -1) {
        nodes[n] = md_pair(e, "llvm.loop.unroll.full", null);
        n += 1;
    } else if (w.unroll == 1) {
        nodes[n] = md_pair(e, "llvm.loop.unroll.disable", null);
        n += 1;
    } else if (w.unroll > 1) {
        nodes[n] = md_pair(e, "llvm.loop.unroll.count", e.i32_const(w.unroll as u32));
        n += 1;
    }
    if (w.vectorize == 0) {
        nodes[n] = md_pair(e, "llvm.loop.vectorize.width", e.i32_const(1));
        nodes[n + 1] = md_pair(e, "llvm.loop.interleave.count", e.i32_const(1));
        n += 2;
    } else if (w.vectorize == 1) {
        nodes[n] = md_pair(e, "llvm.loop.vectorize.enable", e.bool_const(true));
        n += 1;
        if (w.vector_width != 0) {
            nodes[n] = md_pair(e, "llvm.loop.vectorize.width", e.i32_const(w.vector_width));
            n += 1;
        }
    }
    if (group != null) {
        const name = "llvm.loop.parallel_accesses";
        var pair = [_]?*llvm.Metadata{ api.md_string_in_context2(e.ctx, name.ptr, name.len), group };
        nodes[n] = api.md_node_in_context2(e.ctx, &pair, 2);
        n += 1;
    }
    const tmp = api.temporary_md_node(e.ctx, null, 0);
    nodes[0] = tmp;
    const md = api.md_node_in_context2(e.ctx, &nodes, n);
    api.metadata_replace_all_uses_with(tmp, md);
    return md;
}

// @vectorize(.independent) 的访问组：一个没有操作数、谁也不等于谁的节点（distinct !{}）。C 接口造不出这样的，
// 读一小段位码（access_group.bc 就是 !g = !{!0}、!0 = distinct !{}，llvm-as 汇编的），每读一次是一个新的
fn access_group(e: *Emitter) ?*llvm.Metadata {
    const api = e.api;
    const bits = #embed_file("access_group.bc");
    const buf = api.create_memory_buffer_with_memory_range_copy(bits.ptr, bits.len, "access group");
    defer api.dispose_memory_buffer(buf);
    var m: ?*llvm.Module = null;
    if (api.parse_bitcode_in_context2(e.ctx, buf, &m) != 0 or m == null) return null;
    defer api.dispose_module(m);
    if (api.get_named_metadata_num_operands(m, "g") != 1) return null;
    var node: ?*llvm.Value = null;
    api.get_named_metadata_operands(m, "g", &node);
    return api.value_as_metadata(node);
}

// 循环里（head 起新加的块，end 是外面的）读写内存的指令标上访问组；里面那层循环标过的，两个都记着
fn mark_accesses(e: *Emitter, group: *llvm.Metadata, head: *llvm.BasicBlock, end: *llvm.BasicBlock) void {
    const api = e.api;
    const name = "llvm.access.group";
    const kind = api.get_md_kind_id_in_context(e.ctx, name.ptr, name.len as u32);
    var bb: ?*llvm.BasicBlock = head;
    while (bb) |b| : (bb = api.get_next_basic_block(b)) {
        if (b == end) continue;
        var at = api.get_first_instruction(b);
        while (at) |x| : (at = api.get_next_instruction(x)) {
            if (api.get_instruction_opcode(x) not in .{ .load, .store, .call, .invoke }) continue;
            var md = group;
            if (api.get_metadata(x, kind)) |old| {
                const n = api.get_md_node_num_operands(old) as usize;
                const all = mem.alloc(e.names.allocator(), ?*llvm.Metadata, #max(n, 1) + 1);
                if (n == 0) all[0] = api.value_as_metadata(old)
                else {
                    const olds = mem.alloc(e.names.allocator(), ?*llvm.Value, n);
                    api.get_md_node_operands(old, olds.ptr as *?*llvm.Value);
                    for o, *to in olds, all[0..n] { to.* = api.value_as_metadata(o); }
                }
                all[^1] = group;
                md = api.md_node_in_context2(e.ctx, all.ptr, all.len);
            }
            api.set_metadata(x, kind, api.metadata_as_value(e.ctx, md));
        }
    }
}

// !{!"名字"} 或 !{!"名字", 值}
fn md_pair(e: *Emitter, name: []const u8, v: ?*llvm.Value) *llvm.Metadata {
    var nodes = [_]?*llvm.Metadata{ e.api.md_string_in_context2(e.ctx, name.ptr, name.len), null };
    if (v != null) nodes[1] = e.api.value_as_metadata(v);
    return e.api.md_node_in_context2(e.ctx, &nodes, if (v != null) 2 else 1);
}

fn return_value(e: *Emitter, rt: *Type, v: Val) void {
    switch (e.abi_cat(rt)) {
        .scalar => _ = e.api.build_ret(e.b, v.a),
        .pair => {
            var agg = e.api.get_poison(e.pair_val_t(rt));
            agg = e.api.build_insert_value(e.b, agg, v.a, 0, "");
            agg = e.api.build_insert_value(e.b, agg, v.b, 1, "");
            _ = e.api.build_ret(e.b, agg);
        },
        else => _ = e.api.build_ret_void(e.b),
    }
}

// 刚生成的调用（e.last_call）标 musttail，后面紧跟 ret 它的结果；成对的结果拆开的那几条（extractvalue）删掉
fn finish_tail(e: *Emitter) void {
    const ci = e.last_call.!;
    e.api.set_tail_call_kind(ci, .must_tail);
    const bb = e.api.get_instruction_parent(ci).!;
    while (e.api.get_last_instruction(bb)) |last| {
        if (last == ci) break;
        e.api.instruction_erase_from_parent(last);
    }
    e.at_end(bb);
    if (e.api.get_type_kind(e.api.type_of(ci)) == .void) _ = e.api.build_ret_void(e.b)
    else _ = e.api.build_ret(e.b, ci);
}

// switch 的大区间：在默认分支里按顺序比
const BigRange = struct { bb: *llvm.BasicBlock, r: hir.Range, hint: hir.Hint };

// 分支的 #branch_hint 换成 switch 的权重：同 clang 的 getLikelihoodWeights（likely 2000、不标的 1、unlikely / cold 0）
fn hint_weight(h: hir.Hint) u32 {
    return switch (h) {
        .likely => 2000,
        .none, .unpredictable => 1,
        .unlikely, .cold => 0,
    };
}

// 解释器的分派：基本块的地址排成一张表，按值间接跳过去。和 switch 差在 LLVM 的后端：间接跳转（C 的 computed goto）
// 它复制到每个 continue :sw 的地方，CPU 就按“刚跑的是哪条指令”各猜各的下一条；switch 换成的跳转表只有一处，全挤在那里猜。
// 值太宽、分得太散、这个目标没有间接跳转的给 false：照 switch 来
fn jump_through_table(
    e: *Emitter, key: *llvm.Value, sw: hir.Switch, targets: []const *llvm.BasicBlock, dflt: *llvm.BasicBlock
) bool {
    const api = e.api;
    if (e.opts.platform.arch not in .{ .x86_64, .aarch64, .riscv64, .loongarch64 }) return false;
    const bits = api.get_int_type_width(api.type_of(key));
    var n: usize = if (bits <= 8) (1 as usize) << bits else 0; // 一个字节以内：每个值一格，不用查越界
    for cs in sw.cases {
        if (cs.errors.len != 0 or cs.hint != .none) return false;
        for r in cs.ranges { if (bits > 8 or r.hi -% r.lo > 255) return false; }
        if (bits <= 8) continue;
        for v in cs.values {
            if (v < 0 or v >= 1024 or sw.otherwise != null) return false;
            n = #max(n, v as usize + 1);
        }
    }
    const f = api.get_basic_block_parent(dflt);
    const slots = mem.alloc(e.a, ?*llvm.Value, n);
    defer mem.free(e.a, slots);
    slots.fill(api.block_address(f, dflt));
    for cs, i in sw.cases, [0..) {
        const at = api.block_address(f, targets[i]);
        for v in cs.values { slots[(if (bits <= 8) v & 0xff else v) as usize] = at; }
        for r in cs.ranges {
            var v = r.lo;
            while (v <= r.hi) : (v += 1) slots[(v & 0xff) as usize] = at;
        }
    }
    const table = api.const_array2(e.ptr_t(), slots.ptr, n);
    const g = api.add_global(e.m, api.type_of(table), "dispatch");
    api.set_initializer(g, table);
    api.set_linkage(g, .private);
    api.set_global_constant(g, 1);
    api.set_unnamed_address(g, .global);
    var at = [_]?*llvm.Value{api.build_z_ext(e.b, key, e.int_t(64), "")};
    const slot = api.build_in_bounds_gep2(e.b, e.ptr_t(), g, &at, 1, "");
    const jump = api.build_indirect_br(e.b, api.build_load2(e.b, e.ptr_t(), slot, ""), targets.len as u32 + 1);
    for t in targets { api.add_destination(jump, t); }
    api.add_destination(jump, dflt);
    return true;
}

// 调用方准备好目标块，这里只写分支，不生成分支体。小区间展开成常量，大区间仅在常量都没命中时比较上下界
fn switch_dispatch(
    e: *Emitter, key: *llvm.Value, ty: *Type, cases: []const hir.SwitchCase, targets: []const *llvm.BasicBlock,
    dflt: *llvm.BasicBlock, has_else: bool, fallback_hint: hir.Hint
) void {
    const kt = e.api.type_of(key);
    const it = types.int_repr(ty);
    const sg = it != null and it.data.int.is_signed;
    const inst = e.api.build_switch(e.b, key, dflt, cases.len as u32);
    var big = List(BigRange).init(e.a);
    defer big.deinit();
    // 分支标了提示：每个去处一个权重（默认分支在前；没有 else 时默认分支走不到，算 0）
    var hinted = fallback_hint != .none;
    for cs in cases { hinted = hinted or cs.hint != .none; }
    var unpredictable = fallback_hint == .unpredictable;
    const dflt_w: u32 = if (has_else) hint_weight(fallback_hint) else 0;
    var weights = List(u32).init(e.a);
    defer weights.deinit();
    weights.push(dflt_w);
    for cs, i in cases, [0..) {
        const bb = targets[i];
        const w = hint_weight(cs.hint);
        if (cs.hint == .unpredictable) unpredictable = true;
        for v in cs.values {
            e.api.add_case(inst, e.int_const(kt, v), bb);
            weights.push(w);
        }
        for name in cs.errors {
            e.api.add_case(inst, e.api.const_int(kt, e.error_code(name), 0), bb);
            weights.push(w);
        }
        for r in cs.ranges {
            // i512 的闭区间可能横跨整个有符号域，差值回绕为负时一定是大区间
            const distance = r.hi -% r.lo;
            if (distance < 0 or distance >= 64) {
                big.push(.{ .bb, .r, .hint = cs.hint });
                continue;
            }
            var v = r.lo;
            while (true) {
                e.api.add_case(inst, e.int_const(kt, v), bb);
                weights.push(w);
                if (v == r.hi) break;
                v += 1;
            }
        }
    }
    if (hinted) e.branch_weights(inst, weights.items);
    if (unpredictable) e.mark_unpredictable(inst);
    if (big.items.len == 0) return;
    const first = e.new_block("switch.range");
    e.api.set_successor(inst, 0, first);
    e.at_end(first);
    for x, i in big.items, [0..) {
        const lo = e.api.build_i_cmp(e.b, if (sg) .sge else .uge, key, e.int_const(kt, x.r.lo), "");
        const hi = e.api.build_i_cmp(e.b, if (sg) .sle else .ule, key, e.int_const(kt, x.r.hi), "");
        const next = if (i + 1 == big.items.len) dflt else e.new_block("switch.range");
        const br = e.cond_br(e.api.build_and(e.b, lo, hi, ""), x.bb, next);
        if (hinted) e.branch_weights(br, &.{ hint_weight(x.hint), dflt_w });
        if (next != dflt) e.at_end(next);
    }
}

fn missing_case(e: *Emitter, span: Span) void {
    if (e.opts.checks)
        e.panic(
            "switch got a value it doesn't handle (an enum or union holding a value that isn't one of its members)",
            span
        );
    _ = e.api.build_unreachable(e.b);
}
