//*
函数体的检查（第十三批“自举”的 ③）：查一段代码时的状态 `Body`（所在的模块、类型、泛型绑定、函数、作用域、循环），函数体、语句、
switch、for、捕获，函数体以外的一段表达式（初值、默认值、长度）和编译期求值的接口。表达式在 exprs.bsl、调用在 calls.bsl、
接口和插值字符串在 ifaces.bsl、内建和向量在 builtins.bsl。语义照 C++ 版的 compiler/sema/check/，写法是自己定的（用户 2026-12-12：
不必逐行照 C++）：C++ 版是 Checker 上存了又恢复的一堆字段，这里是显式的 `Body`。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap};
import ..syntax.ast;
import ..syntax.lexer.{Tok, tok_text};
import .hir;
import .types;
import .code_index;
import .eval;

// break 和 continue 的目标是循环或带标签的 switch。

const Loop = struct {
    label: []const u8,
    w: *hir.While,
    owns_iterator: bool = false, // 离开循环前必须先释放临时迭代器。
    iter: ?*hir.While = null, // 反射循环 的这一遍：continue 跳出它
    dispatch: ?*hir.Local = null, // 带标签的 switch：continue :sw 值 写进它、再分派一次
    cont: ?*hir.While = null, // for x in (查询)：break 跳出整个（w），continue 到最里层的这一个循环
    used_break: bool = false,
    used_cont: bool = false,
};

const Scoped = struct {
    name: []const u8,
    local: *hir.Local,
};

// 只有不可变局部量的标签在分支内保持不变。多个提前退出可逐一排除分支。
const ChoiceFact = struct { local: *hir.Local, variant: u32, matches: bool, dead: bool = false }; // dead：之后又赋了可能为空的值
const ScopeMark = struct { names: usize, facts: usize, defers: u32, errdefers: u32 };

// 查一段代码（函数体；以后还有全局变量的初值、默认值）时的状态
pub const Body = struct {
    x: Ctx,
    func: ?*hir.Function = null,
    names: List(Scoped) = .{}, // 作用域里的名字：往外找就是从后往前
    marks: List(ScopeMark) = .{},
    facts: List(ChoiceFact) = .{},
    locals: List(*hir.Local) = .{}, // 声明过的局部变量（S103）
    loops: List(Loop) = .{},
    ct_values: HashMap(*hir.Local, *hir.Expr) = .{}, // 没定类型的局部常量（const n = 4;）：用到的地方直接是它的值
    const_inits: HashMap(*hir.Local, *hir.Expr) = .{}, // 初值是常量的 const 局部变量：编译期求值也能读
    masks: List(Mask) = .{}, // #where 的块里：现在的掩码（套着的和外层与起来了）
    ct_error_mark: ?World.Mark = null, // 报了 #compile_error：这以后这个函数里连带的错不报
    owned: List(*hir.Local) = .{}, // 有 deinit 的局部变量（S106 看它放了没有）
    hints: List(ReleaseHint) = .{}, // 声明和释放之间隔着的（S110）
    branch_hints: List(*ast.Node) = .{}, // 认下的 #branch_hint（分支体的第一句）：查到它时不报放错了地方
    bit_fields: HashMap(*hir.Expr, BitField) = .{}, // 读位字段 / 一位的表达式（赋值、取地址时认出来）
    ct_vars: HashMap(*hir.Local, u32) = .{}, // comptime var：声明时套在几层运行时的循环 / 分支里（更深处改它是错）
    runtime_depth: u32 = 0, // 现在套在几层运行时的循环 / 分支里
    defer_depth: u32 = 0, // 现在在几层 defer / errdefer 的体里（体里不能离开）
    live_defers: u32 = 0, // 现在的作用域里登记了的 defer / errdefer（return #tail 不能越过）
    live_errdefers: u32 = 0,
    keep_optional: bool = false, // 过渡期：.? / orelse / ?. / == null / 捕获的左边不缩小（删旧写法时去掉）
    catch_depth: u32 = 0, // 当前函数内正在检查的错误处理分支，lambda 有独立的 Body。
    ct_block_depth: u32 = 0, // comptime { … } 里（变量是普通的变量，整块交给解释器跑）
    loop_floor: usize = 0, // break / continue 只找 loops 里这以后的（comptime { … } 跳不出去）
    chain_base: HashMap(*ast.Node, *hir.Expr) = .{}, // a?.b 的链里已经取出来的值（键是 ?. 那一环的字段节点）
    parent: ?*Body = null, // lambda 的体：写它的那一段（外层的局部变量经上下文捕获）
    paste: ?*Paste = null, // 插值或泛型回调的调用处展开帧
    frame: ?*Frame = null, // lambda 的体：它的上下文

    // 在这个函数体里解析类型（类型里的长度能写局部常量）
    pub fn ctx(self: *Body) Ctx {
        var x = self.x;
        x.scope = self;
        return x;
    }

    pub fn al(self: *const Body) mem.Allocator {
        return self.x.c.al();
    }

    pub fn tt(self: *const Body) *TypeTable {
        return self.x.c.w.types;
    }

    pub fn at(self: *const Body, s: ast.Span) Span {
        return self.x.c.at(s);
    }

    pub fn push_scope(self: *Body) void {
        self.marks.push(self.al(), .{ .names = self.names.items.len, .facts = self.facts.items.len, .defers = self.live_defers, .errdefers = self.live_errdefers }).!;
    }

    pub fn pop_scope(self: *Body) void {
        const mark = self.marks.pop().!;
        self.names.items = self.names.items[0..mark.names];
        self.facts.items = self.facts.items[0..mark.facts];
        self.live_defers = mark.defers; // 块里的 defer 出了块就做完了
        self.live_errdefers = mark.errdefers;
    }

    pub fn assume_choice(self: *Body, cond: *hir.Expr, yes: bool) void {
        if (cond.data == .logical) { // a and b 成立、a or b 不成立时，两边都定了
            const l = cond.data.logical;
            if (l.is_and == yes) {
                self.assume_choice(l.lhs, yes);
                self.assume_choice(l.rhs, yes);
            }
            return;
        }
        if (cond.data != .compare) return;
        const cmp = cond.data.compare;
        if (cmp.lhs.data == .opt_has and cmp.rhs.data == .bool_ and !cmp.rhs.data.bool_) { // x == null / x != null
            const o = cmp.lhs.data.opt_has;
            const has = yes == (cmp.op == .ne);
            var l: ?*hir.Local = self.captured_source(o);
            var captured = l != null;
            if (o.data == .local) l = o.data.local;
            if (has and l != null) {
                // var 经闭包读的不收窄（外层随时能改）；自己的 var 要没人能绕过赋值去改它
                const holds = if (captured) !l.!.is_mut else self.narrowable(l.!);
                if (holds) self.facts.push(self.al(), .{ .local = l.!, .variant = 1, .matches = true }).!;
            }
            return;
        }
        if ((cmp.op != .eq and cmp.op != .ne) or cmp.lhs.data != .tag_of or cmp.rhs.data != .int) return;
        const base = cmp.lhs.data.tag_of;
        if (base.data != .local or base.data.local.is_mut or base.ty.data != .union_ or !base.ty.data.union_.choice) return;
        // （可空值 ?T 的判空在下面的 assume_optional）
        self.facts.push(self.al(), .{ .local = base.data.local, .variant = cmp.rhs.data.int as u32, .matches = yes == (cmp.op == .eq) }).!;
    }

    // 闭包体里：外层的 name 是不是判过不是 null（事实记在声明它的那一层或中间的层上）
    pub fn outer_present(self: *Body, name: []const u8) bool {
        var p = self.parent;
        var found: ?*hir.Local = null;
        while (p != null and found == null) {
            found = p.!.find_local(name);
            if (found == null) p = p.!.parent;
        }
        if (found == null) return false;
        var q: ?*Body = self;
        while (q != null) {
            for f in q.!.facts.items {
                if (f.local == found and f.matches and !f.dead and !f.local.is_mut) return true;
            }
            q = q.!.parent;
        }
        return false;
    }

    // var 能不能在判过空以后当载荷：函数里没有对它取地址，闭包里也没给它赋可能为空的值
    fn narrowable(self: *Body, l: *hir.Local) bool {
        if (!l.is_mut) return true;
        if (self.func == null) return false;
        const body = self.func.!.decl.body ?? return false;
        var all: List(*ast.Node) = .{};
        defer all.deinit(self.al());
        ast.walk(self.al(), body, &all).!;
        var names: List([]const u8) = .{};
        defer names.deinit(self.al());
        for x in all.items {
            if (x.data == .unary) {
                const u = x.data.unary;
                if (u.op == .amp and u.operand.data == .ident) names.push(self.al(), u.operand.data.ident).!;
            }
            if (x.data == .lambda) {
                const inside = x.data.lambda.body;
                if (inside != null) assigned_names(self.al(), inside, &names);
            }
        }
        for name in names.items {
            if (name == l.name) return false;
        }
        return true;
    }

    // n 里给这些名字赋了可能为空的值：之前判过的不再算数（赋值处、进循环前）
    pub fn forget_assigned(self: *Body, n: *ast.Node) void {
        if (self.facts.items.len == 0) return;
        var names: List([]const u8) = .{};
        defer names.deinit(self.al());
        assigned_names(self.al(), n, &names);
        for *f in self.facts.items {
            if (f.local.ty.data != .optional) continue;
            for name in names.items {
                if (name == f.local.name) f.dead = true;
            }
        }
    }

    // o 是经闭包上下文读的外层变量时，它是哪一个
    fn captured_source(self: *Body, o: *hir.Expr) ?*hir.Local {
        if (self.frame == null) return null;
        const fr = self.frame.!;
        const read = if (o.data == .deref) o.data.deref else o;
        if (read.data != .field) return null;
        const base = read.data.field.base;
        const ctx = if (base.data == .deref) base.data.deref else base;
        if (ctx.data != .local or ctx.data.local != fr.ctx) return null;
        return fr.captured.items[read.data.field.index];
    }

    pub fn narrowed(self: *Body, l: *hir.Local, span: ast.Span) ?*hir.Expr {
        if (self.facts.items.len == 0) return null;
        if (l.ty.data == .optional) { // 判过不是 null 的 ?T：当它的载荷
            if (self.keep_optional) return null;
            for f in self.facts.items {
                if (f.local == l and f.matches and !f.dead) return mk(self, l.ty.data.optional, span, .{ .opt_value = .{ .opt = local_ref(self, l, span), .checked = false } });
            }
            return null;
        }
        if (l.ty.data != .union_ or !l.ty.data.union_.choice) return null;
        var remaining: ?u32 = null;
        const variants = l.ty.data.union_.variants.items;
        for _, i in variants, [0..) {
            var possible = true;
            for f in self.facts.items {
                if (f.local == l and (f.variant == i) != f.matches) {
                    possible = false;
                    break;
                }
            }
            if (!possible) continue;
            if (remaining != null) return null;
            remaining = i as u32;
        }
        const k = remaining ?? return null;
        const ty = variants[k].payload;
        if (ty.data == .void_) return null;
        return mk(self, ty, span, .{ .payload = .{ .base = local_ref(self, l, span), .variant = k, .checked = false } });
    }

    // 局部的类型别名（const W = #Int(.unsigned, 64);）：名字是这样一个常量时给它的类型
    pub fn local_type(self: *Body, name: []const u8) ?*Type {
        const l = self.find_local(name) ?? return null;
        const e = const_init(self, l) ?? return null;
        if (e.data != .type_value) return null;
        l.used = true;
        return e.data.type_value;
    }

    pub fn find_local(self: *const Body, name: []const u8) ?*hir.Local {
        var i = self.names.items.len;
        while (i > 0) {
            i -= 1;
            if (self.names.items[i].name == name) return self.names.items[i].local;
        }
        return null;
    }
};

pub fn rep(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    b.x.c.err(code, b.at(span), fmt.alloc_print(b.al(), s).!);
}

fn warn(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    b.x.c.warn(code, b.at(span), fmt.alloc_print(b.al(), s).!);
}

// 给刚报的那条加一个改法（这个模块里的位置）
pub fn fix(b: *Body, title: []const u8, span: ast.Span, text: []const u8) void {
    b.x.c.fix(title, b.at(span), text);
}

pub fn tname(b: *Body, t: *const Type) []u8 {
    return types.type_name(b.al(), t);
}

// “要 A、给的是 B”的两个名字：写出来一样时（两个模块里同名的类型）换成带模块的全名，不然报错看不出差在哪
pub fn tname_pair(b: *Body, want: *const Type, got: *const Type) [2][]u8 {
    const p = tname(b, want);
    const q = tname(b, got);
    if (p != q) return .{ p, q };
    return .{ types.type_key(b.al(), want), types.type_key(b.al(), got) };
}

pub fn mk(b: *Body, ty: *Type, span: ast.Span, data: hir.ExprData) *hir.Expr {
    const e = mem.create(b.al(), hir.Expr).!;
    e.* = .{ .ty, .span = b.at(span), .data };
    return e;
}

// 已经有位置的（换个类型、包一层）
pub fn mk_at(b: *Body, ty: *Type, span: Span, data: hir.ExprData) *hir.Expr {
    const e = mem.create(b.al(), hir.Expr).!;
    e.* = .{ .ty, .span, .data };
    return e;
}

pub fn st(b: *Body, span: ast.Span, data: hir.StmtData) *hir.Stmt {
    const s = mem.create(b.al(), hir.Stmt).!;
    s.* = .{ .span = b.at(span), .data };
    return s;
}

pub fn new_block(b: *Body, span: ast.Span) *hir.Block {
    const blk = mem.create(b.al(), hir.Block).!;
    blk.* = .{ .span = b.at(span) };
    return blk;
}

pub fn error_expr(b: *Body, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().error_t, span, .undef);
}

pub fn is_err(t: *const Type) bool {
    return t.data == .error_;
}

// ---------------------------------------------------------------- 函数体

// 这个模块排着的函数体（签名都定了再查）
// first 以后的诊断里和前面一样的（编号、位置、说法）去掉
fn drop_repeats(w: *World, first: usize) void {
    var kept = first;
    for i in [first..w.diags.items.len) {
        const d = w.diags.items[i];
        var dup = false;
        for e in w.diags.items[0..first] { dup = dup or (e.code == d.code and e.span.unit == d.span.unit and e.span.begin == d.span.begin and e.message == d.message); }
        if (dup) {
            if (d.severity == .error_) w.errors -= 1;
            continue;
        }
        w.diags.items[kept] = d;
        kept += 1;
    }
    w.diags.items = w.diags.items[0..kept];
    w.last = null;
}

pub fn check_bodies(c: *Checker) void {
    while (c.next_body < c.bodies.items.len) {
        const func = c.bodies.items[c.next_body];
        c.next_body += 1;
        if (func.test_decl) |t| check_test(c, func, t) else check_body(c, func);
        reach(c.w, func); // 它用到的（依赖包里还没查的）排进各自的队列
    }
}

// test "名字" { … } / 表测试 / fuzz 块：一个返回 anyerror!void 的函数（表测试多一个第几组的参数，fuzz 多一个输入）
pub fn new_test(c: *Checker, t: *ast.TestDecl, index: usize) void {
    const a = c.al();
    const tt = c.w.types;
    const kind = if (t.is_bench) "bench" else if (t.is_fuzz) "fuzz" else "test";
    const decl = mem.create(a, ast.FnDecl).!;
    decl.* = .{ .name = fmt.alloc_print(a, $"{kind} \"{t.name}\"").!, .name_span = t.name_span, .body = t.body };
    var params: List(*hir.Local) = .{};
    var ps: List(*Type) = .{};
    if (t.is_fuzz) { // 收输入的字节；带类型的参数在体的开头从字节切出来（fuzz_inputs）
        const typed = typed_fuzz(t);
        for p in t.fuzz {
            const cap = p.pattern;
            if (cap.by_ref or cap.destructure) c.err("S005", c.at(cap.span), "a fuzz block's inputs are plain names: 'fuzz \"…\" |data| { … }' or 'fuzz \"…\" |n: u16, s: []const u8| { … }'");
            if (typed and p.ty == null) c.err("S005", c.at(cap.span), fmt.alloc_print(a, $"'{cap.name}' needs a type: when one input of a fuzz block has a type, every one does").!);
        }
        const at = if (t.fuzz.len > 0) t.fuzz[0].pattern.span else t.name_span;
        const name = if (typed or t.fuzz.len == 0 or t.fuzz[0].pattern.destructure) "_" else t.fuzz[0].pattern.name;
        const l = mem.create(a, hir.Local).!;
        l.* = .{ .name, .ty = tt.slice(tt.u8_t(), true), .span = c.at(at), .is_param = true, .used = typed };
        params.push(a, l).!;
        ps.push(a, l.ty).!;
    }
    if (t.table) |tb| {
        const l = mem.create(a, hir.Local).!;
        l.* = .{ .name = "case_index", .ty = tt.usize_t(), .span = c.at(tb.span), .is_param = true, .used = true, .param_index = params.items.len as u32 }; // 表头绑捕获时用
        params.push(a, l).!;
        ps.push(a, l.ty).!;
    }
    const func = mem.create(a, hir.Function).!;
    func.* = .{ .decl, .display = decl.name, .symbol = fmt.alloc_print(a, $"{c.src().prefix}.{kind}.{index + 1}").!, .unit = c.unit, .test_decl = t };
    func.params = params.to_owned_slice(a).!;
    func.ty = tt.function(ps.items, tt.error_union(tt.any_error_t, tt.void_t));
    c.w.functions.push(c.w.a, func).!;
    c.bodies.push(a, func).!;
    ps.deinit(a);
}

fn check_test(c: *Checker, func: *hir.Function, t: *ast.TestDecl) void {
    const errors = c.w.errors;
    var b = Body{ .x = .{ .c }, .func };
    b.push_scope();
    const body_n = if (t.table) |tb| tb.data.for_loop.body else t.body.!;
    const body = new_block(&b, body_n.span);
    if (t.is_fuzz and typed_fuzz(t)) {
        fuzz_inputs(&b, func, t, body);
    } else if (t.is_fuzz and func.params[0].name != "_") {
        b.names.push(c.al(), .{ .name = func.params[0].name, .local = func.params[0] }).!;
    }
    if (t.table) |tb| func.test_cases = table_case(&b, func, tb, body);
    if (body_n.data == .block) {
        push_stmts(&b, body, body_n.data.block.stmts);
    } else if (stmt(&b, body_n)) |x| {
        body.stmts.push(c.al(), x).!;
    }
    func.body = body;
    finish_body(&b, func, body_n.span, errors);
}

// 模糊测试块的输入带类型（|n: u16, p: Point|；不止一个也算）：不是原样的字节
fn typed_fuzz(t: *const ast.TestDecl) bool {
    return t.fuzz.len > 1 or (t.fuzz.len == 1 and t.fuzz[0].ty != null);
}

// 带类型的输入（syntax.md 第 18 节）：体的开头 std.core.diag.fuzz.begin(data)，每个参数 const 名字 = take(T, 是不是最后一个)
fn fuzz_inputs(b: *Body, func: *hir.Function, t: *ast.TestDecl, body: *hir.Block) void {
    const a = b.al();
    const s = t.name_span;
    const data = local_ref(b, func.params[0], s);
    body.stmts.push(a, st(b, s, .{ .expr = call_std(b, "std.diag.fuzz", "begin", &.{}, &.{data}, b.at(s)) })).!;
    for p, k in t.fuzz, [0..) {
        const tn = p.ty;
        if (tn == null) continue; // 报过了
        const ty = resolve_type(b.ctx(), tn);
        if (is_err(ty)) continue;
        const cap = p.pattern;
        const last = hir.Value{ .bool_ = k + 1 == t.fuzz.len };
        const v = call_std(b, "std.diag.fuzz", "take", &.{ .{ .ty = ty }, last }, &.{}, b.at(cap.span));
        const l = mem.create(a, hir.Local).!;
        l.* = .{ .name = cap.name, .ty, .span = b.at(cap.span) };
        body.stmts.push(a, var_stmt(b, cap.span, l, v)).!;
        if (cap.name != "_") b.names.push(a, .{ .name = cap.name, .local = l }).!;
    }
}

// 表测试的头 for c in cases：cases 是数组或者指向数组的指针（组数编译期就知道，build.md 第 3 节），
// 捕获同 for 的（|c|、|*c|、解构）；返回组数
fn table_case(b: *Body, func: *hir.Function, tb: *ast.Node, body: *hir.Block) u32 {
    const f = tb.data.for_loop;
    if (f.operands.len != 1 or f.captures.len != 1 or f.operands[0].data == .range) {
        rep(b, "S002", tb.span, $"a table test takes one array of cases and one capture: 'test \"…\" for c in cases {{ … }}'");
        for *cap in f.captures { declare_failed(b, cap); }
        return 0;
    }
    var xs = check(b, f.operands[0], null);
    var t = xs.ty;
    if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .array) {
        xs = mk_at(b, t.data.pointer.elem, xs.span, .{ .deref = xs });
        t = t.data.pointer.elem;
    }
    if (t.data != .array) {
        if (!is_err(t)) rep(b, "S002", f.operands[0].span, $"a table test needs an array of cases (its length is known when compiling), found {tname(b, xs.ty)}");
        for *cap in f.captures { declare_failed(b, cap); }
        return 0;
    }
    if (!is_place(xs)) {
        const tmp = hidden_local(b, "__cases", t, f.operands[0].span);
        body.stmts.push(b.al(), var_stmt(b, f.operands[0].span, tmp, xs)).!;
        xs = local_ref(b, tmp, f.operands[0].span);
    }
    const cap = &f.captures[0];
    var v = mk(b, t.data.array.elem, cap.span, .{ .index = .{ .base = xs, .index = local_ref(b, func.params[^1], cap.span), .checked = false } }); // 运行时只给 0..组数
    if (cap.by_ref and !cap.destructure) v = addr_of(b, v, cap.span);
    bind_capture(b, cap, v, body);
    return t.data.array.len as u32;
}

fn check_body(c: *Checker, func: *hir.Function) void {
    if (func.body != null) return;
    const errors = c.w.errors;
    const first_diag = c.w.diags.items.len;
    func.checking = true;
    var b = Body{ .x = .{ .c, .owner = func.owner, .env = func.env, .self_t = func.self_t, .iface = func.iface, .bounds = func.bounds }, .func };
    b.push_scope();
    for p in func.params {
        if (p.name == "_") continue;
        if (b.find_local(p.name) != null) {
            c.err("S003", p.span, fmt.alloc_print(c.al(), $"parameter '{p.name}' is declared twice").!);
        } else if (own_symbol(c, p.name)) |s| {
            if (s.kind != .builtin_module) c.err("S003", p.span, fmt.alloc_print(c.al(), $"parameter '{p.name}' shadows a declaration of this module; give it another name").!);
        }
        b.names.push(c.al(), .{ .name = p.name, .local = p }).!;
    }
    const f = func.decl;
    const body = f.body.!;
    const blk = new_block(&b, body.span);
    if (f.is_async) async_fn(&b, func);
    if (func.naked) naked_body(&b, func, body);
    push_stmts(&b, blk, body.data.block.stmts);
    func.body = blk;
    finish_body(&b, func, body.span, errors);
    if (b.ct_error_mark) |m| c.w.drop_since(m.diags, c.at(.{ .begin = f.name_span.begin, .end = body.span.end }));
    if (func.site.end > func.site.begin and c.w.diags.items.len > first_diag) {
        // 泛型的实例：先指到第一次调它的地方（用的人要看的），再指到实例造出来的地方
        if (func.owner != null) {
            if (c.w.first_call.get(func)) |at| c.w.note_since(first_diag, at, fmt.alloc_print(c.al(), $"in '{func.display}', called here").!);
        }
        c.w.note_since(first_diag, func.site, fmt.alloc_print(c.al(), $"in the instance '{func.display}' made here").!);
        note_made_chain(c.w, first_diag, func);
    }
    if (func.version_of != null) drop_repeats(c.w, first_diag); // 多版本：同一段体查几遍报的一样的错只留一个
    func.has_errors = c.w.errors > errors;
    func.checking = false;
}

// @naked 的函数（syntax.md 第 19.3 节）：没有栈帧，体里只能是 #asm 的语句（局部变量、调用、return 的值都要栈或者约定好的寄存器）；
// 返回 void 或者 noreturn（返回值由汇编放进寄存器）；走到末尾是 unreachable（汇编自己 bx lr / 跳走）
fn naked_body(b: *Body, func: *hir.Function, body: *ast.Node) void {
    const ret = func.ty.!.data.function.ret;
    if (ret.data != .void_ and ret.data != .noreturn) rep(b, "S025", func.decl.name_span, $"a '@naked' function returns void or noreturn: its '#asm' puts the result in the registers itself");
    const stmts: []*ast.Node = if (body.data == .block) body.data.block.stmts else &.{body};
    for s in stmts {
        if (s.data == .builtin_call and s.data.builtin_call.name == "asm") continue;
        rep(b, "S025", s.span, $"a '@naked' function's body is only '#asm(…)' statements (it has no stack frame for locals, calls or a return value)");
        return;
    }
}

