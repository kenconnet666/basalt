//*
函数体的检查（第十三批“自举”的 ③）：查一段代码时的状态 `Body`（所在的模块、类型、泛型绑定、函数、作用域、循环），函数体、语句、
switch、for、捕获，函数体以外的一段表达式（初值、默认值、长度）和编译期求值的接口。表达式在 exprs.bsl、调用在 calls.bsl、
接口和插值字符串在 ifaces.bsl、内建和向量在 builtins.bsl。语义照 C++ 版的 compiler/sema/check/，写法是自己定的（用户 2026-12-12：
不必逐行照 C++）：C++ 版是 Checker 上存了又恢复的一堆字段，这里是显式的 `Body`。还没移植的写法碰到时整个函数记成没移植
（`Function.todo`），对照的测试跳过它里面的诊断（selfhost/sema/cases.bsl）。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap};
import ..syntax.ast;
import ..syntax.lexer.{Tok, tok_text};
import .hir;
import .types;
import .eval;

// 循环（和带标签的块）：break / continue 找它
const Loop = struct {
    label: []const u8,
    w: *hir.While,
    is_block: bool,
    iter: ?*hir.While = null, // inline for 的这一遍：continue 跳出它
    used_break: bool = false,
    used_cont: bool = false,
};

const Scoped = struct {
    name: []const u8,
    local: *hir.Local,
};

// 查一段代码（函数体；以后还有全局变量的初值、默认值）时的状态
pub const Body = struct {
    x: Ctx,
    func: ?*hir.Function = null,
    names: List(Scoped) = .{}, // 作用域里的名字：往外找就是从后往前
    marks: List(usize) = .{}, // 每层作用域开始时 names 有多长
    locals: List(*hir.Local) = .{}, // 声明过的局部变量（S103）
    loops: List(Loop) = .{},
    ct_values: HashMap(*hir.Local, *hir.Expr) = .{}, // 没定类型的局部常量（const n = 4;）：用到的地方直接是它的值
    const_inits: HashMap(*hir.Local, *hir.Expr) = .{}, // 初值是常量的 const 局部变量：编译期求值也能读
    masks: List(Mask) = .{}, // #where 的块里：现在的掩码（套着的和外层与起来了）
    ct_error_mark: ?World.Mark = null, // 报了 #compile_error：这以后这个函数里连带的错不报
    owned: List(*hir.Local) = .{}, // 有 deinit 的局部变量（S106 看它放了没有）
    hints: List(ReleaseHint) = .{}, // 声明和释放之间隔着的（S110 / S111）
    bit_fields: HashMap(*hir.Expr, BitField) = .{}, // 读位字段 / 一位的表达式（赋值、取地址时认出来）
    defer_depth: u32 = 0,
    todo: bool = false, // 碰到了还没移植的写法
    parent: ?*Body = null, // lambda 的体：写它的那一段（外层的局部变量经上下文捕获）
    paste: ?*Paste = null, // 贴进来的 inline fn 的体：它的帧（return 跳出、调到交过来的块时回到调用处）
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
        self.marks.push(self.al(), self.names.items.len).!;
    }

    pub fn pop_scope(self: *Body) void {
        self.names.items = self.names.items[0..self.marks.pop().?];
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

pub inline fn rep(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    b.x.c.err(code, b.at(span), fmt.alloc_print(b.al(), s).!);
}

inline fn warn(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    b.x.c.warn(code, b.at(span), fmt.alloc_print(b.al(), s).!);
}

pub fn tname(b: *Body, t: *const Type) []u8 {
    return types.type_name(b.al(), t);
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

// 还没移植的写法：整段记成没移植，给一个报过错的值（不连着报）；记下是这个文件的哪一处（对照的测试按次数排，先补最多的）
pub fn todo(b: *Body, span: ast.Span, at: builtin.Src = #src()) *hir.Expr {
    mark_todo(b, at);
    return error_expr(b, span);
}

// 同 todo，原因更细（哪个内建、哪种节点）：按原因记
pub fn todo_why(b: *Body, span: ast.Span, why: []const u8) *hir.Expr {
    mark_todo(b);
    const w = b.x.c.w;
    const n = w.todo_reasons.get(why) orelse 0;
    w.todo_reasons.put(w.a, why, n + 1).!;
    return error_expr(b, span);
}

pub fn mark_todo(b: *Body, at: builtin.Src = #src()) void {
    b.todo = true;
    const w = b.x.c.w;
    var cut: usize = 0; // 文件名（不带目录）:行
    for (at.file, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') cut = i + 1;
    }
    const key = fmt.alloc_print(w.a, $"{at.file[cut..]}:{at.line}").!;
    const n = w.todo_sites.get(key) orelse 0;
    w.todo_sites.put(w.a, key, n + 1).!;
}

pub fn is_err(t: *const Type) bool {
    return t.data == .error_;
}

// ---------------------------------------------------------------- 函数体

// 这个模块排着的函数体（签名都定了再查）
pub fn check_bodies(c: *Checker) void {
    while (c.next_body < c.bodies.items.len) {
        const func = c.bodies.items[c.next_body];
        c.next_body += 1;
        check_body(c, func);
    }
}

fn check_body(c: *Checker, func: *hir.Function) void {
    if (func.body != null) return;
    const errors = c.w.errors;
    const resolve_todos = c.w.resolve_todos;
    const first_diag = c.w.diags.items.len;
    func.checking = true;
    defer func.checking = false;
    var b = Body{ .x = .{ .c, .owner = func.owner, .env = func.env, .self_t = func.self_t, .iface = func.iface, .bounds = func.bounds }, .func };
    b.push_scope();
    for (func.params) |p| {
        if (p.name == "_") continue;
        if (b.find_local(p.name) != null) {
            c.err("S003", p.span, fmt.alloc_print(c.al(), $"parameter '{p.name}' is declared twice").!);
        } else if (own_symbol(c, p.name)) |s| {
            if (s.kind != .builtin_module) c.err("S003", p.span, fmt.alloc_print(c.al(), $"parameter '{p.name}' shadows a declaration of this module; give it another name").!);
        }
        b.names.push(c.al(), .{ .name = p.name, .local = p }).!;
    }
    const f = func.decl;
    const body = f.body.?;
    const blk = new_block(&b, body.span);
    const ret = func.ty.?.data.function.ret;
    if (f.is_async) {
        mark_todo(&b);
    } else if (f.is_arrow) {
        const v = expr(&b, body, if (ret.data == .void_) null else ret);
        blk.stmts.push(c.al(), if (ret.data == .void_) st(&b, body.span, .{ .expr = v }) else make_return(&b, body.span, v)).!;
    } else {
        push_stmts(&b, blk, body.data.block.stmts);
    }
    func.body = blk;
    finish_body(&b, func, body.span, errors);
    if (b.ct_error_mark) |m| c.w.drop_since(m.diags, c.at(.{ .begin = f.name_span.begin, .end = body.span.end }));
    if (func.site.end > func.site.begin and c.w.diags.items.len > first_diag) {
        // 泛型的实例：先指到第一次调它的地方（用的人要看的），再指到实例造出来的地方
        if (func.owner != null) {
            if (c.w.first_call.get(func)) |at| c.w.note_since(first_diag, at, fmt.alloc_print(c.al(), $"in '{func.display}', called here").!);
        }
        c.w.note_since(first_diag, func.site, fmt.alloc_print(c.al(), $"in the instance '{func.display}' made here").!);
    }
    func.todo = func.todo or b.todo or c.w.resolve_todos != resolve_todos; // 查的时候它要的实例没移植完的，已经记上了
    if (func.todo) spread_todo(func);
    func.has_errors = c.w.errors > errors;
}

// 函数体查完：!void 走到末尾补上没错的 return，别的走得到末尾时报错；没用到的局部变量
pub fn finish_body(b: *Body, func: *hir.Function, body_span: ast.Span, errors: u32) void {
    const blk = func.body.?;
    const ret = func.ty.?.data.function.ret;
    const void_err = ret.data == .error_union and ret.data.error_union.payload.data == .void_;
    const end = ast.Span{ .begin = if (body_span.end > 0) body_span.end - 1 else body_span.end, .end = body_span.end };
    const whole = hir.Stmt{ .span = b.at(end), .data = .{ .block = blk } };
    if (void_err and !terminates(&whole)) {
        blk.stmts.push(b.al(), st(b, end, .{ .return_ = .{ .value = mk(b, ret, end, .{ .err_wrap_ok = null }) } })).!;
    }
    const reaches = !terminates(&whole);
    if (ret.data != .void_ and !is_err(ret) and !void_err and reaches and !b.todo) {
        if (ret.data == .noreturn) {
            rep(b, "S014", end, $"a noreturn function must not reach its end");
        } else {
            rep(b, "S014", end, $"'{func.decl.name}' returns {tname(b, ret)} but this path reaches the end without 'return'");
        }
    }
    if (b.x.c.w.errors > errors or b.todo) return; // 有错的函数不报没用到的（出错的表达式里用到的没记上）
    for (func.params) |p| unused(b, p, "parameter ");
    for (b.locals.items) |l| unused(b, l, "");
    warn_release_hints(b);
    for (b.owned.items) |l| {
        if (!l.used or l.released) continue;
        b.x.c.warn("S106", l.span, fmt.alloc_print(b.al(), $"'{l.name}' has a 'deinit' but is never released: add 'defer {l.name}.deinit(…);' right after it, or hand it over").!);
    }
}

fn unused(b: *Body, l: *hir.Local, what: []const u8) void {
    if (l.used or l.hidden or l.name.len == 0 or l.name[0] == '_' or is_err(l.ty)) return;
    b.x.c.warn("S103", l.span, fmt.alloc_print(b.al(), $"{what}'{l.name}' is never used (write '_ = {l.name};', or name it '_{l.name}' if that's on purpose)").!);
}

fn declare_local(b: *Body, name: []const u8, span: ast.Span, ty: *Type, is_mut: bool) *hir.Local {
    const l = mem.create(b.al(), hir.Local).!;
    l.* = .{ .name, .ty, .span = b.at(span), .is_mut };
    if (name == "_") return l;
    check_name(b.x.c, name, b.at(span), "variable", false);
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

// 一串语句：走不到的（return / break / continue / unreachable 后面的）警告一次（S104），照样查
pub fn push_stmts(b: *Body, blk: *hir.Block, stmts: []*ast.Node) void {
    var dead = false;
    for (stmts) |s| {
        if (!dead and blk.stmts.items.len != 0 and diverges(blk.stmts.items[blk.stmts.items.len - 1])) {
            warn(b, "S104", s.span, $"this code is never reached");
            dead = true;
        }
        if (stmt(b, s)) |h| blk.stmts.push(b.al(), h).!;
    }
    note_release_hints(b, stmts); // 块里声明的变量还在作用域里
}

pub fn block(b: *Body, n: *ast.Node, stmts: []*ast.Node) *hir.Block {
    const blk = new_block(b, n.span);
    b.push_scope();
    push_stmts(b, blk, stmts);
    b.pop_scope();
    return blk;
}

// if / while 的体：块，或者一条语句（放进自己的作用域）
pub fn branch(b: *Body, n: *ast.Node) *hir.Stmt {
    if (n.data == .block and n.data.block.label.len == 0) return st(b, n.span, .{ .block = block(b, n, n.data.block.stmts) });
    b.push_scope();
    const s = stmt(b, n);
    b.pop_scope();
    return s orelse st(b, n.span, .{ .block = new_block(b, n.span) });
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
        .defer_stmt => |d| {
            if (d.capture != null) {
                mark_todo(b);
                return null;
            }
            const ret = if (b.paste) |pf| pf.func.ty.?.data.function.ret else b.func.?.ty.?.data.function.ret; // inline fn 里的：看它自己的返回类型
            if (d.on_error and ret.data != .error_union and !is_err(ret)) rep(b, "S002", n.span, $"'errdefer' only runs when the function returns an error ('!T'); use 'defer'");
            b.defer_depth += 1;
            const body = branch(b, d.body);
            b.defer_depth -= 1;
            return st(b, n.span, .{ .defer_ = .{ .body, .on_error = d.on_error } });
        },
        .assign => |a| return assign(b, n, a),
        .block => |blk| {
            if (blk.label.len == 0) return st(b, n.span, .{ .block = block(b, n, blk.stmts) });
            const w = new_while(b);
            w.once = true;
            b.loops.push(b.al(), .{ .label = blk.label, .w, .is_block = true }).!;
            w.body = st(b, n.span, .{ .block = block(b, n, blk.stmts) });
            _ = b.loops.pop();
            return st(b, n.span, .{ .while_ = w });
        },
        .if_expr => |i| {
            if (i.capture != null or i.else_capture != null) return if_capture(b, n, i);
            const cond = expr(b, i.cond, b.tt().bool_t);
            const k = ct_value(b, cond);
            if (k.data == .bool_) { // 条件编译期就知道（f.type == i32、常量）：只查走得到的那支；包在 if (true) 里，后面的语句不算走不到（S104）
                const yes = k.data.bool_;
                const other: ?*ast.Node = if (yes) i.otherwise else i.then;
                if (other) |o| mark_used_in(b, o); // 不查的那支（别的平台的代码）里用到的不算没用过
                const taken: ?*ast.Node = if (yes) i.then else i.otherwise;
                const s = if (taken) |t| branch(b, t) else null;
                const always = mk(b, b.tt().bool_t, n.span, .{ .bool_ = true });
                return st(b, n.span, .{ .if_ = .{ .cond = always, .then = s orelse st(b, n.span, .{ .block = new_block(b, n.span) }), .otherwise = null } });
            }
            const then = branch(b, i.then);
            const otherwise: ?*hir.Stmt = if (i.otherwise) |o| branch(b, o) else null;
            return st(b, n.span, .{ .if_ = .{ .cond, .then, .otherwise } });
        },
        .while_loop => |w| return while_loop(b, n, w),
        .return_expr => |value| return return_stmt(b, n, value),
        .break_expr => |br| {
            if (br.value != null) {
                mark_todo(b);
                return null;
            }
            const l = find_loop(b, br.label, n.span, true) orelse return null;
            l.used_break = true;
            return st(b, n.span, .{ .break_ = .{ .target = l.w } });
        },
        .continue_expr => |cn| {
            if (cn.value != null) {
                mark_todo(b);
                return null;
            }
            const l = find_loop(b, cn.label, n.span, false) orelse return null;
            if (l.iter) |it| { // inline for：跳出这一遍
                l.used_cont = true;
                return st(b, n.span, .{ .break_ = .{ .target = it } });
            }
            return st(b, n.span, .{ .continue_ = l.w });
        },
        .unreachable_lit => return st(b, n.span, .unreachable_),
        .for_loop => |f| return for_loop(b, n, f),
        .switch_expr => |sw| return switch_lower(b, n, sw, null, false),
        .comptime_expr, .yield_expr => {
            mark_todo(b);
            return null;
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
    if (b.defer_depth > 0) {
        rep(b, "S013", span, $"'{word}' can't leave a defer block");
        return null;
    }
    var i = b.loops.items.len;
    while (i > 0) {
        i -= 1;
        const l = &b.loops.items[i];
        if (label.len == 0 and l.is_block) continue; // 不带标签的只认循环
        if (label.len != 0 and l.label != label) continue;
        if (!is_break and l.is_block) {
            rep(b, "S013", span, $"'continue' needs a loop; '{label}' is a block");
            return null;
        }
        return l;
    }
    if (label.len == 0) rep(b, "S013", span, $"'{word}' outside a loop") else rep(b, "S013", span, $"unknown label '{label}'");
    return null;
}

fn while_loop(b: *Body, n: *ast.Node, w: *ast.While) ?*hir.Stmt {
    const s = new_while(b);
    loop_attrs(b, s, w.attrs);
    if (w.capture) |cap| {
        // while (opt) |v| body：每一轮先算一次 opt，没有值就停
        b.loops.push(b.al(), .{ .label = w.label, .w = s, .is_block = false }).!;
        const body = new_block(b, w.body.span);
        var payload: ?*hir.Expr = null;
        if (capture_subject(b, check(b, w.cond, null), w.cond, cap, body, &payload)) |has| {
            const no = mk(b, b.tt().bool_t, n.span, .{ .unary = .{ .op = .not, .operand = has } });
            body.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = no, .then = st(b, n.span, .{ .break_ = .{ .target = s } }), .otherwise = null } })).!;
        }
        const inner = new_block(b, w.body.span);
        b.push_scope();
        bind_capture(b, cap, payload, inner);
        if (w.cont) |c| s.cont = stmt(b, c);
        if (w.body.data == .block and w.body.data.block.label.len == 0) {
            push_stmts(b, inner, w.body.data.block.stmts);
        } else if (stmt(b, w.body)) |x| {
            inner.stmts.push(b.al(), x).!;
        }
        b.pop_scope();
        body.stmts.push(b.al(), st(b, w.body.span, .{ .block = inner })).!;
        s.body = st(b, w.body.span, .{ .block = body });
        _ = b.loops.pop();
        return st(b, n.span, .{ .while_ = s });
    }
    var cond = expr(b, w.cond, b.tt().bool_t);
    if (cond.data == .bool_ and cond.data.bool_) {
        s.cond = null; // while (true)：一直转
    } else {
        s.cond = cond;
    }
    b.loops.push(b.al(), .{ .label = w.label, .w = s, .is_block = false }).!;
    if (w.cont) |c| {
        b.push_scope();
        s.cont = stmt(b, c);
        b.pop_scope();
    }
    s.body = branch(b, w.body);
    _ = b.loops.pop();
    return st(b, n.span, .{ .while_ = s });
}