// 函数体查完：anyerror!void 走到末尾补上没错的 return，别的走得到末尾时报错；没用到的局部变量
pub fn finish_body(b: *Body, func: *hir.Function, body_span: ast.Span, errors: u32) void {
    const blk = func.body.!;
    const ret = fn_body_ret(func);
    const void_err = ret.data == .error_union and ret.data.error_union.payload.data == .void_;
    const end = ast.Span{ .begin = if (body_span.end > 0) body_span.end - 1 else body_span.end, .end = body_span.end };
    const whole = hir.Stmt{ .span = b.at(end), .data = .{ .block = blk } };
    if (void_err and !terminates(&whole)) {
        blk.stmts.push(b.al(), st(b, end, .{ .return_ = .{ .value = mk(b, ret, end, .{ .err_wrap_ok = null }) } })).!;
    }
    const reaches = !terminates(&whole);
    if (func.yields == null and !func.naked and ret.data != .void_ and !is_err(ret) and !void_err and reaches) { // 生成器走到末尾就是结束；裸函数由汇编返回
        if (ret.data == .noreturn) {
            rep(b, "S014", end, $"a noreturn function must not reach its end");
        } else {
            rep(b, "S014", end, $"'{func.decl.name}' returns {tname(b, ret)} but this path reaches the end without 'return'");
        }
    }
    if (b.x.c.w.errors > errors) return; // 有错的函数不报没用到的（出错的表达式里用到的没记上）
    for p in func.params { unused(b, p, "parameter "); }
    for l in b.locals.items { unused(b, l, ""); }
    warn_release_hints(b);
    for l in b.owned.items {
        if (!l.used or l.released) continue;
        b.x.c.warn("S106", l.span, fmt.alloc_print(b.al(), $"'{l.name}' has a 'deinit' but is never released: call '{l.name}.deinit(…)' on every exit, or hand it over").!);
    }
}

fn unused(b: *Body, l: *hir.Local, what: []const u8) void {
    if (l.used or l.hidden or l.name.len == 0 or l.name[0] == '_' or is_err(l.ty)) return;
    b.x.c.warn("S103", l.span, fmt.alloc_print(b.al(), $"{what}'{l.name}' is never used (write '_ = {l.name};', or name it '_{l.name}' if that's on purpose)").!);
    // 名字在位置的开头（参数 x: T）或结尾（捕获 |*x|）
    const text = b.x.c.span_text(l.span);
    const at: ?u32 = if (text.starts_with(l.name)) l.span.begin else if (text.ends_with(l.name)) l.span.end - l.name.len as u32 else null;
    if (at != null) b.x.c.fix(fmt.alloc_print(b.al(), $"rename it to '_{l.name}'").!, .{ .unit = l.span.unit, .begin = at, .end = at }, "_");
}

fn declare_local(b: *Body, name: []const u8, span: ast.Span, ty: *Type, is_mut: bool) *hir.Local {
    const l = mem.create(b.al(), hir.Local).!;
    l.* = .{ .name, .ty, .span = b.at(span), .is_mut };
    if (name == "_") return l;
    code_index.index_decl(b.x.c, b.at(span), name, .local, is_mut);
    if (ty.data == .meta) check_name(b.x.c, name, b.at(span), "type", true) else check_name(b.x.c, name, b.at(span), "variable", false); // 局部的类型别名照类型起名
    b.locals.push(b.al(), l).!;
    if (b.find_local(name)) |prev| {
        rep(b, "S003", span, $"'{name}' shadows another local; give it another name");
        b.x.c.note(prev.span, "the other one is here");
    } else if (own_symbol(b.x.c, name)) |s| {
        if (s.kind != .builtin_module) rep(b, "S003", span, $"'{name}' shadows a declaration of this module; give it another name");
    }
    b.names.push(b.al(), .{ .name, .local = l }).!;
    return l;
}

// ---------------------------------------------------------------- 语句

// 一串语句：走不到的（return / break / continue / unreachable 后面的）警告一次（S104），照样查。
// 编译期就知道条件的 if / switch 走到的那支走不下去（if (#type_kind(T) != .int) return 1;）时，后面的在这个实例 / 平台上不查也不生成
// （同 Zig；别的实例、平台上走得到，所以也不报 S104）：同不查的那支，里面用到的名字记成用过、给 LSP 试着查一遍
pub fn push_stmts(b: *Body, blk: *hir.Block, stmts: []*ast.Node) void {
    var dead = false;
    for s, k in stmts, [0..) {
        if (!dead and blk.stmts.items.len != 0 and diverges(blk.stmts.items[^1])) {
            warn(b, "S104", s.span, $"this code is never reached");
            dead = true;
        }
        if (s.data == .builtin_call and s.data.builtin_call.name == "coro_on_close") {
            register_close(b, blk, s, stmts);
            continue;
        }
        const h = stmt(b, s) ?? continue;
        blk.stmts.push(b.al(), h).!;
        if (k + 1 < stmts.len and !diverges(h) and diverges_here(h)) {
            skip_stmts(b, stmts[k + 1 ..]);
            note_release_hints(b, stmts[0 .. k + 1]);
            return;
        }
    }
    note_release_hints(b, stmts); // 块里声明的变量还在作用域里
}

// 仅在协程函数体的最外层登记。先算出闭包并存进帧，挂起时的销毁路径和正常出口共用一次调用。
fn register_close(b: *Body, blk: *hir.Block, n: *ast.Node, stmts: []*ast.Node) void {
    const f = b.func;
    if (f == null or !f.!.decl.is_async or b.paste != null or f.!.decl.body == null or
        f.!.decl.body.!.data != .block or f.!.decl.body.!.data.block.stmts.ptr != stmts.ptr)
    {
        rep(b, "S013", n.span, $"#coro_on_close must be a direct statement in an async function body");
        return;
    }
    const args = n.data.builtin_call.args;
    if (args.len != 1) {
        rep(b, "S010", n.span, $"#coro_on_close takes one callback of type 'Fn() void'");
        return;
    }
    const tt = b.tt();
    const sig = tt.function(&.{}, tt.void_t);
    const ty = tt.closure(sig);
    const callback = expr(b, args[0], ty);
    if (is_err(callback.ty)) return;
    // 只有已登记的回调直接释放捕获的资源，才替外层记一次释放。
    const closure = if (callback.data == .stmt_expr) callback.data.stmt_expr.value ?? callback else callback;
    if (closure.data == .make_closure and args[0].data == .lambda) {
        if (args[0].data.lambda.body) |action| {
            for local in closure.data.make_closure.func.captured {
                if (close_release(b, action, local.name) != null) local.released = true;
            }
        }
    }
    const saved = hidden_local(b, "__on_close", ty, n.span);
    blk.stmts.push(b.al(), var_stmt(b, n.span, saved, callback)).!;
    const cv = mem.create(b.al(), hir.CallValue).!;
    cv.* = .{ .callee = local_ref(b, saved, n.span), .args = &.{}, .closure = true, .lowered = with_ctx(b, sig) };
    const invoke = mk(b, tt.void_t, n.span, .{ .call_value = cv });
    blk.stmts.push(b.al(), st(b, n.span, .{ .scope_exit = .{ .action = st(b, n.span, .{ .expr = invoke }) } })).!;
}

// 编译期就知道走不到、不查的代码（编译期的 if 没走的那支、走到的那支走不下去以后的语句、编译期的 switch 没走到的分支）：
// 里面用到的名字记成用过，给 LSP 试着查一遍（着色、跳转）
fn skip_node(b: *Body, n: *ast.Node) void {
    mark_used_in(b, n);
    shadow_check(b, n);
}

// 一串语句包成一个块一起（前面声明的后面用得到）
fn skip_stmts(b: *Body, stmts: []*ast.Node) void {
    const n = mem.create(b.al(), ast.Node).!;
    n.* = .{ .span = .{ .begin = stmts[0].span.begin, .end = stmts[^1].span.end }, .data = .{ .block = .{ .stmts } } };
    skip_node(b, n);
}

pub fn block(b: *Body, n: *ast.Node, stmts: []*ast.Node) *hir.Block {
    const blk = new_block(b, n.span);
    b.push_scope();
    push_stmts(b, blk, stmts);
    b.pop_scope();
    return blk;
}

// ---------------------------------------------------------------- 分支的提示（#branch_hint，syntax.md 第 11 节）

// 分支体的第一句是 #branch_hint(.likely / .unlikely / .cold / .unpredictable)：认下这句（查体时不再报放错了地方），给出提示。
// 实参不对的在查那句时报（builtins.bsl），这里当没有
pub fn branch_hint(b: *Body, body: ?*ast.Node) hir.Hint {
    const n = body ?? return .none;
    if (n.data != .block or n.data.block.stmts.len == 0) return .none;
    const first = n.data.block.stmts[0];
    if (first.data != .builtin_call or !(first.data.builtin_call.name == "branch_hint")) return .none;
    b.branch_hints.push(b.al(), first).!;
    return hint_named(first.data.builtin_call.args);
}

pub fn hint_named(args: []*ast.Node) hir.Hint {
    if (args.len != 1 or args[0].data != .enum_lit) return .none;
    const s = args[0].data.enum_lit;
    if (s == "likely") return .likely;
    if (s == "unlikely") return .unlikely;
    if (s == "cold") return .cold;
    if (s == "unpredictable") return .unpredictable;
    return .none;
}

// cold 的一边走到的概率：同检查失败的分支（1 : 2^20 - 1，emit.bsl）；unlikely 是 llvm.expect 的 1 : 2000
const cold_odds: f64 = 1.0 - 1.0 / 1048576.0;

// 两边的提示换算到条件上：unpredictable 包成 #unpredictable（生成时跳转标 !unpredictable），别的是 llvm.expect（cold 带概率）
pub fn hinted(b: *Body, cond: *hir.Expr, then_hint: hir.Hint, else_hint: hir.Hint, at: ast.Span) *hir.Expr {
    if (then_hint == .none and else_hint == .none) return cond;
    const tt = b.tt();
    if (then_hint == .unpredictable or else_hint == .unpredictable) return intrinsic(b, tt.bool_t, at, .unpredictable, &.{cond});
    const up = then_hint == .likely or else_hint == .unlikely or else_hint == .cold; // 条件多半成立
    const down = then_hint == .unlikely or then_hint == .cold or else_hint == .likely;
    if (up and down) {
        rep(b, "S002", at, $"the branch hints of the two sides say opposite things");
        return cond;
    }
    const want = mk(b, tt.bool_t, at, .{ .bool_ = up });
    if (then_hint != .cold and else_hint != .cold) return intrinsic(b, tt.bool_t, at, .expect, &.{ cond, want });
    return intrinsic(b, tt.bool_t, at, .expect, &.{ cond, want, mk(b, tt.f64_t(), at, .{ .float = cold_odds }) });
}

// if / while 的体：块，或者一条语句（放进自己的作用域）
pub fn branch(b: *Body, n: *ast.Node) *hir.Stmt {
    if (n.data == .block) return st(b, n.span, .{ .block = block(b, n, n.data.block.stmts) });
    b.push_scope();
    const s = stmt(b, n);
    b.pop_scope();
    return s ?? st(b, n.span, .{ .block = new_block(b, n.span) });
}

pub fn stmt(b: *Body, n: *ast.Node) ?*hir.Stmt {
    if (b.masks.items.len > 0) { // #where 的块里：只收给向量的赋值、局部常量和套着的 #where
        const ok = n.data == .assign or n.data == .var_decl or (n.data == .builtin_call and n.data.builtin_call.name == "where");
        if (!ok) {
            rep(b, "S002", n.span, $"inside '#where' go assignments to vectors, local constants and another '#where' (every lane runs; control flow would leave some lanes behind)");
            return null;
        }
    }
    switch (n.data) {
        .var_decl => |v| return local_var(b, n, v),
        .assign => |a| return assign(b, n, a),
        .block => |blk| return st(b, n.span, .{ .block = block(b, n, blk.stmts) }),
        .defer_stmt => |d| return defer_stmt(b, n, d),
        .if_expr => |i| {
            if (i.capture != null or i.else_capture != null) return if_capture(b, n, i);
            const then_hint = branch_hint(b, i.then); // 先认下两边的 #branch_hint（编译期就知道走哪支时也要：查那支时不报）
            const else_hint = branch_hint(b, i.otherwise);
            const cond = expr(b, i.cond, b.tt().bool_t);
            const k = ct_value(b, cond);
            if (k.data == .bool_) { // 条件编译期就知道（f.type == i32、常量）：只查走得到的那支；包在 if (true) 里，后面的语句不算走不到（S104），
                // 走到的那支走不下去时后面的不查（push_stmts）
                const yes = k.data.bool_;
                const other: ?*ast.Node = if (yes) i.otherwise else i.then;
                if (other != null) skip_node(b, other); // 不查的那支（别的平台的代码）里用到的不算没用过
                const taken: ?*ast.Node = if (yes) i.then else i.otherwise;
                const s = if (taken != null) branch(b, taken) else null;
                const always = mk(b, b.tt().bool_t, n.span, .{ .bool_ = true });
                return st(b, n.span, .{ .if_ = .{ .cond = always, .then = s ?? st(b, n.span, .{ .block = new_block(b, n.span) }), .otherwise = null } });
            }
            b.runtime_depth += 1; // 运行时才知道走哪支
            const saved = b.facts.items.len;
            b.assume_choice(cond, true);
            const then = branch(b, i.then);
            b.facts.items = b.facts.items[0..saved];
            b.assume_choice(cond, false);
            const otherwise: ?*hir.Stmt = if (i.otherwise) |o| branch(b, o) else null;
            if (!diverges(then)) {
                b.facts.items = b.facts.items[0..saved];
                if (otherwise != null and diverges(otherwise.!)) b.assume_choice(cond, true);
            }
            const exit_value: ?*hir.Stmt = st(b, n.span, .{ .if_ = .{ .cond = hinted(b, cond, then_hint, else_hint, i.cond.span), .then, .otherwise } });
            b.runtime_depth -= 1;
            return exit_value;
        },
        .while_loop => |w| return while_loop(b, n, w),
        .return_expr => |value| return return_stmt(b, n, value),
        .throw_expr => |value| return throw_stmt(b, n, value),
        .break_expr => |label| {
            const l = find_loop(b, label, n.span, true) ?? return null;
            l.used_break = true;
            return st(b, n.span, .{ .break_ = .{ .target = l.w } });
        },
        .continue_expr => |cn| {
            const l = find_loop(b, cn.label, n.span, false) ?? return null;
            if (l.dispatch) |cur| { // continue :sw 值：带标签的 switch 再分派一次
                const v = cn.value;
                if (v == null) {
                    rep(b, "S013", n.span, $"'continue :{cn.label}' takes the value to switch on next: 'continue :{cn.label} .next'");
                    return null;
                }
                const blk = new_block(b, n.span);
                blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, cur, n.span), .rhs = expr(b, v, cur.ty) } })).!;
                blk.stmts.push(b.al(), st(b, n.span, .{ .continue_ = l.w })).!;
                return st(b, n.span, .{ .block = blk });
            }
            if (cn.value) |v| {
                rep(b, "S002", v.span, $"only a labeled switch takes a value with 'continue' ('sw: switch (x) {{ … continue :sw y; }}')");
                return null;
            }
            if (l.iter) |it| { // 反射循环：跳出这一遍
                l.used_cont = true;
                return st(b, n.span, .{ .break_ = .{ .target = it } });
            }
            if (l.cont) |cw| return st(b, n.span, .{ .continue_ = cw }); // for (查询)：最里层的下一个
            return st(b, n.span, .{ .continue_ = l.w });
        },
        .unreachable_lit => return st(b, n.span, .unreachable_),
        .for_loop => |f| return for_loop(b, n, f),
        .switch_expr => |sw| return switch_lower(b, n, sw, null, false),
        .comptime_expr => |value| {
            if (value.data == .block) {
                if (b.ct_block_depth != 0 or in_type_fn(b)) return st(b, n.span, .{ .block = block(b, value, value.data.block.stmts) }); // 已经在编译期跑了
                return comptime_block(b, value, n.span);
            }
            return expr_stmt(b, check(b, n, null), n.span); // comptime f(…);
        },
        .yield_expr => |value| { // yield x：只在生成器里（不在 comptime、fn 贴进来的体、lambda 里）
            const yt = (if (b.func) |f| f.yields else null);
            if (yt == null) {
                rep(b, "S013", n.span, $"'yield' is only inside an async fn that returns a generator 'co.Gen(T)' or a stream 'co.Stream(T)'");
                return null;
            }
            if (b.ct_block_depth > 0) rep(b, "S013", n.span, $"'yield' can't be inside a 'comptime {{ … }}' block");
            if (b.paste != null) rep(b, "S013", n.span, $"'yield' can't be inside a specialized function's body (it would suspend the caller)");
            return st(b, n.span, .{ .yield_ = expr(b, value, yt) });
        },
        .unsupported => |what| {
            b.x.c.unsupported(b.at(n.span), what);
            return null;
        },
        .error_node => return null,
        else => return expr_stmt(b, check(b, n, null), n.span),
    }
}

pub fn new_while(b: *Body) *hir.While {
    const w = mem.create(b.al(), hir.While).!;
    w.* = .{};
    return w;
}

fn find_loop(b: *Body, label: []const u8, span: ast.Span, is_break: bool) ?*Loop {
    const word = if (is_break) "break" else "continue";
    var i = b.loops.items.len;
    while (i > b.loop_floor) {
        i -= 1;
        const l = &b.loops.items[i];
        if (label.len == 0 and l.dispatch != null) continue; // 不带标签的只认循环
        if (label.len != 0 and l.label != label) continue;
        return l;
    }
    if (label.len == 0) rep(b, "S013", span, $"'{word}' outside a loop") else rep(b, "S013", span, $"unknown label '{label}'");
    return null;
}

fn while_loop(b: *Body, n: *ast.Node, w: *ast.While) ?*hir.Stmt {
    b.forget_assigned(n); // 下一轮回到开头时可能已经赋过
    b.runtime_depth += 1;
    const s = new_while(b);
    loop_attrs(b, s, w.attrs, n.span);
    if (w.capture) |cap| {
        // while (opt) |v| body：每一轮先算一次 opt，没有值就停
        b.loops.push(b.al(), .{ .label = w.label, .w = s }).!;
        const body = new_block(b, w.body.span);
        var payload: ?*hir.Expr = null;
        const subject = if (w.cond.data == .binary and w.cond.data.binary.op == .kw_is) is_binding(b, w.cond, cap, body, &payload) else capture_subject(b, check(b, w.cond, null), w.cond, cap, body, &payload);
        if (subject != null) {
            const no = mk(b, b.tt().bool_t, n.span, .{ .unary = .{ .op = .not, .operand = subject } });
            body.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = no, .then = st(b, n.span, .{ .break_ = .{ .target = s } }), .otherwise = null } })).!;
        }
        const inner = new_block(b, w.body.span);
        b.push_scope();
        bind_capture(b, cap, payload, inner);
        if (w.cont) |c| {
            for decl in inner.stmts.items {
                if (decl.data == .var_ and !decl.data.var_.local.hidden) decl.data.var_.local.step_capture = true;
            }
            s.cont = stmt(b, c);
        }
        if (w.body.data == .block) {
            push_stmts(b, inner, w.body.data.block.stmts);
        } else if (stmt(b, w.body)) |x| {
            inner.stmts.push(b.al(), x).!;
        }
        b.pop_scope();
        body.stmts.push(b.al(), st(b, w.body.span, .{ .block = inner })).!;
        s.body = st(b, w.body.span, .{ .block = body });
        _ = b.loops.pop();
        const outcome: ?*hir.Stmt = st(b, n.span, .{ .while_ = s });
        b.runtime_depth -= 1;
        return outcome;
    }
    var cond = expr(b, w.cond, b.tt().bool_t);
    if (cond.data == .bool_ and cond.data.bool_) {
        s.cond = null; // while (true)：一直转
    } else {
        s.cond = cond;
    }
    b.loops.push(b.al(), .{ .label = w.label, .w = s }).!;
    if (w.cont) |c| {
        b.push_scope();
        s.cont = stmt(b, c);
        b.pop_scope();
    }
    s.body = branch(b, w.body);
    _ = b.loops.pop();
    const outcome: ?*hir.Stmt = st(b, n.span, .{ .while_ = s });
    b.runtime_depth -= 1;
    return outcome;
}

// return; 明确选择 void。null 即使同样没有载荷，也必须写 return null。
pub fn empty_return(b: *Body, ret: *Type, at: ast.Span) ?*hir.Expr {
    if (ret.data == .error_union and ret.data.error_union.payload.data == .void_) return mk(b, ret, at, .{ .err_wrap_ok = null });
    if (ret.data == .union_ and ret.data.union_.choice) {
        if (ret.data.union_.variant_index("void")) |i| return mk(b, ret, at, .{ .union_init = .{ .variant = i as u32, .payload = null } });
    }
    return null;
}

// defer 语句 / errdefer 语句：体登记到现在的作用域，离开时倒着做。体里不能 return、yield，break / continue 只能对体里自己的循环
fn defer_stmt(b: *Body, n: *ast.Node, d: ast.Defer) ?*hir.Stmt {
    if (d.on_error and b.func != null and !can_fail(fn_body_ret(b.func.!))) rep(b, "S002", n.span, $"'errdefer' only runs when the function returns an error, and this one can't");
    if (d.on_error and b.paste != null) rep(b, "S013", n.span, $"'errdefer' isn't possible inside a specialized function's pasted body");
    const floor = b.loop_floor;
    b.loop_floor = b.loops.items.len;
    b.defer_depth += 1;
    if (d.on_error) b.runtime_depth += 1; // 做不做运行时才知道
    const body = branch(b, d.body);
    if (d.on_error) b.runtime_depth -= 1;
    b.defer_depth -= 1;
    b.loop_floor = floor;
    b.live_defers += 1;
    if (d.on_error) b.live_errdefers += 1;
    return st(b, n.span, .{ .scope_exit = .{ .action = body, .on_error = d.on_error } });
}

fn can_fail(ret: *Type) bool {
    return ret.data == .error_union or ret.has_error_branch() or is_err(ret);
}

// throw e：同 return，但值必须是错误（error.名字，或者接住的错误原样再抛）
fn throw_stmt(b: *Body, n: *ast.Node, value: *ast.Node) ?*hir.Stmt {
    // 抛普通枚举的值：换成它的错误编号（throw 一定是抛，即使返回值类型就是这个枚举）
    if (value.data != .error_lit and b.func != null and b.paste == null and can_fail(fn_body_ret(b.func.!))) {
        const e = probe_thrown(b, value);
        if (e != null) return make_return(b, n.span, coerce(b, enum_to_error(b, e, value.span), fn_body_ret(b.func.!)));
    }
    const s = return_stmt(b, n, value) ?? return null;
    if (b.func != null and can_fail(fn_body_ret(b.func.!)) and !is_error_return(s)) rep(b, "S002", value.span, $"'throw' needs an error, like 'throw error.name'; use 'return' for a value");
    return s;
}

// throw 后面写的是“枚举.成员”或者一个枚举类型的变量时，取它的值
fn probe_thrown(b: *Body, value: *ast.Node) ?*hir.Expr {
    if (value.data != .ident and value.data != .field) return null;
    const e = check(b, value, null);
    return if (throwable(e.ty)) e else null;
}

fn is_error_return(s: *hir.Stmt) bool {
    return switch (s.data) {
        .return_ => |r| r.errors == .yes,
        .block => |blk| blk.stmts.items.len > 0 and is_error_return(blk.stmts.items[^1]),
        else => false,
    };
}