fn return_stmt(b: *Body, n: *ast.Node, value: ?*ast.Node) ?*hir.Stmt {
    if (b.defer_depth > 0) rep(b, "S013", n.span, $"'return' can't leave a defer block");
    if (b.paste) |pf| return paste_return(b, pf, n, value); // inline fn 里的 return：跳出贴进来的代码
    const func = b.func.?;
    const ret = func.ty.?.data.function.ret;
    const v = value orelse {
        if (ret.data == .error_union and ret.data.error_union.payload.data == .void_) {
            return st(b, n.span, .{ .return_ = .{ .value = mk(b, ret, n.span, .{ .err_wrap_ok = null }) } });
        }
        if (ret.data != .void_ and !is_err(ret)) rep(b, "S002", n.span, $"'{func.display}' returns {tname(b, ret)}; 'return' needs a value");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    };
    if (ret.data == .void_) {
        rep(b, "S002", v.span, $"'{func.display}' returns void; remove the value");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (v.data == .builtin_call and v.data.builtin_call.name == "tail") {
        mark_todo(b);
        return null;
    }
    return make_return(b, n.span, expr(b, v, ret));
}

// return v：返回错误时先记一处追踪（error.x 从头记，转交别的错误接着记），标上是不是出错的路（errdefer 要用）
pub fn make_return(b: *Body, span: ast.Span, v: *hir.Expr) *hir.Stmt {
    if (v.data == .err_wrap_err) {
        var code = v.data.err_wrap_err;
        while (code.data == .cast) code = code.data.cast.value;
        const blk = new_block(b, span);
        blk.stmts.push(b.al(), st(b, span, .{ .err_trace = code.data == .error_const })).!;
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = v, .path = .err } })).!;
        return st(b, span, .{ .block = blk });
    }
    const path: hir.ErrPath = if (v.ty.data == .error_union and v.data != .err_wrap_ok) .unknown else .ok;
    return st(b, span, .{ .return_ = .{ .value = v, .path } });
}

fn expr_stmt(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Stmt {
    switch (e.ty.data) {
        .error_union => rep(b, "S002", span, $"the error of this call is ignored: handle it with 'try' or 'catch', or discard it with '_ = …'"),
        .void_, .noreturn, .error_ => {},
        else => {
            if (e.data == .call) {
                const callee = e.data.call.callee;
                if (resource_type(e.ty)) {
                    warn(b, "S113", span, $"'{callee.display}' returns a {tname(b, e.ty)}, which has a 'deinit'; ignoring it leaks it: keep it in a 'scope' variable, or release it");
                } else {
                    warn(b, "S101", span, $"the return value of '{callee.display}' ({tname(b, e.ty)}) is not used; write '_ = …' to discard it");
                }
            } else {
                rep(b, "S002", span, $"the value ({tname(b, e.ty)}) is not used; write '_ = …' to discard it");
            }
        },
    }
    return st(b, span, .{ .expr = e });
}

fn resource_type(t: *Type) bool {
    const nd = t.named() orelse return false;
    return nd.methods.contains("deinit");
}

fn local_var(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    if (v.is_comptime or v.attrs.len != 0 or v.pattern != null) {
        mark_todo(b);
        return null;
    }
    var t: ?*Type = if (v.ty) |tn| resolve_type(b.ctx(), tn) else null;
    var init: ?*hir.Expr = null;
    if (v.value) |value| {
        if (value.data == .undefined_lit) {
            if (t == null) rep(b, "S006", value.span, $"'undefined' needs a type: write 'var x: T = undefined;'");
        } else {
            const e = expr(b, value, t);
            init = e;
            if (t == null) {
                var it = e.ty;
                if (it.is_untyped() and v.is_const) { // const n = 4;：不生成变量，用到的地方直接是这个常量
                    if (e.data == .int or e.data == .float) {
                        const l = declare_local(b, v.name, v.name_span, it, false);
                        b.ct_values.put(b.al(), l, e).!;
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
    var ty = t orelse b.tt().error_t;
    if (ty.data == .void_ or ty.data == .noreturn) {
        rep(b, "S002", v.name_span, $"a variable can't have type {tname(b, ty)}");
        ty = b.tt().error_t;
    }
    if (types.comptime_only(ty) and !in_type_fn(b)) { // 类型、#fields 的项：类型函数以外不能存进变量
        rep(b, "S019", v.name_span, $"'{v.name}' would hold {tname(b, ty)}, which only exists at compile time: use it where it's written (e.g. 'inline for (#fields(T)) |f|')");
        ty = b.tt().error_t;
    }
    const l = declare_local(b, v.name, v.name_span, ty, !v.is_const);
    if (resource_type(ty)) {
        if (copied_from(init)) |from| { // 复制了别处的资源：还归原来的地方管，这里放了就放了两次
            warn(b, "S112", v.name_span, $"'{v.name}' is a copy of a {tname(b, ty)} that still belongs to {from}: don't release it here (it would be released twice); look at it through a pointer ('&…'), or clone it to own a copy");
        } else {
            b.owned.push(b.al(), l).!; // S106 要看它释放了没有
        }
    }
    if (v.is_const and init != null and is_constant(init.?)) b.const_inits.put(b.al(), l, init.?).!; // const plan = comptime …：编译期也能读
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

fn assign(b: *Body, n: *ast.Node, a: ast.Assign) ?*hir.Stmt {
    if (a.lhs.data == .anon_init) {
        mark_todo(b);
        return null;
    }
    if (a.lhs.data == .ident and a.lhs.data.ident == "_" and a.op == .eq) {
        var e = check(b, a.rhs, null);
        if (resource_type(e.ty) and copied_from(e) == null) {
            warn(b, "S113", a.rhs.span, $"this {tname(b, e.ty)} has a 'deinit', and '_ =' drops it without releasing it (a leak): release it, or keep it in a 'scope' variable");
        }
        if (e.ty.is_untyped()) e = mk(b, b.tt().void_t, a.rhs.span, .undef); // 丢掉一个字面量：什么都不用算
        return st(b, n.span, .{ .expr = e });
    }
    const lhs = check(b, a.lhs, null);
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
    if (a.op == .eq) return st(b, n.span, .{ .assign = .{ .lhs, .rhs = expr(b, a.rhs, lhs.ty) } });
    if (lhs.ty.named() != null) {
        const tok = tok_text(a.op);
        const in_place = fmt.alloc_print(b.al(), $"operator{tok}").!;
        const bin_name = fmt.alloc_print(b.al(), $"operator{tok[0 .. tok.len - 1]}").!;
        if (op_type(lhs.ty, &.{ in_place, bin_name })) |t| return op_assign(b, n, a, lhs, t); // a += b：operator+= 或者 a = a + b
    }
    if (lhs.ty.data == .vector) { // v += w、v *= 2.0：同 v = v + w（标量广播）；矩阵乘矩阵要写 m = m * n
        const vop = compound_op(a.op) orelse {
            mark_todo(b);
            return null;
        };
        const bin = vector_binary(b, vop, lhs, check(b, a.rhs, lhs.ty), n.span, n.span);
        if (bin.data != .binary) {
            if (!is_err(bin.ty)) rep(b, "S002", n.span, $"'*=' on a matrix only scales it; write 'm = m * n' for a matrix product");
            return null;
        }
        return st(b, n.span, .{ .compound_assign = .{ .op = vop, .lhs, .rhs = bin.data.binary.rhs } });
    }
    const op = compound_op(a.op) orelse {
        mark_todo(b);
        return null;
    };
    if (flags_enum(lhs.ty)) { // x |= .ctrl：位标志只有 | & ^
        if (op != .bor and op != .band and op != .bxor) {
            rep(b, "S002", n.span, $"'{tok_text(a.op)}' doesn't apply to flags (use |= &= ^=)");
            return null;
        }
        return st(b, n.span, .{ .compound_assign = .{ .op, .lhs, .rhs = expr(b, a.rhs, lhs.ty) } });
    }
    var rhs: *hir.Expr = undefined;
    if (op == .shl or op == .shr or op == .shl_sat) {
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
            else => is_mutable(ix.base),
        },
        else => false,
    };
}

// 走得到下一句吗（S104）：break / continue 也算走不下去
pub fn diverges(s: *const hir.Stmt) bool {
    switch (s.data) {
        .break_, .continue_ => return true,
        .block => |blk| {
            for (blk.stmts.items) |x| {
                if (diverges(x)) return true;
            }
            return false;
        },
        .if_ => |i| return i.otherwise != null and diverges(i.then) and diverges(i.otherwise.?),
        .switch_ => |w| {
            for (w.cases) |c| {
                if (!diverges(c.body.?)) return false;
            }
            return w.otherwise == null or diverges(w.otherwise.?);
        },
        else => return terminates(s),
    }
}

// 函数一定走不到末尾：return、unreachable、调 noreturn、两边都走不到末尾的 if、一直转又不 break 的 while
pub fn terminates(s: *const hir.Stmt) bool {
    switch (s.data) {
        .return_, .unreachable_ => return true,
        .block => |blk| {
            for (blk.stmts.items) |x| {
                if (terminates(x)) return true;
            }
            return false;
        },
        .if_ => |i| {
            if (i.cond.data == .bool_ and i.cond.data.bool_) return terminates(i.then);
            return i.otherwise != null and terminates(i.then) and terminates(i.otherwise.?);
        },
        .while_ => |w| {
            if (w.once) return terminates(w.body.?) and !has_break(w.body.?, w);
            return w.cond == null and !has_break(w.body.?, w);
        },
        .expr => |e| return e.ty.data == .noreturn,
        .switch_ => |w| { // 没有 else 时穷尽过（检查过）：每个分支都走不到末尾就走不到
            for (w.cases) |c| {
                if (!terminates(c.body.?)) return false;
            }
            return w.otherwise == null or terminates(w.otherwise.?);
        },
        else => return false,
    }
}

fn has_break(s: *const hir.Stmt, target: *const hir.While) bool {
    return switch (s.data) {
        .break_ => |br| br.target == target,
        .block => |blk| {
            for (blk.stmts.items) |x| {
                if (has_break(x, target)) return true;
            }
            return false;
        },
        .if_ => |i| has_break(i.then, target) or (i.otherwise != null and has_break(i.otherwise.?, target)),
        .while_ => |w| has_break(w.body.?, target) or (w.cont != null and has_break(w.cont.?, target)),
        .switch_ => |w| {
            for (w.cases) |c| {
                if (has_break(c.body.?, target)) return true;
            }
            return w.otherwise != null and has_break(w.otherwise.?, target);
        },
        // 表达式里的 break（i + (x orelse break)、f(y catch break)）：break 在某一支的语句块里，那一支可能套在别的表达式里
        .expr => |e| has_break_in(e, target),
        .var_ => |v| v.init != null and has_break_in(v.init.?, target),
        .assign => |a| has_break_in(a.rhs, target),
        else => false,
    };
}

fn has_break_in(e: *hir.Expr, target: *const hir.While) bool {
    if (e.data == .stmt_expr) {
        for (e.data.stmt_expr.body.stmts.items) |s| {
            if (has_break(s, target)) return true;
        }
    }
    var found = false;
    hir.each_child(e) |c| {
        found = found or has_break_in(c, target);
    }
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

// 声明和释放之间：var x = …; 后面同一层的 x.deinit(…)（defer 里的或者手动的）
const ReleaseHint = struct { local: *hir.Local, decl: *ast.VarDecl, call: *ast.Node, early: bool, manual: bool };

// x.deinit(…)（不带尾随块）：给出那个调用
fn deinit_call(n: *ast.Node, name: []const u8) ?*ast.Node {
    if (n.data != .call) return null;
    const c = n.data.call;
    if (c.trailing != null or c.callee.data != .field) return null;
    const f = c.callee.data.field;
    if (f.name != "deinit" or f.base.data != .ident or f.base.data.ident != name) return null;
    return n;
}

// n 里有没有放 name 之前就提前离开的 return / try（会跳过后面手动的 deinit）：块里先放了的、后面的出口不算；不进 lambda 的体
fn skips_release(b: *Body, n: *ast.Node, name: []const u8) bool {
    switch (n.data) {
        .lambda => return false,
        .return_expr, .try_expr => return true,
        .block => |blk| {
            for (blk.stmts) |s| {
                if (deinit_call(s, name) != null) return false;
                if (skips_release(b, s, name)) return true;
            }
            return false;
        },
        else => {},
    }
    var kids: List(*ast.Node) = .{};
    defer kids.deinit(b.al());
    ast.children(b.al(), n, &kids).!;
    for (kids.items) |k| {
        if (skips_release(b, k, name)) return true;
    }
    return false;
}

// 块里 var x = …; 后面同一层的释放（照 Zig：紧跟着声明写 defer x.deinit(…)；函数查完时 x 没整个交出去过才报）：
// 声明和释放之间有会跳过它的 return / try 是 S110（漏放）；defer 只是隔着几句是 S111（弱警告）
fn note_release_hints(b: *Body, stmts: []*ast.Node) void {
    for (stmts, 0..) |s, i| {
        if (s.data != .var_decl) continue;
        const v = s.data.var_decl;
        if (v.pattern != null or v.is_comptime or v.name.len == 0 or v.name == "_") continue;
        const l = b.find_local(v.name) orelse continue;
        if (!resource_type(l.ty)) continue;
        var j = i + 1;
        while (j < stmts.len) : (j += 1) {
            const sj = stmts[j];
            var c: ?*ast.Node = null;
            const is_defer = sj.data == .defer_stmt;
            if (is_defer) {
                const d = sj.data.defer_stmt;
                if (!d.on_error and d.capture == null) c = deinit_call(d.body, v.name);
            } else {
                c = deinit_call(sj, v.name);
            }
            const call = c orelse continue;
            var early = false;
            for (stmts[i + 1 .. j]) |x| early = early or skips_release(b, x, v.name);
            if (early or (is_defer and j > i + 1)) b.hints.push(b.al(), .{ .local = l, .decl = v, .call, .early, .manual = !is_defer }).!;
            break;
        }
    }
}

fn warn_release_hints(b: *Body) void {
    for (b.hints.items) |h| {
        if (h.local.copied) continue; // 整个交出去过：放不放由那边管，不好说
        const x = h.decl.name;
        if (h.early) {
            const call = n_text(b, h.call.span);
            const what = if (h.manual) fmt.alloc_print(b.al(), $"'{call}'").! else "'defer'";
            warn(b, "S110", h.decl.name_span, $"a 'return' or 'try' between '{x}' and its {what} skips the release (a leak): write 'defer {call};' right after the declaration (syntax.md section 10.1)");
        } else {
            b.x.c.hint("S111", b.at(h.decl.name_span), fmt.alloc_print(b.al(), $"'{x}' is released by a 'defer' a few lines down: put it right after the declaration, where it can't be skipped").!);
        }
    }
}

// ---------------------------------------------------------------- switch（syntax.md 第 7、11 节）

// switch 当值：结果放进隐藏的局部变量（有期望的类型就是它，没有就按第一个给值的分支）
pub fn switch_value(b: *Body, n: *ast.Node, sw: ast.Switch, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    const untyped = expected == null or is_err(expected.?);
    const res = hidden_local(b, "__switch", if (untyped) tt.error_t else expected.?, n.span);
    res.is_mut = true;
    const blk = new_block(b, n.span);
    blk.stmts.push(b.al(), var_stmt(b, n.span, res, null)).!;
    if (switch_lower(b, n, sw, res, untyped)) |s| blk.stmts.push(b.al(), s).!;
    return stmt_expr(b, res.ty, n.span, blk, local_ref(b, res, n.span));
}

// 分支里的值：编译期常量，落到被 switch 的类型上
fn switch_const(b: *Body, item: *ast.Node, sty: *Type) ?i512 {
    const e = expr(b, item, sty);
    if (is_err(e.ty)) return null;
    switch (e.data) {
        .bool_ => |v| return if (v) 1 else 0,
        .int => |v| return v,
        else => {
            if (e.data == .global or e.data == .field) {
                mark_todo(b); // 常量的名字：全局变量的初值那一步
                return null;
            }
            rep(b, "S019", item.span, $"a switch prong needs a compile-time constant");
            return null;
        },
    }
}

const SeenRange = struct { lo: i512, hi: i512 };

// 处理过的闭区间是不是盖住了这个整数类型的全部值
fn covers_all(b: *Body, seen: []SeenRange, t: *Type) bool {
    const i = t.data.int;
    if (i.bits >= 512) return false;
    const lo: i512 = if (i.is_signed) -((1 as i512) << ((i.bits - 1) as u9)) else 0;
    const top: i512 = if (i.is_signed) ((1 as i512) << ((i.bits - 1) as u9)) - 1 else ((1 as i512) << (i.bits as u9)) - 1;
    const sorted = mem.dupe(b.al(), SeenRange, seen).!;
    sorted.sort_by(less_range);
    var need = lo;
    for (sorted) |r| {
        if (need < r.lo) return false; // 中间有空
        if (r.hi >= need) {
            if (r.hi == top) return true;
            need = r.hi + 1;
        }
    }
    return false;
}

fn less_range(x: *const SeenRange, y: *const SeenRange) bool {
    return x.lo < y.lo;
}

// switch 当语句（result 为空），或者当值（每个给值的分支把值赋给 result；infer 时 result 的类型由第一个给值的分支定）
fn switch_lower(b: *Body, n: *ast.Node, sw: ast.Switch, result: ?*hir.Local, untyped: bool) ?*hir.Stmt {
    const tt = b.tt();
    if (sw.label.len != 0) {
        mark_todo(b); // 带标签的 switch：那一步
        return null;
    }
    for (sw.prongs) |pr| {
        if (pr.guard != null or pr.is_inline) {
            mark_todo(b); // 守卫、inline 的分支：那一步
            return null;
        }
    }
    const outer = new_block(b, n.span);
    b.push_scope();
    defer b.pop_scope();
    var subj = check(b, sw.operand, null);
    if (subj.ty.data == .untyped_int) subj = coerce(b, subj, tt.int_t(64, true, false));
    const sty = subj.ty;
    const ut: ?*types.UnionInfo = if (sty.data == .union_) sty.data.union_ else null;
    const et: ?*types.EnumInfo = if (sty.data == .enum_) sty.data.enum_ else null;
    const es: ?*types.ErrorSetInfo = if (sty.data == .error_set) sty.data.error_set else null;
    const is_bool = sty.data == .bool_;
    if (types.is_string(sty) or sty.data == .struct_) {
        mark_todo(b); // 字符串、元组上的 switch：那一步
        return null;
    }
    if (et != null and et.?.flags) {
        rep(b, "S002", sw.operand.span, $"can't switch on flags ({tname(b, sty)} is a set of members); test them with '.{et.?.members.items[0].name}'");
        return null;
    }
    const int_like = sty.is_int() or et != null;
    const usable = ut != null or int_like or is_bool or es != null;
    if (!usable) {
        if (!is_err(sty)) rep(b, "S002", sw.operand.span, $"can't switch on {tname(b, sty)} (switch takes integers, enums, unions, errors, strings, bool and tuples of them)");
        return null;
    }
    // 只算一次：不是位置的先存进隐藏变量（联合的捕获要从它取载荷）
    if (!is_place(subj)) {
        const tmp = hidden_local(b, "__subject", sty, sw.operand.span);
        outer.stmts.push(b.al(), var_stmt(b, sw.operand.span, tmp, subj)).!;
        subj = local_ref(b, tmp, sw.operand.span);
    }
    const key = if (ut) |u| mk_at(b, u.tag.?, subj.span, .{ .tag_of = subj }) else subj;
    var cases: List(hir.SwitchCase) = .{};
    var otherwise: ?*hir.Stmt = null;
    var seen: List(SeenRange) = .{};
    defer seen.deinit(b.al());
    var seen_names: List([]const u8) = .{};
    defer seen_names.deinit(b.al());
    var has_else = false;
    var typed = !untyped;
    for (sw.prongs) |*pr| {
        var values: List(i512) = .{};
        var errors: List([]const u8) = .{};
        var ranges: List(hir.Range) = .{};
        var variants: List(u32) = .{};
        defer variants.deinit(b.al());
        if (pr.is_else) {
            if (has_else) rep(b, "S003", pr.span, $"a switch has only one 'else' prong");
            has_else = true;
        }
        for (pr.items) |item| {
            if (es) |e| { // error.name：按名字记，编号生成时查
                if (item.data != .error_lit) {
                    rep(b, "S002", item.span, $"a prong on an error names it: 'error.name'");
                    continue;
                }
                const name = item.data.error_lit;
                if (!e.has(name)) {
                    rep(b, "S002", item.span, $"error.{name} is not in {tname(b, sty)}");
                    continue;
                }
                if (seen_names.items.contains(name)) {
                    rep(b, "S003", item.span, $"'error.{name}' is already handled");
                    continue;
                }
                seen_names.push(b.al(), name).!;
                errors.push(b.al(), name).!;
                continue;
            }
            if (item.data == .switch_range) {
                const r = item.data.switch_range;
                if (!sty.is_int()) {
                    rep(b, "S002", item.span, $"a range ('a...b') works on integers");
                    continue;
                }
                const lo = switch_const(b, r.lo, sty) orelse continue;
                const hi = switch_const(b, r.hi, sty) orelse continue;
                if (hi < lo) {
                    rep(b, "S002", item.span, $"the range is empty (its start is bigger than its end)");
                    continue;
                }
                if (!mark_seen(b, &seen, lo, hi, item.span, "part of this range")) continue;
                ranges.push(b.al(), .{ .lo, .hi }).!;
                continue;
            }
            var v: i512 = 0;
            var what: []const u8 = "";
            if (ut) |u| {
                if (item.data != .enum_lit) {
                    rep(b, "S002", item.span, $"a union's prong names a variant: '.name'");
                    continue;
                }
                const name = item.data.enum_lit;
                const i = u.variant_index(name) orelse {
                    rep(b, "S012", item.span, $"'{u.named.display}' has no variant '{name}'");
                    continue;
                };
                variants.push(b.al(), i as u32).!;
                v = u.tag.?.data.enum_.members.items[i].value as i512;
                what = fmt.alloc_print(b.al(), $"'.{name}'").!;
            } else {
                v = switch_const(b, item, sty) orelse continue;
                what = if (item.data == .enum_lit) fmt.alloc_print(b.al(), $"'.{item.data.enum_lit}'").! else if (is_bool) (if (v == 0) "false" else "true") else fmt.alloc_print(b.al(), $"{v}").!;
            }
            if (!mark_seen(b, &seen, v, v, item.span, what)) continue;
            values.push(b.al(), v).!;
        }
        // 分支：先绑捕获，再是体
        const body_span = if (pr.body) |x| x.span else pr.span;
        const body = new_block(b, body_span);
        b.push_scope();
        for (pr.captures) |*c| bind_capture(b, c, capture_payload(b, c, ut, variants.items, subj), body);
        if (pr.body) |pb| {
            if (result != null and !ends_flow(pb)) {
                const res = result.?;
                const v = if (typed) expr(b, pb, res.ty) else check(b, pb, null);
                var val = v;
                if (!typed and v.ty.data != .noreturn) {
                    if (v.ty.is_untyped()) {
                        rep(b, "S006", pb.span, $"the switch gives a literal; it needs a type to land on: 'const x: T = switch …'");
                        val = error_expr(b, pb.span);
                    }
                    res.ty = val.ty;
                    typed = true;
                }
                if (val.ty.data == .noreturn) {
                    body.stmts.push(b.al(), st(b, pb.span, .{ .expr = val })).!;
                } else {
                    body.stmts.push(b.al(), st(b, pb.span, .{ .assign = .{ .lhs = local_ref(b, res, pb.span), .rhs = val } })).!;
                }
            } else if (stmt(b, pb)) |s| {
                body.stmts.push(b.al(), s).!;
            }
        }
        b.pop_scope();
        const body_st = st(b, body_span, .{ .block = body });
        if (pr.is_else) {
            otherwise = body_st;
        } else {
            cases.push(b.al(), .{ .values = values.to_owned_slice(b.al()).!, .errors = errors.to_owned_slice(b.al()).!, .ranges = ranges.to_owned_slice(b.al()).!, .body = body_st }).!;
        }
    }
    if (result) |res| {
        if (!typed) res.ty = tt.noreturn_t; // 每个分支都走不到后面
    }
    // 穷尽（编译期查）：枚举、联合的每个成员；整数、bool 的每个值；错误集的每个错误
    if (!has_else) {
        if (es) |e| {
            if (e.any) {
                rep(b, "S021", n.span, $"switch on any error needs an 'else' prong");
            } else {
                var missing: List(u8) = .{};
                defer missing.deinit(b.al());
                for (e.names) |name| {
                    if (seen_names.items.contains(name)) continue;
                    if (missing.items.len != 0) missing.append_slice(b.al(), ", ").!;
                    missing.append_slice(b.al(), "error.").!;
                    missing.append_slice(b.al(), name).!;
                }
                if (missing.items.len != 0) rep(b, "S021", n.span, $"switch doesn't handle {missing.items} (or add an 'else' prong)");
            }
        } else if (ut != null or et != null) {
            const members = if (ut) |u| u.tag.?.data.enum_.members.items else et.?.members.items;
            var missing: List(u8) = .{};
            defer missing.deinit(b.al());
            for (members) |m| {
                var hit = false;
                for (seen.items) |r| hit = hit or (r.lo <= m.value and m.value <= r.hi);
                if (hit) continue;
                if (missing.items.len != 0) missing.append_slice(b.al(), ", ").!;
                missing.append_slice(b.al(), m.name).!;
            }
            if (missing.items.len != 0) rep(b, "S021", n.span, $"switch doesn't handle {missing.items} (or add an 'else' prong; guarded prongs don't count)");
        } else if (is_bool) {
            if (!covers_all(b, seen.items, tt.int_t(1, false, false))) rep(b, "S021", n.span, $"switch on {tname(b, sty)} needs an 'else' prong: not every value is handled");
        } else if (!covers_all(b, seen.items, sty)) {
            rep(b, "S021", n.span, $"switch on {tname(b, sty)} needs an 'else' prong: not every value is handled");
        }
    }
    outer.stmts.push(b.al(), st(b, n.span, .{ .switch_ = .{ .subject = key, .cases = cases.to_owned_slice(b.al()).!, .otherwise } })).!;
    return st(b, n.span, .{ .block = outer });
}

fn mark_seen(b: *Body, seen: *List(SeenRange), lo: i512, hi: i512, span: ast.Span, what: []const u8) bool {
    for (seen.items) |r| {
        if (!(hi < r.lo) and !(r.hi < lo)) {
            rep(b, "S003", span, $"{what} is already handled");
            return false;
        }
    }
    seen.push(b.al(), .{ .lo, .hi }).!;
    return true;
}

fn ends_flow(n: *const ast.Node) bool {
    return switch (n.data) {
        .return_expr, .break_expr, .continue_expr, .unreachable_lit => true,
        else => false,
    };
}

// 一个分支的捕获拿到的东西：变体的载荷（几个变体的要是同一个类型）；不对时报错、给出过错的值
fn capture_payload(b: *Body, c: *ast.Capture, ut: ?*types.UnionInfo, variants: []u32, subj: *hir.Expr) *hir.Expr {
    const u = ut orelse {
        rep(b, "S002", c.span, $"only a union's variant carries a value to capture");
        return error_expr(b, c.span);
    };
    if (variants.len == 0) {
        rep(b, "S002", c.span, $"the 'else' prong has no variant to capture");
        return error_expr(b, c.span);
    }
    const pt = u.variants.items[variants[0]].payload;
    for (variants) |i| {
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
};

pub fn addr_of(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (e.data == .local) e.data.local.used = true;
    return mk(b, b.tt().pointer(e.ty, !is_mutable(e), false, false), span, .{ .addr_of = e });
}

// inline for（syntax.md 第 16 节）：序列编译期就知道（数组、元组、字符串、#fields(T)、lo..hi）：每个元素把体查一遍、按顺序排开；
// 常量的元素捕获成编译期的常量，不是常量的（长度知道的数组、元组的变量）捕获成取那个元素。break 跳出整个、continue 到下一个
// （用到时才包只转一圈的循环）
fn inline_for(b: *Body, n: *ast.Node, f: *ast.For) ?*hir.Stmt {
    const tt = b.tt();
    const outer = new_block(b, n.span);
    if (f.captures.len != f.operands.len and f.captures.len != 0) {
        rep(b, "S010", n.span, $"for has {f.operands.len} sequences but {f.captures.len} captures");
    }
    const seqs = mem.alloc(b.al(), List(*hir.Expr), f.operands.len).!;
    const open = mem.alloc(b.al(), ?i512, f.operands.len).!;
    for (seqs) |*x| x.* = .{};
    for (open) |*x| x.* = null;
    var count: ?usize = null;
    var ok = true;
    for (f.operands, 0..) |op, k| {
        if (op.data == .range) {
            const r = op.data.range;
            const lo = ct_value(b, check(b, r.lo, null));
            const hi: ?*hir.Expr = if (r.hi) |h| ct_value(b, check(b, h, null)) else null;
            const a = const_int(lo);
            const z: ?i512 = if (hi) |h| const_int(h) else null;
            if (a == null or (hi != null and z == null)) {
                if (!is_err(lo.ty) and (hi == null or !is_err(hi.?.ty))) rep(b, "S019", op.span, $"an 'inline for' range must be known at compile time");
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
                open[k] = a.?;
                continue;
            }
            const to = z.? + (if (r.inclusive) 1 else 0);
            var v = a.?;
            while (v < to) : (v += 1) seqs[k].push(b.al(), mk(b, t, op.span, .{ .int = v })).!;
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
                rep(b, "S010", op.span, $"the sequences of this 'inline for' have different lengths ({c} and {len})");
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
    if (!ok) return st(b, n.span, .{ .block = outer });
    const total = count.?;
    for (open, 0..) |o, k| {
        const from = o orelse continue;
        for (0..total) |i| seqs[k].push(b.al(), mk(b, tt.usize_t(), f.operands[k].span, .{ .int = from + (i as i512) })).!;
    }
    if (total == 0) mark_used_in(b, f.body); // 一遍都不转（空的 #fields）：体不查，里面的名字算用过
    const all = new_while(b); // break 的去处
    all.once = true;
    const group = new_block(b, n.span);
    var used_break = false;
    const caps = mem.alloc(b.al(), List(*hir.Local), f.captures.len).!;
    for (caps) |*x| x.* = .{};
    const first_diag = b.x.c.w.diags.items.len;
    for (0..total) |i| {
        const iter = new_while(b); // continue 的去处
        iter.once = true;
        const body = new_block(b, f.body.span);
        b.push_scope();
        for (f.captures, 0..) |*cap, k| {
            if (k >= seqs.len) break;
            if (bind_inline_capture(b, cap, seqs[k].items[i], body)) |l| caps[k].push(b.al(), l).!;
        }
        b.loops.push(b.al(), .{ .label = f.label, .w = all, .is_block = false, .iter }).!;
        const inner = branch(b, f.body);
        const e = b.loops.pop().?;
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
    for (caps) |ls| { // 捕获在哪一遍用到就算用到了（编译期的 if 可能只在有的一遍里用）
        var used = false;
        for (ls.items) |l| used = used or l.used;
        for (ls.items) |l| l.used = used;
    }
    if (used_break) {
        all.body = st(b, n.span, .{ .block = group });
        outer.stmts.push(b.al(), st(b, n.span, .{ .while_ = all })).!;
    } else {
        outer.stmts.push(b.al(), st(b, n.span, .{ .block = group })).!;
    }
    return st(b, n.span, .{ .block = outer });
}

// inline for 的一个序列拆成元素：常量的数组 / 元组 / 字符串取出各个常量；变量的数组 / 元组（长度知道）存进隐藏变量、按下标取
fn elements_of(b: *Body, e0: *hir.Expr, at: ast.Span, pre: *hir.Block, out: *List(*hir.Expr)) bool {
    const tt = b.tt();
    var e = e0;
    if (e.ty.data == .pointer and !e.ty.data.pointer.many and e.ty.data.pointer.elem.data == .array) e = mk_at(b, e.ty.data.pointer.elem, e.span, .{ .deref = e });
    e = ct_value(b, e);
    const t = e.ty;
    switch (e.data) {
        .str => |s| {
            for (s) |ch| out.push(b.al(), mk(b, tt.u8_t(), at, .{ .int = ch })).!;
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
        for (0..t.data.array.len) |i| out.push(b.al(), mk(b, t.data.array.elem, at, .{ .index = .{ .base, .index = mk(b, tt.usize_t(), at, .{ .int = i as i512 }), .checked = false } })).!;
        return true;
    }
    if (t.data == .struct_ and t.data.struct_.shape == .tuple) {
        const base = hoist(b, e, pre, "__seq");
        for (t.data.struct_.fields.items, 0..) |fd, i| out.push(b.al(), mk(b, fd.ty, at, .{ .field = .{ .base, .index = i as u32 } })).!;
        return true;
    }
    rep(b, "S019", at, $"'inline for' needs a sequence known at compile time (an array, a tuple, a string constant, #fields(T) or lo..hi), found {tname(b, t)}");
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

// for (xs, 0..) |x, i| body 拆成：
//   { const __n = xs.len; var __i: usize = 0; while (__i < __n) : (__i +%= 1) { const x = xs[__i]; const i = 0 + __i; body } }
// 只有一个区间时下标就是区间的类型：for (lo..hi) |k| → { var __k = lo; const __hi = hi; while (__k < __hi) : (__k +%= 1) { const k = __k; body } }
fn for_loop(b: *Body, n: *ast.Node, f: *ast.For) ?*hir.Stmt {
    if (f.is_await) {
        mark_todo(b); // for await：那一步
        return null;
    }
    if (f.is_inline) return inline_for(b, n, f);
    if (f.operands.len == 1 and f.operands[0].data == .query) {
        mark_todo(b); // for (查询)：查询那一步
        return null;
    }
    const tt = b.tt();
    const outer = new_block(b, n.span);
    b.push_scope();
    defer b.pop_scope();
    if (f.captures.len != f.operands.len and f.captures.len != 0)
        rep(b, "S010", n.span, $"for has {f.operands.len} sequences but {f.captures.len} captures");
    var open_ranges: u32 = 0;
    for (f.operands) |op| {
        if (op.data == .range and op.data.range.hi == null) {
            open_ranges += 1;
            if (open_ranges == 2) rep(b, "S005", op.span, $"a 'for' over several sequences counts with one '0..': the only range is one '0..'");
        }
    }
    var srcs: List(ForSource) = .{};
    defer srcs.deinit(b.al());
    var broken = false;
    for (f.operands) |op| {
        var s = ForSource{};
        switch (op.data) {
            .range => |r| {
                var lo = check(b, r.lo, null);
                var hi: ?*hir.Expr = if (r.hi) |h| check(b, h, null) else null;
                s.inclusive = r.inclusive;
                if (hi != null) {
                    var h = hi.?;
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
                    const nd = base.named().?;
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
    loop_attrs(b, loop, f.attrs);
    const single_range = srcs.items.len == 1 and srcs.items[0].seq == null and srcs.items[0].hi != null;
    var counter: *hir.Local = undefined;
    if (single_range) {
        const s = srcs.items[0];
        const ct = if (s.lo.?.ty.is_int()) s.lo.?.ty else tt.usize_t();
        counter = hidden_local(b, "__i", ct, n.span);
        counter.is_mut = true;
        outer.stmts.push(b.al(), var_stmt(b, n.span, counter, s.lo)).!;
        const hi = hidden_local(b, "__hi", ct, n.span);
        outer.stmts.push(b.al(), var_stmt(b, n.span, hi, s.hi)).!;
        const one = mk(b, ct, n.span, .{ .int = 1 });
        const step = st(b, n.span, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, counter, n.span), .rhs = one } });
        if (s.inclusive) {
            // lo..=hi：先看 lo <= hi，体走完再看是不是到了 hi（hi 是最大值时也不回绕）
            const at_end = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .eq, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
            const cont = new_block(b, n.span);
            cont.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = at_end, .then = st(b, n.span, .{ .break_ = .{ .target = loop } }), .otherwise = null } })).!;
            cont.stmts.push(b.al(), step).!;
            loop.cont = st(b, n.span, .{ .block = cont });
            const guard = new_block(b, n.span);
            guard.stmts.push(b.al(), st(b, n.span, .{ .while_ = loop })).!;
            const le = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .le, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
            outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = le, .then = st(b, n.span, .{ .block = guard }), .otherwise = null } })).!;
        } else {
            loop.cond = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
            loop.cont = step;
            outer.stmts.push(b.al(), st(b, n.span, .{ .while_ = loop })).!;
        }
    } else {
        // 长度：每个有长度的（切片、数组、封顶的区间），第一个当循环的长度，别的在循环前查和它一样长
        var lens: List(*hir.Expr) = .{};
        defer lens.deinit(b.al());
        for (srcs.items) |s| {
            if (s.seq) |seq| {
                lens.push(b.al(), mk_at(b, tt.usize_t(), seq.span, .{ .len = seq })).!;
            } else if (s.hi) |hi| {
                const lo = s.lo.?;
                if (lo.ty != tt.usize_t() and !is_err(lo.ty)) {
                    b.x.c.err("S002", lo.span, fmt.alloc_print(b.al(), $"a range beside other sequences counts in usize, found {tname(b, lo.ty)}").!);
                    continue;
                }
                lens.push(b.al(), mk_at(b, tt.usize_t(), hi.span, .{ .binary = .{ .op = .sub, .lhs = hi, .rhs = lo } })).!;
            }
        }
        if (lens.items.len == 0) {
            if (!broken) rep(b, "S002", n.span, $"an unbounded range (lo..) needs a slice or array beside it for the length");
            return null;
        }
        for (srcs.items) |*s| {
            if (s.seq == null and s.lo != null) s.lo = coerce(b, s.lo.?, tt.usize_t());
        }
        counter = hidden_local(b, "__i", tt.usize_t(), n.span);
        counter.is_mut = true;
        const len_local = hidden_local(b, "__n", tt.usize_t(), n.span);
        outer.stmts.push(b.al(), var_stmt(b, n.span, len_local, lens.items[0])).!;
        for (lens.items[1..]) |other| {
            outer.stmts.push(b.al(), st(b, n.span, .{ .same_len = .{ .a = local_ref(b, len_local, n.span), .b = other } })).!;
        }
        outer.stmts.push(b.al(), var_stmt(b, n.span, counter, usize_const(b, 0, n.span))).!;
        loop.cond = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, len_local, n.span) } });
        loop.cont = st(b, n.span, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, counter, n.span), .rhs = usize_const(b, 1, n.span) } });
        outer.stmts.push(b.al(), st(b, n.span, .{ .while_ = loop })).!;
    }
    // 体：先绑上捕获
    const body = new_block(b, f.body.span);
    b.push_scope();
    for (f.captures, 0..) |*c, k| {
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
            v = if (single_range) idx else mk(b, tt.usize_t(), c.span, .{ .binary = .{ .op = .add_wrap, .lhs = s.lo.?, .rhs = idx } });
        }
        bind_capture(b, c, v, body);
    }
    b.loops.push(b.al(), .{ .label = f.label, .w = loop, .is_block = false }).!;
    const inner = branch(b, f.body);
    _ = b.loops.pop();
    body.stmts.push(b.al(), inner).!;
    b.pop_scope();
    loop.body = st(b, f.body.span, .{ .block = body });
    return st(b, n.span, .{ .block = outer });
}