fn return_stmt(b: *Body, n: *ast.Node, value: ?*ast.Node) ?*hir.Stmt {
    if (b.defer_depth > 0) rep(b, "S013", n.span, $"'return' can't leave a 'defer' block");
    if (b.ct_block_depth > 0) rep(b, "S013", n.span, $"'return' can't leave a 'comptime {{ … }}' block");
    if (b.paste) |pf| return paste_return(b, pf, n, value); // fn 里的 return：跳出贴进来的代码
    const func = b.func.!;
    if (func.yields != null) { // 生成器、流：return; 是结束（值都是 yield 出来的）
        if (value != null) rep(b, "S002", value.span, $"a generator gives its values with 'yield'; 'return;' (no value) ends it");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    const ret = fn_body_ret(func);
    const v = value;
    if (v == null) {
        if (empty_return(b, ret, n.span)) |ok| return st(b, n.span, .{ .return_ = .{ .value = ok } });
        if (ret.data != .void_ and !is_err(ret)) rep(b, "S002", n.span, $"'{func.display}' returns {tname(b, ret)}; 'return' needs a value");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (ret.data == .void_) {
        rep(b, "S002", v.span, $"'{func.display}' returns void; remove the value");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (v.data == .builtin_call and v.data.builtin_call.name == "tail") return tail_return(b, n, v, v.data.builtin_call);
    return make_return(b, n.span, expr(b, v, ret));
}

// return #tail f(x)：一定是尾调用（LLVM 的 musttail）：被调的收一样的参数、返回一样的类型；
// 放在内存里传的、经 Fn 调的、C 函数不行
fn tail_return(b: *Body, n: *ast.Node, bn: *ast.Node, bc: ast.BuiltinCall) *hir.Stmt {
    const span = n.span;
    if (bc.args.len != 1 or bc.args[0].data != .call) {
        rep(b, "S010", bn.span, $"'#tail' takes a call: 'return #tail f(x);'");
        return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
    }
    const func = b.func.!;
    if (func.decl.is_async) return tail_fail(b, bn, span, "can't bypass coroutine completion");
    if (b.live_defers > 0) return tail_fail(b, bn, span, "can't bypass a 'defer'; use an ordinary return");
    for loop in b.loops.items {
        if (loop.owns_iterator) return tail_fail(b, bn, span, "can't bypass iterator cleanup; use an ordinary return");
    }
    const me_t = func.ty.!;
    const me = me_t.data.function;
    const e = check(b, bc.args[0], me.ret);
    if (is_err(e.ty)) return st(b, span, .{ .return_ = .{ .value = e } });
    const is_call = e.data == .call;
    const is_cv = e.data == .call_value;
    if (is_cv and e.data.call_value.closure) return tail_fail(b, bn, span, "can't go through an 'Fn' value: calling it passes its context first, so it never matches this function's parameters (use a '*fn', e.g. a dispatch table of '*fn')");
    if ((!is_call and !is_cv) or (is_call and e.data.call.callee.is_extern)) return tail_fail(b, bn, span, "calls a basalt function directly or through a '*fn' (not a C function or an interface method)");
    // powerpc64le（ELFv2）：只有共用一个 TOC 的直接调用（同一个模块里的函数）变得成跳转——经 *fn 的、别的模块里的，调完要恢复调用方的 TOC（r2），
    // LLVM 做不了 musttail 会在生成时整个崩掉；在这里就报（2026-12-14）
    if (!b.x.c.w.opts.target.musttail()) {
        rep(b, "S033", bn.span, $"'#tail' isn't possible on {b.x.c.w.opts.target.arch_name()}: LLVM doesn't do guaranteed tail calls there");
        return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
    }
    if (b.x.c.w.opts.target.arch == .powerpc64le) {
        const why: ?[]const u8 = if (is_cv and !b.x.c.w.opts.target.indirect_musttail()) "through a '*fn'" else if (is_call and hir.emit_unit(e.data.call.callee) != hir.emit_unit(func)) "to a function in another module" else null;
        if (why != null) {
            rep(b, "S033", bn.span, $"'#tail' {why} isn't possible on powerpc64le: the caller has to restore its TOC (r2) after such a call, so it can't become a jump");
            return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
        }
    }
    const it_t = if (is_call) e.data.call.callee.ty.! else e.data.call_value.lowered;
    const it = it_t.data.function;
    var same = it.ret == me.ret and it.params.len == me.params.len;
    if (same) {
        for p, i in me.params, [0..) { same = same and it.params[i] == p; }
    }
    if (!same) return tail_fail(b, bn, span, fmt.alloc_print(b.al(), $"needs the callee to take and return the same types as '{func.display}' ({tname(b, me_t)}), found {tname(b, it_t)}").!);
    for p in me.params {
        if (in_memory(p)) return tail_fail(b, bn, span, fmt.alloc_print(b.al(), $"can't pass {tname(b, p)}: it goes by address into the caller's frame; pass a pointer").!);
    }
    if (in_memory(me.ret)) return tail_fail(b, bn, span, fmt.alloc_print(b.al(), $"can't return {tname(b, me.ret)}: it goes through the caller's memory").!);
    if (is_cv) { // 经 *fn：C 的约定，只认两边传法一样的标量
        for p in me.params {
            if (!c_plain(p)) return tail_fail(b, bn, span, fmt.alloc_print(b.al(), $"through a '*fn' can only pass scalars that C passes the same way (32- or 64-bit integers, floats, pointers, enums over those), found {tname(b, p)}").!);
        }
        if (!c_plain(me.ret)) return tail_fail(b, bn, span, fmt.alloc_print(b.al(), $"through a '*fn' can only return a scalar that C returns the same way, found {tname(b, me.ret)}").!);
    }
    if (b.paste != null) return tail_fail(b, bn, span, "doesn't apply inside a specialized function's pasted body");
    if (is_cv) e.data.call_value.tail = true else e.data.call.tail = true;
    return st(b, span, .{ .return_ = .{ .value = e } });
}

fn tail_fail(b: *Body, bn: *ast.Node, span: ast.Span, why: []const u8) *hir.Stmt {
    rep(b, "S011", bn.span, $"'#tail' {why}");
    return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
}

// 放在内存里传的：结构体（packed struct 是整数）、数组、联合、里面不是标量的 ?T / E!T
fn in_memory(t: *Type) bool {
    return switch (t.data) {
        .struct_ => |s| s.backing == null,
        .array, .union_ => true,
        .optional => |e| e.data != .pointer and (e.data == .struct_ or e.data == .array or e.data == .union_),
        .error_union => |u| u.payload.data == .struct_ or u.payload.data == .array or u.payload.data == .union_,
        else => false,
    };
}

// C 和 basalt 传法一样的标量
fn c_plain(t0: *Type) bool {
    var t = t0;
    if (t.data == .void_ or t.is_float() or t.data == .pointer) return true;
    if (t.data == .optional) return t.data.optional.data == .pointer;
    if (t.data == .enum_) t = t.data.enum_.tag.!;
    return t.is_int() and (t.data.int.bits == 32 or t.data.int.bits == 64);
}

// 常量错误开启新路径。错误处理分支中的重新映射沿用被处理错误的来源。
fn trace_origin(v: *hir.Expr) ?bool {
    if (v.data == .err_wrap_err) {
        var code = v.data.err_wrap_err;
        while (code.data == .cast) code = code.data.cast.value;
        return code.data == .error_const;
    }
    var code = v;
    if (v.data == .union_init and v.ty.data == .union_ and v.ty.data.union_.choice) {
        code = v.data.union_init.payload ?? return null;
    }
    if (code.ty.error_base == null) return null;
    if (code.data == .int) return true;
    if (code.data == .local or code.data == .payload) return false;
    return null;
}

pub fn make_return(b: *Body, span: ast.Span, v: *hir.Expr) *hir.Stmt {
    check_escape(b, v, span, null);
    if (trace_origin(v)) |begin| {
        const blk = new_block(b, span);
        blk.stmts.push(b.al(), st(b, span, .{ .err_trace = begin and b.catch_depth == 0 })).!;
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = v, .errors = .yes } })).!;
        return st(b, span, .{ .block = blk });
    }
    // 直接转交调用或已保存的结果时，先求值，再检查实际标签。成功和 null 都不记录。
    const forwards = v.data != .err_wrap_ok and v.data != .union_init and v.data != .undef and
        (v.ty.data == .error_union or v.ty.has_error_branch());
    if (forwards and (!b.x.c.w.opts.release or b.live_errdefers > 0)) {
        const blk = new_block(b, span);
        const saved = hidden_local(b, "__returned", v.ty, span);
        blk.stmts.push(b.al(), var_stmt(b, span, saved, v)).!;
        const ref = local_ref(b, saved, span);
        const failed = failure_test(b, ref);
        if (!b.x.c.w.opts.release) {
            const append = st(b, span, .{ .err_trace = false });
            blk.stmts.push(b.al(), st(b, span, .{ .if_ = .{ .cond = failed, .then = append, .otherwise = null } })).!;
        }
        const errors: hir.ErrExit = if (b.live_errdefers > 0) .{ .when = failure_test(b, ref) } else .no;
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = ref, .errors } })).!;
        return st(b, span, .{ .block = blk });
    }
    return st(b, span, .{ .return_ = .{ .value = v } });
}