// for (it) |x| body：迭代器（有 next(self: *Self) ?T 的）、有 iter() 给出迭代器的容器、生成器 co.Gen(T)，拆成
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
    if (!base.named().?.methods.contains("next")) {
        if (!is_place(src) and src.ty.data != .pointer) src = hoist(b, src, outer, "__src");
        src = method_call(b, src, "iter", &.{}, s) orelse return done;
    }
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
            if (itn != null and itn.?.methods.contains("deinit")) { // 归这个循环：结束时放掉
                if (method_call(b, local_ref(b, it, s), "deinit", &.{}, s)) |d| outer.stmts.push(b.al(), st(b, s, .{ .defer_ = .{ .body = st(b, s, .{ .expr = d }) } })).!;
            }
        }
    }
    const nx = method_call(b, recv, "next", &.{}, s) orelse return done;
    if (nx.ty.data != .optional) {
        if (!is_err(nx.ty)) rep(b, "S002", s, $"'next' gives {tname(b, nx.ty)}; a for loop needs an iterator whose next() gives ?T");
        return done;
    }
    const loop = new_while(b);
    loop_attrs(b, loop, f.attrs);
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
    b.loops.push(b.al(), .{ .label = f.label, .w = loop, .is_block = false }).!;
    const inner = branch(b, f.body);
    _ = b.loops.pop();
    body.stmts.push(b.al(), inner).!;
    b.pop_scope();
    loop.body = st(b, f.body.span, .{ .block = body });
    outer.stmts.push(b.al(), st(b, s, .{ .while_ = loop })).!;
    return done;
}

// 循环的属性（llvm.md 第 5 节）：@unroll / @unroll(n)、@vectorize(…)、@float_mode(.fast / .strict)
fn loop_attrs(b: *Body, w: *hir.While, attrs: []ast.Attr) void {
    for (attrs) |a| {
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
            } else if (arg.data.enum_lit == "require") { // 一定要向量化：release 档没做成是错误 S032（生成那一步记下）
                w.vectorize = 1;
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
        if (a.args.len != 1 or v == null or v.? == 0 or v.? > 1024) {
            rep(b, "S025", a.span, $"{usage}");
            continue;
        }
        if (unroll) {
            w.unroll = v.? as i32;
        } else {
            w.vectorize = 1;
            w.vector_width = v.? as u32;
        }
    }
}

// ---------------------------------------------------------------- 捕获

// if (opt) |v| / while (opt) |v| 的条件：可选算一次存进隐藏变量（|*v| 时要原来的位置）；返回“有值”，payload 是捕获拿到的东西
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
            return null;
        }
        if (!is_place(o)) {
            const tmp = hidden_local(b, "__optional", o.ty, cond.span);
            pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o)).!;
            o = local_ref(b, tmp, cond.span);
        }
        const v = mk(b, elem, c.span, .{ .opt_value = .{ .opt = o, .checked = false } });
        payload.* = mk(b, tt.pointer(elem, !is_mutable(o), false, false), c.span, .{ .addr_of = v });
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
    const o = check(b, cond, null);
    if (o.ty.data == .error_union) {
        const eu = o.ty.data.error_union;
        if (else_c == null) rep(b, "S002", cond.span, $"an 'if' on an error union needs 'else |e|' (or handle it with 'catch')");
        const tmp = hidden_local(b, "__res", o.ty, cond.span);
        pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o)).!;
        if (c) |cap| {
            if (cap.by_ref) {
                rep(b, "S002", cap.span, $"'|*x|' isn't supported on an error union; write '|x|'");
            } else if (eu.payload.data != .void_) {
                payload.* = mk(b, eu.payload, cap.span, .{ .err_value = local_ref(b, tmp, cond.span) });
            } else if (!cap.destructure and cap.name != "_") {
                rep(b, "S002", cap.span, $"{tname(b, o.ty)} carries no value to capture");
            }
        }
        err.* = mk(b, eu.set, cond.span, .{ .err_code = local_ref(b, tmp, cond.span) });
        const is_e = mk(b, tt.bool_t, cond.span, .{ .err_is_err = local_ref(b, tmp, cond.span) });
        return mk(b, tt.bool_t, cond.span, .{ .unary = .{ .op = .not, .operand = is_e } });
    }
    if (else_c) |ec| {
        if (!is_err(o.ty)) rep(b, "S002", ec.span, $"'else |e|' needs an error union, found {tname(b, o.ty)}");
    }
    const cap = c orelse return if (o.ty.data == .bool_) o else null;
    return capture_subject(b, o, cond, cap, pre, payload);
}