fn expr_stmt(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Stmt {
    if (e.ty.has_error_branch()) {
        rep(b, "S002", span, $"the error result of {tname(b, e.ty)} is ignored; use 'switch', 'if ... is ...' or 'return'");
        return st(b, span, .{ .expr = e });
    }
    switch (e.ty.data) {
        .error_union => rep(b, "S002", span, $"the error of this call is ignored: handle it with 'catch' or 'if ... else |err|'"),
        .void_, .noreturn, .error_ => {},
        else => {
            if (e.data == .call) {
                const callee = e.data.call.callee;
                if (resource_type(e.ty)) {
                    warn(b, "S113", span, $"'{callee.display}' returns a {tname(b, e.ty)}, which has a 'deinit'; ignoring it leaks it: bind it with 'var' and call 'deinit' when done");
                } else {
                    warn(b, "S101", span, $"the return value of '{callee.display}' ({tname(b, e.ty)}) is not used; write '_ = …' to discard it");
                    fix(b, "discard the value with '_ = '", .{ .begin = span.begin, .end = span.begin }, "_ = ");
                }
            } else {
                rep(b, "S002", span, $"the value ({tname(b, e.ty)}) is not used; write '_ = …' to discard it");
                fix(b, "discard the value with '_ = '", .{ .begin = span.begin, .end = span.begin }, "_ = ");
            }
        },
    }
    return st(b, span, .{ .expr = e });
}

pub fn resource_type(t: *Type) bool {
    const nd = t.named() ?? return false;
    return nd.methods.contains("deinit");
}

fn local_var(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    if (v.pattern != null) return destructure_var(b, n, v);
    if (v.is_comptime and !in_type_fn(b) and b.ct_block_depth == 0) return comptime_local(b, n, v); // 类型函数、comptime { … } 里就是普通的变量（都在编译期跑）
    var t: ?*Type = if (v.ty) |tn| resolve_type(b.ctx(), tn) else null;
    var init: ?*hir.Expr = null;
    if (v.value) |value| {
        if (value.data == .undefined_lit) {
            if (t == null) rep(b, "S006", value.span, $"'undefined' needs a type: write 'var x: T = undefined;'");
        } else if (v.is_const and t == null and is_type_decl_node(value)) {
            // const Local = struct { … };：函数里声明的类型，同局部的类型别名（不生成变量，当类型、当值用都是它）
            const f = b.func;
            const symbol = if (f != null) fmt.alloc_print(b.al(), $"{f.symbol}.{v.name}").! else v.name;
            const lt = local_type(b.ctx(), value, v.name, symbol, v.name_span);
            const l = declare_local(b, v.name, v.name_span, b.tt().meta_t, false);
            b.ct_values.put(b.al(), l, type_value(b, lt, value.span)).!;
            return st(b, n.span, .{ .block = new_block(b, n.span) });
        } else {
            const e = expr(b, value, t);
            init = e;
            if (t == null) {
                var it = e.ty;
                if (it.is_untyped() and v.is_const) { // const n = 4;：不生成变量，用到的地方直接是这个常量
                    if (e.data == .int or e.data == .rat) {
                        const l = declare_local(b, v.name, v.name_span, it, false);
                        b.ct_values.put(b.al(), l, e).!;
                        return st(b, n.span, .{ .block = new_block(b, n.span) });
                    }
                }
                // const W = #Int(.unsigned, 2 * #bits(T));：局部的类型别名，同上不生成变量，当类型、当值用都是这个类型（自己定的，十进制的实现要）
                if (it.data == .meta and v.is_const and !in_type_fn(b)) {
                    const k = ct_known(e);
                    if (k.data == .type_value) {
                        const l = declare_local(b, v.name, v.name_span, it, false);
                        b.ct_values.put(b.al(), l, k).!;
                        return st(b, n.span, .{ .block = new_block(b, n.span) });
                    }
                }
                if (it.is_untyped()) {
                    if (v.is_const) {
                        rep(b, "S006", value.span, $"this constant isn't known when compiling, so it needs a type: 'const {v.name}: i32 = …'");
                    } else {
                        rep(b, "S006", value.span, $"this literal has no type to land on; write it: 'var {v.name}: i32 = …'");
                    }
                    it = b.tt().error_t;
                }
                t = it;
            }
        }
    } else {
        rep(b, "S019", v.name_span, $"a local needs an initial value (write '= undefined' to leave it uninitialized)");
    }
    var ty = t ?? b.tt().error_t;
    if (ty.data == .void_ or ty.data == .noreturn) {
        rep(b, "S002", v.name_span, $"a variable can't have type {tname(b, ty)}");
        ty = b.tt().error_t;
    }
    if (types.comptime_only(ty) and !in_type_fn(b)) { // 类型、#fields 的项：类型函数以外不能存进变量
        rep(b, "S019", v.name_span, $"'{v.name}' would hold {tname(b, ty)}, which only exists at compile time: use it where it's written (e.g. 'for f in #fields(T)')");
        ty = b.tt().error_t;
    }
    const l = declare_local(b, v.name, v.name_span, ty, !v.is_const);
    if (v.ty == null) code_index.index_hint(b.x.c, b.at(v.name_span), ty); // LSP 的行内提示：推出来的类型
    for a in v.attrs {
        if (a.name == "align") l.align = attr_align(b.x, a) else other_attr(b.x.c, a, "a local variable");
    }
    if (resource_type(ty)) {
        if (copied_from(init)) |from| { // 复制了别处的资源：还归原来的地方管，这里放了就放了两次
            warn(b, "S112", v.name_span, $"'{v.name}' is a copy of a {tname(b, ty)} that still belongs to {from}: don't release it here (it would be released twice); look at it through a pointer ('&…'), or clone it to own a copy");
        } else {
            b.owned.push(b.al(), l).!; // S106 要看它释放了没有
        }
    }
    if (v.is_const and init != null) { // const plan = comptime …、const b = 1 << k（k 是 反射循环 的下标）：编译期也能读
        const k = ct_value(b, init.!); // 常量和由它们不调函数算出来的折成常量；算不了的原样（运行时才知道）
        if (is_constant(k)) b.const_inits.put(b.al(), l, k).!;
    }
    if (init) |e| l.points_to = escaping_local(e); // const p = &x; return p;（S031）
    return st(b, n.span, .{ .var_ = .{ .local = l, .init } });
}

pub fn compound_op(k: Tok) ?hir.BinOp {
    return switch (k) {
        .plus_eq => .add,
        .minus_eq => .sub,
        .star_eq => .mul,
        .slash_eq => .div,
        .percent_eq => .rem,
        .plus_percent_eq => .add_wrap,
        .minus_percent_eq => .sub_wrap,
        .star_percent_eq => .mul_wrap,
        .plus_pipe_eq => .add_sat,
        .minus_pipe_eq => .sub_sat,
        .star_pipe_eq => .mul_sat,
        .shl_pipe_eq => .shl_sat,
        .amp_eq => .band,
        .pipe_eq => .bor,
        .caret_eq => .bxor,
        .shl_eq => .shl,
        .shr_eq => .shr,
        else => null,
    };
}

// 一眼看得出不是 null 的值：赋给判过空的变量以后它还是非空
fn surely_present(n: *const ast.Node) bool {
    if (n.data == .int_lit or n.data == .float_lit or n.data == .string_lit or n.data == .istring) return true;
    if (n.data != .binary) return false;
    const op = n.data.binary.op;
    return op != .kw_orelse and op != .kw_catch;
}

fn assigned_names(a: mem.Allocator, n: *ast.Node, out: *List([]const u8)) void {
    var all: List(*ast.Node) = .{};
    defer all.deinit(a);
    ast.walk(a, n, &all).!;
    for x in all.items {
        if (x.data != .assign) continue;
        const s = x.data.assign;
        if (s.op != .eq or surely_present(s.rhs)) continue;
        if (s.lhs.data == .ident) out.push(a, s.lhs.data.ident).!;
        if (s.lhs.data == .anon_init) {
            var parts: List(*ast.Node) = .{};
            defer parts.deinit(a);
            ast.walk(a, s.lhs, &parts).!;
            for p in parts.items {
                if (p.data == .ident) out.push(a, p.data.ident).!;
            }
        }
    }
}

fn assign(b: *Body, n: *ast.Node, a: ast.Assign) ?*hir.Stmt {
    if (a.lhs.data == .anon_init and a.op == .eq) return destructure_assign(b, n, a);
    if (ct_var_of(b, a.lhs)) |cv| return comptime_assign(b, n, a, cv);
    if (a.lhs.data == .ident and a.lhs.data.ident == "_" and a.op == .eq) {
        var e = check(b, a.rhs, null);
        if (e.ty.has_error_branch()) {
            rep(b, "S002", a.rhs.span, $"cannot discard {tname(b, e.ty)} with '_ =': handle the error branch or return the result");
        } else if (e.ty.data == .error_union) {
            rep(b, "S002", a.rhs.span, $"cannot discard {tname(b, e.ty)} with '_ =': handle the error with 'catch' or 'if ... else |err|'");
        }
        if (resource_type(e.ty) and copied_from(e) == null) {
            warn(b, "S113", a.rhs.span, $"this {tname(b, e.ty)} has a 'deinit', and '_ =' drops it without releasing it (a leak): bind it with 'var' and call 'deinit' when done");
        }
        if (e.ty.is_untyped()) e = mk(b, b.tt().void_t, a.rhs.span, .undef); // 丢掉一个字面量：什么都不用算
        return st(b, n.span, .{ .expr = e });
    }
    // 整个赋值要的是变量本身（判过空也不缩小）；复合赋值改的是载荷
    const lhs = if (a.op == .eq) check_optional(b, a.lhs) else check(b, a.lhs, null);
    if (lhs.data == .local) lhs.data.local.reassigned = true;
    if (b.bit_fields.get(lhs)) |bf| return bit_assign(b, n, a, bf); // f.level = 3、m.alt = true
    if (!is_err(lhs.ty)) {
        if (!is_place(lhs)) {
            rep(b, "S009", a.lhs.span, $"can't assign to this: only variables, fields and elements can be assigned");
        } else if (!is_mutable(lhs)) {
            rep(b, "S009", a.lhs.span, $"can't assign through a constant (declare it with 'var', or use a *T pointer)");
        }
    }
    if (b.masks.items.len > 0 and !is_err(lhs.ty)) return masked_assign(b, n, a, lhs);
    if (a.op == .eq) {
        const rhs = expr(b, a.rhs, lhs.ty);
        b.forget_assigned(n);
        check_escape(b, rhs, a.rhs.span, lhs); // 存进全局、经指针参数能到的地方（别的地方 escape_key 是空的，不管）
        if (lhs.data == .local) lhs.data.local.points_to = escaping_local(rhs); // 最后一次赋值指着谁
        return st(b, n.span, .{ .assign = .{ .lhs, .rhs } });
    }
    if (lhs.ty.named() != null) {
        const tok = tok_text(a.op);
        const in_place = fmt.alloc_print(b.al(), $"operator{tok}").!;
        const bin_name = fmt.alloc_print(b.al(), $"operator{tok[0 .. ^1]}").!;
        if (op_type(lhs.ty, &.{ in_place, bin_name })) |t| return op_assign(b, n, a, lhs, t); // a += b：operator+= 或者 a = a + b
    }
    if (lhs.ty.data == .vector) { // v += w、v *= 2.0：同 v = v + w（标量广播）；矩阵乘矩阵要写 m = m * n
        const vop = compound_op(a.op).!; // 解析器只给这几种复合赋值
        const bin = vector_binary(b, vop, lhs, check(b, a.rhs, lhs.ty), n.span, n.span);
        if (bin.data != .binary) {
            if (!is_err(bin.ty)) rep(b, "S002", n.span, $"'*=' on a matrix only scales it; write 'm = m * n' for a matrix product");
            return null;
        }
        return st(b, n.span, .{ .compound_assign = .{ .op = vop, .lhs, .rhs = bin.data.binary.rhs } });
    }
    const op = compound_op(a.op).!;
    if (flags_enum(lhs.ty)) { // x |= .ctrl：位标志只有 | & ^
        if (op != .bor and op != .band and op != .bxor) {
            rep(b, "S002", n.span, $"'{tok_text(a.op)}' doesn't apply to flags (use |= &= ^=)");
            return null;
        }
        return st(b, n.span, .{ .compound_assign = .{ .op, .lhs, .rhs = expr(b, a.rhs, lhs.ty) } });
    }
    var rhs: *hir.Expr = undefined;
    if (lhs.ty.data == .pointer and lhs.ty.data.pointer.many and (op == .add or op == .sub)) {
        rhs = pointer_offset(b, a.rhs);
    } else if (op == .shl or op == .shr or op == .shl_sat) {
        rhs = shift_amount(b, check(b, a.rhs, null), lhs.ty, op == .shl_sat);
    } else {
        rhs = expr(b, a.rhs, lhs.ty);
        if (!arith_ok(b, op, lhs.ty, n.span)) return null;
    }
    return st(b, n.span, .{ .compound_assign = .{ .op, .lhs, .rhs } });
}

// 能不能赋值、取地址：局部变量、全局变量、字段、元素、解引用、联合的载荷、可选的值（可以为空的指针的不是）
pub fn is_place(e: *hir.Expr) bool {
    return switch (e.data) {
        .local, .global, .deref => true,
        .field => |f| is_place(f.base) or f.base.ty.data == .pointer,
        .payload => |p| is_place(p.base),
        .opt_value => |o| o.opt.ty.data.optional.data != .pointer and is_place(o.opt),
        .index => |ix| !types.elems_inline(ix.base.ty) or is_place(ix.base),
        else => false,
    };
}

pub fn is_mutable(e: *hir.Expr) bool {
    return switch (e.data) {
        .local => |l| l.is_mut,
        .global => |g| g.is_mut,
        .deref => |p| !p.ty.data.pointer.is_const,
        .field => |f| if (f.base.ty.data == .pointer) !f.base.ty.data.pointer.is_const else is_mutable(f.base),
        .payload => |p| is_mutable(p.base),
        .opt_value => |o| is_mutable(o.opt),
        .index => |ix| switch (ix.base.ty.data) {
            .slice => |s| !s.is_const,
            .pointer => |p| !p.is_const,
            .gpu_buffer => |g| g.writable, // gpu.Buffer(T) 只读、gpu.RwBuffer(T) 能写
            else => is_mutable(ix.base),
        },
        else => false,
    };
}

// 走得到下一句吗（S104）：break / continue 也算走不下去
pub fn diverges(s: *const hir.Stmt) bool {
    return diverges_in(s, false);
}

// 只在这个实例 / 平台上走不下去的也算：编译期就知道条件的 if、switch（查的时候换成了 if (true) { 走到的那支 }）走到的那支走不下去
fn diverges_here(s: *const hir.Stmt) bool {
    return diverges_in(s, true);
}

fn diverges_in(s: *const hir.Stmt, here: bool) bool {
    switch (s.data) {
        .break_, .continue_ => return true,
        .block => |blk| {
            for x in blk.stmts.items {
                if (diverges_in(x, here)) return true;
            }
            return false;
        },
        .if_ => |i| {
            if (i.otherwise == null) return here and i.cond.data == .bool_ and i.cond.data.bool_ and diverges_in(i.then, here);
            return diverges_in(i.then, here) and diverges_in(i.otherwise.!, here);
        },
        .switch_ => |w| {
            for c in w.cases {
                if (!diverges_in(c.body.!, here)) return false;
            }
            return w.otherwise == null or diverges_in(w.otherwise.!, here);
        },
        else => return terminates(s),
    }
}

// 函数一定走不到末尾：return、unreachable、调 noreturn、两边都走不到末尾的 if、一直转又不 break 的 while
pub fn terminates(s: *const hir.Stmt) bool {
    switch (s.data) {
        .return_, .unreachable_ => return true,
        .block => |blk| {
            for x in blk.stmts.items {
                if (terminates(x)) return true;
            }
            return false;
        },
        .if_ => |i| {
            if (i.cond.data == .bool_ and i.cond.data.bool_) return terminates(i.then);
            return i.otherwise != null and terminates(i.then) and terminates(i.otherwise.!);
        },
        .while_ => |w| {
            if (w.once) return terminates(w.body.!) and !has_break(w.body.!, w);
            return w.cond == null and !has_break(w.body.!, w);
        },
        .expr => |e| return e.ty.data == .noreturn,
        .switch_ => |w| { // 没有 else 时穷尽过（检查过）：每个分支都走不到末尾就走不到
            for c in w.cases {
                if (!terminates(c.body.!)) return false;
            }
            return w.otherwise == null or terminates(w.otherwise.!);
        },
        else => return false,
    }
}

fn has_break(s: *const hir.Stmt, target: *const hir.While) bool {
    return switch (s.data) {
        .break_ => |br| br.target == target,
        .block => |blk| {
            for x in blk.stmts.items {
                if (has_break(x, target)) return true;
            }
            return false;
        },
        .if_ => |i| has_break(i.then, target) or (i.otherwise != null and has_break(i.otherwise.!, target)),
        .while_ => |w| has_break(w.body.!, target) or (w.cont != null and has_break(w.cont.!, target)),
        .switch_ => |w| {
            for c in w.cases {
                if (has_break(c.body.!, target)) return true;
            }
            return w.otherwise != null and has_break(w.otherwise.!, target);
        },
        // 表达式里的 break（i + (x orelse break)、f(y catch break)）：break 在某一支的语句块里，那一支可能套在别的表达式里
        .expr => |e| has_break_in(e, target),
        .var_ => |v| v.init != null and has_break_in(v.init.!, target),
        .assign => |a| has_break_in(a.rhs, target),
        else => false,
    };
}

fn has_break_in(e: *hir.Expr, target: *const hir.While) bool {
    if (e.data == .stmt_expr) {
        for s in e.data.stmt_expr.body.stmts.items {
            if (has_break(s, target)) return true;
        }
    }
    var found = false;
    hir.each_child(e, |c| => {
        found = found or has_break_in(c, target);
    });
    return found;
}

// ---------------------------------------------------------------- 资源（safety.md 第 3 节）：有 deinit 的局部变量要放，或者整个交出去

// 值是不是从别处复制来的（还归那里管）：字段、元素、*p、联合的载荷、全局变量；别的局部变量（var b = a;）多半是交给 b，不算
fn copied_from(e0: ?*hir.Expr) ?[]const u8 {
    var e = e0;
    while (e) |x| {
        switch (x.data) {
            .cast => |c| e = c.value,
            .opt_value => |o| e = o.opt,
            .field => return "the struct it's a field of",
            .index => return "the array or slice it's an element of",
            .deref => return "the place the pointer points to",
            .payload => return "the union it came out of",
            .global => return "the global variable",
            else => return null,
        }
    }
    return null;
}

const ReleaseHint = struct { local: *hir.Local, decl: *ast.VarDecl, call: *ast.Node };

// x.deinit(…)（不带回调）：给出那个调用
fn deinit_call(n: *ast.Node, name: []const u8) ?*ast.Node {
    if (n.data != .call) return null;
    const c = n.data.call;
    if (c.callee.data != .field) return null;
    const f = c.callee.data.field;
    if (f.name != "deinit" or f.base.data != .ident or f.base.data.ident != name) return null;
    return n;
}

// 只认关闭回调中直接执行的释放。条件分支或提前返回之后的释放不能保证执行。
fn close_release(b: *Body, action: *ast.Node, name: []const u8) ?*ast.Node {
    if (action.data != .block) return deinit_call(action, name);
    for s in action.data.block.stmts {
        if (deinit_call(s, name)) |call| return call;
        if (skips_release(b, s, name)) return null;
    }
    return null;
}

// n 里有没有放 name 之前就提前离开的 return（会跳过后面手动的 deinit）：块里先放了的、后面的出口不算；不进 lambda 的体
fn skips_release(b: *Body, n: *ast.Node, name: []const u8) bool {
    switch (n.data) {
        .lambda => return false,
        .return_expr, .throw_expr, .try_expr => return true,
        .block => |blk| {
            for s in blk.stmts {
                if (deinit_call(s, name) != null) return false;
                if (skips_release(b, s, name)) return true;
            }
            return false;
        },
        else => {},
    }
    var kids: List(*ast.Node) = .{};
    ast.children(b.al(), n, &kids).!;
    for k in kids.items {
        if (skips_release(b, k, name)) { kids.deinit(b.al()); return true; };
    }
    kids.deinit(b.al());
    return false;
}

// 同一作用域中的显式释放，检查前面的出口和紧随其后的错误转交。
fn note_release_hints(b: *Body, stmts: []*ast.Node) void {
    for s, i in stmts, [0..) {
        if (s.data != .var_decl) continue;
        const v = s.data.var_decl;
        if (v.pattern != null or v.is_comptime or v.name.len == 0 or v.name == "_") continue;
        const l = b.find_local(v.name) ?? continue;
        if (!resource_type(l.ty)) continue;
        for sj, j in stmts[i + 1 ..], [i + 1 ..) {
            const call = deinit_call(sj, v.name) ?? continue;
            if (j + 1 < stmts.len and stmts[j + 1].data == .return_expr) {
                if (stmts[j + 1].data.return_expr) |value| {
                    if (value.data == .ident and value.data.ident == v.name) {
                        rep(b, "S022", value.span, $"'{v.name}' has already been released; return the live resource or release it without returning it");
                        b.x.c.note(b.at(call.span), "released here");
                    }
                }
            }
            for x in stmts[i + 1 .. j] {
                if (!skips_release(b, x, v.name)) continue;
                b.hints.push(b.al(), .{ .local = l, .decl = v, .call }).!;
                break;
            }
            break;
        }
    }
}

fn warn_release_hints(b: *Body) void {
    for h in b.hints.items {
        if (h.local.copied) continue;
        const call = n_text(b, h.call.span);
        warn(b, "S110", h.decl.name_span, $"a 'return' between '{h.decl.name}' and its '{call}' skips the release (a leak): release it before returning or use a scoped callback");
    }
}

// ---------------------------------------------------------------- switch（syntax.md 第 7、11 节）

// switch 当值：结果放进隐藏的局部变量（有期望的类型就是它，没有就按第一个给值的分支）
pub fn switch_value(b: *Body, n: *ast.Node, sw: ast.Switch, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    const untyped = expected == null or is_err(expected.!);
    const res = hidden_local(b, "__switch", if (untyped) tt.error_t else expected.!, n.span);
    res.is_mut = true;
    const blk = new_block(b, n.span);
    blk.stmts.push(b.al(), var_stmt(b, n.span, res, null)).!;
    if (switch_lower(b, n, sw, res, untyped)) |s| blk.stmts.push(b.al(), s).!;
    return stmt_expr(b, res.ty, n.span, blk, local_ref(b, res, n.span));
}

// 分支里的值：编译期常量，落到被 switch 的类型上
fn switch_const(b: *Body, item: *ast.Node, sty: *Type) ?i512 {
    const e = ct_known(expr(b, item, sty));
    if (is_err(e.ty)) return null;
    switch (e.data) {
        .bool_ => |v| return if (v) 1 else 0,
        .int => |v| return v,
        else => {
            // 常量的名字（模块的常量、类型里的常量）、Kind.a as u8 这类：检查时折不出来的交给解释器算
            if (ct_eval(b, e, b.at(item.span), true)) |k| {
                switch (k.data) {
                    .bool_ => |v| return if (v) 1 else 0,
                    .int => |v| return v,
                    else => {},
                }
            }
            rep(b, "S019", item.span, $"a switch prong needs a compile-time constant");
            return null;
        },
    }
}

// switch 的内部表示仍用闭区间。先检查空区间，避免在最小值或最大值处对端点作越界运算。
fn switch_bounds(b: *Body, item: *ast.Node, t: *Type) ?hir.Range {
    const r = item.data.switch_range;
    const tag = types.int_repr(t) ?? return null;
    const info = tag.data.int;
    const domain = info.switch_domain();
    if ((r.lo == null or r.hi == null) and domain == null) {
        rep(b, "S002", item.span, $"an unbounded pattern needs an integer type of at most 511 bits");
        return null;
    }
    var lo = if (r.lo) |x| switch_const(b, x, t) ?? return null else domain.!.lo;
    var hi = if (r.hi) |x| switch_const(b, x, t) ?? return null else domain.!.hi;
    if (lo > hi or (lo == hi and ((r.lo != null and r.open_left) or (r.hi != null and !r.inclusive)))) {
        rep(b, "S002", item.span, $"the range is empty (its start is bigger than its end)");
        return null;
    }
    if (r.lo != null and r.open_left) lo += 1;
    if (r.hi != null and !r.inclusive) hi -= 1;
    if (lo > hi) {
        rep(b, "S002", item.span, $"the interval contains no integer");
        return null;
    }
    return .{ .lo, .hi };
}

const SeenRange = struct { lo: i512, hi: i512 };

// 编译期就知道的被 switch 的值（ct_key）：整数（枚举、bool、联合的标签按它们的值）或者名字（错误、字符串）
const CtKey = struct {
    int: i512 = 0,
    name: ?[]const u8 = null,

    fn matches(self: CtKey, v: i512) bool {
        return self.name == null and self.int == v;
    }

    fn in_range(self: CtKey, lo: i512, hi: i512) bool {
        return self.name == null and lo <= self.int and self.int <= hi;
    }

    fn named(self: CtKey, s: []const u8) bool {
        return self.name != null and self.name.! == s;
    }
};

// 编译期的 switch 的一个分支：对上了没有，联合的变体（走到它时绑捕获用）
const CtProng = struct { pi: usize, hit: bool, variants: []u32 };

// 被 switch 的值编译期就知道时它的样子（builtin.os、#type_kind(T)、常量）；不知道是 null
fn ct_key(b: *Body, subj: *hir.Expr, ut: ?*types.UnionInfo) ?CtKey {
    const k = ct_value(b, subj);
    switch (k.data) {
        .int => |v| return .{ .int = v },
        .bool_ => |v| return .{ .int = if (v) 1 else 0 },
        .str => |s| return .{ .name = s },
        .error_const => |name| return .{ .name },
        .union_init => |u| {
            const t = ut ?? return null;
            return .{ .int = t.tag.!.data.enum_.members.items[u.variant].value as i512 };
        },
        else => return null,
    }
}

// 被 switch 的值：分支绑捕获要用
const Subject = struct { subj: *hir.Expr, sty: *Type, ut: ?*types.UnionInfo, usable: bool, tup: bool };

// 一个分支查出来的：body 绑捕获、判守卫；有守卫时体在 inner 里（命中守卫才跑），没有时 inner 就是 body
const ProngBody = struct { body: *hir.Block, inner: *hir.Block, guard: ?*hir.Expr };

// 一个分支：先绑捕获（守卫里能用），再判守卫，再是体；当值时（result）体的值赋给它，typed 记着 result 的类型定了没有
fn prong_body(b: *Body, pr: *ast.Prong, s: Subject, variants: []u32, tuple_variants: []i32, result: ?*hir.Local, typed: *bool) ProngBody {
    const tt = b.tt();
    const body_span = if (pr.body) |x| x.span else pr.span;
    const body = new_block(b, body_span);
    b.push_scope();
    for *c in pr.captures {
        if (s.tup and pr.items.len != 1) {
            rep(b, "S002", c.span, $"a capture on a tuple's switch goes with a prong of one pattern");
            bind_capture(b, c, error_expr(b, c.span), body);
            continue;
        }
        const payload = if (s.tup) tuple_capture(b, c, s.sty, s.subj, tuple_variants) else capture_payload(b, c, s.ut, s.usable, variants, s.subj);
        bind_capture(b, c, payload, body);
    }
    const guard: ?*hir.Expr = if (pr.guard) |g| expr(b, g, tt.bool_t) else null;
    const inner = if (guard != null) new_block(b, body_span) else body;
    if (pr.body) |pb| {
        if (result != null and !ends_flow(pb)) {
            const res = result.!;
            const v = if (typed.*) expr(b, pb, res.ty) else check(b, pb, null);
            var val = v;
            if (!typed.* and v.ty.data != .noreturn) {
                if (v.ty.is_untyped()) {
                    rep(b, "S006", pb.span, $"the switch gives a literal; it needs a type to land on: 'const x: T = switch …'");
                    val = error_expr(b, pb.span);
                }
                res.ty = val.ty;
                typed.* = true;
            }
            if (val.ty.data == .noreturn) {
                inner.stmts.push(b.al(), st(b, pb.span, .{ .expr = val })).!;
            } else {
                inner.stmts.push(b.al(), st(b, pb.span, .{ .assign = .{ .lhs = local_ref(b, res, pb.span), .rhs = val } })).!;
            }
        } else if (stmt(b, pb)) |x| {
            inner.stmts.push(b.al(), x).!;
        }
    }
    b.pop_scope();
    return .{ .body, .inner, .guard };
}

// 处理过的闭区间是不是盖住了这个整数类型的全部值
fn covers_all(b: *Body, seen: []SeenRange, t: *Type) bool {
    const domain = t.data.int.switch_domain() ?? return false;
    const sorted = mem.dupe(b.al(), SeenRange, seen).!;
    sorted.sort_by(less_range);
    var need = domain.lo;
    for r in sorted {
        if (need < r.lo) return false; // 中间有空
        if (r.hi >= need) {
            if (r.hi == domain.hi) return true;
            need = r.hi + 1;
        }
    }
    return false;
}

fn less_range(x: *const SeenRange, y: *const SeenRange) bool {
    return x.lo < y.lo;
}

// switch 当语句（result 为空），或者当值（每个给值的分支把值赋给 result；infer 时 result 的类型由第一个给值的分支定）。
// 有守卫、按字符串或者元组分支时按顺序展开成一串 if（每个分支的匹配条件 + 守卫，命中的跑完跳出），不然是 LLVM 的 switch
// 类型分支按实际类型匹配，别名等价，跨模块的同名类型不相等。
pub fn choice_index(b: *Body, u: *types.UnionInfo, item: *ast.Node) ?usize {
    if (item.data == .null_lit) {
        if (u.variant_index("null")) |i| return i;
        rep(b, "S002", item.span, $"'{u.named.display}' does not include null");
        return null;
    }
    const t = resolve_type(b.ctx(), item);
    if (is_err(t)) return null;
    for v, i in u.variants.items, [0..) {
        if (v.name != "null" and v.payload == t) return i;
    }
    rep(b, "S002", item.span, $"'{tname(b, t)}' is not an alternative of '{u.named.display}'");
    return null;
}

fn switch_lower(b: *Body, n: *ast.Node, sw: ast.Switch, result: ?*hir.Local, untyped: bool) ?*hir.Stmt {
    const tt = b.tt();
    const w = b.x.c.w;
    b.runtime_depth += 1;
    const outer = new_block(b, n.span);
    b.push_scope();
    var subj = check(b, sw.operand, null);
    if (subj.ty.data == .untyped_int) subj = coerce(b, subj, tt.int_t(64, true, false));
    var sty = subj.ty;
    const ut: ?*types.UnionInfo = if (sty.data == .union_) sty.data.union_ else null;
    const et: ?*types.EnumInfo = if (sty.data == .enum_) sty.data.enum_ else null;
    const es: ?*types.ErrorSetInfo = if (sty.data == .error_set) sty.data.error_set else null;
    const is_bool = sty.data == .bool_;
    const is_str = types.is_string(sty);
    const tup = sty.data == .struct_ and sty.data.struct_.shape == .tuple; // switch (.{ a, b })：元组上逐个元素匹配
    var usable = ut != null or sty.is_int() or et != null or is_bool or es != null or is_str or tup;
    if (et != null and et.!.flags) { // 值是成员的组合，不是一个成员
        rep(b, "S002", sw.operand.span, $"can't switch on flags ({tname(b, sty)} is a set of members); test them with '.{et.!.members.items[0].name}'");
        usable = false;
        sty = tt.error_t;
    } else if (!usable and !is_err(sty)) {
        rep(b, "S002", sw.operand.span, $"can't switch on {tname(b, sty)} (switch takes integers, enums, unions, errors, strings, bool and tuples of them)");
    }
    var guarded_any = false;
    for pr in sw.prongs { guarded_any = guarded_any or pr.guard != null; }
    // 被 switch 的值编译期就知道（builtin.os、#type_kind(T)、常量）：分支的项照常查（重复、穷尽），体只查走到的那个，
    // 别的不查也不生成（同 Zig，同编译期就知道条件的 if）。带标签的（运行时再分派）、有守卫的、按元组分的照常
    const ct: ?CtKey = if (usable and sw.label.len == 0 and !guarded_any and !tup) ct_key(b, subj, ut) else null;
    const kc = ct ?? CtKey{};
    var ct_prongs: List(CtProng) = .{};
    // 带标签的 switch（sw: switch (x) { … continue :sw y; … }，syntax.md 第 7 节，同 Zig 0.14）：被 switch 的值放进隐藏的变量，
    // 整个包在一个循环里；continue :sw y 把 y 写进去再分派一次，分支走完跳出循环
    var dispatch_loop: ?*hir.While = null;
    if (sw.label.len != 0) {
        for pr in sw.prongs {
            for c in pr.captures {
                if (c.by_ref) rep(b, "S002", c.span, $"a labeled switch dispatches on its own copy of the value: capture by value ('|x|')");
            }
        }
        const cur = hidden_local(b, "__dispatch", sty, sw.operand.span);
        cur.is_mut = true;
        outer.stmts.push(b.al(), var_stmt(b, sw.operand.span, cur, subj)).!;
        subj = local_ref(b, cur, sw.operand.span);
        dispatch_loop = new_while(b);
        b.loops.push(b.al(), .{ .label = sw.label, .w = dispatch_loop.!, .dispatch = cur }).!;
    }
    // 只算一次：不是位置的先存进隐藏变量（联合的捕获要从它取载荷）；编译期的 switch 不分派，只有联合要
    if (usable and !is_place(subj) and (ct == null or ut != null)) {
        const tmp = hidden_local(b, "__subject", sty, sw.operand.span);
        outer.stmts.push(b.al(), var_stmt(b, sw.operand.span, tmp, subj)).!;
        subj = local_ref(b, tmp, sw.operand.span);
    }
    const key_t = if (ut != null) ut.tag.! else sty;
    const key = if (ut != null) mk_at(b, key_t, subj.span, .{ .tag_of = subj }) else subj;
    const facts = Subject{ .subj, .sty, .ut, .usable, .tup };
    const chain = guarded_any or is_str or tup;
    var tuple_all = false; // 元组：有没有全是 _ 、不带守卫的分支（算穷尽）
    const once = new_while(b); // 展开时：命中的分支跑完 break 出这个块
    once.once = true;
    const chain_body = new_block(b, n.span);
    var else_block: ?*hir.Block = null;
    var cases: List(hir.SwitchCase) = .{};
    var otherwise: ?*hir.Stmt = null;
    var otherwise_hint: hir.Hint = .none;
    var seen: List(SeenRange) = .{}; // 已经处理的值（带守卫的分支只查有没有被前面盖住，不算处理过）
    var seen_names: List([]const u8) = .{}; // 错误名字、字符串
    var has_else = false;
    var typed = !untyped;
    const prongs = expand_prongs(b, sw, ut);
    var group_mark: usize = 0;
    for *xp, pi in prongs, [0..) {
        const pr = &xp.prong;
        if (xp.group >= 0 and (pi == 0 or prongs[pi - 1].group != xp.group)) group_mark = w.diags.items.len;
        const guarded = pr.guard != null;
        var values: List(i512) = .{};
        var errors: List([]const u8) = .{};
        var ranges: List(hir.Range) = .{};
        var variants: List(u32) = .{};
        var tuple_variants: List(i32) = .{}; // 元组：每个位置匹配的联合变体（没有是 -1）
        var match: ?*hir.Expr = null; // 展开时这个分支的匹配条件
        var hit = false; // 编译期的 switch：这个分支对上了
        if (pr.is_else) {
            if (has_else) rep(b, "S003", pr.span, $"a switch has only one 'else' prong");
            if (pr.guard) |g| rep(b, "S002", g.span, $"the 'else' prong can't have a guard");
            has_else = true;
        }
        for item in pr.items {
            if (!usable) break;
            if (tup) {
                const m = tuple_match(b, item, sty, subj, &tuple_variants);
                if (m == null) continue; // 一个模式时捕获用它
                if (m.data == .bool_ and !guarded) tuple_all = true;
                match = any_of(b, match, m);
                continue;
            }
            if (es != null) { // error.name：按名字记，编号生成时查
                if (item.data != .error_lit) {
                    rep(b, "S002", item.span, $"a prong on an error names it: 'error.name'");
                    continue;
                }
                const name = item.data.error_lit;
                b.x.c.w.note_error(name);
                if (!es.has(name)) {
                    rep(b, "S002", item.span, $"error.{name} is not in {tname(b, sty)}");
                    continue;
                }
                if (!mark_name(b, &seen_names, name, item.span, fmt.alloc_print(b.al(), $"'error.{name}'").!, guarded)) continue;
                errors.push(b.al(), name).!;
                hit = hit or kc.named(name);
                match = any_of(b, match, eq_key(b, key, mk(b, sty, item.span, .{ .error_const = name }), item.span));
                continue;
            }
            if (is_str) {
                const e = expr(b, item, sty);
                if (e.data != .str) {
                    if (!is_err(e.ty)) rep(b, "S019", item.span, $"a switch prong needs a compile-time constant (a string literal)");
                    continue;
                }
                if (mark_name(b, &seen_names, e.data.str, item.span, fmt.alloc_print(b.al(), $"\"{e.data.str}\"").!, guarded)) {
                    match = any_of(b, match, eq_key(b, key, e, item.span));
                    hit = hit or kc.named(e.data.str);
                }
                continue;
            }
            if (item.data == .switch_range) {
                if (!sty.is_int()) {
                    rep(b, "S002", item.span, $"a range ('a...b') works on integers");
                    continue;
                }
                const bounds = switch_bounds(b, item, sty) ?? continue;
                const lo = bounds.lo;
                const hi = bounds.hi;
                if (!mark_seen(b, &seen, lo, hi, item.span, "part of this range", guarded)) continue;
                ranges.push(b.al(), .{ .lo, .hi }).!;
                hit = hit or kc.in_range(lo, hi);
                const ge = mk(b, tt.bool_t, item.span, .{ .compare = .{ .op = .ge, .lhs = key, .rhs = mk(b, key_t, item.span, .{ .int = lo }) } });
                const le = mk(b, tt.bool_t, item.span, .{ .compare = .{ .op = .le, .lhs = key, .rhs = mk(b, key_t, item.span, .{ .int = hi }) } });
                match = any_of(b, match, mk(b, tt.bool_t, item.span, .{ .logical = .{ .is_and = true, .lhs = ge, .rhs = le } }));
                continue;
            }
            var v: i512 = 0;
            var what: []const u8 = "";
            if (ut != null) {
                var i: usize = undefined;
                if (xp.variant) |known| i = known else if (ut.choice) i = choice_index(b, ut, item) ?? continue else {
                    if (item.data != .enum_lit) {
                        rep(b, "S002", item.span, $"a union's prong names a variant: '.name'");
                        continue;
                    }
                    const name = item.data.enum_lit;
                    const found = ut.variant_index(name);
                    if (found == null) {
                        rep(b, "S012", item.span, $"'{ut.named.display}' has no variant '{name}'");
                        continue;
                    }
                    member_use(b, .{ .begin = item.span.end - name.len as u32, .end = item.span.end }, sty, name, false);
                    i = found;
                }
                variants.push(b.al(), i as u32).!;
                v = ut.tag.!.data.enum_.members.items[i].value as i512;
                const name = ut.variants.items[i].name;
                what = if (ut.choice) name else fmt.alloc_print(b.al(), $"'.{name}'").!;
            } else {
                v = switch_const(b, item, sty) ?? continue;
                what = if (item.data == .enum_lit) fmt.alloc_print(b.al(), $"'.{item.data.enum_lit}'").! else if (is_bool) (if (v == 0) "false" else "true") else fmt.alloc_print(b.al(), $"{v}").!;
            }
            if (!mark_seen(b, &seen, v, v, item.span, what, guarded)) continue;
            values.push(b.al(), v).!;
            hit = hit or kc.matches(v);
            const k = if (is_bool) mk(b, tt.bool_t, item.span, .{ .bool_ = v != 0 }) else mk(b, key_t, item.span, .{ .int = v });
            match = any_of(b, match, eq_key(b, key, k, item.span));
        }
        if (ct != null) { // 编译期的 switch：知道走哪个以后再查体（else 要等别的都没对上）
            ct_prongs.push(b.al(), .{ .pi, .hit, .variants = mem.dupe(b.al(), u32, variants.items).! }).!;
            if (xp.group >= 0 and (pi + 1 == prongs.len or prongs[pi + 1].group != xp.group)) w.dedupe(group_mark);
            tuple_variants.deinit(b.al());
            variants.deinit(b.al());
            continue;
        }
        const body_span = if (pr.body) |x| x.span else pr.span;
        const prong_hint = branch_hint(b, pr.body); // 分支体第一句的 #branch_hint：整数的 switch 生成时出权重，按一串 if 比的换算到条件上
        const pb = prong_body(b, pr, facts, variants.items, tuple_variants.items, result, &typed);
        const body = pb.body;
        const inner = pb.inner;
        const guard = pb.guard;
        if (chain) {
            inner.stmts.push(b.al(), st(b, pr.span, .{ .break_ = .{ .target = once } })).!;
            if (guard != null) body.stmts.push(b.al(), st(b, pr.guard.!.span, .{ .if_ = .{ .cond = guard, .then = st(b, body_span, .{ .block = inner }), .otherwise = null } })).!;
            if (pr.is_else) {
                else_block = body; // else 放到最后
            } else if (match) |m| {
                chain_body.stmts.push(b.al(), st(b, pr.span, .{ .if_ = .{ .cond = hinted(b, m, prong_hint, .none, pr.span), .then = st(b, body_span, .{ .block = body }), .otherwise = null } })).!;
            }
        } else if (pr.is_else) {
            otherwise = st(b, body_span, .{ .block = body });
            otherwise_hint = prong_hint;
        } else {
            cases.push(b.al(), .{ .values = values.to_owned_slice(b.al()).!, .errors = errors.to_owned_slice(b.al()).!, .ranges = ranges.to_owned_slice(b.al()).!, .body = st(b, body_span, .{ .block = body }), .hint = prong_hint }).!;
        }
        if (xp.group >= 0 and (pi + 1 == prongs.len or prongs[pi + 1].group != xp.group)) w.dedupe(group_mark);
        tuple_variants.deinit(b.al());
        variants.deinit(b.al());
    }
    const ct_then: ?*hir.Stmt = if (ct != null) ct_prong(b, prongs, ct_prongs.items, facts, result, &typed) else null;
    if (result != null) {
        if (!typed) result.ty = tt.noreturn_t; // 每个分支都走不到后面
    }
    // 穷尽（编译期查）：枚举、联合的每个成员；整数、bool 的每个值；错误集的每个错误；字符串要有 else
    if (usable and !has_else) {
        if (tup) {
            if (!tuple_all) rep(b, "S021", n.span, $"a switch on a tuple needs an 'else' prong (or one of all '_'): combinations aren't checked");
        } else if (is_str) {
            rep(b, "S021", n.span, $"a switch on strings needs an 'else' prong");
        } else if (es != null) {
            if (es.any) {
                rep(b, "S021", n.span, $"switch on any error needs an 'else' prong");
            } else {
                var missing: List(u8) = .{};
                for name in es.names {
                    if (seen_names.items.contains(name)) continue;
                    if (missing.items.len != 0) missing.append_slice(b.al(), ", ").!;
                    missing.append_slice(b.al(), "error.").!;
                    missing.append_slice(b.al(), name).!;
                }
                if (missing.items.len != 0) rep(b, "S021", n.span, $"switch doesn't handle {missing.items} (or add an 'else' prong)");
                missing.deinit(b.al());
            }
        } else if (ut != null or et != null) {
            const members = if (ut != null) ut.tag.!.data.enum_.members.items else et.!.members.items;
            var missing: List(u8) = .{};
            for m in members {
                var hit = false;
                for r in seen.items { hit = hit or (r.lo <= m.value and m.value <= r.hi); }
                if (hit) continue;
                if (missing.items.len != 0) missing.append_slice(b.al(), ", ").!;
                missing.append_slice(b.al(), m.name).!;
            }
            if (missing.items.len != 0) rep(b, "S021", n.span, $"switch doesn't handle {missing.items} (or add an 'else' prong; guarded prongs don't count)");
            missing.deinit(b.al());
        } else if (is_bool) {
            if (!covers_all(b, seen.items, tt.int_t(1, false, false))) rep(b, "S021", n.span, $"switch on {tname(b, sty)} needs an 'else' prong: not every value is handled");
        } else if (!covers_all(b, seen.items, sty)) {
            rep(b, "S021", n.span, $"switch on {tname(b, sty)} needs an 'else' prong: not every value is handled");
        }
    }
    if (ct != null) { // 编译期的 switch：同编译期的 if，包在 if (true) 里（走到的那支走不下去时后面的不查，见 push_stmts）
        const then = ct_then ?? st(b, n.span, .unreachable_); // 没有对上的分支：不穷尽，上面报过
        outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = mk(b, tt.bool_t, n.span, .{ .bool_ = true }), .then, .otherwise = null } })).!;
        const outcome: ?*hir.Stmt = st(b, n.span, .{ .block = outer });
        seen_names.deinit(b.al());
        seen.deinit(b.al());
        ct_prongs.deinit(b.al());
        b.pop_scope();
        b.runtime_depth -= 1;
        return outcome;
    }
    var dispatch = st(b, n.span, .{ .switch_ = .{ .subject = key, .cases = cases.to_owned_slice(b.al()).!, .otherwise, .otherwise_hint } });
    if (chain) {
        // 没有 else 时前面的分支盖住了全部的值（检查过）：走到这里是 bug
        if (else_block) |eb| {
            chain_body.stmts.push(b.al(), st(b, n.span, .{ .block = eb })).!;
        } else {
            chain_body.stmts.push(b.al(), st(b, n.span, .unreachable_)).!;
        }
        once.body = st(b, n.span, .{ .block = chain_body });
        dispatch = st(b, n.span, .{ .while_ = once });
    }
    if (dispatch_loop) |dl| {
        const body = new_block(b, n.span);
        body.stmts.push(b.al(), dispatch).!;
        body.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = dl } })).!; // 分支走完：出去
        dl.body = st(b, n.span, .{ .block = body });
        dispatch = st(b, n.span, .{ .while_ = dl });
        _ = b.loops.pop();
    }
    outer.stmts.push(b.al(), dispatch).!;
    const outcome: ?*hir.Stmt = st(b, n.span, .{ .block = outer });
    seen_names.deinit(b.al());
    seen.deinit(b.al());
    ct_prongs.deinit(b.al());
    b.pop_scope();
    b.runtime_depth -= 1;
    return outcome;
}