// 捕获登记成当前作用域的局部变量（出错时照样登记，类型是出过错的）；拆开的是解构那一步
pub fn bind_capture(b: *Body, c: *ast.Capture, payload: ?*hir.Expr, into: *hir.Block) void {
    if (c.destructure) {
        mark_todo(b);
        return;
    }
    if (c.name == "_") return;
    const ok = payload != null and !is_err(payload.?.ty);
    const l = declare_local(b, c.name, c.span, if (ok) payload.?.ty else b.tt().error_t, false);
    if (ok) into.stmts.push(b.al(), var_stmt(b, c.span, l, payload)).!;
}

pub fn capture_body(b: *Body, body: *ast.Node, c: *ast.Capture, payload: ?*hir.Expr) *hir.Block {
    const blk = new_block(b, body.span);
    b.push_scope();
    bind_capture(b, c, payload, blk);
    if (body.data == .block and body.data.block.label.len == 0) {
        push_stmts(b, blk, body.data.block.stmts);
    } else if (stmt(b, body)) |s| {
        blk.stmts.push(b.al(), s).!;
    }
    b.pop_scope();
    return blk;
}

// if (x) |v| A else |e| B（语句）
fn if_capture(b: *Body, n: *ast.Node, i: ast.If) *hir.Stmt {
    const tt = b.tt();
    const outer = new_block(b, n.span);
    var payload: ?*hir.Expr = null;
    var err: ?*hir.Expr = null;
    const has = cond_capture(b, i.cond, i.capture, i.else_capture, outer, &payload, &err);
    const then = if (i.capture) |cap| st(b, i.then.span, .{ .block = capture_body(b, i.then, cap, payload) }) else branch(b, i.then);
    var otherwise: ?*hir.Stmt = null;
    if (i.otherwise) |o| {
        otherwise = if (i.else_capture) |ec| st(b, o.span, .{ .block = capture_body(b, o, ec, err) }) else branch(b, o);
    }
    const cond = has orelse mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond, .then, .otherwise } })).!;
    return st(b, n.span, .{ .block = outer });
}