// 编译期的 switch 走到的分支：第一个对上的，都没对上是 else。只查它的体（不算运行时的分支：同编译期的 if，里面能改 comptime var），
// 别的分支的体同不查的那支（inline 展开的几个共用一个体：走到的那个体不再跳过、一个体只跳过一次）。没有对上的是 null
fn ct_prong(b: *Body, prongs: []Expanded, cps: []CtProng, facts: Subject, result: ?*hir.Local, typed: *bool) ?*hir.Stmt {
    var taken: ?usize = null;
    for cp, i in cps, [0..) {
        if (taken == null and cp.hit) taken = i;
    }
    for cp, i in cps, [0..) {
        if (taken == null and prongs[cp.pi].prong.is_else) taken = i;
    }
    const chosen: ?*ast.Node = if (taken) |t| prongs[cps[t].pi].prong.body else null;
    var skipped: List(*ast.Node) = .{};
    for cp in cps {
        const body = prongs[cp.pi].prong.body ?? continue;
        if ((chosen != null and chosen.! == body) or skipped.items.contains(body)) continue;
        skipped.push(b.al(), body).!;
        mark_used_in(b, body);
        shadow(b, body, true, prongs[cp.pi].prong.captures); // 捕获也登记上（LSP 的着色、跳转）
    }
    const t = taken ?? { skipped.deinit(b.al()); return null; };
    const pr = &prongs[cps[t].pi].prong;
    _ = branch_hint(b, pr.body); // 认下体里的 #branch_hint（查体时不报放错了地方）
    b.runtime_depth -= 1;
    const pb = prong_body(b, pr, facts, cps[t].variants, &.{}, result, typed);
    b.runtime_depth += 1;
    const outcome: ?*hir.Stmt = st(b, if (pr.body) |x| x.span else pr.span, .{ .block = pb.body });
    skipped.deinit(b.al());
    return outcome;
}

// 有捕获的联合分支按各自的载荷类型检查。显式分支沿用源码节点，else 只补尚未覆盖的变体。
const Expanded = struct { prong: ast.Prong, group: i32 = -1, variant: ?usize = null };

fn expand_prongs(b: *Body, sw: ast.Switch, ut: ?*types.UnionInfo) []Expanded {
    var out: List(Expanded) = .{};
    for pr, gi in sw.prongs, [0..) {
        if (ut == null or pr.captures.len == 0 or pr.items.len == 1) {
            out.push(b.al(), .{ .prong = pr }).!;
            continue;
        }
        if (!pr.is_else) {
            for _, j in pr.items, [0..) {
                var p = pr;
                p.items = pr.items[j .. j + 1];
                out.push(b.al(), .{ .prong = p, .group = gi as i32 }).!;
            }
            continue;
        }
        const u = ut.!;
        const covered = mem.alloc(b.al(), bool, u.variants.items.len).!;
        for *flag in covered { flag.* = false; }
        for other in sw.prongs {
            if (other.is_else or other.guard != null) continue;
            for item in other.items {
                const idx = if (u.choice) choice_index(b, u, item) else if (item.data == .enum_lit) u.variant_index(item.data.enum_lit) else null;
                if (idx != null) covered[idx] = true;
            }
        }
        const start = out.items.len;
        for v, k in u.variants.items, [0..) {
            if (covered[k]) continue;
            var p = pr;
            p.is_else = false;
            const lit = mem.create(b.al(), ast.Node).!;
            lit.* = .{ .span = pr.span, .data = .{ .enum_lit = v.name } };
            p.items = mem.alloc(b.al(), *ast.Node, 1).!;
            p.items[0] = lit;
            out.push(b.al(), .{ .prong = p, .group = gi as i32, .variant = k }).!;
        }
        if (out.items.len == start) rep(b, "S002", pr.span, $"no remaining variant to capture");
        mem.free(b.al(), covered);
    }
    return out.to_owned_slice(b.al()).!;
}

fn eq_key(b: *Body, key: *hir.Expr, v: *hir.Expr, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().bool_t, span, .{ .compare = .{ .op = .eq, .lhs = key, .rhs = v } });
}

fn any_of(b: *Body, a: ?*hir.Expr, x: *hir.Expr) *hir.Expr {
    const l = a ?? return x;
    return mk_at(b, b.tt().bool_t, x.span, .{ .logical = .{ .is_and = false, .lhs = l, .rhs = x } });
}

// 元组上 switch 的一个分支 .{ p0, p1, … }（syntax.md 第 7 节）：每个位置是 _（不加条件）、联合的变体 / 枚举成员（.name）、
// 编译期的常量、整数的区间；条件 and 起来（全是 _ 时是 true）。variants 的第 i 个是第 i 个位置匹配的变体（捕获拿它的载荷），不是的为 -1
fn tuple_match(b: *Body, item: *ast.Node, tup: *Type, subj: *hir.Expr, variants: *List(i32)) ?*hir.Expr {
    const tt = b.tt();
    const info = tup.data.struct_;
    const nf = info.fields.items.len;
    var ok = item.data == .anon_init and item.data.anon_init.len == nf;
    if (ok) {
        for x in item.data.anon_init { ok = ok and x.name.len == 0 and !x.spread; }
    }
    if (!ok) {
        rep(b, "S002", item.span, $"a prong on a tuple of {nf} is '.{{ p0, p1, … }}', one pattern per element ('_' matches anything)");
        return null;
    }
    variants.items = variants.items[0..0];
    for _ in [0..nf) { variants.push(b.al(), -1).!; }
    var all: ?*hir.Expr = null;
    for x, i in item.data.anon_init, [0..) {
        const p = x.value;
        if (p.data == .ident and p.data.ident == "_") continue;
        const et = info.fields.items[i].ty;
        const elem = mk(b, et, p.span, .{ .field = .{ .base = subj, .index = i as u32 } });
        var cond: *hir.Expr = undefined;
        if (et.data == .union_) {
            const u = et.data.union_;
            const k: ?usize = if (p.data == .enum_lit) u.variant_index(p.data.enum_lit) else null;
            if (k == null) {
                if (p.data == .enum_lit) rep(b, "S012", p.span, $"'{u.named.display}' has no variant '{p.data.enum_lit}'") else rep(b, "S002", p.span, $"a union's position names a variant: '.name' (or '_')");
                return null;
            }
            variants.items[i] = k.! as i32;
            member_use(b, .{ .begin = p.span.end - p.data.enum_lit.len as u32, .end = p.span.end }, et, p.data.enum_lit, false);
            const tag = u.tag.!;
            const tv = mk(b, tag, p.span, .{ .int = tag.data.enum_.members.items[k.!].value as i512 });
            cond = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .eq, .lhs = mk(b, tag, p.span, .{ .tag_of = elem }), .rhs = tv } });
        } else if (p.data == .switch_range) {
            if (!(et.is_int() or et.data == .enum_)) {
                rep(b, "S002", p.span, $"a range ('a...b') works on integers known at compile time");
                return null;
            }
            const bounds = switch_bounds(b, p, et) ?? return null;
            const lo = mk(b, et, p.span, .{ .int = bounds.lo });
            const hi = mk(b, et, p.span, .{ .int = bounds.hi });
            const ge = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .ge, .lhs = elem, .rhs = lo } });
            const le = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .le, .lhs = mk(b, et, p.span, .{ .field = .{ .base = subj, .index = i as u32 } }), .rhs = hi } });
            cond = mk(b, tt.bool_t, p.span, .{ .logical = .{ .is_and = true, .lhs = ge, .rhs = le } });
        } else {
            const v = ct_known(expr(b, p, et));
            if (is_err(v.ty)) return null;
            if (!is_constant(v)) {
                rep(b, "S019", p.span, $"a switch prong needs a compile-time constant (or '_')");
                return null;
            }
            cond = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .eq, .lhs = elem, .rhs = v } });
        }
        all = if (all) |a| mk(b, tt.bool_t, item.span, .{ .logical = .{ .is_and = true, .lhs = a, .rhs = cond } }) else cond;
    }
    return all ?? mk(b, tt.bool_t, item.span, .{ .bool_ = true });
}

// 元组上 switch 的捕获 |.{ x, _ }|：按位置拿，匹配了变体的位置是它的载荷（没有载荷的是那个元素），别的是那个元素
fn tuple_capture(b: *Body, c: *ast.Capture, tup: *Type, subj: *hir.Expr, variants: []const i32) *hir.Expr {
    if (c.by_ref) {
        rep(b, "S002", c.span, $"'|*x|' doesn't work on a tuple's switch; capture by value");
        return error_expr(b, c.span);
    }
    const info = tup.data.struct_;
    var ts: List(*Type) = .{};
    var vs: List(*hir.Expr) = .{};
    for f, i in info.fields.items, [0..) {
        var elem = mk(b, f.ty, c.span, .{ .field = .{ .base = subj, .index = i as u32 } });
        const k: i32 = if (i < variants.len) variants[i] else -1;
        if (k >= 0) {
            const pt = f.ty.data.union_.variants.items[k as usize].payload;
            if (pt.data != .void_) elem = mk(b, pt, c.span, .{ .payload = .{ .base = elem, .variant = k as u32, .checked = false } });
        }
        ts.push(b.al(), elem.ty).!;
        vs.push(b.al(), elem).!;
    }
    const exit_value: *hir.Expr = mk(b, b.tt().tuple(ts.items), c.span, .{ .struct_init = vs.to_owned_slice(b.al()).! });
    ts.deinit(b.al());
    return exit_value;
}

fn mark_seen(b: *Body, seen: *List(SeenRange), lo: i512, hi: i512, span: ast.Span, what: []const u8, guarded: bool) bool {
    for r in seen.items {
        if (!(hi < r.lo) and !(r.hi < lo)) {
            rep(b, "S003", span, $"{what} is already handled");
            return false;
        }
    }
    if (!guarded) seen.push(b.al(), .{ .lo, .hi }).!;
    return true;
}

fn mark_name(b: *Body, seen: *List([]const u8), name: []const u8, span: ast.Span, what: []const u8, guarded: bool) bool {
    if (seen.items.contains(name)) {
        rep(b, "S003", span, $"{what} is already handled");
        return false;
    }
    if (!guarded) seen.push(b.al(), name).!;
    return true;
}

fn ends_flow(n: *const ast.Node) bool {
    return switch (n.data) {
        .return_expr, .throw_expr, .break_expr, .continue_expr, .unreachable_lit => true,
        else => false,
    };
}

// 一个分支的捕获拿到的东西：变体的载荷（几个变体的要是同一个类型）；不对时报错、给出过错的值
fn capture_payload(b: *Body, c: *ast.Capture, ut: ?*types.UnionInfo, usable: bool, variants: []u32, subj: *hir.Expr) *hir.Expr {
    const u = ut;
    if (u == null) {
        if (usable) rep(b, "S002", c.span, $"only a union's variant carries a value to capture");
        return error_expr(b, c.span);
    }
    if (variants.len == 0) {
        rep(b, "S002", c.span, $"the 'else' prong has no variant to capture");
        return error_expr(b, c.span);
    }
    const pt = u.variants.items[variants[0]].payload;
    for i in variants {
        if (u.variants.items[i].payload != pt) {
            rep(b, "S002", c.span, $"the variants of this prong carry different types; give each its own prong");
            return error_expr(b, c.span);
        }
    }
    if (pt.data == .void_) {
        rep(b, "S002", c.span, $"'.{u.variants.items[variants[0]].name}' carries no value");
        return error_expr(b, c.span);
    }
    const v = mk(b, pt, c.span, .{ .payload = .{ .base = subj, .variant = variants[0], .checked = false } });
    return if (c.by_ref) addr_of(b, v, c.span) else v;
}

// ---------------------------------------------------------------- for（syntax.md 第 11 节）

const ForSource = struct {
    seq: ?*hir.Expr = null, // 切片 / 数组（存进隐藏变量的）
    lo: ?*hir.Expr = null, // 区间的起点
    hi: ?*hir.Expr = null, // 区间的终点（不封顶的没有）
    inclusive: bool = false,
    open_left: bool = false,
};

pub fn addr_of(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (e.data == .local) e.data.local.used = true;
    return mk(b, b.tt().pointer_of(.{ .elem = e.ty, .is_const = !is_mutable(e), .many = false, .zero_end = false, .is_volatile = hir.is_volatile(e) }), span, .{ .addr_of = e });
}

// 反射循环（syntax.md 第 16 节）：序列编译期就知道（数组、元组、字符串、#fields(T)、lo..hi）：每个元素把体查一遍、按顺序排开；
// 常量的元素捕获成编译期的常量，不是常量的（长度知道的数组、元组的变量）捕获成取那个元素。break 跳出整个、continue 到下一个
// （用到时才包只转一圈的循环）
fn specialized_for(b: *Body, n: *ast.Node, f: *ast.For) ?*hir.Stmt {
    const tt = b.tt();
    const outer = new_block(b, n.span);
    if (f.captures.len != f.operands.len and f.captures.len != 0) {
        rep(b, "S010", n.span, $"for has {f.operands.len} sequences but {f.captures.len} captures");
    }
    const seqs = mem.alloc(b.al(), List(*hir.Expr), f.operands.len).!;
    const open = mem.alloc(b.al(), ?i512, f.operands.len).!;
    for *x in seqs { x.* = .{}; }
    for *x in open { x.* = null; }
    var count: ?usize = null;
    var ok = true;
    for op, k in f.operands, [0..) {
        if (op.data == .range) {
            const r = op.data.range;
            const start = r.lo;
            if (start == null) {
                rep(b, "S002", op.span, $"a loop needs a lower endpoint");
                ok = false;
                continue;
            }
            if (f.operands.len > 1 and r.math and (r.open_left or r.inclusive)) {
                rep(b, "S002", op.span, $"a range alongside another sequence must be [lo..hi) or [lo..)");
                ok = false;
                continue;
            }
            const lo = ct_value(b, check(b, start, null));
            const hi: ?*hir.Expr = if (r.hi) |h| ct_value(b, check(b, h, null)) else null;
            const a = const_int(lo);
            const z: ?i512 = if (hi != null) const_int(hi) else null;
            if (a == null or (hi != null and z == null)) {
                if (!is_err(lo.ty) and (hi == null or !is_err(hi.!.ty))) rep(b, "S019", op.span, $"the range must be known at compile time");
                ok = false;
                continue;
            }
            const t = if (f.operands.len == 1 and !lo.ty.is_untyped()) lo.ty else tt.usize_t();
            if (!t.is_int()) {
                rep(b, "S002", op.span, $"a range needs integers, found {tname(b, t)}");
                ok = false;
                continue;
            }
            if (hi == null) {
                open[k] = a.!;
                continue;
            }
            var v = a.!;
            while (v < z.! or (r.inclusive and v == z.!)) {
                if (!r.open_left or v != a.!) seqs[k].push(b.al(), mk(b, t, op.span, .{ .int = v })).!;
                if (v == z.!) break;
                v += 1;
            }
        } else {
            const e = check(b, op, null);
            if (is_err(e.ty) or !elements_of(b, e, op.span, outer, &seqs[k])) {
                ok = false;
                continue;
            }
        }
        const len = seqs[k].items.len;
        if (count) |c| {
            if (c != len) {
                rep(b, "S010", op.span, $"the sequences of this loop have different lengths ({c} and {len})");
                ok = false;
            }
        } else {
            count = len;
        }
    }
    if (ok and count == null) {
        rep(b, "S002", n.span, $"an unbounded range (lo..) needs a sequence beside it for the length");
        ok = false;
    }
    if (!ok) {
        shadow_loop(b, f.body, f.captures);
        return st(b, n.span, .{ .block = outer });
    }
    const total = count.!;
    for o, k in open, [0..) {
        const from = o ?? continue;
        for i in [0..total) { seqs[k].push(b.al(), mk(b, tt.usize_t(), f.operands[k].span, .{ .int = from + (i as i512) })).!; }
    }
    if (total == 0) { // 一遍都不转（空的 #fields、占位的类型）：体不查，里面的名字算用过；LSP 照样试查一遍要里面的名字（捕获的类型不知道）
        mark_used_in(b, f.body);
        shadow_loop(b, f.body, f.captures);
    }
    const all = new_while(b); // break 的去处
    all.once = true;
    const group = new_block(b, n.span);
    var used_break = false;
    const caps = mem.alloc(b.al(), List(*hir.Local), f.captures.len).!;
    for *x in caps { x.* = .{}; }
    const first_diag = b.x.c.w.diags.items.len;
    for i in [0..total) {
        const iter = new_while(b); // continue 的去处
        iter.once = true;
        const body = new_block(b, f.body.span);
        b.push_scope();
        for *cap, k in f.captures, [0..) {
            if (k >= seqs.len) break;
            if (bind_inline_capture(b, cap, seqs[k].items[i], body)) |l| caps[k].push(b.al(), l).!;
        }
        b.loops.push(b.al(), .{ .label = f.label, .w = all, .iter }).!;
        const inner = branch(b, f.body);
        const e = b.loops.pop().!;
        b.pop_scope();
        body.stmts.push(b.al(), inner).!;
        used_break = used_break or e.used_break;
        if (e.used_cont) {
            iter.body = st(b, f.body.span, .{ .block = body });
            group.stmts.push(b.al(), st(b, f.body.span, .{ .while_ = iter })).!;
        } else {
            group.stmts.push(b.al(), st(b, f.body.span, .{ .block = body })).!;
        }
    }
    b.x.c.w.dedupe(first_diag); // 同一个错每遍都报的只留一条
    for ls in caps { // 捕获在哪一遍用到就算用到了（编译期的 if 可能只在有的一遍里用）
        var used = false;
        for l in ls.items { used = used or l.used; }
        for l in ls.items { l.used = used; }
    }
    if (used_break) {
        all.body = st(b, n.span, .{ .block = group });
        outer.stmts.push(b.al(), st(b, n.span, .{ .while_ = all })).!;
    } else {
        outer.stmts.push(b.al(), st(b, n.span, .{ .block = group })).!;
    }
    return st(b, n.span, .{ .block = outer });
}

// 反射循环 的一个序列拆成元素：常量的数组 / 元组 / 字符串取出各个常量；变量的数组 / 元组（长度知道）存进隐藏变量、按下标取
fn elements_of(b: *Body, e0: *hir.Expr, at: ast.Span, pre: *hir.Block, out: *List(*hir.Expr)) bool {
    const tt = b.tt();
    var e = e0;
    if (e.ty.data == .pointer and !e.ty.data.pointer.many and e.ty.data.pointer.elem.data == .array) e = mk_at(b, e.ty.data.pointer.elem, e.span, .{ .deref = e });
    e = ct_value(b, e);
    const t = e.ty;
    switch (e.data) {
        .str => |s| {
            for ch in s { out.push(b.al(), mk(b, tt.u8_t(), at, .{ .int = ch })).!; }
            return true;
        },
        .array_init => |xs| {
            if (is_constant(e)) {
                out.append_slice(b.al(), xs).!;
                return true;
            }
        },
        .const_slice => |arr| { // 编译期算出来的切片（plan.params）
            out.append_slice(b.al(), arr.data.array_init).!;
            return true;
        },
        .struct_init => |xs| {
            if (t.data == .struct_ and t.data.struct_.shape == .tuple and is_constant(e)) {
                out.append_slice(b.al(), xs).!;
                return true;
            }
        },
        else => {},
    }
    if (t.data == .array) {
        const base = hoist(b, e, pre, "__seq");
        for i in [0..t.data.array.len) { out.push(b.al(), mk(b, t.data.array.elem, at, .{ .index = .{ .base, .index = mk(b, tt.usize_t(), at, .{ .int = i as i512 }), .checked = false } })).!; }
        return true;
    }
    if (t.data == .struct_ and t.data.struct_.shape == .tuple) {
        const base = hoist(b, e, pre, "__seq");
        for fd, i in t.data.struct_.fields.items, [0..) { out.push(b.al(), mk(b, fd.ty, at, .{ .field = .{ .base, .index = i as u32 } })).!; }
        return true;
    }
    rep(b, "S019", at, $"'comptime' needs a sequence of known length (an array, a tuple, a string constant, #fields(T) or lo..hi), found {tname(b, t)}");
    return false;
}