// ---------------------------------------------------------------- 编译期的值、初值、默认值

// 编译期就知道的值（syntax.md 第 16 节）：字面量、它们组成的结构体 / 数组 / 可选、错误、类型、函数的地址
pub fn is_constant(e: *const hir.Expr) bool {
    return switch (e.data) {
        .int, .float, .bool_, .str, .undef, .type_value, .opt_none, .error_const, .fn_ref => true,
        .struct_init, .array_init => |xs| {
            for (xs) |x| {
                if (!is_constant(x)) return false;
            }
            return true;
        },
        .union_init => |u| u.payload == null or is_constant(u.payload.?),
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
    hir.each_child(e) |c| {
        found = found or calls_function(c);
    }
    return found;
}

// 编译期知道的整数：常量、读没定类型 / 不可改的常量全局变量、整数之间的转换
pub fn const_int(e: *const hir.Expr) ?i512 {
    switch (e.data) {
        .int => |v| return v,
        .global => |g| {
            if (g.is_mut) return null;
            const init = g.init orelse return null;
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
        .ensure_body = |f| {
            const ok = ensure_body(w, f);
            if (f.todo) mark_todo(b);
            return ok and !f.todo;
        },
        .const_local = |l| const_init(b, l),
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
    const f = b.func orelse return false;
    const t = f.ty orelse return false;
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

// 函数体以外写的、要查成值才知道的类型（const Owner = OwnerT();、const Slot = if (builtin.profile) On else Off;）；
// 碰到还没移植的写法给 null
pub fn type_outside(x: Ctx, n: *ast.Node) ?*Type {
    var b = Body{ .x };
    const e = check(&b, n, null);
    if (b.todo) return null;
    const t = type_of_value(&b, e, n.span);
    return if (b.todo) null else t;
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
    return ct_eval(b, e, e.span, true) orelse e;
}

fn ct_leaves(b: *Body, e: *hir.Expr) bool {
    return switch (e.data) {
        .local => |l| const_init(b, l) != null,
        .global => |g| !g.is_mut and g.init != null and is_constant(g.init.?),
        .binary => |x| ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .compare => |x| ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .logical => |x| ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .unary => |x| ct_leaves(b, x.operand),
        .cast => |x| ct_leaves(b, x.value),
        .field => |x| ct_leaves(b, x.base),
        .index => |x| ct_leaves(b, x.base) and ct_leaves(b, x.index),
        .len, .opt_wrap => |x| ct_leaves(b, x),
        .size_of => true, // #size_of / #align_of：照生成时的布局算
        .struct_init, .array_init => |xs| blk: { // .{ .x = -1e30, … }：字段都算得出就整个折掉
            for (xs) |x| {
                if (!ct_leaves(b, x)) break :blk false;
            }
            break :blk true;
        },
        else => is_constant(e),
    };
}

// 编译期就知道走不到、没有查的代码（if (builtin.os == .windows) 的另一支）：里面出现的名字对应的局部变量、本模块的声明记成用过
// （不然只在那支里用的参数、import 会报 S103 / S102）
pub fn mark_used_in(b: *Body, n: *ast.Node) void {
    var nodes: List(*ast.Node) = .{};
    defer nodes.deinit(b.al());
    ast.walk(b.al(), n, &nodes).!;
    for (nodes.items) |x| {
        if (x.data != .ident) continue;
        if (b.find_local(x.data.ident)) |l| {
            l.used = true;
        } else if (own_symbol(b.x.c, x.data.ident)) |s| {
            s.used = true;
        }
    }
}

// 函数体以外的一段表达式（初值、默认值、长度……）：在 x 里查、落到 want 上；碰到还没移植的写法时 todo 是 true
pub const Checked = struct { e: *hir.Expr, todo: bool };

pub fn check_outside(x: Ctx, n: *ast.Node, want: ?*Type) Checked {
    var b = Body{ .x };
    var e = expr(&b, n, want);
    if (!b.todo) {
        if (fold(&b, e, n.span)) |f| e = f; // 常量算出来的（n / 8、const m = n * 2）：编译期折成常量
    }
    return .{ .e, .todo = b.todo };
}

// 编译期的整数（数组的长度、枚举成员的值……）：算不了的是 null（todo 时是还没移植）
pub const ConstInt = struct { v: ?i512, todo: bool, failed: bool };

// 函数体里的编译期整数（类型里的长度）：局部常量也认（const n = 4; var buf: [n]u8）
pub fn const_int_in(b: *Body, n: *ast.Node, want: ?*Type) ConstInt {
    const was = b.todo;
    b.todo = false;
    var e = expr(b, n, want);
    const t = b.todo;
    b.todo = was or t;
    if (t) return .{ .v = null, .todo = true, .failed = false };
    if (fold(b, e, n.span)) |f| e = f;
    return .{ .v = const_int(e), .todo = false, .failed = is_err(e.ty) };
}

pub fn const_int_of(x: Ctx, n: *ast.Node, want: ?*Type) ConstInt {
    const r = check_outside(x, n, want);
    if (r.todo) return .{ .v = null, .todo = true, .failed = false };
    const v = const_int(r.e);
    return .{ .v, .todo = false, .failed = is_err(r.e.ty) };
}

// 全局变量的初值（同 C++ 的 resolve_global）：有错的报，没定类型的常量（const page = 4096;）不生成变量；
// 别的常量算出来的（const m = n * 2）编译期直接算（check_outside 里折好了）；碰到还没移植的写法返回 true
pub fn global_init(x: Ctx, g: *hir.Global, v: *ast.VarDecl, val: *ast.Node, t0: ?*Type) bool {
    const r = check_outside(x, val, t0);
    if (r.todo) return true;
    var e = r.e;
    var t = t0;
    const c = x.c;
    if (t == null) {
        var et = e.ty;
        if (et.is_untyped() and v.is_const and (e.data == .int or e.data == .float)) {
            g.ty = et; // const page = 4096;：读到的地方直接是它的值
            g.init = e;
            return false;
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
    return false;
}

// 字段的默认值：编译期常量（写常量的名字、常量算出来的也行：折成它的值）；碰到还没移植的写法返回 true
pub fn field_default(x: Ctx, f: *types.StructField, val: *ast.Node) bool {
    const r = check_outside(x, val, f.ty);
    if (r.todo) return true;
    const e = ct_known(r.e);
    if (is_err(e.ty)) return false;
    if (!is_constant(e)) {
        if (calls_function(e)) {
            x.c.err("S019", x.c.at(val.span), "a field's default value is computed when compiling: to run a function then, write 'comptime f(…)'");
        } else {
            x.c.err("S019", x.c.at(val.span), "a field's default value must be a compile-time constant");
        }
        return false;
    }
    f.default = e;
    return false;
}

// 参数的默认值：在调用处补上，要是编译期常量（自己报过错的不再报）；#src() 这类每次调用不一样的是那一步，返回 true
pub fn param_default(x: Ctx, t: *Type, val: *ast.Node) ?*hir.Expr {
    if (val.data == .builtin_call) return null;
    const before = x.c.w.errors;
    const r = check_outside(x, val, t);
    if (r.todo) return null;
    const e = ct_known(r.e);
    if (x.c.w.errors == before and !is_err(e.ty) and !is_constant(e)) {
        x.c.err("S024", x.c.at(val.span), "a default value must be a compile-time constant (it's filled in at each call)");
    }
    return e;
}