// 一遍的捕获：常量登记成编译期的值（用到的地方直接是它，不生成变量），别的照普通的捕获；返回登记的变量（S103 要合并看）
fn bind_inline_capture(b: *Body, c: *ast.Capture, v0: *hir.Expr, into: *hir.Block) ?*hir.Local {
    var v = v0;
    if (c.by_ref) {
        if (!is_place(v)) {
            rep(b, "S016", c.span, $"this element has no address (it's a compile-time constant)");
            return null;
        }
        v = addr_of(b, v, c.span);
    }
    if (c.destructure or c.name == "_" or !is_constant(v) or c.by_ref) {
        bind_capture(b, c, v, into);
        return if (c.destructure or c.name == "_") null else b.find_local(c.name);
    }
    const l = declare_local(b, c.name, c.span, v.ty, false);
    b.ct_values.put(b.al(), l, v).!;
    return l;
}

fn usize_const(b: *Body, v: i512, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().usize_t(), span, .{ .int = v });
}

// for x, i in xs, [0..) body 拆成：
//   { const __n = xs.len; var __i: usize = 0; while (__i < __n) : (__i +%= 1) { const x = xs[__i]; const i = 0 + __i; body } }
// 只有一个区间时下标就是区间的类型：for k in [lo..hi) → { var __k = lo; const __hi = hi; while (__k < __hi) : (__k +%= 1) { const k = __k; body } }
fn for_loop(b: *Body, n: *ast.Node, f: *ast.For) ?*hir.Stmt {
    b.forget_assigned(n);
    if (!f.is_await) {
        if (f.comptime_source) return specialized_for(b, n, f);
        for src in f.operands {
            if (src.data == .builtin_call) {
                const name = src.data.builtin_call.name;
                if (name == "fields" or name == "decls" or name == "parts" or name == "params") return specialized_for(b, n, f);
            }
            if (src.data == .anon_init) return specialized_for(b, n, f);
            if (src.data == .ident) {
                if (b.find_local(src.data.ident)) |l| {
                    if (types.comptime_only(l.ty) or (l.ty.data == .struct_ and l.ty.data.struct_.shape == .tuple)) return specialized_for(b, n, f);
                }
            }
        }
    }
    b.runtime_depth += 1;
    if (f.operands.len == 1 and f.operands[0].data == .query) { const exit_value: ?*hir.Stmt = query_for(b, n, f, f.operands[0].data.query); b.runtime_depth -= 1; return exit_value; };
    const tt = b.tt();
    const outer = new_block(b, n.span);
    b.push_scope();
    if (f.is_await) { const exit_value: ?*hir.Stmt = await_for(b, n, f, outer); b.pop_scope(); b.runtime_depth -= 1; return exit_value; };
    if (f.captures.len != f.operands.len and f.captures.len != 0)
        rep(b, "S010", n.span, $"for has {f.operands.len} sequences but {f.captures.len} captures");
    var open_ranges: u32 = 0;
    for op in f.operands {
        if (op.data == .range and op.data.range.hi == null) {
            open_ranges += 1;
            if (open_ranges == 2) rep(b, "S005", op.span, $"a 'for' over several sequences counts with one '0..': the only range is one '0..'");
        }
    }
    var srcs: List(ForSource) = .{};
    const run_for_loop: Fn() ?*hir.Stmt = || => {
        var broken = false;
        for op in f.operands {
            var s = ForSource{};
            switch (op.data) {
                .range => |r| {
                    const start = r.lo;
                    if (start == null) {
                        rep(b, "S002", op.span, $"a loop needs a lower endpoint");
                        broken = true;
                        continue;
                    }
                    if (f.operands.len > 1 and r.math and (r.open_left or r.inclusive)) {
                        rep(b, "S002", op.span, $"a range alongside another sequence must be [lo..hi) or [lo..)");
                        broken = true;
                        continue;
                    }
                    s.open_left = r.open_left;
                    var lo = check(b, start, null);
                    var hi: ?*hir.Expr = if (r.hi) |h| check(b, h, null) else null;
                    s.inclusive = r.inclusive;
                    if (hi != null) {
                        var h = hi.!;
                        if (!unify(b, &lo, &h, op.span)) {
                            lo = mk(b, tt.error_t, op.span, .undef);
                            h = lo;
                        }
                        hi = h;
                    }
                    if (lo.ty.data == .untyped_int) {
                        lo = coerce(b, lo, tt.usize_t());
                        if (hi) |h| hi = coerce(b, h, tt.usize_t());
                    } else if (!lo.ty.is_int() and !is_err(lo.ty)) {
                        rep(b, "S002", op.span, $"a range needs integers, found {tname(b, lo.ty)}");
                    }
                    s.lo = lo;
                    s.hi = hi;
                },
                .unsupported => |what| {
                    b.x.c.unsupported(b.at(op.span), what);
                    return null;
                },
                else => {
                    var e = check(b, op, null);
                    var t = e.ty;
                    var base = t;
                    if (base.data == .pointer and !base.data.pointer.many) base = base.data.pointer.elem;
                    if (f.operands.len == 1 and base.named() != null) { // 迭代器、有 iter() 的容器、生成器
                        const nd = base.named().!;
                        named_ready(b.x.c.w, base);
                        if (nd.methods.contains("next") or nd.methods.contains("iter")) return iter_for(b, n, f, e, outer);
                    }
                    if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .array) {
                        e = mk_at(b, t.data.pointer.elem, e.span, .{ .deref = e });
                        t = t.data.pointer.elem;
                    }
                    if (t.data != .slice and t.data != .array) {
                        if (!is_err(t)) rep(b, "S002", op.span, $"for needs a slice, an array or a range, found {tname(b, t)}");
                        broken = true;
                    } else {
                        if (!is_place(e)) { // 值（函数的结果）先存进隐藏变量，只算一次
                            const tmp = hidden_local(b, "__seq", t, op.span);
                            outer.stmts.push(b.al(), var_stmt(b, op.span, tmp, e)).!;
                            e = local_ref(b, tmp, op.span);
                        }
                        s.seq = e;
                    }
                },
            }
            srcs.push(b.al(), s).!;
        }
        const loop = new_while(b);
        loop_attrs(b, loop, f.attrs, n.span);
        const single_range = srcs.items.len == 1 and srcs.items[0].seq == null and srcs.items[0].hi != null;
        var counter: *hir.Local = undefined;
        if (single_range) {
            const s = srcs.items[0];
            const ct = if (s.lo.!.ty.is_int()) s.lo.!.ty else tt.usize_t();
            counter = hidden_local(b, "__i", ct, n.span);
            counter.is_mut = true;
            outer.stmts.push(b.al(), var_stmt(b, n.span, counter, s.lo)).!;
            const hi = hidden_local(b, "__hi", ct, n.span);
            outer.stmts.push(b.al(), var_stmt(b, n.span, hi, s.hi)).!;
            const one = mk(b, ct, n.span, .{ .int = 1 });
            const step = st(b, n.span, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, counter, n.span), .rhs = one } });
            // 开左端只在 lo < hi 时前进一步。这样即使 lo 已是最大值也不会回绕。
            const guard = new_block(b, n.span);
            if (s.open_left) guard.stmts.push(b.al(), step).!;
            if (s.inclusive) {
                // lo..=hi：先看 lo <= hi，体走完再看是不是到了 hi（hi 是最大值时也不回绕）
                const at_end = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .eq, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
                const cont = new_block(b, n.span);
                cont.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = at_end, .then = st(b, n.span, .{ .break_ = .{ .target = loop } }), .otherwise = null } })).!;
                cont.stmts.push(b.al(), step).!;
                loop.cont = st(b, n.span, .{ .block = cont });
            } else {
                loop.cond = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
                loop.cont = step;
            }
            const run = st(b, n.span, .{ .while_ = loop });
            if (s.inclusive or s.open_left) {
                guard.stmts.push(b.al(), run).!;
                const cond = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = if (s.open_left) .lt else .le, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
                outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond, .then = st(b, n.span, .{ .block = guard }), .otherwise = null } })).!;
            } else outer.stmts.push(b.al(), run).!;
        } else {
            // 长度：每个有长度的（切片、数组、封顶的区间），第一个当循环的长度，别的在循环前查和它一样长
            var lens: List(*hir.Expr) = .{};
            for s in srcs.items {
                if (s.seq) |seq| {
                    lens.push(b.al(), mk_at(b, tt.usize_t(), seq.span, .{ .len = seq })).!;
                } else if (s.hi) |hi| {
                    const lo = s.lo.!;
                    if (lo.ty != tt.usize_t() and !is_err(lo.ty)) {
                        b.x.c.err("S002", lo.span, fmt.alloc_print(b.al(), $"a range beside other sequences counts in usize, found {tname(b, lo.ty)}").!);
                        continue;
                    }
                    lens.push(b.al(), mk_at(b, tt.usize_t(), hi.span, .{ .binary = .{ .op = .sub, .lhs = hi, .rhs = lo } })).!;
                }
            }
            if (lens.items.len == 0) {
                if (!broken) rep(b, "S002", n.span, $"an unbounded range (lo..) needs a slice or array beside it for the length");
                shadow_loop(b, f.body, f.captures); // LSP：序列不对（占位的类型）也试查体，里面的名字要着色、能跳
                lens.deinit(b.al());
                return null;
            }
            for *s in srcs.items {
                if (s.seq == null and s.lo != null) s.lo = coerce(b, s.lo.!, tt.usize_t());
            }
            counter = hidden_local(b, "__i", tt.usize_t(), n.span);
            counter.is_mut = true;
            const len_local = hidden_local(b, "__n", tt.usize_t(), n.span);
            outer.stmts.push(b.al(), var_stmt(b, n.span, len_local, lens.items[0])).!;
            for other in lens.items[1..] {
                outer.stmts.push(b.al(), st(b, n.span, .{ .same_len = .{ .a = local_ref(b, len_local, n.span), .b = other } })).!;
            }
            outer.stmts.push(b.al(), var_stmt(b, n.span, counter, usize_const(b, 0, n.span))).!;
            loop.cond = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, len_local, n.span) } });
            loop.cont = st(b, n.span, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, counter, n.span), .rhs = usize_const(b, 1, n.span) } });
            outer.stmts.push(b.al(), st(b, n.span, .{ .while_ = loop })).!;
            lens.deinit(b.al());
        }
        // 体：先绑上捕获
        const body = new_block(b, f.body.span);
        b.push_scope();
        for *c, k in f.captures, [0..) {
            if (k >= srcs.items.len) break;
            const s = srcs.items[k];
            const idx = local_ref(b, counter, c.span);
            var v: ?*hir.Expr = null;
            if (s.seq) |seq| {
                const elem = if (seq.ty.data == .slice) seq.ty.data.slice.elem else seq.ty.data.array.elem;
                var x = mk(b, elem, c.span, .{ .index = .{ .base = seq, .index = idx, .checked = false } });
                if (c.by_ref and !c.destructure) x = addr_of(b, x, c.span);
                v = x;
            } else if (s.lo != null) {
                if (c.by_ref) rep(b, "S016", c.span, $"a range element has no address");
                v = if (single_range) idx else mk(b, tt.usize_t(), c.span, .{ .binary = .{ .op = .add_wrap, .lhs = s.lo.!, .rhs = idx } });
            }
            bind_capture(b, c, v, body);
        }
        b.loops.push(b.al(), .{ .label = f.label, .w = loop }).!;
        const inner = branch(b, f.body);
        _ = b.loops.pop();
        body.stmts.push(b.al(), inner).!;
        b.pop_scope();
        loop.body = st(b, f.body.span, .{ .block = body });
        return st(b, n.span, .{ .block = outer });
    };
    const outcome = run_for_loop();
    srcs.deinit(b.al());
    b.pop_scope();
    b.runtime_depth -= 1;
    return outcome;
}

// for x in it body：迭代器（有 next(self: *Self) ?T 的）、有 iter() 给出迭代器的容器、生成器 co.Gen(T)，拆成
//   { var __it = it; while (true) { const __next = __it.next(); if (__next == null) break; const x = __next.?; body } }
// 临时的迭代器（count(10)、xs.iter()）归这个循环：有 deinit 的在循环结束时调（生成器的帧放掉）；
// 变量里的经它的地址走，不动它的主人。只有一个操作数；捕获按值（迭代器给的是值）
fn iter_for(b: *Body, n: *ast.Node, f: *ast.For, src0: *hir.Expr, outer: *hir.Block) ?*hir.Stmt {
    const s = n.span;
    const tt = b.tt();
    var src = src0;
    var base = src.ty;
    if (base.data == .pointer and !base.data.pointer.many) base = base.data.pointer.elem;
    const done = st(b, s, .{ .block = outer });
    if (!base.named().!.methods.contains("next")) {
        if (!is_place(src) and src.ty.data != .pointer) src = hoist(b, src, outer, "__src");
        const found_src = method_call(b, src, "iter", &.{}, s);
        if (found_src == null) {
            shadow_loop(b, f.body, f.captures);
            return done;
        }
        src = found_src;
    }
    var owns_iterator = false;
    var recv = src; // 调 next 的接收者
    if (src.ty.data != .pointer) {
        if (is_place(src) and is_mutable(src)) {
            recv = addr_of(b, src, s); // 变量里的：经地址
        } else {
            const it = hidden_local(b, "__it", src.ty, s);
            it.is_mut = true;
            outer.stmts.push(b.al(), var_stmt(b, s, it, src)).!;
            recv = local_ref(b, it, s);
            const itn = src.ty.named();
            if (itn != null and itn.!.methods.contains("deinit")) { // 归这个循环：结束时放掉
                if (method_call(b, local_ref(b, it, s), "deinit", &.{}, s)) |d| {
                    owns_iterator = true;
                    if (src.data == .local) src.data.local.released = true;
                    outer.stmts.push(b.al(), st(b, s, .{ .scope_exit = .{ .action = st(b, s, .{ .expr = d }) } })).!;
                }
            }
        }
    }
    const nx = method_call(b, recv, "next", &.{}, s);
    if (nx == null) {
        shadow_loop(b, f.body, f.captures);
        return done;
    }
    if (nx.ty.data != .optional) {
        if (!is_err(nx.ty)) rep(b, "S002", s, $"'next' gives {tname(b, nx.ty)}; a for loop needs an iterator whose next() gives ?T");
        shadow_loop(b, f.body, f.captures);
        return done;
    }
    const loop = new_while(b);
    loop_attrs(b, loop, f.attrs, n.span);
    const body = new_block(b, f.body.span);
    const next = hidden_local(b, "__next", nx.ty, s);
    body.stmts.push(b.al(), var_stmt(b, s, next, nx)).!;
    const has = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, next, s) });
    const stop = st(b, s, .{ .break_ = .{ .target = loop } });
    body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = has } }), .then = stop, .otherwise = null } })).!;
    b.push_scope();
    if (f.captures.len > 1) rep(b, "S010", s, $"a for over an iterator has one capture: '|x|'");
    if (f.captures.len != 0) {
        const c = &f.captures[0];
        if (c.by_ref) rep(b, "S016", c.span, $"an iterator gives values; '|*x|' needs a slice or an array");
        bind_capture(b, c, mk(b, nx.ty.data.optional, c.span, .{ .opt_value = .{ .opt = local_ref(b, next, s), .checked = false } }), body);
    }
    b.loops.push(b.al(), .{ .label = f.label, .w = loop, .owns_iterator }).!;
    const inner = branch(b, f.body);
    _ = b.loops.pop();
    body.stmts.push(b.al(), inner).!;
    b.pop_scope();
    loop.body = st(b, f.body.span, .{ .block = body });
    outer.stmts.push(b.al(), st(b, s, .{ .while_ = loop })).!;
    return done;
}

// 循环的属性（llvm.md 第 5 节）：@unroll / @unroll(n)、@vectorize(…)、@float_mode(.fast / .strict)
fn loop_attrs(b: *Body, w: *hir.While, attrs: []ast.Attr, at: ast.Span) void {
    for a in attrs {
        if (a.name == "float_mode") {
            const el: []const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else "";
            if (el == "fast" or el == "strict") {
                w.float_mode = if (el == "fast") 1 else 2;
            } else {
                rep(b, "S025", a.span, $"'@float_mode' takes .fast or .strict");
            }
            continue;
        }
        if (a.name != "unroll" and a.name != "vectorize") {
            other_attr(b.x.c, a, "a loop");
            continue;
        }
        const unroll = a.name == "unroll";
        const usage = if (unroll) "'@unroll' takes nothing (unroll fully) or a count (1 means don't unroll)" else "'@vectorize' takes nothing, true / false, a vector width, .independent or .require";
        if (a.args.len == 0) {
            if (unroll) w.unroll = -1 else w.vectorize = 1;
            continue;
        }
        const arg = a.args[0];
        if (!unroll and a.args.len == 1 and arg.data == .enum_lit) {
            if (arg.data.enum_lit == "independent") {
                w.vectorize = 1;
                w.independent = true;
            } else if (arg.data.enum_lit == "require") { // 一定要向量化：release 档没做成是错误 S032（生成那一步查）
                w.vectorize = 1;
                const req = b.at(at);
                var have = false;
                for x in b.x.c.w.vectorize_required.items {
                    if (x.unit == req.unit and x.begin == req.begin) have = true; // 泛型实例、贴进来的同一处只记一次
                }
                if (!have) b.x.c.w.vectorize_required.push(b.x.c.w.a, req).!;
            } else {
                rep(b, "S025", a.span, $"{usage}");
            }
            continue;
        }
        if (!unroll and arg.data == .bool_lit) {
            w.vectorize = if (arg.data.bool_lit) 1 else 0;
            continue;
        }
        const v = const_int(ct_known(check(b, arg, b.tt().int_t(32, false, false))));
        if (a.args.len != 1 or v == null or v.! == 0 or v.! > 1024) {
            rep(b, "S025", a.span, $"{usage}");
            continue;
        }
        if (unroll) {
            w.unroll = v.! as i32;
        } else {
            w.vectorize = 1;
            w.vector_width = v.! as u32;
        }
    }
}

// ---------------------------------------------------------------- 协程（syntax.md 第 19.1 节）：async fn、yield、await、for await

// 协程的帧从 std.heap 的 frame_alloc / frame_free 来（源码里有 async 时加载器读进来）：第一次碰到协程时找（找不到是 S004）
pub fn need_frames(b: *Body, at: ast.Span) void {
    const w = b.x.c.w;
    if (w.frames_ok) return;
    const a = std_decl(w, "std.heap", "frame_alloc");
    const f = std_decl(w, "std.heap", "frame_free");
    const ok = a != null and f != null and a.!.kind == .fn_ and f.!.kind == .fn_ and a.!.func != null and f.!.func != null;
    if (!ok) {
        rep(b, "S004", at, $"coroutines need std.heap's frame_alloc (the toolchain's std)");
        return;
    }
    w.frames_ok = true;
    w.frame_alloc = a.!.func;
    w.frame_free = f.!.func;
    a.!.func.!.used_outside = true; // 有协程的模块都调它们
    f.!.func.!.used_outside = true;
    want(w, a.!.func.!); // 生成时协程调它们（HIR 里没有这两个调用）：体要查
    want(w, f.!.func.!);
}

// async fn：返回类型决定是哪种协程（编译器只认约定，不写死 std 的名字；返回类型的第一个字段放协程的句柄）：
// 有 pub const Yield = T 的是生成器；有 Output = T 和 Promise（字段 0 是 T、字段 1 是等它的协程）的是任务；
// 有 Item = T 和同样的 Promise 的是流（体里既 yield 又 await、return; 结束）
fn async_fn(b: *Body, func: *hir.Function) void {
    const f = func.decl;
    if (f.is_extern or f.is_export) {
        rep(b, "S002", f.name_span, $"an async fn has a block body and can't be extern or export");
        if (f.is_extern) return;
    }
    need_frames(b, f.name_span);
    const ret = func.ty.!.data.function.ret;
    const w = b.x.c.w;
    const handle = ret.data == .struct_ and ret.data.struct_.fields.items.len != 0 and ret.data.struct_.fields.items[0].ty.data == .pointer;
    if (handle) {
        if (member_type(w, ret, "Yield")) |y| {
            func.yields = y; // 生成器
            return;
        }
        const ps = member_type(w, ret, "Promise");
        if (promise_of(ps, member_type(w, ret, "Output"))) |o| {
            func.output = o;
            func.promise = ps;
            return;
        }
        if (promise_of(ps, member_type(w, ret, "Item"))) |it| {
            func.yields = it;
            func.output = b.tt().void_t;
            func.promise = ps;
            return;
        }
    }
    if (!is_err(ret)) rep(b, "S002", if (f.ret) |r| r.span else f.name_span, $"an async fn returns a generator 'co.Gen(T)', a task 'co.Task(T)' or a stream 'co.Stream(T)', found {tname(b, ret)}");
}

// 类型里叫 name 的类型成员（pub const Yield = T）
fn member_type(w: *World, t: *Type, name: []const u8) ?*Type {
    const m = type_member(w, t, name) ?? return null;
    return if (m.kind == .type) m.ty else null;
}

// Promise 的约定：结构体，字段 0 是 v、字段 1 是等它的协程；对上给 v
fn promise_of(ps: ?*Type, v: ?*Type) ?*Type {
    const p = ps ?? return null;
    const x = v ?? return null;
    if (p.data != .struct_ or p.data.struct_.fields.items.len < 2 or p.data.struct_.fields.items[0].ty != x) return null;
    return x;
}

// 函数体里 return 看的类型：任务是它的结果（返回类型 co.Task(T) 里只放句柄），别的就是返回类型
pub fn fn_body_ret(f: *hir.Function) *Type {
    return if (f.promise != null) f.output.! else f.ty.!.data.function.ret;
}

// await t：只在任务 / 流里（不在 comptime、lambda、fn 的体里）；t 是任务（有 Output / Promise 的约定），
// 值是它的结果；await 以后 t 的帧就放掉了（任务只有一个主人）。不是任务的：有 await_suspend / await_resume 的值
pub fn await_expr(b: *Body, n: *ast.Node, value: *ast.Node) *hir.Expr {
    if (!can_await(b, n, "await")) return error_expr(b, n.span);
    return await_value(b, n, value, check(b, value, null));
}

// 普通 await 和命名等待入口使用相同的挂起边界，不允许在普通回调里挂起调用方。
pub fn can_await(b: *Body, n: *ast.Node, name: []const u8) bool {
    if (b.func == null or b.func.!.promise == null) {
        rep(b, "S013", n.span, $"'{name}' is only inside an async fn that returns a task 'co.Task(T)' or a stream 'co.Stream(T)'");
        return false;
    }
    if (b.ct_block_depth > 0) {
        rep(b, "S013", n.span, $"'{name}' can't be inside a 'comptime {{ … }}' block");
        return false;
    }
    if (b.paste != null) {
        rep(b, "S013", n.span, $"'{name}' can't be inside a specialized function's body (it would suspend the caller)");
        return false;
    }
    return true;
}

// 组合等待只收可交给 Io.spawn_task 的任务，不收普通 awaiter 或生成器。
pub fn joined_output(w: *World, t: *Type) ?*Type {
    if (t.data != .struct_ or t.data.struct_.fields.items.len == 0) return null;
    const field = t.data.struct_.fields.items[0];
    if (field.name != "handle" or field.ty.data != .pointer) return null;
    return promise_of(member_type(w, t, "Promise"), member_type(w, t, "Output"));
}

pub fn await_value(b: *Body, n: *ast.Node, value: *ast.Node, t: *hir.Expr) *hir.Expr {
    if (is_err(t.ty)) return error_expr(b, n.span);
    const w = b.x.c.w;
    const handle = t.ty.data == .struct_ and t.ty.data.struct_.fields.items.len != 0 and t.ty.data.struct_.fields.items[0].ty.data == .pointer;
    const o: ?*Type = if (handle) member_type(w, t.ty, "Output") else null;
    const ps: ?*Type = if (handle) member_type(w, t.ty, "Promise") else null;
    const promise_ok = ps != null and ps.!.data == .struct_ and ps.!.data.struct_.fields.items.len >= 2;
    if (o == null or !promise_ok) {
        if (await_awaiter(b, n, value, t)) |a| return a;
        rep(b, "S002", value.span, $"'await' waits for a task 'co.Task(T)' or a value with 'await_suspend' / 'await_resume' methods, found {tname(b, t.ty)}");
        return error_expr(b, n.span);
    }
    if (t.data == .local) t.data.local.released = true; // 交给 await 了：帧在它里面放掉
    const aw = mem.create(b.al(), hir.Await).!;
    aw.* = .{ .task = t, .promise = ps };
    return mk(b, o.!, n.span, .{ .await_ = aw });
}

// await x，x 不是任务：x 的类型（或者它指着的）有 await_suspend(self: *Self, h: *anyopaque) bool 和 await_resume(self: *Self) R
// （同 C++20 的 awaiter）。x 存进隐藏变量，挂起点调 __awaiter.await_suspend(自己的句柄)，值是 __awaiter.await_resume()
fn await_awaiter(b: *Body, n: *ast.Node, value: *ast.Node, x: *hir.Expr) ?*hir.Expr {
    const tt = b.tt();
    const w = b.x.c.w;
    const p = x.ty.data == .pointer and !x.ty.data.pointer.many;
    const nt = if (p) x.ty.data.pointer.elem else x.ty;
    const nd = nt.named() ?? return null;
    if (!nd.methods.contains("await_suspend") or !nd.methods.contains("await_resume")) return null;
    const s = n.span;
    const sus = method_of(w, nt, "await_suspend").!;
    const sus_t = sus.ty ?? return error_expr(b, s);
    const sp = sus_t.data.function.params;
    const hp_ok = sp.len == 2 and sp[1].data == .pointer and !sp[1].data.pointer.many and sp[1].data.pointer.elem == tt.anyopaque();
    if (!self_ptr(sus, nt) or !hp_ok or sus_t.data.function.ret.data != .bool_) {
        rep(b, "S002", value.span, $"'await' on {tname(b, nt)}: its 'await_suspend' must be 'fn (self: *Self, h: *anyopaque) bool'");
        return error_expr(b, s);
    }
    const res = method_of(w, nt, "await_resume").!;
    if (!self_ptr(res, nt) or res.ty.!.data.function.params.len != 1) {
        rep(b, "S002", value.span, $"'await' on {tname(b, nt)}: its 'await_resume' must be 'fn (self: *Self) T'");
        return error_expr(b, s);
    }
    const l = hidden_local(b, "__awaiter", x.ty, s);
    l.is_mut = true;
    const body = new_block(b, s);
    body.stmts.push(b.al(), var_stmt(b, s, l, x)).!;
    var self = local_ref(b, l, s);
    if (!p) self = mk(b, tt.pointer(nt, false, false, false), s, .{ .addr_of = self });
    const aw = mem.create(b.al(), hir.Await).!;
    aw.* = .{ .task = self, .promise = null, .suspend = sus };
    body.stmts.push(b.al(), st(b, s, .{ .expr = mk(b, tt.void_t, s, .{ .await_ = aw }) })).!;
    const v = method_call(b, local_ref(b, l, s), "await_resume", &.{}, s) ?? return error_expr(b, s);
    return stmt_expr(b, v.ty, s, body, v);
}

fn self_ptr(f: *hir.Function, nt: *Type) bool {
    const sig = f.ty ?? return false;
    const ps = sig.data.function.params;
    return ps.len != 0 and ps[0].data == .pointer and !ps[0].data.pointer.many and ps[0].data.pointer.elem == nt;
}

// for await x in s body（只在任务 / 流里）：s 是流，展开成
//   { var __s = s; // 循环退出时销毁 __s.handle
//     while (true) { await 只恢复 __s; if (#coro_done(__s.handle)) break; const x = #coro_promise(__s.handle, P).value; body } }
// 流归这个循环（结束、break、return 时放掉它的帧）
fn await_for(b: *Body, n: *ast.Node, f: *ast.For, outer: *hir.Block) ?*hir.Stmt {
    const s = n.span;
    const tt = b.tt();
    const w = b.x.c.w;
    const done = st(b, s, .{ .block = outer });
    if (b.func == null or b.func.!.promise == null) {
        rep(b, "S013", s, $"'for await' is only inside an async fn that returns a task or a stream");
        return done;
    }
    if (b.paste != null) rep(b, "S013", s, $"'for await' can't be inside a specialized function body");
    if (f.operands.len != 1) {
        rep(b, "S010", s, $"'for await' takes one stream");
        return done;
    }
    const src = check(b, f.operands[0], null);
    if (is_err(src.ty)) return done;
    const handle = src.ty.data == .struct_ and src.ty.data.struct_.fields.items.len != 0 and src.ty.data.struct_.fields.items[0].ty.data == .pointer;
    const ps: ?*Type = if (handle) member_type(w, src.ty, "Promise") else null;
    const item = if (handle) promise_of(ps, member_type(w, src.ty, "Item")) else null;
    if (item == null) {
        rep(b, "S002", f.operands[0].span, $"'for await' takes a stream 'co.Stream(T)', found {tname(b, src.ty)}");
        return done;
    }
    if (src.data == .local) src.data.local.released = true; // 交给循环了
    const sl = hidden_local(b, "__stream", src.ty, s);
    sl.is_mut = true;
    outer.stmts.push(b.al(), var_stmt(b, s, sl, src)).!;
    const ht = src.ty.data.struct_.fields.items[0].ty;
    const destroy = coro_intr(b, tt.void_t, s, .coro_destroy, sl, ht);
    outer.stmts.push(b.al(), st(b, s, .{ .scope_exit = .{ .action = st(b, s, .{ .expr = destroy }) } })).!;
    const loop = new_while(b);
    loop_attrs(b, loop, f.attrs, n.span);
    const body = new_block(b, f.body.span);
    const aw = mem.create(b.al(), hir.Await).!;
    aw.* = .{ .task = local_ref(b, sl, s), .promise = ps, .resume_only = true };
    body.stmts.push(b.al(), st(b, s, .{ .expr = mk(b, tt.void_t, s, .{ .await_ = aw }) })).!;
    body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = coro_intr(b, tt.bool_t, s, .coro_done, sl, ht), .then = st(b, s, .{ .break_ = .{ .target = loop } }), .otherwise = null } })).!;
    b.push_scope();
    if (f.captures.len > 1) rep(b, "S010", s, $"a for await has one capture: '|x|'");
    if (f.captures.len != 0) {
        const c = &f.captures[0];
        if (c.by_ref) rep(b, "S016", c.span, $"a stream gives values; '|*x|' needs a slice or an array");
        const pp = coro_intr(b, tt.pointer(ps.!, false, false, false), c.span, .coro_promise, sl, ht);
        bind_capture(b, c, mk(b, item.!, c.span, .{ .field = .{ .base = mk(b, ps.!, c.span, .{ .deref = pp }), .index = 0 } }), body);
    }
    b.loops.push(b.al(), .{ .label = f.label, .w = loop }).!;
    const inner = branch(b, f.body);
    _ = b.loops.pop();
    body.stmts.push(b.al(), inner).!;
    b.pop_scope();
    loop.body = st(b, f.body.span, .{ .block = body });
    outer.stmts.push(b.al(), st(b, s, .{ .while_ = loop })).!;
    return done;
}

// #coro_*(__s.handle)
fn coro_intr(b: *Body, ty: *Type, s: ast.Span, op: hir.Intr, sl: *hir.Local, ht: *Type) *hir.Expr {
    const h = mk(b, ht, s, .{ .field = .{ .base = local_ref(b, sl, s), .index = 0 } });
    const args = mem.alloc(b.al(), *hir.Expr, 1).!;
    args[0] = h;
    return mk(b, ty, s, .{ .intrinsic = .{ .op, .args } });
}

// ---------------------------------------------------------------- comptime var、comptime { … }

// 类型函数以外的 comptime var / comptime const：只在编译期有，值记在 ct_values（读到的地方直接是常量），不生成；
// 改它的地方在检查时就算（comptime_assign）。类型、#fields 的项这些只在编译期有的值也能放
fn comptime_local(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    var t: ?*Type = if (v.ty) |tn| resolve_type(b.ctx(), tn) else null;
    var init: ?*hir.Expr = null;
    if (v.value) |value| {
        if (value.data == .undefined_lit) {
            if (t) |tv| {
                init = mk(b, tv, value.span, .undef);
            } else {
                rep(b, "S006", value.span, $"'undefined' needs a type: write 'comptime var x: T = undefined;'");
            }
        } else {
            const e = expr(b, value, t);
            init = e;
            if (t == null) {
                t = e.ty;
                if (e.ty.is_untyped()) {
                    rep(b, "S006", value.span, $"this literal has no type to land on; write it: 'comptime var {v.name}: usize = …'");
                    t = b.tt().error_t;
                }
            }
        }
    } else {
        rep(b, "S019", v.name_span, $"a comptime var needs an initial value (write '= undefined' to fill it in later)");
    }
    const ty = t ?? b.tt().error_t;
    const l = declare_local(b, v.name, v.name_span, ty, !v.is_const);
    var c: ?*hir.Expr = null;
    if (init != null and !is_err(ty) and !is_err(init.!.ty)) c = if (is_constant(init.!)) init else ct_eval(b, init.!, b.at(v.value.!.span), false);
    b.ct_values.put(b.al(), l, c ?? error_expr(b, n.span)).!; // 算不了：读到的地方不再连带报错
    if (l.is_mut) b.ct_vars.put(b.al(), l, b.runtime_depth).!;
    return st(b, n.span, .{ .block = new_block(b, n.span) });
}

// 改的是 comptime var（x = …、x += …、x.f = …、x[i] = …）：outer 是 lambda 外面的（在 lambda 里改是错）
const CtVar = struct { local: *hir.Local, outer: bool };

fn ct_var_of(b: *Body, lhs: *ast.Node) ?CtVar {
    var x = lhs;
    while (true) {
        switch (x.data) {
            .field => |f| x = f.base,
            .index => |ix| x = ix.base,
            .ident => |name| {
                if (b.find_local(name)) |l| return if (b.ct_vars.contains(l) and b.ct_values.contains(l)) CtVar{ .local = l, .outer = false } else null;
                var p = b.parent;
                while (p) |o| {
                    if (o.find_local(name)) |l| return if (o.ct_vars.contains(l)) CtVar{ .local = l, .outer = true } else null;
                    p = o.parent;
                }
                return null;
            },
            else => return null,
        }
    }
}

// 改 comptime var：照常查这句（x 当普通的局部变量），和 x 现在的值一起交给解释器跑，结果记回去。
// 运行时的循环 / 分支 / lambda 里改是错：跑几次、走不走运行时才知道（反射循环、编译期就知道的 if 不算）
fn comptime_assign(b: *Body, n: *ast.Node, a: ast.Assign, cv: CtVar) ?*hir.Stmt {
    const l = cv.local;
    const empty = st(b, n.span, .{ .block = new_block(b, n.span) });
    if (cv.outer or b.runtime_depth > b.ct_vars.get(l).!) {
        rep(b, "S028", n.span, $"'{l.name}' is a comptime var: it changes only where the code runs at compile time, not inside a runtime loop, branch or lambda (use a compile-time sequence, an 'if' known at compile time, or a 'comptime {{ … }}' block)");
        return empty;
    }
    const w = b.x.c.w;
    const old = b.ct_values.remove(l).!;
    const depth = b.ct_vars.remove(l).!;
    const errs = w.errors;
    const s = assign(b, n, a);
    b.ct_vars.put(b.al(), l, depth).!;
    var now: ?*hir.Expr = null;
    if (w.errors == errs and !is_err(old.ty)) {
        const pre = new_block(b, n.span);
        pre.stmts.push(b.al(), var_stmt(b, n.span, l, old)).!;
        if (s != null) pre.stmts.push(b.al(), s).!;
        now = ct_eval(b, stmt_expr(b, l.ty, n.span, pre, local_ref(b, l, n.span)), b.at(n.span), false);
    }
    b.ct_values.put(b.al(), l, now ?? old).!;
    return empty;
}

const CtVal = struct { local: *hir.Local, value: *hir.Expr };

// comptime { … }（函数里）：块里的代码全在编译期跑（循环、分支在这里也是编译期跑），不生成代码。看得见的 comptime var
// 在块里是普通的变量：求值时先按现在的值声明，跑完把新值记回去；读运行时的局部变量是错（S028）；return / 外面的 break 不能跳出
fn comptime_block(b: *Body, blk_n: *ast.Node, at: ast.Span) *hir.Stmt {
    const w = b.x.c.w;
    const tt = b.tt();
    var vars: List(CtVal) = .{};
    var it = b.ct_vars.iter();
    while (it.next()) |e| {
        const v = b.ct_values.get(e.key) ?? continue;
        if (b.find_local(e.key.name) == e.key) vars.push(b.al(), .{ .local = e.key, .value = v }).!;
    }
    for x in vars.items { _ = b.ct_values.remove(x.local); }
    const floor = b.loop_floor; // 块里的 break / continue 只找块里的循环
    b.loop_floor = b.loops.items.len;
    b.ct_block_depth += 1;
    const errs = w.errors;
    const body = block(b, blk_n, blk_n.data.block.stmts);
    b.ct_block_depth -= 1;
    b.loop_floor = floor;
    var ok = w.errors == errs;
    for x in vars.items { ok = ok and !is_err(x.value.ty); }
    var r: ?*hir.Expr = null;
    if (ok) {
        const pre = new_block(b, at);
        var ts: List(*Type) = .{};
        var outs: List(*hir.Expr) = .{};
        for x in vars.items {
            pre.stmts.push(b.al(), var_stmt(b, at, x.local, x.value)).!;
            ts.push(b.al(), x.local.ty).!;
            outs.push(b.al(), local_ref(b, x.local, at)).!;
        }
        pre.stmts.push(b.al(), st(b, at, .{ .block = body })).!;
        const e = if (vars.items.len == 0) stmt_expr(b, tt.void_t, at, pre, mk(b, tt.void_t, at, .undef)) else stmt_expr(b, tt.tuple(ts.items), at, pre, mk(b, tt.tuple(ts.items), at, .{ .struct_init = outs.to_owned_slice(b.al()).! }));
        r = ct_eval(b, e, b.at(at), false);
        ts.deinit(b.al());
    }
    for x, i in vars.items, [0..) {
        var v = x.value;
        if (r != null and r.!.data == .struct_init and i < r.!.data.struct_init.len) v = r.!.data.struct_init[i];
        b.ct_values.put(b.al(), x.local, v).!;
    }
    const exit_value: *hir.Stmt = st(b, at, .{ .block = new_block(b, at) });
    vars.deinit(b.al());
    return exit_value;
}

// 顶层的 comptime { … }：一个编译期跑一次的函数（不生成；断言布局、查编译期算的表对不对用），模块的函数体都查完以后跑
// 实例套实例（泛型函数里又造了别的实例、调了泛型类型实例的方法）：造它的函数也是实例时一层层往外附注，直到用的人自己的代码
//（同 C++ 的 required from here）；最多 8 层
pub fn note_made_chain(w: *World, first_diag: usize, func: *hir.Function) void {
    var f = func.made_in;
    var depth: u32 = 0;
    while (f) |g| : (depth += 1) {
        if (depth >= 8) break;
        // 泛型类型实例的方法：第一次调它的地方（它的 site 是类型实例造出来的地方）；泛型函数的实例：造它的地方
        const at = w.first_call.get(g) ?? (if (g.site.end > g.site.begin) g.site else break);
        w.note_since(first_diag, at, fmt.alloc_print(w.a, $"in '{g.display}', used here").!);
        f = g.made_in;
    }
}

// comptime { … } 块：查一遍、在编译期跑一次。x 是它所在的地方（顶层的是模块；类型里的带着类型和泛型实例的绑定），
// site 是类型实例造出来的地方（块里报的错附注指过去：泛型的实参写错了，用的人要看那里）
pub fn run_comptime_block(x: Ctx, n: *ast.Node, symbol: []const u8, site: ?Span) void {
    const blk_n = n.data.comptime_expr;
    if (blk_n.data != .block) return;
    const c = x.c;
    const a = c.al();
    const tt = c.w.types;
    const decl = mem.create(a, ast.FnDecl).!;
    decl.* = .{ .name = "comptime block", .name_span = n.span, .body = blk_n };
    const func = mem.create(a, hir.Function).!;
    func.* = .{ .decl, .display = "comptime block", .symbol, .unit = c.unit, .ty = tt.function(&.{}, tt.void_t), .comptime_only = true };
    c.w.functions.push(c.w.a, func).!;
    const errors = c.w.errors;
    const first_diag = c.w.diags.items.len;
    const release_value: Fn() void = || => { if (site != null) {
        if (c.w.diags.items.len > first_diag) c.w.note_since(first_diag, site, fmt.alloc_print(a, $"in the instance '{types.type_name(a, x.owner.!)}' made here").!);
    } };;
    var b = Body{ .x, .func, .ct_block_depth = 1 };
    b.push_scope();
    const body = new_block(&b, blk_n.span);
    push_stmts(&b, body, blk_n.data.block.stmts);
    func.body = body;
    finish_body(&b, func, blk_n.span, errors);
    if (c.w.errors != errors) { release_value(); return; };
    _ = ct_eval(&b, stmt_expr(&b, tt.void_t, n.span, body, mk(&b, tt.void_t, n.span, .undef)), c.at(n.span), false);
    release_value();
}

// ---------------------------------------------------------------- 捕获

// if (opt) |v| / while (opt) |v| 的条件：可选算一次存进隐藏变量（|*v| 时要原来的位置）；返回“有值”，payload 是捕获拿到的东西
// x is T name：x 是 ?T 时同 |name| 捕获（T 要是它的载荷类型）；是联合时先把 x 存下、比标签，name 是那一支的载荷
fn is_binding(b: *Body, cond: *ast.Node, c: *ast.Capture, pre: *hir.Block, payload: *?*hir.Expr) ?*hir.Expr {
    const bin = cond.data.binary;
    const value = check_optional(b, bin.lhs);
    if (value.ty.data == .optional) {
        const want = resolve_type(b.ctx(), bin.rhs);
        if (want != value.ty.data.optional and !is_err(want)) rep(b, "S002", bin.rhs.span, $"this is {tname(b, value.ty)}: 'is' can only ask for {tname(b, value.ty.data.optional)}");
        return capture_subject(b, value, bin.lhs, c, pre, payload);
    }
    if (value.ty.data == .union_ and !value.ty.data.union_.choice and value.ty.data.union_.tag != null and bin.rhs.data == .enum_lit) {
        // union(enum)：v is .名字 x，x 是那个变体带的值
        var at: u32 = 0;
        const which = tagged_variant(b, value.ty, bin.rhs, &at) ?? return null;
        const u = value.ty.data.union_;
        const payload_t = u.variants.items[at].payload;
        if (payload_t.data == .void_) {
            rep(b, "S002", c.span, $"'.{bin.rhs.data.enum_lit}' carries no value to bind");
            return null;
        }
        const tmp = hidden_local(b, "__is", value.ty, bin.lhs.span);
        pre.stmts.push(b.al(), var_stmt(b, bin.lhs.span, tmp, value)).!;
        payload.* = mk(b, payload_t, c.span, .{ .payload = .{ .base = local_ref(b, tmp, bin.lhs.span), .variant = at, .checked = false } });
        const tag = mk(b, u.tag.!, bin.lhs.span, .{ .tag_of = local_ref(b, tmp, bin.lhs.span) });
        return mk(b, b.tt().bool_t, cond.span, .{ .compare = .{ .op = .eq, .lhs = tag, .rhs = which } });
    }
    if (value.ty.data == .error_set) { // catch |e| 里：e is FsError f
        const t = resolve_type(b.ctx(), bin.rhs);
        if (!throwable(t) or t.data.enum_.members.items.len == 0) {
            if (!is_err(t)) rep(b, "S002", bin.rhs.span, $"an error 'is' only a plain enum, not {tname(b, t)}");
            return null;
        }
        const tmp = hidden_local(b, "__is", value.ty, bin.lhs.span);
        pre.stmts.push(b.al(), var_stmt(b, bin.lhs.span, tmp, value)).!;
        payload.* = error_to_enum(b, local_ref(b, tmp, bin.lhs.span), t, c.span);
        return error_is(b, local_ref(b, tmp, bin.lhs.span), t, bin.rhs.span);
    }
    if (value.ty.data != .union_ or !value.ty.data.union_.choice) {
        if (!is_err(value.ty)) rep(b, "S002", cond.span, $"'is' needs a union or an optional, found {tname(b, value.ty)}");
        return null;
    }
    const u = value.ty.data.union_;
    const i = choice_index(b, u, bin.rhs) ?? return null;
    const tmp = hidden_local(b, "__is", value.ty, bin.lhs.span);
    pre.stmts.push(b.al(), var_stmt(b, bin.lhs.span, tmp, value)).!;
    payload.* = mk(b, u.variants.items[i].payload, c.span, .{ .payload = .{ .base = local_ref(b, tmp, bin.lhs.span), .variant = i as u32, .checked = false } });
    const tag_t = u.tag.!;
    const tag = mk(b, tag_t, bin.lhs.span, .{ .tag_of = local_ref(b, tmp, bin.lhs.span) });
    const which = mk(b, tag_t, bin.rhs.span, .{ .int = i as i512 });
    return mk(b, b.tt().bool_t, cond.span, .{ .compare = .{ .op = .eq, .lhs = tag, .rhs = which } });
}

fn capture_subject(b: *Body, o0: *hir.Expr, cond: *ast.Node, c: *ast.Capture, pre: *hir.Block, payload: *?*hir.Expr) ?*hir.Expr {
    payload.* = null;
    var o = o0;
    const tt = b.tt();
    if (o.ty.data != .optional) {
        if (!is_err(o.ty)) rep(b, "S002", cond.span, $"a capture '|x|' needs an optional here, found {tname(b, o.ty)}");
        return null;
    }
    const elem = o.ty.data.optional;
    if (c.by_ref) {
        if (elem.data == .pointer) {
            rep(b, "S002", c.span, $"the value of {tname(b, o.ty)} is already a pointer: write '|x|'");
            if (b.x.c.text_before(b.at(c.span), "*")) |star| b.x.c.fix("drop the '*'", star, "");
            return null;
        }
        if (!is_place(o)) {
            const tmp = hidden_local(b, "__optional", o.ty, cond.span);
            pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o)).!;
            o = local_ref(b, tmp, cond.span);
        }
        const v = mk(b, elem, c.span, .{ .opt_value = .{ .opt = o, .checked = false } });
        payload.* = addr_of(b, v, c.span);
        return mk(b, tt.bool_t, cond.span, .{ .opt_has = o });
    }
    const tmp = hidden_local(b, "__opt", o.ty, cond.span);
    pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o)).!;
    payload.* = mk(b, elem, c.span, .{ .opt_value = .{ .opt = local_ref(b, tmp, cond.span), .checked = false } });
    return mk(b, tt.bool_t, cond.span, .{ .opt_has = local_ref(b, tmp, cond.span) });
}

// if (x) |v| A else |e| B 的条件：x 是可选（|v| 是值），或者错误联合（|v| 是值、else |e| 是错误）；返回“走 then”的条件
pub fn cond_capture(b: *Body, cond: *ast.Node, c: ?*ast.Capture, else_c: ?*ast.Capture, pre: *hir.Block, payload: *?*hir.Expr, err: *?*hir.Expr) ?*hir.Expr {
    payload.* = null;
    err.* = null;
    const tt = b.tt();
    if (c != null and cond.data == .binary and cond.data.binary.op == .kw_is) return is_binding(b, cond, c.!, pre, payload);
    const o = check_optional(b, cond);
    if (o.ty.data == .error_union) {
        const eu = o.ty.data.error_union;
        if (else_c == null) rep(b, "S002", cond.span, $"an 'if' on an error union needs 'else |e|' (or handle it with 'catch')");
        const tmp = hidden_local(b, "__res", o.ty, cond.span);
        pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o)).!;
        if (c != null) {
            if (c.by_ref) {
                rep(b, "S002", c.span, $"'|*x|' isn't supported on an error union; write '|x|'");
                if (b.x.c.text_before(b.at(c.span), "*")) |star| b.x.c.fix("drop the '*'", star, "");
            } else if (eu.payload.data != .void_) {
                payload.* = mk(b, eu.payload, c.span, .{ .err_value = local_ref(b, tmp, cond.span) });
            } else if (!c.destructure and c.name != "_") {
                rep(b, "S002", c.span, $"{tname(b, o.ty)} carries no value to capture");
            }
        }
        err.* = mk(b, eu.set, cond.span, .{ .err_code = local_ref(b, tmp, cond.span) });
        const is_e = mk(b, tt.bool_t, cond.span, .{ .err_is_err = local_ref(b, tmp, cond.span) });
        return mk(b, tt.bool_t, cond.span, .{ .unary = .{ .op = .not, .operand = is_e } });
    }
    if (else_c != null) {
        if (!is_err(o.ty)) rep(b, "S002", else_c.span, $"'else |e|' needs an error union, found {tname(b, o.ty)}");
    }
    const cap = c ?? return if (o.ty.data == .bool_) o else null;
    return capture_subject(b, o, cond, cap, pre, payload);
}

// 捕获登记成当前作用域的局部变量（出错时照样登记，类型是出过错的）；拆开的是解构那一步
pub fn bind_capture(b: *Body, c: *ast.Capture, payload: ?*hir.Expr, into: *hir.Block) void {
    bind_pattern(b, c, payload, into, false);
}

// mut：var 的解构，拆出来的变量能改
fn bind_pattern(b: *Body, c: *ast.Capture, payload: ?*hir.Expr, into: *hir.Block, mut: bool) void {
    if (c.destructure) {
        destructure(b, c, payload, into, mut);
        return;
    }
    if (c.name == "_") return;
    const ok = payload != null and !is_err(payload.!.ty);
    const l = declare_local(b, c.name, c.span, if (ok) payload.!.ty else b.tt().error_t, mut);
    if (ok) into.stmts.push(b.al(), var_stmt(b, c.span, l, payload)).!;
}

// 模式里的名字都登记成出过错的（报过错以后，体里用到它们不接着报）
fn declare_failed(b: *Body, c: *ast.Capture) void {
    const et = b.tt().error_t;
    if (!c.destructure) {
        if (c.name != "_" and c.name.len != 0) _ = declare_local(b, c.name, c.span, et, false);
        return;
    }
    for f in c.fields {
        if (f.sub) |sub| declare_failed(b, sub) else _ = declare_local(b, f.name, f.span, et, false);
    }
}

// .{ .x, .y = w, .z = .{ … } }：值先存进隐藏变量（只算一次），再按字段一个个绑；经指针的也能拆
// .{ a, b }（元组）：按位置一个个绑，个数要对上，_ 不要那一个；mut：var 的解构，拆出来的变量能改
pub fn destructure(b: *Body, c: *ast.Capture, v: ?*hir.Expr, into: *hir.Block, mut: bool) void {
    if (c.by_ref) rep(b, "S002", c.span, $"'*' can't take a destructuring '.{{ … }}'; take '|*x|' and use 'x.field'");
    if (v == null or is_err(v.!.ty) or c.by_ref) {
        declare_failed(b, c);
        return;
    }
    var base = v.!;
    var t = base.ty;
    if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .struct_) {
        base = mk_at(b, t.data.pointer.elem, base.span, .{ .deref = base });
        t = t.data.pointer.elem;
    }
    const is_struct = t.data == .struct_;
    if (c.positional) {
        var named = false;
        for f in c.fields { named = named or f.name.len != 0; }
        if (named) {
            rep(b, "S002", c.span, $"a pattern names every field ('.{{ .x, .y }}') or none ('.{{ a, b }}' for a tuple)");
            declare_failed(b, c);
            return;
        }
        if (!is_struct or t.data.struct_.shape != .tuple) {
            const hint = if (is_struct) " (name the fields: '.{ .x, .y }')" else "";
            rep(b, "S002", c.span, $"'.{{ a, b }}' destructures a tuple, found {tname(b, t)}{hint}");
            declare_failed(b, c);
            return;
        }
        if (c.fields.len != t.data.struct_.fields.items.len) {
            rep(b, "S002", c.span, $"{tname(b, t)} has {t.data.struct_.fields.items.len} elements, the pattern has {c.fields.len}");
            declare_failed(b, c);
            return;
        }
    } else if (!is_struct) {
        rep(b, "S002", c.span, $"only a struct can be destructured, found {tname(b, t)} ('.{{ .field }}' takes a struct's fields)");
        declare_failed(b, c);
        return;
    }
    const info = t.data.struct_;
    if (!is_place(base)) {
        const tmp = hidden_local(b, "__pat", t, c.span);
        into.stmts.push(b.al(), var_stmt(b, c.span, tmp, base)).!;
        base = local_ref(b, tmp, c.span);
    }
    for f, k in c.fields, [0..) {
        var i = k;
        if (!c.positional) {
            const found_i = info.field_index(f.name);
            if (found_i == null) {
                rep(b, "S012", f.span, $"'{tname(b, t)}' has no field '{f.name}'");
                if (f.sub) |sub| declare_failed(b, sub) else _ = declare_local(b, f.name, f.span, b.tt().error_t, mut);
                continue;
            }
            i = found_i;
        }
        const fv = mk(b, info.fields.items[i].ty, f.span, .{ .field = .{ .base, .index = i as u32 } });
        if (!c.positional) member_use(b, f.span, t, f.name, f.sub == null); // .x：字段，也是绑的同名变量
        if (f.sub) |sub| {
            bind_pattern(b, sub, fv, into, mut);
        } else {
            const l = declare_local(b, f.name, f.span, fv.ty, mut);
            code_index.index_hint(b.x.c, b.at(f.span), fv.ty);
            into.stmts.push(b.al(), var_stmt(b, f.span, l, fv)).!;
        }
    }
}

// const .{ .x, .y } = p; / var .{ a, b } = pair;：右边算一次（不是变量时先存起来），拆出来的变量登记在这一层（syntax.md 第 3 节）
fn destructure_var(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    if (v.ty) |tn| rep(b, "S002", tn.span, $"a destructuring declaration takes its types from the value; drop ': T'");
    for a in v.attrs { rep(b, "S025", a.span, $"'@{a.name}' doesn't apply to a destructuring declaration"); }
    var rhs: ?*hir.Expr = if (v.value) |x| expr(b, x, null) else null;
    if (rhs != null and rhs.!.ty.is_untyped()) {
        rep(b, "S006", v.value.!.span, $"this literal has no type to destructure");
        rhs = null;
    }
    const out = new_block(b, n.span);
    destructure(b, v.pattern.!, rhs, out, !v.is_const);
    return st(b, n.span, .{ .block = out });
}

// .{ a, b } = .{ b, a }; / .{ .lo, .hi } = bounds(xs);：右边先整个算出来放进隐藏变量，再逐个赋给已有的变量（syntax.md 第 3 节）
fn destructure_assign(b: *Body, n: *ast.Node, a: ast.Assign) ?*hir.Stmt {
    const pat = a.lhs.data.anon_init;
    var rhs = check(b, a.rhs, null);
    if (is_err(rhs.ty)) return null;
    var t = rhs.ty;
    if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .struct_) {
        rhs = mk_at(b, t.data.pointer.elem, rhs.span, .{ .deref = rhs });
        t = t.data.pointer.elem;
    }
    var positional = false;
    for it in pat { positional = positional or (it.name.len == 0 and it.value.data != .enum_lit); }
    if (t.data != .struct_ or (positional and t.data.struct_.shape != .tuple)) {
        const what = if (positional) "'.{ a, b } = …' destructures a tuple" else "'.{ .x, .y } = …' destructures a struct";
        rep(b, "S002", a.lhs.span, $"{what}, found {tname(b, t)}");
        return null;
    }
    const info = t.data.struct_;
    if (positional and pat.len != info.fields.items.len) {
        rep(b, "S002", a.lhs.span, $"{tname(b, t)} has {info.fields.items.len} elements, the pattern has {pat.len}");
        return null;
    }
    const blk = new_block(b, n.span);
    const tmp = hidden_local(b, "__rhs", t, a.rhs.span);
    blk.stmts.push(b.al(), var_stmt(b, a.rhs.span, tmp, rhs)).!;
    for it, k in pat, [0..) {
        const target = it.value;
        var i = k;
        if (!positional) { // .lo（赋给同名的变量）、.lo = x
            const name = if (it.name.len == 0) target.data.enum_lit else it.name;
            const found_i2 = info.field_index(name);
            if (found_i2 == null) {
                rep(b, "S012", target.span, $"'{tname(b, t)}' has no field '{name}'");
                continue;
            }
            i = found_i2;
            if (it.name.len == 0) {
                const l = b.find_local(name);
                if (l == null) {
                    rep(b, "S001", target.span, $"unknown variable '{name}' to assign field '{name}' to");
                    continue;
                }
                l.used = true;
                if (!l.is_mut) rep(b, "S009", target.span, $"can't assign to '{name}': declare it with 'var'");
                const fv = mk(b, info.fields.items[i].ty, target.span, .{ .field = .{ .base = local_ref(b, tmp, a.rhs.span), .index = i as u32 } });
                blk.stmts.push(b.al(), st(b, target.span, .{ .assign = .{ .lhs = local_ref(b, l, target.span), .rhs = coerce(b, fv, l.ty) } })).!;
                continue;
            }
        }
        if (target.data == .ident and target.data.ident == "_") continue;
        const lhs = check(b, target, null);
        if (is_err(lhs.ty)) continue;
        if (!is_place(lhs) or !is_mutable(lhs)) {
            rep(b, "S009", target.span, $"can't assign to this: only variables declared with 'var', fields and elements");
            continue;
        }
        const fv = mk(b, info.fields.items[i].ty, target.span, .{ .field = .{ .base = local_ref(b, tmp, a.rhs.span), .index = i as u32 } });
        blk.stmts.push(b.al(), st(b, target.span, .{ .assign = .{ .lhs, .rhs = coerce(b, fv, lhs.ty) } })).!;
    }
    return st(b, n.span, .{ .block = blk });
}

pub fn capture_body(b: *Body, body: *ast.Node, c: *ast.Capture, payload: ?*hir.Expr) *hir.Block {
    const blk = new_block(b, body.span);
    b.push_scope();
    bind_capture(b, c, payload, blk);
    if (body.data == .block) {
        push_stmts(b, blk, body.data.block.stmts);
    } else if (stmt(b, body)) |s| {
        blk.stmts.push(b.al(), s).!;
    }
    b.pop_scope();
    return blk;
}

// if (x) |v| A else |e| B（语句）
fn if_capture(b: *Body, n: *ast.Node, i: ast.If) *hir.Stmt {
    b.runtime_depth += 1;
    const tt = b.tt();
    const outer = new_block(b, n.span);
    var payload: ?*hir.Expr = null;
    var err: ?*hir.Expr = null;
    const has = cond_capture(b, i.cond, i.capture, i.else_capture, outer, &payload, &err);
    const then_hint = branch_hint(b, i.then);
    const else_hint = branch_hint(b, i.otherwise);
    const then = if (i.capture) |cap| st(b, i.then.span, .{ .block = capture_body(b, i.then, cap, payload) }) else branch(b, i.then);
    var otherwise: ?*hir.Stmt = null;
    if (i.otherwise) |o| {
        otherwise = if (i.else_capture) |ec| st(b, o.span, .{ .block = capture_body(b, o, ec, err) }) else branch(b, o);
    }
    const cond = if (has != null) hinted(b, has, then_hint, else_hint, i.cond.span) else mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond, .then, .otherwise } })).!;
    const exit_value: *hir.Stmt = st(b, n.span, .{ .block = outer });
    b.runtime_depth -= 1;
    return exit_value;
}

// ---------------------------------------------------------------- 编译期的值、初值、默认值

// 编译期就知道的值（syntax.md 第 16 节）：字面量、它们组成的结构体 / 数组 / 可选、错误、类型、函数的地址
pub fn is_constant(e: *const hir.Expr) bool {
    return switch (e.data) {
        .int, .float, .rat, .float_bits, .bool_, .str, .undef, .type_value, .opt_none, .error_const, .fn_ref => true,
        .struct_init, .array_init => |xs| {
            for x in xs {
                if (!is_constant(x)) return false;
            }
            return true;
        },
        .union_init => |u| u.payload == null or is_constant(u.payload.!),
        .opt_wrap, .const_slice => |x| is_constant(x),
        .cast => |c| switch (c.kind) {
            .int_resize => c.value.data == .int,
            .slice_ptr, .slice_to_const => c.value.data == .str, // "…" 当 [*:0]const u8：字面量的地址链接时就定了
            else => false,
        },
        else => false,
    };
}

// 表达式里有没有调函数（全局变量的初值要编译期跑函数得写 comptime）
pub fn calls_function(e: *hir.Expr) bool {
    if (e.data == .call or e.data == .call_value or e.data == .iface_call) return true;
    var found = false;
    hir.each_child(e, |c| => {
        found = found or calls_function(c);
    });
    return found;
}

// 编译期知道的整数：常量、读没定类型 / 不可改的常量全局变量、整数之间的转换
pub fn const_int(e: *const hir.Expr) ?i512 {
    switch (e.data) {
        .int => |v| return v,
        .global => |g| {
            if (g.is_mut) return null;
            const init = g.init ?? return null;
            return const_int(init);
        },
        .cast => |c| {
            if (c.kind != .int_resize) return null;
            return const_int(c.value);
        },
        else => return null,
    }
}

// 读到的常量全局变量换成它的值（字段的默认值写常量的名字：state: u32 = unlocked）
pub fn ct_known(e: *hir.Expr) *hir.Expr {
    if (e.data == .global) {
        const g = e.data.global;
        if (!g.is_mut) {
            if (g.init) |init| {
                if (is_constant(init)) return init;
            }
        }
    }
    return e;
}

// 编译期求值（selfhost/sema/eval.bsl）：检查器帮的忙——调到的函数先查体（还没移植完的函数不跑，这段也记成没移植）、
// 外层的 const 局部变量的初值；quiet 时算不了不报（不写 comptime 也在编译期算的：全局常量的初值、数组的长度）
pub fn ct_eval(b: *Body, e: *hir.Expr, at: Span, quiet: bool) ?*hir.Expr {
    const w = b.x.c.w;
    const hooks = eval.Hooks{
        .ensure_body = |f| => ensure_body(w, f),
        .const_local = |l| => const_init(b, l),
    };
    return eval.run(w, hooks, e, at, quiet);
}

// 编译期调到的函数：还没查函数体的先查（在它所在的模块里；正在查的不再查）
pub fn ensure_body(w: *World, f: *hir.Function) bool {
    if (f.body != null) return true;
    if (f.decl.body == null or f.is_extern or f.checking or f.ty == null) return false;
    check_body(&w.mods[f.unit], f);
    return f.body != null;
}

fn const_init(b: *Body, l: *hir.Local) ?*hir.Expr {
    var at: ?*Body = b;
    while (at) |x| : (at = x.parent) {
        if (x.const_inits.get(l)) |e| return e;
        if (x.ct_values.get(l)) |e| return e;
    }
    return null;
}

// 正在查的是类型函数（返回 type 的函数：整个在编译期跑）
pub fn in_type_fn(b: *const Body) bool {
    const f = b.func ?? return false;
    const t = f.ty ?? return false;
    return t.data.function.ret.data == .meta;
}

// 当类型用的值（类型函数的结果、编译期就知道条件的 if 选的类型）：要检查时就知道
pub fn type_of_value(b: *Body, e: *hir.Expr, at: ast.Span) *Type {
    const k = ct_value(b, e);
    if (is_err(k.ty)) return b.tt().error_t;
    if (k.data == .type_value) return k.data.type_value;
    if (k.ty.data == .meta) {
        rep(b, "S019", at, $"this type must be known while checking (a 'type' variable of a type function can't be used as a type)");
    } else {
        rep(b, "S018", at, $"a type was expected here, found a value of type {tname(b, k.ty)}");
    }
    return b.tt().error_t;
}

// 函数体以外写的、要查成值才知道的类型（const Owner = OwnerT();、const Slot = if (builtin.profile) On else Off;）
pub fn type_outside(x: Ctx, n: *ast.Node) *Type {
    var b = Body{ .x };
    const e = check(&b, n, null);
    return type_of_value(&b, e, n.span);
}

// 不写 comptime 也在编译期算的（全局常量的初值、数组的长度、默认值）：常量和它们不调函数算出来的折成常量；算不了给 null，不报错
pub fn fold(b: *Body, e: *hir.Expr, at: ast.Span) ?*hir.Expr {
    if (is_constant(e)) return e;
    if (is_err(e.ty) or calls_function(e)) return null;
    return ct_eval(b, e, b.at(at), true);
}

// 编译期就知道的值折成常量（常量、初值是常量的 const 局部变量、常量的全局、它们不调函数算出来的）；不知道的原样返回，不报错
pub fn ct_value(b: *Body, e: *hir.Expr) *hir.Expr {
    if (is_constant(e) or !ct_leaves(b, e)) return e;
    return ct_eval(b, e, e.span, true) ?? e;
}

fn ct_leaves(b: *Body, e: *hir.Expr) bool {
    switch (e.data) {
        .local => |l| return const_init(b, l) != null,
        .global => |g| return !g.is_mut and g.init != null and is_constant(g.init.!),
        .binary => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .compare => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .logical => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .unary => |x| return ct_leaves(b, x.operand),
        .cast => |x| return ct_leaves(b, x.value),
        .field => |x| return ct_leaves(b, x.base),
        .index => |x| return ct_leaves(b, x.base) and ct_leaves(b, x.index),
        .len, .opt_wrap => |x| return ct_leaves(b, x),
        .size_of => return true, // #size_of / #align_of：照生成时的布局算
        .struct_init, .array_init => |xs| { // .{ .x = -1e30, … }：字段都算得出就整个折掉
            for x in xs {
                if (!ct_leaves(b, x)) return false;
            }
            return true;
        },
        else => return is_constant(e),
    }
}

// 编译期就知道走不到、没有查的代码（if (builtin.os == .windows) 的另一支）：里面出现的名字对应的局部变量、本模块的声明记成用过
// （不然只在那支里用的参数、import 会报 S103 / S102）
// LSP（索引、补全开着）：不查的那支（别的平台的代码）也试着查一遍，只为它里面的名字的着色、跳转、悬停、补全。
// 报的错、要生成和要查体的函数、登记的局部变量都去掉（同 C++ 版的 shadow_check）；按运行时的分支查（里面改不了 comptime var，
// 不然会改掉真走的代码看到的值）
pub fn shadow_check(b: *Body, n: *ast.Node) void {
    shadow(b, n, true, &.{});
}

pub fn shadow_expr(b: *Body, n: *ast.Node) void {
    shadow(b, n, false, &.{});
}

// 反射循环 一遍都不转时的体：捕获登记成类型是错误的局部变量
fn shadow_loop(b: *Body, n: *ast.Node, caps: []ast.Capture) void {
    shadow(b, n, true, caps);
}

fn shadow(b: *Body, n: *ast.Node, is_stmt: bool, caps: []ast.Capture) void {
    const w = b.x.c.w;
    if (w.opts.index == null and w.opts.probe == null) return;
    const mark = w.mark();
    const fns = w.functions.items.len;
    const ct_mark = b.ct_error_mark; // 里面记的位置在去掉的诊断里：照原样恢复
    const locals = b.locals.items.len;
    const release_value: Fn() void = || => {
        b.ct_error_mark = ct_mark;
        b.locals.items = b.locals.items[0..locals];
    };
    var queued: List(usize) = .{};
    for *m in w.mods { queued.push(b.al(), m.bodies.items.len).!; }
    b.runtime_depth += 1;
    if (is_stmt) {
        b.push_scope();
        for *cap in caps {
            if (!cap.destructure and cap.name != "_") _ = declare_local(b, cap.name, cap.span, b.tt().error_t, false);
        }
        const w0 = new_while(b); // 体里的 break / continue 有地方去
        w0.once = true;
        if (caps.len != 0) b.loops.push(b.al(), .{ .label = "", .w = w0, .iter = w0 }).!;
        _ = branch(b, n);
        if (caps.len != 0) _ = b.loops.pop();
        b.pop_scope();
    } else {
        _ = check(b, n, null);
    }
    w.rewind(mark);
    w.functions.items = w.functions.items[0..fns];
    for *m, i in w.mods, [0..) {
        if (m.bodies.items.len > queued.items[i]) m.bodies.items = m.bodies.items[0..#max(queued.items[i], m.next_body)];
    }
    b.runtime_depth -= 1;
    queued.deinit(b.al());
    release_value();
}

pub fn mark_used_in(b: *Body, n: *ast.Node) void {
    var nodes: List(*ast.Node) = .{};
    ast.walk(b.al(), n, &nodes).!;
    for x in nodes.items {
        if (x.data != .ident) continue;
        if (b.find_local(x.data.ident)) |l| {
            l.used = true;
        } else if (own_symbol(b.x.c, x.data.ident)) |s| {
            s.used = true;
        }
    }
    nodes.deinit(b.al());
}

// 函数体以外的一段表达式（初值、默认值、长度……）：在 x 里查、落到 want 上；常量算出来的（n / 8、const m = n * 2）折成常量
pub fn check_outside(x: Ctx, n: *ast.Node, want: ?*Type) *hir.Expr {
    var b = Body{ .x };
    const e = expr(&b, n, want);
    return fold(&b, e, n.span) ?? e;
}

// 编译期的整数（数组的长度、枚举成员的值……）：算不了的是 null；failed 是报过错（不再连着报）
pub const ConstInt = struct { v: ?i512, failed: bool };

// 函数体里的编译期整数（类型里的长度）：局部常量也认（const n = 4; var buf: [n]u8）
pub fn const_int_in(b: *Body, n: *ast.Node, want: ?*Type) ConstInt {
    var e = expr(b, n, want);
    if (fold(b, e, n.span)) |f| e = f;
    return .{ .v = const_int(e), .failed = is_err(e.ty) };
}

pub fn const_int_of(x: Ctx, n: *ast.Node, want: ?*Type) ConstInt {
    const e = check_outside(x, n, want);
    return .{ .v = const_int(e), .failed = is_err(e.ty) };
}

// 全局变量的初值（同 C++ 的 resolve_global）：有错的报，没定类型的常量（const page = 4096;）不生成变量；
// 别的常量算出来的（const m = n * 2）编译期直接算（check_outside 里折好了）
pub fn global_init(x: Ctx, g: *hir.Global, v: *ast.VarDecl, val: *ast.Node, t0: ?*Type) void {
    var e = check_outside(x, val, t0);
    var t = t0;
    const c = x.c;
    if (t == null) {
        var et = e.ty;
        if (et.is_untyped() and v.is_const and (e.data == .int or e.data == .rat)) {
            g.ty = et; // const page = 4096;：读到的地方直接是它的值
            g.init = e;
            return;
        }
        if (et.is_untyped()) {
            if (v.is_const) {
                c.err("S006", c.at(val.span), fmt.alloc_print(c.al(), $"this constant isn't known when compiling, so it needs a type: 'const {v.name}: i32 = …'").!);
            } else {
                c.err("S006", c.at(val.span), fmt.alloc_print(c.al(), $"this literal has no type to land on; write it: 'var {v.name}: i32 = …'").!);
            }
            et = c.w.types.error_t;
        }
        t = et;
    }
    e = ct_known(e);
    if (!is_constant(e) and !is_err(e.ty)) {
        if (calls_function(e)) {
            c.err("S019", c.at(val.span), "a global's initial value is computed when compiling: to run a function then, write 'comptime f(…)'");
        } else {
            c.err("S019", c.at(val.span), "a global's initial value must be a compile-time constant");
        }
    }
    g.ty = t;
    g.init = e;
}

// 字段的默认值：编译期常量（写常量的名字、常量算出来的也行：折成它的值）
pub fn field_default(x: Ctx, f: *types.StructField, val: *ast.Node) void {
    const e = ct_known(check_outside(x, val, f.ty));
    if (is_err(e.ty)) return;
    if (!is_constant(e)) {
        if (calls_function(e)) {
            x.c.err("S019", x.c.at(val.span), "a field's default value is computed when compiling: to run a function then, write 'comptime f(…)'");
        } else {
            x.c.err("S019", x.c.at(val.span), "a field's default value must be a compile-time constant");
        }
        return;
    }
    f.default = e;
}

// 参数的默认值：在调用处补上，要是编译期常量（自己报过错的不再报）；#src() 这类每次调用不一样的给 null（在调用处补）
pub fn param_default(x: Ctx, t: *Type, val: *ast.Node) ?*hir.Expr {
    if (val.data == .builtin_call) return null;
    const before = x.c.w.errors;
    const e = ct_known(check_outside(x, val, t));
    if (x.c.w.errors == before and !is_err(e.ty) and !is_constant(e)) {
        x.c.err("S024", x.c.at(val.span), "a default value must be a compile-time constant (it's filled in at each call)");
    }
    return e;
}
