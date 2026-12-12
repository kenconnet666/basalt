//*
函数体的检查（第十三批“自举”的 ③ 的检查器，第五块，移植中）：作用域和局部变量、语句、表达式、落地（coerce）、两边统一（unify）、
没落地的常量的折叠、走不到末尾和没用到的局部变量的报告。语义照 C++ 版的 compiler/sema/check/{stmts,exprs,operators,control,types}.cpp，
写法是自己定的（用户 2026-12-12：不必逐行照 C++）：查一段代码时的状态是一个 `Body`（所在的模块、类型、泛型绑定、函数、作用域、循环），
C++ 版是 Checker 上存了又恢复的一堆字段。

移植了：字面量、名字（局部变量、参数、全局变量和没落地的常量、泛型实例绑的值）、算术 / 比较 / 逻辑 / 移位 / 一元运算和常量的折叠、
`as`、调非泛型的函数和方法（模块里的、别的模块 pub 的、类型上的、经值的方法自动取地址）、结构体的字段、切片 / 数组的 len、下标、
局部变量和常量、赋值和复合赋值、`_ = x`、return、if（不带捕获的）、while（不带捕获的）、块、break / continue、defer、unreachable、
S014 / S101 / S103 / S104。别的写法碰到时整个函数记成还没移植（`Function.todo`），对照的测试跳过它里面的诊断；一块块补上。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.io;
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
    defer_depth: u32 = 0,
    todo: bool = false, // 碰到了还没移植的写法
    parent: ?*Body = null, // lambda 的体：写它的那一段（外层的局部变量经上下文捕获）
    paste: ?*Paste = null, // 贴进来的 inline fn 的体：它的帧（return 跳出、调到交过来的块时回到调用处）
    frame: ?*Frame = null, // lambda 的体：它的上下文

    fn al(self: *const Body) mem.Allocator {
        return self.x.c.al();
    }

    fn tt(self: *const Body) *TypeTable {
        return self.x.c.w.types;
    }

    fn at(self: *const Body, s: ast.Span) Span {
        return self.x.c.at(s);
    }

    fn push_scope(self: *Body) void {
        self.marks.push(self.al(), self.names.items.len).!;
    }

    fn pop_scope(self: *Body) void {
        self.names.items = self.names.items[0..self.marks.pop().?];
    }

    fn find_local(self: *const Body, name: []const u8) ?*hir.Local {
        var i = self.names.items.len;
        while (i > 0) {
            i -= 1;
            if (self.names.items[i].name == name) return self.names.items[i].local;
        }
        return null;
    }
};

inline fn rep(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    b.x.c.err(code, b.at(span), fmt.alloc_print(b.al(), s).!);
}

inline fn warn(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    b.x.c.warn(code, b.at(span), fmt.alloc_print(b.al(), s).!);
}

fn tname(b: *Body, t: *const Type) []u8 {
    return types.type_name(b.al(), t);
}

fn mk(b: *Body, ty: *Type, span: ast.Span, data: hir.ExprData) *hir.Expr {
    const e = mem.create(b.al(), hir.Expr).!;
    e.* = .{ .ty, .span = b.at(span), .data };
    return e;
}

// 已经有位置的（换个类型、包一层）
fn mk_at(b: *Body, ty: *Type, span: Span, data: hir.ExprData) *hir.Expr {
    const e = mem.create(b.al(), hir.Expr).!;
    e.* = .{ .ty, .span, .data };
    return e;
}

fn st(b: *Body, span: ast.Span, data: hir.StmtData) *hir.Stmt {
    const s = mem.create(b.al(), hir.Stmt).!;
    s.* = .{ .span = b.at(span), .data };
    return s;
}

fn new_block(b: *Body, span: ast.Span) *hir.Block {
    const blk = mem.create(b.al(), hir.Block).!;
    blk.* = .{ .span = b.at(span) };
    return blk;
}

fn error_expr(b: *Body, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().error_t, span, .undef);
}

// 还没移植的写法：整段记成没移植，给一个报过错的值（不连着报）；记下是这个文件的哪一处（对照的测试按次数排，先补最多的）
fn todo(b: *Body, span: ast.Span, at: builtin.Src = #src()) *hir.Expr {
    mark_todo(b, at);
    return error_expr(b, span);
}

// 同 todo，原因更细（哪个内建、哪种节点）：按原因记
fn todo_why(b: *Body, span: ast.Span, why: []const u8) *hir.Expr {
    mark_todo(b);
    const w = b.x.c.w;
    const n = w.todo_reasons.get(why) orelse 0;
    w.todo_reasons.put(w.a, why, n + 1).!;
    return error_expr(b, span);
}

fn mark_todo(b: *Body, at: builtin.Src = #src()) void {
    b.todo = true;
    const w = b.x.c.w;
    const n = w.todo_sites.get(at.line) orelse 0;
    w.todo_sites.put(w.a, at.line, n + 1).!;
}

fn is_err(t: *const Type) bool {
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
    func.checking = true;
    defer func.checking = false;
    var b = Body{ .x = .{ .c, .owner = func.owner, .env = func.env, .self_t = func.self_t, .iface = func.iface }, .func };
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
    func.todo = func.todo or b.todo or c.w.resolve_todos != resolve_todos; // 查的时候它要的实例没移植完的，已经记上了
    if (func.todo) spread_todo(func);
    func.has_errors = c.w.errors > errors;
}

// 函数体查完：!void 走到末尾补上没错的 return，别的走得到末尾时报错；没用到的局部变量
fn finish_body(b: *Body, func: *hir.Function, body_span: ast.Span, errors: u32) void {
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
fn push_stmts(b: *Body, blk: *hir.Block, stmts: []*ast.Node) void {
    var dead = false;
    for (stmts) |s| {
        if (!dead and blk.stmts.items.len != 0 and diverges(blk.stmts.items[blk.stmts.items.len - 1])) {
            warn(b, "S104", s.span, $"this code is never reached");
            dead = true;
        }
        if (stmt(b, s)) |h| blk.stmts.push(b.al(), h).!;
    }
}

fn block(b: *Body, n: *ast.Node, stmts: []*ast.Node) *hir.Block {
    const blk = new_block(b, n.span);
    b.push_scope();
    push_stmts(b, blk, stmts);
    b.pop_scope();
    return blk;
}

// if / while 的体：块，或者一条语句（放进自己的作用域）
fn branch(b: *Body, n: *ast.Node) *hir.Stmt {
    if (n.data == .block and n.data.block.label.len == 0) return st(b, n.span, .{ .block = block(b, n, n.data.block.stmts) });
    b.push_scope();
    const s = stmt(b, n);
    b.pop_scope();
    return s orelse st(b, n.span, .{ .block = new_block(b, n.span) });
}

fn stmt(b: *Body, n: *ast.Node) ?*hir.Stmt {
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
            const ret = b.func.?.ty.?.data.function.ret;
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
            return st(b, n.span, .{ .break_ = .{ .target = l.w } });
        },
        .continue_expr => |cn| {
            if (cn.value != null) {
                mark_todo(b);
                return null;
            }
            const l = find_loop(b, cn.label, n.span, false) orelse return null;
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

fn new_while(b: *Body) *hir.While {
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
    if (w.attrs.len != 0) {
        mark_todo(b); // 循环的属性：属性那一步
        return null;
    }
    const s = new_while(b);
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
fn make_return(b: *Body, span: ast.Span, v: *hir.Expr) *hir.Stmt {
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
    var t: ?*Type = if (v.ty) |tn| resolve_type(b.x, tn) else null;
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
    if (ty.data == .meta) {
        mark_todo(b); // 类型存进变量：类型函数那一步
        return null;
    }
    if (resource_type(ty)) {
        mark_todo(b); // 资源的检查（S106 / S112）：资源那一步
        return null;
    }
    const l = declare_local(b, v.name, v.name_span, ty, !v.is_const);
    if (v.is_const and init != null and is_constant(init.?)) b.const_inits.put(b.al(), l, init.?).!; // const plan = comptime …：编译期也能读
    return st(b, n.span, .{ .var_ = .{ .local = l, .init } });
}

fn compound_op(k: Tok) ?hir.BinOp {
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
        if (resource_type(e.ty)) {
            mark_todo(b);
            return null;
        }
        if (e.ty.is_untyped()) e = mk(b, b.tt().void_t, a.rhs.span, .undef); // 丢掉一个字面量：什么都不用算
        return st(b, n.span, .{ .expr = e });
    }
    const lhs = check(b, a.lhs, null);
    if (lhs.data == .local) lhs.data.local.reassigned = true;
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
        mark_todo(b); // 运算符重载
        return null;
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
    if (lhs.ty.data == .enum_ and lhs.ty.data.enum_.flags) {
        mark_todo(b);
        return null;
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
fn is_place(e: *hir.Expr) bool {
    return switch (e.data) {
        .local, .global, .deref => true,
        .field => |f| is_place(f.base) or f.base.ty.data == .pointer,
        .payload => |p| is_place(p.base),
        .opt_value => |o| o.opt.ty.data.optional.data != .pointer and is_place(o.opt),
        .index => |ix| !types.elems_inline(ix.base.ty) or is_place(ix.base),
        else => false,
    };
}

fn is_mutable(e: *hir.Expr) bool {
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
fn diverges(s: *const hir.Stmt) bool {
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
fn terminates(s: *const hir.Stmt) bool {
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

// ---------------------------------------------------------------- 表达式

// 查一个表达式并落到 expected 上；整个交出去的局部变量记一下（S106 不管它了）
fn expr(b: *Body, n: *ast.Node, expected: ?*Type) *hir.Expr {
    const e = check(b, n, expected);
    if (e.data == .local) {
        e.data.local.released = true;
        e.data.local.copied = true;
    }
    return coerce(b, e, expected);
}

fn check(b: *Body, n: *ast.Node, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    switch (n.data) {
        .int_lit => |text| return int_lit(b, n, text),
        .float_lit => |text| return float_lit(b, n, text, expected),
        .comptime_expr => |value| { // comptime e：检查时就算，结果是常量
            if (value.data == .block) return todo(b, n.span); // comptime { … } 当值：编译期块那一步
            const e = check(b, value, expected);
            if (is_err(e.ty) or e.ty.is_untyped() or is_constant(e)) return e;
            return ct_eval(b, e, b.at(n.span), false) orelse error_expr(b, n.span);
        },
        .slice => |se| return slice_expr(b, n, se),
        .deref => |base| {
            const ptr = check(b, base, null);
            if (is_err(ptr.ty)) return error_expr(b, n.span);
            if (ptr.ty.data != .pointer or ptr.ty.data.pointer.many) {
                rep(b, "S002", n.span, $"'.*' needs a single-item pointer, found {tname(b, ptr.ty)}");
                return error_expr(b, n.span);
            }
            return mk(b, ptr.ty.data.pointer.elem, n.span, .{ .deref = ptr });
        },
        .char_lit => |ch| return mk(b, tt.untyped_int_t, n.span, .{ .int = ch as i512 }),
        .string_lit => |s| return mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = s }),
        .bool_lit => |v| return mk(b, tt.bool_t, n.span, .{ .bool_ = v }),
        .null_lit => {
            if (expected) |t| {
                if (t.data == .optional) return mk(b, t, n.span, .opt_none);
                if (is_err(t)) return error_expr(b, n.span);
                if (t.data == .anyval or t.data == .error_union) return todo(b, n.span);
                rep(b, "S002", n.span, $"'null' needs an optional type ('?T'), but {tname(b, t)} is expected");
            } else {
                rep(b, "S006", n.span, $"'null' needs a type to land on: give the variable an optional type ('?T')");
            }
            return error_expr(b, n.span);
        },
        .undefined_lit => {
            if (expected) |t| {
                if (!is_err(t) and !t.is_untyped()) return mk(b, t, n.span, .undef);
            }
            rep(b, "S002", n.span, $"'undefined' needs a type to land on: a variable's initial value, a field, or an argument");
            return error_expr(b, n.span);
        },
        .ident => |name| return ident(b, n, name, expected),
        .binary => |bin| return binary(b, n, bin, expected),
        .unary => |u| return unary(b, n, u, expected),
        .as_expr => |a| return as_expr(b, n, a),
        .call => |c| return call(b, n, c),
        .field => |f| return field(b, n, f, expected),
        .index => |ix| return index(b, n, ix),
        .enum_lit => |name| return enum_lit(b, n, name, expected),
        .unwrap => |base| return unwrap(b, n, base),
        .unwrap_error => |base| return unwrap_error(b, n, base),
        .try_expr => |v| return try_expr(b, n, v),
        .catch_expr => |c| return catch_expr(b, n, c, expected),
        .error_lit => |name| return error_lit(b, n, name),
        .return_expr, .break_expr, .continue_expr, .unreachable_lit => return diverging(b, n),
        .block => |blk| return block_value(b, n, blk),
        .anon_init => |items| return anon_init(b, n, items, expected),
        .lambda => |lam| return lambda(b, n, lam, expected),
        .builtin_call => |bc| return builtin_call(b, n, bc, expected),
        .switch_expr => |sw| return switch_value(b, n, sw, expected),
        .typed_init => |ti| return typed_init(b, n, ti),
        .if_expr => |i| {
            if (i.capture != null or i.else_capture != null or i.otherwise == null) return todo(b, n.span);
            const cond = expr(b, i.cond, tt.bool_t);
            const k = ct_value(b, cond);
            if (k.data == .bool_) { // 条件编译期就知道（builtin.os == .windows、常量）：同 if 语句，只查走得到的那支
                mark_used_in(b, if (k.data.bool_) i.otherwise.? else i.then);
                const v = check(b, if (k.data.bool_) i.then else i.otherwise.?, expected);
                return if (expected) |t| coerce(b, v, t) else v;
            }
            const other = i.otherwise.?;
            if (expected == null and (i.then.data == .null_lit) != (other.data == .null_lit)) {
                // 一支是 null、没有期望的类型：类型是另一支的类型包成可选（syntax.md 第 9 节，同 Zig）
                const v = check(b, if (i.then.data == .null_lit) other else i.then, null);
                if (is_err(v.ty)) return v;
                if (v.ty.is_untyped() or v.ty.data == .optional) return todo(b, n.span);
                const ot = tt.optional(v.ty);
                const some = coerce(b, v, ot);
                const none = mk(b, ot, if (i.then.data == .null_lit) i.then.span else other.span, .opt_none);
                const then = if (i.then.data == .null_lit) none else some;
                const els = if (i.then.data == .null_lit) some else none;
                return mk(b, ot, n.span, .{ .if_expr = .{ .cond, .then, .otherwise = els } });
            }
            var x = check(b, i.then, expected);
            var y = check(b, other, expected);
            if (expected) |t| {
                x = coerce(b, x, t);
                y = coerce(b, y, t);
            } else if (!unify(b, &x, &y, n.span)) {
                return error_expr(b, n.span);
            }
            const ty = if (x.ty.data == .noreturn) y.ty else x.ty;
            if (ty.is_untyped()) return todo(b, n.span); // 两支都是字面量：if 表达式那一步
            return mk(b, ty, n.span, .{ .if_expr = .{ .cond, .then = x, .otherwise = y } });
        },
        .unsupported => |what| {
            b.x.c.unsupported(b.at(n.span), what);
            return error_expr(b, n.span);
        },
        .error_node => return error_expr(b, n.span),
        else => return todo_why(b, n.span, #tag_name(n.data)),
    }
}

// 整数字面量：原样（带 _ 和 0x / 0o / 0b）；最多 511 位
// 浮点字面量：十进制照 fmt.parse_f64（正确舍入）；十六进制（0x1.8p3）的尾数先成整数、再乘 2 的幂。要的是浮点类型时就是它，不然是字面量
fn float_lit(b: *Body, n: *ast.Node, text: []const u8, expected: ?*Type) *hir.Expr {
    var digits: List(u8) = .{};
    for (text) |ch| {
        if (ch != '_') digits.push(b.al(), ch).!;
    }
    const t = digits.to_owned_slice(b.al()).!;
    const hex = t.len > 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X');
    const v = (if (hex) hex_float(t[2..]) else fmt.parse_f64(t) catch null) orelse {
        rep(b, "L003", n.span, $"malformed float literal");
        return error_expr(b, n.span);
    };
    const ty = if (expected != null and expected.?.is_float()) expected.? else b.tt().untyped_float_t;
    return mk(b, ty, n.span, .{ .float = v });
}

// 十六进制浮点数的 "1.8p3" 部分（0x 已经去掉）：尾数最多留 15 位十六进制数字（60 位，超过 f64 的 53 位），多的只记指数
fn hex_float(s: []const u8) ?f64 {
    var m: u64 = 0;
    var shift: i32 = 0;
    var frac = false;
    var seen = false;
    var i: usize = 0;
    while (i < s.len and s[i] != 'p' and s[i] != 'P') : (i += 1) {
        const c = s[i];
        if (c == '.') {
            if (frac) return null;
            frac = true;
            continue;
        }
        const d: u64 = if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'f') c - 'a' + 10 else if (c >= 'A' and c <= 'F') c - 'A' + 10 else return null;
        seen = true;
        if (m >> 56 != 0) {
            if (!frac) shift += 4;
            continue;
        }
        m = m << 4 | d;
        if (frac) shift -= 4;
    }
    if (!seen) return null;
    if (i < s.len) {
        i += 1;
        var neg = false;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) {
            neg = s[i] == '-';
            i += 1;
        }
        if (i == s.len) return null;
        var e: i32 = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] < '0' or s[i] > '9') return null;
            if (e < 100000) e = e * 10 + ((s[i] - '0') as i32);
        }
        shift += if (neg) -e else e;
    }
    // 尾数转成 f64 舍入一次，乘 2 的幂是精确的（除非落到非规格数或溢出）
    var v = m as f64;
    while (shift > 0) {
        const k = #min(shift, 60);
        v *= ((1 as u64) << (k as u6)) as f64;
        shift -= k;
    }
    while (shift < 0) {
        const k = #min(-shift, 60);
        v /= ((1 as u64) << (k as u6)) as f64;
        shift += k;
    }
    return v;
}

fn int_lit(b: *Body, n: *ast.Node, text: []const u8) *hir.Expr {
    var base: i512 = 10;
    var digits = text;
    if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'o' or text[1] == 'b')) {
        base = if (text[1] == 'x') 16 else if (text[1] == 'o') 8 else 2;
        digits = text[2..];
    }
    var v: i512 = 0;
    var ok = true;
    for (digits) |ch| {
        if (ch == '_') continue;
        const d: i512 = if (ch >= '0' and ch <= '9') ch - '0' else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10 else if (ch >= 'A' and ch <= 'F') ch - 'A' + 10 else 0;
        const m = #checked_mul(v, base) orelse {
            ok = false;
            break;
        };
        v = #checked_add(m, d) orelse {
            ok = false;
            break;
        };
    }
    if (!ok) {
        rep(b, "S007", n.span, $"the integer literal is too large (more than 511 bits)");
        return error_expr(b, n.span);
    }
    return mk(b, b.tt().untyped_int_t, n.span, .{ .int = v });
}

fn ident(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) *hir.Expr {
    if (b.find_local(name)) |l| {
        l.used = true;
        if (b.ct_values.get(l)) |v| return mk(b, v.ty, n.span, v.data); // 没定类型的局部常量：值，位置换成这里
        return mk(b, l.ty, n.span, .{ .local = l });
    }
    if (b.parent != null) { // lambda 里用外层的：经上下文
        if (outer_local(b, name, n.span)) |e| return e;
    }
    if (b.paste) |pf| {
        if (find_pasted(pf, name) != null) {
            rep(b, "S002", n.span, $"'{name}' is the pasted block: it can only be called here (not stored or passed on)");
            return error_expr(b, n.span);
        }
    }
    if (name == "_") {
        rep(b, "S001", n.span, $"'_' discards a value: it can only be assigned to ('_ = f();')");
        return error_expr(b, n.span);
    }
    if (bound(b.x, name)) |v| {
        return switch (v.*) {
            .int => |iv| mk(b, iv.ty, n.span, .{ .int = iv.v as i512 }),
            .bool_ => |x| mk(b, b.tt().bool_t, n.span, .{ .bool_ = x }),
            .str => |s| mk(b, b.tt().slice(b.tt().u8_t(), true), n.span, .{ .str = s }),
            .ty => |t| type_value(b, t, n.span),
        };
    }
    if (member_here(b.x, name)) |m| {
        if (m.kind == .type) return type_value(b, m.ty, n.span);
        return if (m.global) |g| global_ref(b, g, n.span) else error_expr(b, n.span);
    }
    if (lookup(b.x.c, name, b.at(n.span))) |s| {
        if (s.kind == .global) resolve(b.x.c, s);
        switch (s.kind) {
            .global => return if (s.global) |g| global_ref(b, g, n.span) else error_expr(b, n.span),
            .ctor => rep(b, "S026", n.span, $"'{name}' is generic: give its parameters, e.g. '{name}(…)'"),
            .fn_ => {
                if (s.generic) {
                    rep(b, "S026", n.span, $"'{name}' is generic and can't be used as a value; call it");
                } else {
                    resolve(b.x.c, s);
                    const func = s.func orelse return error_expr(b, n.span);
                    return fn_value_of(b, func, name, n.span, expected);
                }
            },
            .type => {
                resolve(b.x.c, s);
                return type_value(b, s.ty, n.span);
            },
            .builtin_module, .module => rep(b, "S002", n.span, $"'{name}' is a module, not a value"),
            .alias => {},
        }
        return error_expr(b, n.span);
    }
    if (b.tt().builtin(name)) |t| return type_value(b, t, n.span); // i32 当值
    rep(b, "S001", n.span, $"unknown name '{name}'");
    return error_expr(b, n.span);
}

// 读一个全局变量；没定类型的模块常量不生成变量，读到的地方直接是它的值
fn global_ref(b: *Body, g: *hir.Global, span: ast.Span) *hir.Expr {
    const t = g.ty orelse return todo(b, span); // 没写类型的全局常量：初值那一步
    if (t.is_untyped()) {
        const init = g.init orelse return todo(b, span);
        return mk(b, init.ty, span, init.data);
    }
    return mk(b, t, span, .{ .global = g });
}

// .名字：期望的类型是枚举时是它的成员
fn enum_lit(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) *hir.Expr {
    const t = expected orelse return todo(b, n.span);
    switch (t.data) {
        .enum_ => |et| {
            if (et.member_index(name) == null and type_member(b.x.c.w, t, name) != null) return todo(b, n.span); // 声明字面量（类型里的常量）：那一步
            return enum_member(b, t, name, n.span);
        },
        .union_ => |ut| {
            if (ut.variant_index(name) == null) return todo(b, n.span); // 声明字面量：那一步
            return union_void(b, t, name, n.span);
        },
        .error_ => return error_expr(b, n.span),
        else => return todo(b, n.span),
    }
}

// ---------------------------------------------------------------- 运算

fn arith_op(k: Tok) ?hir.BinOp {
    return switch (k) {
        .plus => .add,
        .minus => .sub,
        .star => .mul,
        .plus_pipe => .add_sat,
        .minus_pipe => .sub_sat,
        .star_pipe => .mul_sat,
        .slash => .div,
        .percent => .rem,
        .plus_percent => .add_wrap,
        .minus_percent => .sub_wrap,
        .star_percent => .mul_wrap,
        .amp => .band,
        .pipe => .bor,
        .caret => .bxor,
        else => null,
    };
}

fn cmp_op(k: Tok) ?hir.CmpOp {
    return switch (k) {
        .eq_eq => .eq,
        .bang_eq => .ne,
        .lt => .lt,
        .lt_eq => .le,
        .gt => .gt,
        .gt_eq => .ge,
        else => null,
    };
}

const op_names = [_][]const u8{ "+", "-", "*", "/", "%", "+%", "-%", "*%", "&", "|", "^", "<<", ">>" };

fn arith_ok(b: *Body, op: hir.BinOp, t: *Type, span: ast.Span) bool {
    if (is_err(t)) return false;
    const is_int = t.is_int() or t.data == .untyped_int;
    const is_float = t.is_float() or t.data == .untyped_float;
    const float_ok = op == .add or op == .sub or op == .mul or op == .div;
    if (is_int or (is_float and float_ok)) return true;
    const what = if (float_ok) "numbers" else "integers";
    const i = op as usize;
    const name = if (i < op_names.len) op_names[i] else "the operator";
    rep(b, "S002", span, $"'{name}' needs {what}, found {tname(b, t)}");
    return false;
}

// 移位的位数：无符号整数（字面量落成 u32）；常量的不能超过位宽（饱和的不查）
fn shift_amount(b: *Body, e0: *hir.Expr, lhs: *Type, saturating: bool) *hir.Expr {
    var e = e0;
    if (e.ty.data == .untyped_int) e = coerce(b, e, b.tt().int_t(32, false, false));
    if (!e.ty.is_int() or e.ty.data.int.is_signed) {
        if (!is_err(e.ty)) b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"the shift amount must be an unsigned integer, found {tname(b, e.ty)}").!);
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    if (lhs.is_int() and !saturating and e.data == .int) {
        const bits = lhs.data.int.bits;
        if (e.data.int >= (bits as i512)) {
            b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"shifting {tname(b, lhs)} by {e.data.int} bits (must be less than {bits})").!);
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
    }
    return e;
}

// 两个没落地的整数常量直接算（溢出 512 位报 S007）
fn fold_untyped(b: *Body, op: hir.BinOp, x: i512, y: i512, span: ast.Span) *hir.Expr {
    if ((op == .div or op == .rem) and y == 0) {
        rep(b, "S007", span, $"division by zero in a constant expression");
        return error_expr(b, span);
    }
    const r: ?i512 = switch (op) {
        .add, .add_wrap, .add_sat => #checked_add(x, y),
        .sub, .sub_wrap, .sub_sat => #checked_sub(x, y),
        .mul, .mul_wrap, .mul_sat => #checked_mul(x, y),
        .div => if (x == i512_min and y == -1) null else x / y,
        .rem => if (y == -1) 0 else x % y,
        .band => x & y,
        .bor => x | y,
        .bxor => x ^ y,
        .shl, .shl_sat => if (y < 0 or y >= 511) null else shl_checked(x, y as u9),
        .shr => if (y >= 511) (if (x < 0) -1 else 0) else x >> (y as u9),
    };
    const v = r orelse {
        rep(b, "S007", span, $"the constant expression overflows");
        return error_expr(b, span);
    };
    return mk(b, b.tt().untyped_int_t, span, .{ .int = v });
}

const i512_min: i512 = -(1 << 510) * 2;

fn shl_checked(x: i512, n: u9) ?i512 {
    const r = x << n;
    return if (r >> n == x) r else null;
}

fn binary(b: *Body, n: *ast.Node, bin: ast.Binary, expected: ?*Type) *hir.Expr {
    const k = bin.op;
    const tt = b.tt();
    if (k == .kw_orelse) return orelse_expr(b, n, bin);
    if (k == .kw_and or k == .kw_or) {
        const x = expr(b, bin.lhs, tt.bool_t);
        if (x.data == .bool_) return todo(b, n.span); // 左边编译期就知道：右边不查（不查的那支在表达式那一步）
        const y = expr(b, bin.rhs, tt.bool_t);
        return mk(b, tt.bool_t, n.span, .{ .logical = .{ .is_and = k == .kw_and, .lhs = x, .rhs = y } });
    }
    if (cmp_op(k)) |c| return compare(b, n, bin, c);
    if (k == .shl or k == .shr or k == .shl_pipe) {
        const sop: hir.BinOp = if (k == .shl) .shl else if (k == .shl_pipe) .shl_sat else .shr;
        var x = check(b, bin.lhs, null);
        const y = check(b, bin.rhs, null);
        if (x.ty.data == .vector or y.ty.data == .vector) return vector_binary(b, sop, x, y, n.span, bin.op_span);
        if (x.ty.named() != null or y.ty.named() != null) return todo(b, n.span);
        if (x.ty.data == .untyped_int) {
            if (y.ty.data == .untyped_int and y.data == .int) return fold_untyped(b, sop, x.data.int, y.data.int, n.span);
            const t = expected orelse {
                rep(b, "S006", bin.lhs.span, $"the shifted literal needs a type: write '(1 as u32) << n'");
                return error_expr(b, n.span);
            };
            if (!t.is_int()) {
                rep(b, "S006", bin.lhs.span, $"the shifted literal needs a type: write '(1 as u32) << n'");
                return error_expr(b, n.span);
            }
            x = coerce(b, x, t);
            if (is_err(x.ty)) return error_expr(b, n.span);
        }
        if (!arith_ok(b, sop, x.ty, bin.op_span)) return error_expr(b, n.span);
        return mk(b, x.ty, n.span, .{ .binary = .{ .op = sop, .lhs = x, .rhs = shift_amount(b, y, x.ty, sop == .shl_sat) } });
    }
    const op = arith_op(k) orelse return todo(b, n.span); // orelse、++ 这些
    const hint: ?*Type = if (expected) |t| (if (t.is_int() or t.is_float()) t else null) else null;
    var x = check(b, bin.lhs, hint);
    if (x.ty.data == .vector) return vector_binary(b, op, x, check(b, bin.rhs, x.ty), n.span, bin.op_span); // 向量 / 矩阵：另一边是标量时广播
    if (x.ty.named() != null or x.ty.data == .pointer) return todo(b, n.span); // 运算符重载、位标志、[*]T 挪
    const wrap = op == .add_wrap or op == .sub_wrap or op == .mul_wrap;
    if (wrap and x.ty.data == .untyped_int and hint != null and hint.?.is_int()) x = coerce(b, x, hint.?);
    if (!x.ty.is_untyped() and !arith_ok(b, op, x.ty, bin.op_span)) return error_expr(b, n.span);
    var y = check(b, bin.rhs, if (x.ty.is_untyped()) hint else x.ty);
    if (y.ty.data == .vector) return vector_binary(b, op, x, y, n.span, bin.op_span); // 2.0 * v
    if (y.ty.named() != null) return todo(b, n.span);
    if (!unify(b, &x, &y, bin.op_span)) return error_expr(b, n.span);
    if (!arith_ok(b, op, x.ty, bin.op_span)) return error_expr(b, n.span);
    if (x.ty.data == .untyped_int) return fold_untyped(b, op, x.data.int, y.data.int, n.span);
    if (x.ty.data == .untyped_float) {
        const p = x.data.float;
        const q = y.data.float;
        const r = switch (op) {
            .add => p + q,
            .sub => p - q,
            .mul => p * q,
            .div => p / q,
            else => 0,
        };
        return mk(b, tt.untyped_float_t, n.span, .{ .float = r });
    }
    if ((op == .div or op == .rem) and x.ty.is_int() and y.data == .int and y.data.int == 0) {
        rep(b, "S007", bin.rhs.span, $"division by zero");
        return error_expr(b, n.span);
    }
    return mk(b, x.ty, n.span, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
}

fn compare(b: *Body, n: *ast.Node, bin: ast.Binary, c: hir.CmpOp) *hir.Expr {
    const tt = b.tt();
    const eq_ne = c == .eq or c == .ne;
    const false_ = mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    if (eq_ne and (bin.lhs.data == .null_lit or bin.rhs.data == .null_lit)) { // x == null 就是“没有值”
        const other = if (bin.lhs.data == .null_lit) bin.rhs else bin.lhs;
        const o = check(b, other, null);
        if (o.ty.data != .optional) {
            if (!is_err(o.ty)) rep(b, "S002", bin.op_span, $"only an optional can be compared with 'null', found {tname(b, o.ty)}");
            return false_;
        }
        const has = mk(b, tt.bool_t, n.span, .{ .opt_has = o });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = has, .rhs = false_ } });
    }
    if (bin.lhs.data == .enum_lit or bin.rhs.data == .enum_lit) return todo(b, n.span);
    var x = check(b, bin.lhs, null);
    if (x.ty.data == .vector) return vector_compare(b, c, x, check(b, bin.rhs, x.ty), n.span, bin.op_span); // 得到 bool 向量
    if (x.ty.named() != null or x.ty.data == .optional) return todo(b, n.span);
    var y = check(b, bin.rhs, if (x.ty.is_untyped()) null else x.ty);
    if (y.ty.data == .vector) return vector_compare(b, c, x, y, n.span, bin.op_span);
    if (y.ty.named() != null or y.ty.data == .optional) return todo(b, n.span);
    if (!unify(b, &x, &y, bin.op_span)) return false_;
    const t = x.ty;
    if (eq_ne and t.data == .meta) { // f.type == i32：类型在编译期比
        if (x.data == .type_value and y.data == .type_value) return mk(b, tt.bool_t, n.span, .{ .bool_ = (x.data.type_value == y.data.type_value) == (c == .eq) });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } }); // 类型函数里 type 的变量：解释器比
    }
    const ok = t.is_numeric() or (eq_ne and (t.data == .bool_ or t.data == .pointer or t.data == .enum_ or t.data == .error_set or types.is_string(t)));
    if (!ok) {
        rep(b, "S002", bin.op_span, $"can't compare {tname(b, t)} with '{n_text(b, bin.op_span)}'");
        return false_;
    }
    if (t.is_untyped()) { // 两个字面量比较：落成最宽的类型再比
        const to = if (t.data == .untyped_int) tt.int_t(64, true, false) else tt.f64_t;
        x = coerce(b, x, to);
        y = coerce(b, y, to);
    }
    return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } });
}

fn n_text(b: *Body, s: ast.Span) []const u8 {
    return b.x.c.src().text[s.begin..s.end];
}

fn unary(b: *Body, n: *ast.Node, u: ast.Unary, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    switch (u.op) {
        .bang => {
            if (expected != null and expected.?.data == .vector) { // 掩码取反
                const v = check(b, u.operand, expected);
                if (v.ty.data == .vector and v.ty.data.vector.elem.data == .bool_) return mk(b, v.ty, n.span, .{ .unary = .{ .op = .not, .operand = v } });
                return mk(b, tt.bool_t, n.span, .{ .unary = .{ .op = .not, .operand = coerce(b, v, tt.bool_t) } });
            }
            const e = expr(b, u.operand, tt.bool_t);
            if (e.data == .bool_) return mk(b, tt.bool_t, n.span, .{ .bool_ = !e.data.bool_ });
            return mk(b, tt.bool_t, n.span, .{ .unary = .{ .op = .not, .operand = e } });
        },
        .minus, .minus_percent => {
            const e = check(b, u.operand, expected);
            if (e.ty.data == .untyped_int) {
                const v = #checked_sub(0 as i512, e.data.int) orelse {
                    rep(b, "S007", n.span, $"the constant expression overflows");
                    return error_expr(b, n.span);
                };
                return mk(b, e.ty, n.span, .{ .int = v });
            }
            if (e.ty.data == .untyped_float) return mk(b, e.ty, n.span, .{ .float = -e.data.float });
            if (e.ty.data == .vector) { // 向量按分量取负
                const el = e.ty.data.vector.elem;
                if (el.is_float() or (el.is_int() and (el.data.int.is_signed or u.op == .minus_percent))) {
                    return mk(b, e.ty, n.span, .{ .unary = .{ .op = if (u.op == .minus) .neg else .neg_wrap, .operand = e } });
                }
                rep(b, "S002", n.span, $"can't negate {tname(b, e.ty)}");
                return error_expr(b, n.span);
            }
            if (e.ty.named() != null) return todo(b, n.span);
            if (is_err(e.ty)) return e;
            if (e.ty.is_int() and e.ty.data.int.is_signed or e.ty.is_float()) {
                return mk(b, e.ty, n.span, .{ .unary = .{ .op = if (u.op == .minus) .neg else .neg_wrap, .operand = e } });
            }
            if (e.ty.is_int()) {
                rep(b, "S002", n.span, $"can't negate an unsigned integer ({tname(b, e.ty)}); write '0 -% x' to wrap");
            } else {
                rep(b, "S002", n.span, $"can't negate {tname(b, e.ty)}");
            }
            return error_expr(b, n.span);
        },
        .tilde => {
            var e = check(b, u.operand, expected);
            if (e.ty.data == .untyped_int) {
                const t = expected orelse return todo(b, n.span);
                if (!t.is_int()) return todo(b, n.span);
                e = coerce(b, e, t);
            }
            if (e.ty.data == .vector and e.ty.data.vector.elem.is_int()) return mk(b, e.ty, n.span, .{ .unary = .{ .op = .bnot, .operand = e } });
            if (e.ty.named() != null) return todo(b, n.span);
            if (!e.ty.is_int()) {
                if (!is_err(e.ty)) rep(b, "S002", n.span, $"'~' needs an integer, found {tname(b, e.ty)}");
                return error_expr(b, n.span);
            }
            return mk(b, e.ty, n.span, .{ .unary = .{ .op = .bnot, .operand = e } });
        },
        .amp => { // &x：取地址
            if (u.operand.data == .field) { // 位字段（packed struct 的字段）没有地址
                const f = u.operand.data.field;
                const base = check(b, f.base, null);
                var bt = base.ty;
                if (bt.data == .pointer and !bt.data.pointer.many) bt = bt.data.pointer.elem;
                if (bt.data == .struct_ and bt.data.struct_.backing != null and bt.data.struct_.field_index(f.name) != null) {
                    rep(b, "S016", n.span, $"can't take the address of a bit field of a packed struct: it's a few bits of an integer");
                    return error_expr(b, n.span);
                }
            }
            if (u.operand.data == .anon_init) {
                // &.{} / &.{ 1, 2 }：常量的切片；要的是 ?[]T、E![]T 时照里面的切片做（外面那层由调用方的 coerce 包上）
                var want = expected;
                if (want != null and want.?.data == .error_union) want = want.?.data.error_union.payload;
                if (want != null and want.?.data == .optional) want = want.?.data.optional;
                if (want != null and want.?.data == .slice) return slice_literal(b, u.operand, want.?, n.span);
            }
            const e = check(b, u.operand, null);
            if (is_err(e.ty)) return e;
            if (!is_place(e)) {
                if (u.operand.data == .anon_init) return todo(b, n.span); // &.{ … } 落到指针、数组上：那一步
                rep(b, "S016", u.operand.span, $"can't take the address of this value: only of variables, fields and elements");
                return error_expr(b, n.span);
            }
            if (e.data == .local) e.data.local.used = true;
            return mk(b, tt.pointer(e.ty, !is_mutable(e), false, false), n.span, .{ .addr_of = e });
        },
        else => return todo(b, n.span),
    }
}

// &.{ … } 落到切片上（syntax.md 第 2.1 节）：元素都是常量、要的是 []const T 时做成常量数组再切（生成时是一个私有的常量全局）；
// 别的（有运行时的值、要可改的 []T）在函数的栈上放一个数组再切，同在这句前面写 `var t = [N]T{ … };` 再 `&t`
fn slice_literal(b: *Body, lit: *ast.Node, slice_t: *Type, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const sl = slice_t.data.slice;
    const items = lit.data.anon_init;
    var arr = init_value(b, lit, tt.array(sl.elem, items.len), items);
    if (is_err(arr.ty)) return arr;
    if (items.len == 0) return mk(b, slice_t, at, .{ .const_slice = arr });
    // 元素是常量算出来的（&.{ -n, n * 2 }）：先算了，也是常量（要调函数的不在编译时跑）
    if (fold(b, arr, lit.span)) |f| arr = f;
    if (is_constant(arr) and sl.is_const) return mk(b, slice_t, at, .{ .const_slice = arr });
    if (b.func == null) {
        const msg = if (calls_function(arr)) "a global's '&.{ … }' needs constant elements: to run a function when compiling write 'comptime f(…)'" else "a global's '&.{ … }' needs constant elements";
        rep(b, "S016", lit.span, $"{msg}");
        return error_expr(b, at);
    }
    const pre = new_block(b, at);
    const elems = hidden_local(b, "__elems", arr.ty, lit.span);
    elems.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, lit.span, elems, arr)).!;
    const ptr = mk(b, tt.pointer(arr.ty, false, false, false), at, .{ .addr_of = local_ref(b, elems, at) });
    return stmt_expr(b, slice_t, at, pre, coerce(b, ptr, slice_t));
}

fn as_expr(b: *Body, n: *ast.Node, a: ast.AsExpr) *hir.Expr {
    const to = resolve_type(b.x, a.ty);
    const numeric = to.is_numeric();
    const e = check(b, a.value, if (numeric and a.value.data != .if_expr and a.value.data != .switch_expr) to else null);
    const from = e.ty;
    if (is_err(to) or is_err(from)) return error_expr(b, n.span);
    if (from == to) return e;
    if (to.data == .interface_) return make_iface(b, e, to, n.span, n_text(b, a.value.span)); // &x as Shape
    if (from.data == .vector or to.data == .vector) return vector_cast(b, e, to, n.span);
    if (from.data == .struct_ and from.data.struct_.backing != null) return todo(b, n.span);
    if (to.data == .struct_ and to.data.struct_.backing != null) return todo(b, n.span);
    if (from.data == .untyped_float and to.is_int()) return todo(b, n.span);
    if (to.data == .enum_) return todo(b, n.span);
    if (from.data == .enum_ and to.is_int()) {
        return mk(b, to, n.span, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = !int_widens(from.data.enum_.tag.?, to) } });
    }
    if (from.is_untyped()) return coerce(b, e, to);
    if (from.is_int() and to.is_int()) return mk(b, to, n.span, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = !int_widens(from, to) } });
    if (from.is_int() and to.is_float()) return mk(b, to, n.span, .{ .cast = .{ .kind = .int_to_float, .value = e } });
    if (from.is_float() and to.is_int()) return mk(b, to, n.span, .{ .cast = .{ .kind = .float_to_int, .value = e } });
    if (from.is_float() and to.is_float()) return mk(b, to, n.span, .{ .cast = .{ .kind = .float_resize, .value = e } });
    if (from.data == .bool_ and to.is_int()) return mk(b, to, n.span, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
    if (from.data == .pointer and to.data == .pointer) {
        if (from.data.pointer.is_const and !to.data.pointer.is_const) {
            rep(b, "S002", n.span, $"'as' can't drop const from a pointer");
            return error_expr(b, n.span);
        }
        return mk(b, to, n.span, .{ .cast = .{ .kind = .ptr_cast, .value = e } });
    }
    if (from.data == .slice and to.data == .slice) {
        const fs = from.data.slice;
        const ts = to.data.slice;
        if (ts.elem == fs.elem and (ts.is_const or !fs.is_const)) return mk(b, to, n.span, .{ .cast = .{ .kind = .slice_to_const, .value = e } });
    }
    const c = coerce(b, e, to);
    return if (c.ty == to) c else error_expr(b, n.span);
}

// ---------------------------------------------------------------- 泛型函数的调用和实例（syntax.md 第 12 节）

// $T 这些推断变量（按第一次出现的先后）
fn infer_vars(n0: ?*ast.Node, out: *List([]const u8), a: mem.Allocator) void {
    const n = n0 orelse return;
    switch (n.data) {
        .infer_type => |name| {
            if (!out.items.contains(name)) out.push(a, name).!;
        },
        .ptr_type => |p| infer_vars(p.elem, out, a),
        .slice_type => |s| infer_vars(s.elem, out, a),
        .array_type => |x| infer_vars(x.elem, out, a),
        .optional_type => |e| infer_vars(e, out, a),
        .error_union_type => |u| infer_vars(u.payload, out, a),
        .call => |c| {
            for (c.args) |x| infer_vars(x, out, a);
        },
        .fn_type => |ft| {
            for (ft.params) |x| infer_vars(x, out, a);
            infer_vars(ft.ret, out, a);
        },
        else => {},
    }
}

// 推断：参数的类型模式（$T、*T、[]T、?T、[N]T）对上实参的类型，绑还没绑的推断变量；碰到还没移植的模式（List($T)、Fn(…) $R）给 false
fn infer(b: *Body, pat0: ?*ast.Node, t: *Type, env: *hir.Env, vars: []const []const u8) bool {
    const pat = pat0 orelse return true;
    if (is_err(t) or t.is_untyped()) return true;
    switch (pat.data) {
        .infer_type, .ident => {
            const name = if (pat.data == .infer_type) pat.data.infer_type else pat.data.ident;
            if (vars.contains(name) and !env.contains(name)) env.put(b.al(), name, .{ .ty = t }).!;
            return true;
        },
        .ptr_type => |p| {
            if (t.data == .pointer) return infer(b, p.elem, t.data.pointer.elem, env, vars);
            return t.data != .closure;
        },
        .slice_type => |s| {
            return switch (t.data) {
                .slice => |x| infer(b, s.elem, x.elem, env, vars),
                .array => |x| infer(b, s.elem, x.elem, env, vars),
                .pointer => |x| if (x.elem.data == .array) infer(b, s.elem, x.elem.data.array.elem, env, vars) else true,
                else => true,
            };
        },
        .array_type => |x| return if (t.data == .array) infer(b, x.elem, t.data.array.elem, env, vars) else true,
        .optional_type => |e| return infer(b, e, if (t.data == .optional) t.data.optional else t, env, vars),
        .call, .fn_type => return false, // 按构造器的实例、Fn 的签名推：那一步
        else => return true,
    }
}

// 泛型函数的调用：实参在这里查，推断和实例在模板所在的模块里；owner 是泛型方法所在的类型，self_arg 是 x.f() 的 x
fn generic_call(b: *Body, n: *ast.Node, f: *ast.FnDecl, unit: u32, owner: ?*Type, call_args: []*ast.Node, self_arg: ?*hir.Expr) *hir.Expr {
    if (f.is_inline or f.where.len != 0 or is_type_kw(f.ret)) return todo(b, n.span); // 贴进来的、带 where 的、类型函数：那一步
    const w = b.x.c.w;
    const first: usize = if (self_arg != null) 1 else 0;
    if (call_args.len + first > f.params.len) {
        rep(b, "S010", n.span, $"'{f.name}' takes {f.params.len - first} arguments, got {call_args.len}");
        return error_expr(b, n.span);
    }
    const m = &w.mods[unit];
    const tpl = Ctx{ .c = m, .owner, .env = if (owner) |o| o.named().?.env else null };
    const checked = mem.alloc(b.al(), ?*hir.Expr, f.params.len).!;
    const fixed = mem.alloc(b.al(), ?hir.Value, f.params.len).!;
    for (checked) |*c| c.* = null;
    for (fixed) |*x| x.* = null;
    if (self_arg) |s| checked[0] = s;
    for (call_args, 0..) |a, k| {
        const i = k + first;
        const p = f.params[i];
        if (a.data == .lambda) return todo(b, n.span); // lambda 实参：那一步
        if (is_type_kw(p.ty)) {
            fixed[i] = .{ .ty = resolve_type(b.x, a) };
            continue;
        }
        // 参数的类型不靠推断：照它查实参（.{ … }、.red、null 要它落地）；类型里用到别的编译期参数解析不了时不给（报的错退回去）
        var want: ?*Type = null;
        if (!has_infer(p.ty)) {
            const mark = w.mark();
            const t = resolve_type(tpl, p.ty);
            if (w.errors != mark.errors or is_err(t)) w.rewind(mark) else want = t;
        }
        if (p.is_comptime) {
            const e = check(b, a, want);
            fixed[i] = switch (e.data) {
                .int => |v| .{ .int = .{ .v = v as i128, .ty = e.ty } },
                .bool_ => |v| .{ .bool_ = v },
                .str => |v| .{ .str = v },
                else => return todo(b, n.span), // 结构体这些编译期的值：那一步
            };
            continue;
        }
        if (want) |t| {
            checked[i] = check(b, a, t);
        } else if ((a.data != .anon_init or p.ty.?.data == .infer_type) and a.data != .enum_lit and a.data != .null_lit) {
            checked[i] = check(b, a, null);
        }
    }
    const inst = fn_instance(b, m, f, owner, fixed, checked, n.span) orelse return error_expr(b, n.span);
    const sig = inst.ty orelse return error_expr(b, n.span);
    var args: List(*hir.Expr) = .{};
    var rt: usize = 0; // 实例里第几个运行时参数（编译期的不传）
    for (f.params, 0..) |p, i| {
        if (p.is_comptime or is_type_kw(p.ty)) continue;
        const pt = sig.data.function.params[rt];
        if (checked[i]) |c| {
            args.push(b.al(), coerce(b, c, pt)).!;
        } else if (i >= first and i - first < call_args.len) {
            args.push(b.al(), expr(b, call_args[i - first], pt)).!;
        } else if (rt < inst.defaults.len and inst.defaults[rt] != null) {
            args.push(b.al(), inst.defaults[rt].?).!;
        } else if (p.value != null) {
            return todo(b, n.span);
        } else {
            rep(b, "S010", n.span, $"'{f.name}' needs an argument for '{p.name}'");
            return error_expr(b, n.span);
        }
        rt += 1;
    }
    return mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = inst, .args = args.to_owned_slice(b.al()).! } });
}

// 按绑定造（或者找到已经造过的）泛型函数的实例；在模板所在的模块 m 里
fn fn_instance(b: *Body, m: *Checker, f: *ast.FnDecl, owner: ?*Type, fixed: []?hir.Value, checked: []?*hir.Expr, at: ast.Span) ?*hir.Function {
    const a = b.al();
    const env = mem.create(a, hir.Env).!;
    env.* = .{};
    if (owner) |o| {
        if (o.named().?.env) |te| {
            var it = te.iter();
            while (it.next()) |e| env.put(a, e.key, e.value).!;
        }
    }
    var vars: List([]const u8) = .{};
    defer vars.deinit(a);
    for (f.params) |p| infer_vars(p.ty, &vars, a);
    const tpl = Ctx{ .c = m, .owner, .env };
    for (f.params, 0..) |p, i| {
        const v = fixed[i] orelse continue;
        var x = v;
        if (x == .int) x = .{ .int = .{ .v = x.int.v, .ty = resolve_type(tpl, p.ty) } }; // 落到参数的类型上
        env.put(a, p.name, x).!;
    }
    for (f.params, 0..) |p, i| { // 按位置推；第一个实参推不出时后面写 T 的实参也能推
        const c = checked[i] orelse continue;
        if (!infer(b, p.ty, c.ty, env, vars.items)) {
            mark_todo(b);
            return null;
        }
    }
    var key_args: List(hir.Value) = .{};
    defer key_args.deinit(a);
    for (vars.items) |v| {
        const bound_v = env.get(v) orelse {
            var who: []const u8 = v;
            for (f.params) |p| {
                var mine: List([]const u8) = .{};
                defer mine.deinit(a);
                infer_vars(p.ty, &mine, a);
                if (mine.items.contains(v)) {
                    who = p.name;
                    break;
                }
            }
            rep(b, "S026", at, $"can't infer the type of '{who}': give the literal a type, e.g. '3 as i32'");
            return null;
        };
        key_args.push(a, bound_v).!;
    }
    for (f.params) |p| {
        if (p.is_comptime or is_type_kw(p.ty)) key_args.push(a, env.get(p.name) orelse return null).!;
    }
    for (key_args.items) |k| {
        if (k == .ty and types.has_error(k.ty)) return null; // 实参里带着报过错的类型：不造实例（错报过了）
    }
    const shown = args_text(a, key_args.items, false);
    const key_text = args_text(a, key_args.items, true);
    const fp: u64 = #int_from_ptr(f);
    const op: u64 = if (owner) |o| #int_from_ptr(o) else 0;
    const key = fmt.alloc_print(a, $"{fp}/{op}{key_text}").!;
    if (m.fn_instances.get(key)) |fn_| {
        used_by(b, fn_);
        return fn_;
    }
    const func = new_function(Ctx{ .c = m, .owner, .env }, f, owner, true);
    used_by(b, func);
    if (key_args.items.len != 0) {
        func.symbol = fmt.alloc_print(a, $"{func.symbol}{key_text}").!;
        func.display = fmt.alloc_print(a, $"{func.display}{shown}").!;
    }
    m.fn_instances.put(a, key, func).!;
    resolve_signature(m.w, func);
    return func;
}

// 记下实例是在哪个函数里要的（lambda、贴进来的体算写它们的那个函数）；实例已经查完、没移植完时这里也算没查完
fn used_by(b: *Body, inst: *hir.Function) void {
    var x = b;
    while (true) {
        if (x.parent) |p| {
            x = p;
        } else if (x.paste) |pf| {
            x = pf.caller;
        } else {
            break;
        }
    }
    const user = x.func orelse return;
    if (inst.body != null and inst.todo) mark_todo(b);
    inst.users.push(b.al(), user).!;
}

// 没移植完的实例：要它的函数（一层层往上）也算没查完
fn spread_todo(f: *hir.Function) void {
    for (f.users.items) |u| {
        if (u.todo) continue;
        u.todo = true;
        spread_todo(u);
    }
}

// ---------------------------------------------------------------- lambda、函数当值、调一个值（syntax.md 第 13 节）

// lambda 的体是单独的一段（单独的 Body），外层的局部变量经上下文拿：上下文的第 j 个字段是 captured[j] 的地址
pub const Frame = struct {
    ctx: ?*hir.Local, // 没有的是交给 *fn 的（C 的函数指针，不能捕获）
    ctx_type: ?*Type, // 上下文的结构体
    captured: List(*hir.Local) = .{},
};

// 外层（写这个 lambda 的那些段）有没有叫 name 的局部变量
fn has_outer(b: *const Body, name: []const u8) bool {
    var p = b.parent;
    while (p) |o| {
        if (o.find_local(name) != null) return true;
        p = o.parent;
    }
    return false;
}

// 这一段自己作用域里有没有 l
fn owns(b: *const Body, l: *const hir.Local) bool {
    for (b.names.items) |e| {
        if (e.local == l) return true;
    }
    return false;
}

// 外层的局部变量：从里往外找；找到了按这一段到它那一段之间的 lambda 一层层捕获
fn outer_local(b: *Body, name: []const u8, span: ast.Span) ?*hir.Expr {
    var p = b.parent;
    while (p) |o| {
        if (o.find_local(name)) |l| {
            l.used = true;
            if (o.ct_values.get(l)) |v| return mk(b, v.ty, span, v.data); // 没定类型的常量：直接是值，不用捕获
            return place_in(b, l, span);
        }
        p = o.parent;
    }
    return null;
}

// l 在 b 这一段里怎么拿：自己的就是它，外层的经上下文（捕获一律取地址，改了外面看得见）
fn place_in(b: *Body, l: *hir.Local, span: ast.Span) *hir.Expr {
    if (owns(b, l) or b.frame == null) return local_ref(b, l, span);
    const fr = b.frame.?;
    const ctx = fr.ctx orelse {
        rep(b, "S002", span, $"this lambda is passed as a '*fn' (a C function pointer, no context), so it can't use '{l.name}'");
        return error_expr(b, span);
    };
    const st_info = fr.ctx_type.?.data.struct_;
    var j: usize = 0;
    while (j < fr.captured.items.len and fr.captured.items[j] != l) j += 1;
    if (j == fr.captured.items.len) {
        fr.captured.push(b.al(), l).!;
        st_info.fields.push(b.al(), .{ .name = l.name, .ty = b.tt().pointer(l.ty, !l.is_mut, false, false), .span = .{} }).!;
    }
    const pt = st_info.fields.items[j].ty;
    const c = mk(b, fr.ctx_type.?, span, .{ .deref = local_ref(b, ctx, span) });
    const f = mk(b, pt, span, .{ .field = .{ .base = c, .index = j as u32 } });
    return mk(b, l.ty, span, .{ .deref = f });
}

// |x| …：一个单独的函数（名字是所在函数.l序号）+ 这一帧里的上下文；交给 *fn 的没有上下文、不能捕获
fn lambda(b: *Body, n: *ast.Node, lam: ast.Lambda, expected0: ?*Type) *hir.Expr {
    var expected = expected0 orelse {
        rep(b, "S006", n.span, $"a lambda needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, n.span);
    };
    if (is_err(expected)) return error_expr(b, n.span);
    if (expected.data == .optional) expected = expected.data.optional; // ?Fn(…)：按 Fn 查、调用方再包上
    const tt = b.tt();
    var sig: ?*Type = null;
    if (expected.data == .closure) sig = expected.data.closure;
    if (expected.data == .pointer and expected.data.pointer.elem.data == .function) sig = expected.data.pointer.elem;
    const outer_fn = b.func orelse {
        rep(b, "S005", n.span, $"a lambda goes inside a function");
        return error_expr(b, n.span);
    };
    const s = sig orelse {
        rep(b, "S006", n.span, $"a lambda needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, n.span);
    };
    const want = s.data.function;
    if (lam.params.len != want.params.len) {
        const plural = if (lam.params.len == 1) "" else "s";
        rep(b, "S010", n.span, $"this lambda takes {lam.params.len} parameter{plural}, but here it must take {want.params.len}");
        return error_expr(b, n.span);
    }
    const c_ptr = expected.data != .closure;
    const c = b.x.c;
    c.lambda_count += 1;
    const id = c.lambda_count;
    const decl = mem.create(b.al(), ast.FnDecl).!;
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer_fn.display}.l{id}").!, .name_span = n.span, .body = lam.body };
    const func = mem.create(b.al(), hir.Function).!;
    func.* = .{ .decl, .display = decl.name, .symbol = fmt.alloc_print(b.al(), $"{outer_fn.symbol}.l{id}").!, .unit = c.unit };
    var frame = Frame{ .ctx = null, .ctx_type = null };
    var params: List(*hir.Local) = .{};
    var ps: List(*Type) = .{};
    defer ps.deinit(b.al());
    if (!c_ptr) {
        const ctx_t = tt.new_struct();
        const nd = ctx_t.named().?;
        nd.name = fmt.alloc_print(b.al(), $"{func.symbol}.ctx").!;
        nd.display = fmt.alloc_print(b.al(), $"{func.display} context").!;
        nd.state = .resolved;
        nd.unit = c.unit;
        const ctx = hidden_local(b, "__ctx", tt.pointer(ctx_t, true, false, false), n.span);
        ctx.is_param = true;
        params.push(b.al(), ctx).!;
        ps.push(b.al(), ctx.ty).!;
        frame = .{ .ctx, .ctx_type = ctx_t };
    }
    const errors = c.w.errors;
    var inner = Body{ .x = b.x, .func, .parent = b, .frame = &frame };
    inner.push_scope();
    for (lam.params, 0..) |lp, i| {
        const t = want.params[i];
        if (lp.ty) |tn| {
            const w2 = resolve_type(b.x, tn);
            if (w2 != t and !is_err(w2) and !is_err(t)) rep(b, "S002", tn.span, $"this parameter is {tname(b, t)} here, not {tname(b, w2)}");
        }
        const cap = lp.pattern;
        if (cap.by_ref) rep(b, "S005", cap.span, $"a lambda parameter is a name or a pattern ('|*x|' is for captures of 'for', 'if' and 'switch')");
        if (cap.destructure) return todo(b, n.span); // |.{ .x, .y }|：解构那一步
        const l = mem.create(b.al(), hir.Local).!;
        l.* = .{ .name = cap.name, .ty = t, .span = b.at(cap.span), .is_param = true, .param_index = ps.items.len as u32 };
        if (cap.name != "_") inner.names.push(b.al(), .{ .name = cap.name, .local = l }).!;
        params.push(b.al(), l).!;
        ps.push(b.al(), t).!;
    }
    func.ty = tt.function(ps.items, want.ret);
    func.params = params.to_owned_slice(b.al()).!;
    const body_node = lam.body orelse return error_expr(b, n.span);
    const blk = new_block(&inner, body_node.span);
    if (body_node.data == .block) {
        push_stmts(&inner, blk, body_node.data.block.stmts);
    } else if (want.ret.data == .void_) {
        if (stmt(&inner, body_node)) |x| blk.stmts.push(b.al(), x).!; // |x| io.print(…)：当语句
    } else {
        blk.stmts.push(b.al(), make_return(&inner, body_node.span, expr(&inner, body_node, want.ret))).!;
    }
    func.body = blk;
    finish_body(&inner, func, n.span, errors);
    func.todo = inner.todo;
    if (inner.todo) b.todo = true; // lambda 里还没移植的：外面的函数一起不比
    c.w.functions.push(c.w.a, func).!;
    if (c_ptr) return mk(b, expected, n.span, .{ .fn_ref = func });
    if (frame.captured.items.len == 0) return mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = null } });
    // 上下文是这一帧里的一个隐藏变量，放抓到的变量的地址（外层也是 lambda 时从它的上下文拿）
    const ctx_t = frame.ctx_type.?;
    var inits: List(*hir.Expr) = .{};
    for (frame.captured.items, 0..) |l, j| {
        const place = place_in(b, l, n.span);
        inits.push(b.al(), coerce(b, addr_of(b, place, n.span), ctx_t.data.struct_.fields.items[j].ty)).!;
    }
    const cl = hidden_local(b, "__ctx", ctx_t, n.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, n.span, cl, mk(b, ctx_t, n.span, .{ .struct_init = inits.to_owned_slice(b.al()).! }))).!;
    const addr = mk(b, tt.pointer(ctx_t, true, false, false), n.span, .{ .addr_of = local_ref(b, cl, n.span) });
    return stmt_expr(b, expected, n.span, pre, mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = addr } }));
}

// 一个函数（具名的、别的模块的、类型上的方法）当值：交给 Fn 的用转接函数，交给 *fn 的是它的地址，没有期望的类型时是 Fn(…) R
fn fn_value_of(b: *Body, f: *hir.Function, name: []const u8, span: ast.Span, expected0: ?*Type) *hir.Expr {
    const sig = f.ty orelse return error_expr(b, span);
    var expected = expected0;
    if (expected != null and expected.?.data == .optional) expected = expected.?.data.optional;
    if (expected) |t| {
        if (is_err(t)) return error_expr(b, span);
        if (t.data == .closure) {
            if (t.data.closure != sig) {
                rep(b, "S002", span, $"expected {tname(b, t)}, found '{name}' of type {tname(b, sig)}");
                return error_expr(b, span);
            }
            return mk(b, t, span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
        }
        if (t.data == .pointer and t.data.pointer.elem.data == .function) {
            if (t.data.pointer.elem != sig) {
                rep(b, "S002", span, $"expected {tname(b, t)}, found '{name}' of type {tname(b, sig)}");
                return error_expr(b, span);
            }
            return mk(b, t, span, .{ .fn_ref = f });
        }
        if (t.data != .anyval) {
            rep(b, "S006", span, $"'{name}' used as a value needs a function type: 'Fn(…) R' or '*fn (…) R'");
            return error_expr(b, span);
        }
    }
    return mk(b, b.tt().closure(sig), span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
}

// 具名函数交给 Fn：在用到的模块里生成 f.fn(ctx, …) { return f(…); }（每个模块一份）
fn thunk_for(b: *Body, f: *hir.Function) *hir.Function {
    const c = b.x.c;
    if (c.thunks.get(f)) |t| return t;
    const tt = b.tt();
    const sig = f.ty.?.data.function;
    const fn_ = mem.create(b.al(), hir.Function).!;
    fn_.* = .{ .decl = f.decl, .display = f.display, .symbol = fmt.alloc_print(b.al(), $"{f.symbol}.fn").!, .unit = c.unit };
    var params: List(*hir.Local) = .{};
    var ps: List(*Type) = .{};
    defer ps.deinit(b.al());
    const span = f.decl.name_span;
    const ctx = mem.create(b.al(), hir.Local).!;
    ctx.* = .{ .name = "__ctx", .ty = tt.pointer(tt.u8_t(), true, false, false), .span = .{ .unit = f.unit, .begin = span.begin, .end = span.end }, .is_param = true, .hidden = true };
    params.push(b.al(), ctx).!;
    ps.push(b.al(), ctx.ty).!;
    var args: List(*hir.Expr) = .{};
    for (sig.params, 0..) |pt, i| {
        const l = mem.create(b.al(), hir.Local).!;
        l.* = .{ .name = fmt.alloc_print(b.al(), $"a{i}").!, .ty = pt, .span = ctx.span, .is_param = true, .hidden = true, .param_index = ps.items.len as u32 };
        params.push(b.al(), l).!;
        ps.push(b.al(), pt).!;
        args.push(b.al(), mk_at(b, pt, ctx.span, .{ .local = l })).!;
    }
    fn_.ty = tt.function(ps.items, sig.ret);
    fn_.params = params.to_owned_slice(b.al()).!;
    const call_e = mk_at(b, sig.ret, ctx.span, .{ .call = .{ .callee = f, .args = args.to_owned_slice(b.al()).! } });
    const blk = mem.create(b.al(), hir.Block).!;
    blk.* = .{ .span = ctx.span };
    const s = mem.create(b.al(), hir.Stmt).!;
    s.* = .{ .span = ctx.span, .data = if (sig.ret.data == .void_) .{ .expr = call_e } else .{ .return_ = .{ .value = call_e } } };
    blk.stmts.push(b.al(), s).!;
    fn_.body = blk;
    c.w.functions.push(c.w.a, fn_).!;
    c.thunks.put(b.al(), f, fn_).!;
    return fn_;
}

// 调一个值：Fn（上下文排在实参前面）或者 *fn（C 的函数指针）
fn call_value(b: *Body, n: *ast.Node, callee: *hir.Expr, args: []*ast.Node) *hir.Expr {
    if (is_err(callee.ty)) return error_expr(b, n.span);
    const tt = b.tt();
    var sig: ?*Type = null;
    var closure = false;
    if (callee.ty.data == .closure) {
        sig = callee.ty.data.closure;
        closure = true;
    } else if (callee.ty.data == .pointer and callee.ty.data.pointer.elem.data == .function) {
        sig = callee.ty.data.pointer.elem;
    }
    const s = sig orelse {
        b.x.c.err("S011", callee.span, fmt.alloc_print(b.al(), $"this is {tname(b, callee.ty)}, not a function, so it can't be called").!);
        return error_expr(b, n.span);
    };
    const want = s.data.function;
    if (args.len != want.params.len) {
        const plural = if (want.params.len == 1) "" else "s";
        rep(b, "S010", n.span, $"this {tname(b, callee.ty)} takes {want.params.len} argument{plural}, got {args.len}");
        return error_expr(b, n.span);
    }
    var out: List(*hir.Expr) = .{};
    for (args, 0..) |a, i| out.push(b.al(), expr(b, a, if (want.params[i] == tt.per_paste()) null else want.params[i])).!;
    var lowered = s;
    if (closure) { // Fn 的函数真正的签名：前面多一个上下文（不透明的指针）
        var ps: List(*Type) = .{};
        defer ps.deinit(b.al());
        ps.push(b.al(), tt.pointer(tt.u8_t(), true, false, false)).!;
        ps.append_slice(b.al(), want.params).!;
        lowered = tt.function(ps.items, want.ret);
    }
    const cv = mem.create(b.al(), hir.CallValue).!;
    cv.* = .{ .callee, .lowered, .closure, .args = out.to_owned_slice(b.al()).! };
    return mk(b, want.ret, n.span, .{ .call_value = cv });
}

// ---------------------------------------------------------------- 贴进来的 inline fn 和尾随块（syntax.md 第 13.1 节）

// 交给 Fn 参数的尾随块 / 表达式 lambda：等 inline fn 的体里调到时，回到调用处查
const PastedBody = struct {
    name: []const u8,
    lam: ast.Lambda,
    span: ast.Span,
    sig: *Type, // Fn 的签名
};

// 正在贴的 inline fn
pub const Paste = struct {
    func: *hir.Function,
    caller: *Body, // 调用处（块回到这里查）
    bodies: List(PastedBody) = .{},
    interps: List(InterpArg) = .{}, // fmt.Interp 参数拿到的插值字符串
    result: ?*hir.Local = null, // 结果（void / noreturn 的没有）
    exit: *hir.While, // inline fn 的 return：写结果、跳出
};

fn find_pasted(pf: *Paste, name: []const u8) ?*PastedBody {
    for (pf.bodies.items) |*pb| {
        if (pb.name == name) return pb;
    }
    return null;
}

// 要不要贴：有尾随块，或者有表达式 lambda 交给 Fn 参数（体是块的 lambda 照普通的交）
fn wants_paste(func: *hir.Function, c: ast.Call, self_n: usize) bool {
    if (!func.decl.is_inline or func.ty == null) return false;
    if (c.trailing != null) return true;
    const params = func.ty.?.data.function.params;
    for (c.args, 0..) |a, k| {
        if (a.data != .lambda) continue;
        const body = a.data.lambda.body orelse continue;
        if (body.data != .block and k + self_n < params.len and params[k + self_n].data == .closure) return true;
    }
    return false;
}

// inline fn 的调用贴进来：交给 Fn 参数的尾随块和表达式 lambda 记下来、等体里调到时贴；别的实参在这里算好
fn paste_call(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call) *hir.Expr {
    const f = func.decl;
    const sig = func.ty.?.data.function;
    const tt = b.tt();
    const self_n: usize = if (self_arg != null) 1 else 0;
    // 运行时的参数和它们的实参：self 的实参是空的，最后一个可能是尾随块
    var rparams: List(*ast.Param) = .{};
    defer rparams.deinit(b.al());
    var rargs: List(?*ast.Node) = .{};
    defer rargs.deinit(b.al());
    for (f.params, 0..) |*p, k| {
        if (p.is_comptime or is_type_kw(p.ty)) return todo(b, n.span); // 编译期的参数：泛型的贴那一步
        rparams.push(b.al(), p).!;
        rargs.push(b.al(), if (k < self_n) null else if (k - self_n < c.args.len) c.args[k - self_n] else c.trailing).!;
    }
    const total = self_n + c.args.len + (if (c.trailing != null) 1 else 0);
    if (c.trailing) |tb| {
        if (sig.params.len == 0 or sig.params[sig.params.len - 1].data != .closure) {
            rep(b, "S010", tb.span, $"a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '{func.display}' has none");
            return error_expr(b, n.span);
        }
    }
    if (total != f.params.len) {
        const note = if (c.trailing != null) " (the trailing block is the last)" else "";
        rep(b, "S010", n.span, $"'{func.display}' takes {f.params.len - self_n} arguments{note}, got {total - self_n}");
        return error_expr(b, n.span);
    }
    const errors_at_start = b.x.c.w.mark();
    const exit = new_while(b);
    exit.once = true;
    var pf = Paste{ .func, .caller = b, .exit };
    const blk = new_block(b, n.span);
    blk.inlined = func;
    blk.call_site = b.at(n.span);
    var binds: List(*hir.Local) = .{};
    defer binds.deinit(b.al());
    for (sig.params, 0..) |pt, i| {
        const arg = rargs.items[i];
        const p = rparams.items[i];
        if (is_interp(pt) and arg != null) { // fmt.Interp：插值字符串留着等 #write 展开（洞到时候回到这里查），别的要是一个字符串
            const a = arg.?;
            if (a.data == .istring) {
                pf.interps.push(b.al(), .{ .name = p.name, .parts = a.data.istring }).!;
                continue;
            }
            if (a.data == .ident and b.paste != null and find_interp(b.paste.?, a.data.ident) != null) return todo(b, n.span); // 外层 inline fn 的 Interp 转交下去：那一步
            const v0 = check(b, a, null);
            var v = v0;
            if (v.ty.data == .pointer and !v.ty.data.pointer.many and v.ty.data.pointer.elem.data == .array) v = coerce(b, v, tt.slice(v.ty.data.pointer.elem.data.array.elem, true)); // &buf
            if (is_err(v.ty)) return error_expr(b, n.span);
            if (is_interp(v.ty)) { // inline fn 自己的体按普通函数查的那一遍：它的 fmt.Interp 参数交下去，只查不展开
                pf.interps.push(b.al(), .{ .name = p.name }).!;
                continue;
            }
            if (!types.is_string(v.ty)) {
                rep(b, "S002", a.span, $"this takes a string or an interpolated string, found {tname(b, v.ty)}");
                return error_expr(b, n.span);
            }
            pf.interps.push(b.al(), .{ .name = p.name, .value = coerce(b, v, tt.slice(tt.u8_t(), true)) }).!;
            continue;
        }
        if (pt.data == .closure and arg != null and arg.?.data == .lambda) {
            const lam = arg.?.data.lambda;
            const body_is_block = lam.body != null and lam.body.?.data == .block;
            if (arg == c.trailing or !body_is_block) {
                if (body_is_block and pt.data.closure.data.function.ret.data != .void_) {
                    rep(b, "S010", arg.?.span, $"a trailing block gives no value, and '{p.name}' needs {tname(b, pt.data.closure.data.function.ret)}; pass a lambda '|…| value' in the parentheses");
                    return error_expr(b, n.span);
                }
                pf.bodies.push(b.al(), .{ .name = p.name, .lam, .span = arg.?.span, .sig = pt.data.closure }).!;
                continue;
            }
        }
        if (arg != null and arg == c.trailing) {
            rep(b, "S010", arg.?.span, $"a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '{p.name}' is {tname(b, pt)}");
            return error_expr(b, n.span);
        }
        const v = if (i < self_n) coerce(b, self_arg.?, pt) else expr(b, arg.?, pt);
        const l = mem.create(b.al(), hir.Local).!;
        l.* = .{ .name = p.name, .ty = v.ty, .span = b.at(p.span) };
        blk.stmts.push(b.al(), var_stmt(b, p.span, l, v)).!;
        binds.push(b.al(), l).!;
    }
    const ret = sig.ret;
    if (ret.data != .void_ and ret.data != .noreturn and !is_err(ret)) {
        const r = hidden_local(b, "__inline", ret, n.span);
        r.is_mut = true;
        pf.result = r;
        blk.stmts.push(b.al(), var_stmt(b, n.span, r, null)).!;
    }
    // inline fn 的体：在它所在的模块里、带着它的绑定查；作用域只有参数，没有循环
    var ib = Body{ .x = .{ .c = &b.x.c.w.mods[func.unit], .owner = func.owner, .env = func.env, .self_t = func.self_t }, .func = b.func, .paste = &pf };
    ib.push_scope();
    for (binds.items) |l| ib.names.push(b.al(), .{ .name = l.name, .local = l }).!;
    const fbody = f.body.?;
    const inner = new_block(b, fbody.span);
    if (f.is_arrow) {
        const v = expr(&ib, fbody, if (ret.data == .void_) null else ret);
        if (pf.result) |r| {
            inner.stmts.push(b.al(), st(b, fbody.span, .{ .assign = .{ .lhs = local_ref(b, r, fbody.span), .rhs = v } })).!;
        } else {
            inner.stmts.push(b.al(), st(b, fbody.span, .{ .expr = v })).!;
        }
    } else {
        push_stmts(&ib, inner, fbody.data.block.stmts);
    }
    if (ib.todo) b.todo = true;
    // !void 走到末尾：结果是没错
    const whole = hir.Stmt{ .span = b.at(fbody.span), .data = .{ .block = inner } };
    if (ret.data == .error_union and ret.data.error_union.payload.data == .void_ and !terminates(&whole)) {
        inner.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, pf.result.?, n.span), .rhs = mk(b, ret, n.span, .{ .err_wrap_ok = null }) } })).!;
    }
    exit.body = st(b, fbody.span, .{ .block = inner });
    blk.stmts.push(b.al(), st(b, n.span, .{ .while_ = exit })).!;
    // inline fn 自己的体里、贴到这里才出的错：C++ 版改报在调用处，这里先当还没移植（那一步）
    if (moved_errors(b.x.c.w, errors_at_start, func)) mark_todo(b);
    const value = if (pf.result) |r| local_ref(b, r, n.span) else mk(b, if (is_err(ret)) tt.error_t else ret, n.span, .undef);
    return stmt_expr(b, value.ty, n.span, blk, value);
}

// 贴的时候 inline fn 自己的体里报了错：去掉（C++ 版改报在调用处，那一步），说有没有
fn moved_errors(w: *World, m: World.Mark, func: *hir.Function) bool {
    const fb = func.decl.body orelse return false;
    var kept: List(Diag) = .{};
    defer kept.deinit(w.a);
    var dropped = false;
    for (w.diags.items[m.diags..]) |d| {
        if (d.span.unit == func.unit and d.span.begin >= func.decl.name_span.begin and d.span.begin < fb.span.end) {
            dropped = true;
            if (d.severity == .error_) w.errors -= 1;
            continue;
        }
        kept.push(w.a, d).!;
    }
    if (!dropped) return false;
    w.diags.items = w.diags.items[0..m.diags];
    w.diags.append_slice(w.a, kept.items).!;
    return true;
}

// inline fn 的体里调了贴进来的 Fn 参数：实参在这里（inline fn 的体里）算，块回到调用处查
fn paste_body(b: *Body, n: *ast.Node, pf: *Paste, pb: *PastedBody, args: []*ast.Node) *hir.Expr {
    const sig = pb.sig.data.function;
    if (args.len != sig.params.len) {
        rep(b, "S010", n.span, $"this takes {sig.params.len} arguments, got {args.len}");
        return error_expr(b, n.span);
    }
    if (pb.lam.params.len != sig.params.len) {
        const plural = if (pb.lam.params.len == 1) "" else "s";
        pf.caller.x.c.err("S010", pf.caller.at(pb.span), fmt.alloc_print(b.al(), $"this trailing block takes {pb.lam.params.len} value{plural}, and the inline fn passes {sig.params.len}").!);
        return error_expr(b, n.span);
    }
    var vals: List(*hir.Expr) = .{};
    defer vals.deinit(b.al());
    for (args, 0..) |a, i| {
        if (sig.params[i] == b.tt().per_paste()) return todo(b, n.span); // 每次贴时定的类型（Fn($X)）：那一步
        vals.push(b.al(), expr(b, a, sig.params[i])).!;
    }
    // 块在调用处查（作用域、循环、它所在的 inline fn 是调用处的）
    const cb = pf.caller;
    const lam = pb.lam;
    cb.push_scope();
    const blk = new_block(cb, pb.span);
    blk.back_to_caller = true;
    for (lam.params, 0..) |lp, i| {
        if (lp.ty) |tn| {
            const w2 = resolve_type(cb.x, tn);
            if (w2 != sig.params[i] and !is_err(w2)) cb.x.c.err("S002", cb.at(tn.span), fmt.alloc_print(cb.al(), $"this parameter is {tname(cb, sig.params[i])} here, not {tname(cb, w2)}").!);
        }
        bind_capture(cb, lp.pattern, vals.items[i], blk);
    }
    var value: ?*hir.Expr = null;
    const body = lam.body.?;
    if (body.data == .block) {
        push_stmts(cb, blk, body.data.block.stmts);
    } else if (sig.ret.data == .void_) {
        if (stmt(cb, body)) |x| blk.stmts.push(cb.al(), x).!;
    } else {
        value = expr(cb, body, sig.ret);
    }
    cb.pop_scope();
    if (cb.todo) b.todo = true;
    const v = value orelse mk(b, sig.ret, n.span, .undef);
    return stmt_expr(b, v.ty, n.span, blk, v);
}

// inline fn 的体里的 return：写结果、跳出贴进来的代码
fn paste_return(b: *Body, pf: *Paste, n: *ast.Node, value: ?*ast.Node) *hir.Stmt {
    const blk = new_block(b, n.span);
    const ret = pf.func.ty.?.data.function.ret;
    var v: ?*hir.Expr = null;
    if (value) |x| {
        if (ret.data == .void_) {
            rep(b, "S002", x.span, $"'{pf.func.display}' returns void; remove the value");
        } else {
            v = expr(b, x, ret);
        }
    } else if (ret.data == .error_union and ret.data.error_union.payload.data == .void_) {
        v = mk(b, ret, n.span, .{ .err_wrap_ok = null });
    } else if (ret.data != .void_ and !is_err(ret)) {
        rep(b, "S002", n.span, $"'{pf.func.display}' returns {tname(b, ret)}; 'return' needs a value");
    }
    var br = hir.Break{ .target = pf.exit };
    if (v) |x| {
        if (pf.result) |r| {
            blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, r, n.span), .rhs = x } })).!;
            if (ret.data == .error_union and x.data != .err_wrap_ok) {
                br.path = if (x.data == .err_wrap_err) .err else .unknown;
                br.code = mk(b, ret.data.error_union.set, n.span, .{ .err_code = local_ref(b, r, n.span) });
            }
        }
    }
    blk.stmts.push(b.al(), st(b, n.span, .{ .break_ = br })).!;
    return st(b, n.span, .{ .block = blk });
}

// ---------------------------------------------------------------- 接口（syntax.md 第 12.1 节）：编译期当约束，运行时当胖指针

// 接口方法的签名，Self 换成 t、关联类型换成 t 里同名的（在声明它的模块里查名字）
fn iface_sig(w: *World, it: *types.InterfaceInfo, m: types.InterfaceMethod, t: *Type) *Type {
    const x = Ctx{ .c = &w.mods[m.owner_unit], .self_t = t, .iface = it };
    const tt = w.types;
    var ps: List(*Type) = .{};
    defer ps.deinit(w.a);
    for (m.decl.params) |p| ps.push(w.a, resolve_type(x, p.ty)).!;
    const ret = if (m.decl.ret) |r| resolve_type(x, r) else tt.void_t;
    return tt.function(ps.items, ret);
}

// 两个签名对不对得上：接口写 *Self 时，收 *const T 的方法也算
fn same_sig(have: *Type, want: *Type) bool {
    const h = have.data.function;
    const wn = want.data.function;
    if (h.params.len != wn.params.len or h.ret != wn.ret) return false;
    for (h.params, wn.params, 0..) |hp, wp, i| {
        if (hp == wp) continue;
        if (i == 0 and hp.data == .pointer and wp.data == .pointer and hp.data.pointer.elem == wp.data.pointer.elem and hp.data.pointer.is_const and !wp.data.pointer.is_const) continue;
        return false;
    }
    return true;
}

// t 满不满足 it（按结构，不写 impl）：方法名、self 的形式、参数和返回类型都对上；有默认实现的可以没有。不满足时给说明
fn satisfies(b: *Body, t: *Type, it: *types.InterfaceInfo) ?[]const u8 {
    const w = b.x.c.w;
    const nd = t.named();
    for (it.assoc.items) |a| { // 先查关联的：方法的签名里要用
        if (nd == null or type_member(w, t, a) == null) return fmt.alloc_print(b.al(), $"{tname(b, t)} doesn't satisfy {it.display}: it has no 'pub const {a}'").!;
    }
    for (it.methods.items) |m| {
        if (is_operator_name(m.name)) {
            if (t.is_numeric()) continue;
            mark_todo(b); // 运算符的接口：那一步
            return null;
        }
        const want = iface_sig(w, it, m, t);
        const f: ?*hir.Function = if (nd != null) method_of(w, t, m.name) else null;
        if (f == null) {
            if (m.decl.body != null) continue;
        } else if (f.?.ty != null and same_sig(f.?.ty.?, want)) {
            continue;
        } else if (m.decl.body != null) {
            return fmt.alloc_print(b.al(), $"{f.?.display} doesn't match the default in {it.display}: it should be {tname(b, want)}").!;
        }
        return fmt.alloc_print(b.al(), $"{tname(b, t)} doesn't satisfy {it.display}: it has no method '{m.name}' of type {tname(b, want)}").!;
    }
    return null;
}

fn mentions_self(n0: ?*ast.Node) bool {
    const n = n0 orelse return false;
    return switch (n.data) {
        .self_type => true,
        .ptr_type => |p| mentions_self(p.elem),
        .slice_type => |s| mentions_self(s.elem),
        .array_type => |a| mentions_self(a.elem),
        .optional_type => |e| mentions_self(e),
        .error_union_type => |u| mentions_self(u.payload),
        .call => |c| {
            for (c.args) |a| {
                if (mentions_self(a)) return true;
            }
            return false;
        },
        else => false,
    };
}

// 能不能当运行时的接口值：方法只能收 *Self / *const Self，别处不能有 Self，不能是泛型的，不带关联类型；不能时给说明
fn runtime_problem(b: *Body, it: *types.InterfaceInfo) ?[]const u8 {
    if (it.assoc.items.len != 0) return fmt.alloc_print(b.al(), $"{it.display} can't be a runtime interface value: it has associated types or constants").!;
    for (it.methods.items) |m| {
        const f = m.decl;
        const p0 = if (f.params.len != 0) f.params[0].ty else null;
        const self_ptr = p0 != null and p0.?.data == .ptr_type and p0.?.data.ptr_type.elem.data == .self_type;
        var other = mentions_self(f.ret);
        for (f.params[1..]) |p| other = other or mentions_self(p.ty);
        if (!self_ptr) return fmt.alloc_print(b.al(), $"{it.display} can't be a runtime interface value: its method '{m.name}' doesn't take self as '*Self' or '*const Self'").!;
        if (other) return fmt.alloc_print(b.al(), $"{it.display} can't be a runtime interface value: its method '{m.name}' uses Self outside self").!;
        var generic = is_type_kw(f.ret);
        for (f.params) |p| generic = generic or p.is_comptime or is_type_kw(p.ty) or has_infer(p.ty);
        if (generic) return fmt.alloc_print(b.al(), $"{it.display} can't be a runtime interface value: its method '{m.name}' is generic").!;
    }
    return null;
}

// 接口的默认实现按具体的类型展开的一份（Self 换成 t；每个模块一份）
fn iface_default(b: *Body, it_t: *Type, slot: usize, t: *Type) *hir.Function {
    const it = it_t.data.interface_;
    const m = it.methods.items[slot];
    const home = &b.x.c.w.mods[m.owner_unit];
    const ip: u64 = #int_from_ptr(m.decl);
    const tp: u64 = #int_from_ptr(t);
    const key = fmt.alloc_print(b.al(), $"{ip}/{tp}").!;
    if (home.defaults.get(key)) |f| return f;
    const x = Ctx{ .c = home, .self_t = t, .iface = it };
    const func = new_function(x, m.decl, null, true);
    func.symbol = fmt.alloc_print(b.al(), $"{it.name}.{m.name}({types.type_key(b.al(), t)})").!;
    func.display = fmt.alloc_print(b.al(), $"{it.display}.{m.name}({tname(b, t)})").!;
    func.self_t = t;
    func.iface = it;
    home.defaults.put(b.al(), key, func).!;
    resolve_signature(home.w, func);
    return func;
}

// &x as Shape：从指针造接口值；函数表里类型有自己的方法就放自己的，没有放默认实现按它展开的那份
fn make_iface(b: *Body, e: *hir.Expr, it_t: *Type, span: ast.Span, shown: []const u8) *hir.Expr {
    const it = it_t.data.interface_;
    if (e.ty.data != .pointer or e.ty.data.pointer.many or e.ty.data.pointer.elem.data == .interface_) {
        rep(b, "S027", span, $"an interface value is made from a pointer: write '&{shown} as {it.display}'");
        return error_expr(b, span);
    }
    if (runtime_problem(b, it)) |p| {
        rep(b, "S027", span, $"{p}");
        return error_expr(b, span);
    }
    const pt = e.ty.data.pointer;
    const t = pt.elem;
    if (satisfies(b, t, it)) |why| {
        rep(b, "S027", span, $"{why}");
        return error_expr(b, span);
    }
    if (b.todo) return error_expr(b, span);
    var slots: List(?*hir.Function) = .{};
    for (it.methods.items, 0..) |m, i| {
        const self_const = m.decl.params[0].ty.?.data.ptr_type.is_const;
        if (pt.is_const and !self_const) {
            rep(b, "S027", span, $"a pointer to const can't become {it.display}: its method '{m.name}' changes self");
            return error_expr(b, span);
        }
        var takes_interp = false;
        for (m.decl.params) |p| takes_interp = takes_interp or (p.ty != null and p.ty.?.data == .field and p.ty.?.data.field.name == "Interp");
        if (takes_interp) { // w.print($"…")：贴在调用处，不进函数表
            slots.push(b.al(), null).!;
            continue;
        }
        const f = (if (t.named() != null) method_of(b.x.c.w, t, m.name) else null) orelse iface_default(b, it_t, i, t);
        slots.push(b.al(), f).!;
    }
    const mi = mem.create(b.al(), hir.MakeIface).!;
    mi.* = .{ .ptr = e, .table = fmt.alloc_print(b.al(), $"{it.name}.for({types.type_key(b.al(), t)})").!, .slots = slots.to_owned_slice(b.al()).! };
    return mk(b, it_t, span, .{ .make_iface = mi });
}

// s.name()：经函数表调（运行时的接口里 Self 只在 self 上，签名里的 Self 拿 u8 占位，self 按指针传）
fn iface_method_call(b: *Body, n: *ast.Node, it_t: *Type, v: *hir.Expr, f: ast.FieldExpr, args: []*ast.Node) *hir.Expr {
    const it = it_t.data.interface_;
    const i = it.method_index(f.name) orelse {
        rep(b, "S012", f.name_span, $"'{it.display}' has no method '{f.name}'");
        return error_expr(b, n.span);
    };
    const m = it.methods.items[i];
    if (m.decl.is_inline and m.decl.body != null) return todo(b, n.span); // inline 的默认实现（w.print($"…")）：贴在这里，那一步
    const sig = iface_sig(b.x.c.w, it, m, b.tt().u8_t());
    const ps = sig.data.function.params;
    if (args.len + 1 != ps.len) {
        rep(b, "S010", n.span, $"'{it.display}.{f.name}' takes {ps.len - 1} arguments, got {args.len}");
        return error_expr(b, n.span);
    }
    var out: List(*hir.Expr) = .{};
    for (args, 0..) |a, k| out.push(b.al(), expr(b, a, ps[k + 1])).!;
    const ic = mem.create(b.al(), hir.IfaceCall).!;
    ic.* = .{ .iface = v, .slot = i as u32, .sig, .args = out.to_owned_slice(b.al()).! };
    return mk(b, sig.data.function.ret, n.span, .{ .iface_call = ic });
}

// ---------------------------------------------------------------- 插值字符串（syntax.md 第 15 节）：#write 展开成一串写入

// inline fn 的 fmt.Interp 参数拿到的：插值字符串（等 #write 展开，洞回到调用处算），或者一个算好的字符串
const InterpArg = struct {
    name: []const u8,
    parts: ?[]ast.IStringPart = null,
    value: ?*hir.Expr = null,
};

fn find_interp(pf: *Paste, name: []const u8) ?*InterpArg {
    for (pf.interps.items) |*ia| {
        if (ia.name == name) return ia;
    }
    return null;
}

// std 里的一个声明（格式化要 std.core.fmt 的 write_* 和 Spec、std.core.io 的 Writer）
fn std_decl(w: *World, module: []const u8, name: []const u8) ?*Symbol {
    for (w.mods, 0..) |*m, i| {
        if (w.prog.units.items[i].prefix != module) continue;
        const s = own_symbol(m, name) orelse return null;
        resolve(m, s);
        return s;
    }
    return null;
}

// 洞的格式：[[填充]对齐][+][0][宽度][.精度][x X b o]
const FmtSpec = struct {
    fill: u32 = ' ',
    align: u8 = 0,
    plus: bool = false,
    zero: bool = false,
    width: u32 = 0,
    precision: i32 = -1,
    radix: u8 = 0,
};

fn parse_spec(b: *Body, s: []const u8, at: ast.Span) ?FmtSpec {
    var out = FmtSpec{};
    var i: usize = 0;
    const cl: usize = if (s.len == 0) 0 else if (s[0] < 0x80) 1 else if (s[0] < 0xe0) 2 else if (s[0] < 0xf0) 3 else 4;
    if (cl != 0 and cl < s.len and (s[cl] == '<' or s[cl] == '>' or s[cl] == '^')) {
        if (cl != 1) {
            rep(b, "S002", at, $"the fill of a format is one ASCII character");
            return null;
        }
        out.fill = s[0];
        out.align = s[1];
        i = 2;
    } else if (s.len != 0 and (s[0] == '<' or s[0] == '>' or s[0] == '^')) {
        out.align = s[0];
        i = 1;
    }
    if (i < s.len and s[i] == '+') {
        out.plus = true;
        i += 1;
    }
    if (i < s.len and s[i] == '0') {
        out.zero = true;
        i += 1;
    }
    while (i < s.len and s[i] >= '0' and s[i] <= '9' and out.width < 100000) : (i += 1) out.width = out.width * 10 + (s[i] - '0');
    var bad = false;
    if (i < s.len and s[i] == '.') {
        out.precision = 0;
        i += 1;
        const from = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9' and out.precision < 100000) : (i += 1) out.precision = out.precision * 10 + ((s[i] - '0') as i32);
        bad = i == from;
    }
    if (i < s.len and (s[i] == 'x' or s[i] == 'X' or s[i] == 'b' or s[i] == 'o')) {
        out.radix = s[i];
        i += 1;
    }
    if (bad or i != s.len) {
        rep(b, "S002", at, $"bad format '{s}': write [[fill]align][+][0][width][.precision][x X b o], e.g. '{{n:>8}}', '{{n:08}}', '{{n:x}}', '{{avg:.2}}'");
        return null;
    }
    return out;
}

// 格式落成 std.core.fmt.Spec 的值（常量）
fn spec_value(b: *Body, ps: FmtSpec, at: ast.Span) *hir.Expr {
    const s = std_decl(b.x.c.w, "std.core.fmt", "Spec") orelse {
        rep(b, "S004", at, $"formatting needs std.core.fmt.Spec (import std.core.fmt)");
        return error_expr(b, at);
    };
    const t = s.ty orelse return error_expr(b, at);
    if (t.data != .struct_) return error_expr(b, at);
    var fields: List(*hir.Expr) = .{};
    for (t.data.struct_.fields.items) |f| {
        const v: hir.ExprData = if (f.name == "width") .{ .int = ps.width as i512 } else if (f.name == "precision") .{ .int = if (ps.precision < 0) 0 else ps.precision as i512 } else if (f.name == "has_precision") .{ .bool_ = ps.precision >= 0 } else if (f.name == "fill") .{ .int = ps.fill as i512 } else if (f.name == "align") .{ .int = ps.align as i512 } else if (f.name == "base") .{ .int = if (ps.radix == 'x' or ps.radix == 'X') 16 else if (ps.radix == 'b') 2 else if (ps.radix == 'o') 8 else 0 } else if (f.name == "upper") .{ .bool_ = ps.radix == 'X' } else if (f.name == "plus") .{ .bool_ = ps.plus } else if (f.name == "zero") .{ .bool_ = ps.zero } else .undef;
        if (v == .undef and f.default != null) {
            fields.push(b.al(), f.default.?).!;
        } else {
            fields.push(b.al(), mk(b, f.ty, at, v)).!;
        }
    }
    return mk(b, t, at, .{ .struct_init = fields.to_owned_slice(b.al()).! });
}

// 一串写入（#write）：写到哪、结果、只转一圈的循环（出错就跳出）
const WriteChain = struct {
    w: *hir.Expr,
    iface: ?*Type = null, // 写到接口值
    slot: u32 = 0,
    wfn: ?*hir.Function = null, // 写到有 write 方法的值（经指针）
    sig: *Type,
    eu: *Type, // write 返回的 E!void
    w_span: ast.Span,
    at: ast.Span,
    pre: *hir.Block,
    body: *hir.Block,
    result: *hir.Local,
    loop: *hir.While,
    writer: ?*hir.Expr = null, // 洞要的 io.Writer 接口值（只造一次）
};

// 写到哪：接口值、指向有 write 方法的值的指针（值是位置时取地址）；写不了时报在 w_span 上
fn open_chain(b: *Body, w0: *hir.Expr, w_span: ast.Span, at: ast.Span) ?WriteChain {
    var w = w0;
    var iface: ?*Type = null;
    var wt: ?*Type = null;
    if (w.ty.data == .interface_) {
        iface = w.ty;
    } else if (w.ty.data == .pointer and !w.ty.data.pointer.many) {
        const e = w.ty.data.pointer.elem;
        if (e.data == .interface_) {
            iface = e;
            w = mk_at(b, e, w.span, .{ .deref = w });
        } else if (e.named() != null) {
            wt = e;
        }
    } else if (w.ty.named() != null and is_place(w)) {
        wt = w.ty;
        w = addr_of(b, w, w_span);
    }
    var sig: ?*Type = null;
    var slot: u32 = 0;
    var wfn: ?*hir.Function = null;
    if (iface) |it_t| {
        const it = it_t.data.interface_;
        if (it.method_index("write")) |i| {
            slot = i as u32;
            sig = iface_sig(b.x.c.w, it, it.methods.items[i], b.tt().u8_t());
        }
    } else if (wt) |t| {
        if (method_of(b.x.c.w, t, "write")) |m| {
            wfn = m;
            sig = m.ty;
        }
    }
    const ok = sig != null and sig.?.data.function.ret.data == .error_union and sig.?.data.function.ret.data.error_union.payload.data == .void_;
    if (!ok) {
        rep(b, "S002", w_span, $"#write writes into an interface value or a pointer (to something with 'fn write(self, bytes: []const u8) E!void'), found {tname(b, w0.ty)}");
        return null;
    }
    const eu = sig.?.data.function.ret;
    const pre = new_block(b, at);
    if (!is_place(w)) {
        const tmp = hidden_local(b, "__w", w.ty, at);
        pre.stmts.push(b.al(), var_stmt(b, at, tmp, w)).!;
        w = local_ref(b, tmp, at);
    }
    const result = hidden_local(b, "__write", eu, at);
    result.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, at, result, mk(b, eu, at, .{ .err_wrap_ok = null }))).!;
    const loop = new_while(b);
    loop.once = true;
    return .{ .w, .iface, .slot, .wfn, .sig = sig.?, .eu, .w_span, .at, .pre, .body = new_block(b, at), .result, .loop };
}

// 一步：结果写进隐藏变量，是错误就跳出
fn chain_step(b: *Body, c: *WriteChain, call_e: *hir.Expr) void {
    if (is_err(call_e.ty)) return;
    const s = c.at;
    c.body.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = local_ref(b, c.result, s), .rhs = coerce(b, call_e, c.eu) } })).!;
    const is_e = mk(b, b.tt().bool_t, s, .{ .err_is_err = local_ref(b, c.result, s) });
    c.body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = is_e, .then = st(b, s, .{ .break_ = .{ .target = c.loop } }), .otherwise = null } })).!;
}

// 写一段字节：w.write(bytes)
fn chain_bytes(b: *Body, c: *WriteChain, bytes: *hir.Expr) void {
    const ret = c.sig.data.function.ret;
    if (c.iface) |_| {
        var args: List(*hir.Expr) = .{};
        args.push(b.al(), bytes).!;
        const ic = mem.create(b.al(), hir.IfaceCall).!;
        ic.* = .{ .iface = c.w, .slot = c.slot, .sig = c.sig, .args = args.to_owned_slice(b.al()).! };
        chain_step(b, c, mk(b, ret, c.at, .{ .iface_call = ic }));
        return;
    }
    var args: List(*hir.Expr) = .{};
    args.push(b.al(), coerce(b, c.w, c.sig.data.function.params[0])).!;
    args.push(b.al(), bytes).!;
    chain_step(b, c, mk(b, ret, c.at, .{ .call = .{ .callee = c.wfn.?, .args = args.to_owned_slice(b.al()).! } }));
}

// 洞的写入要 io.Writer 的接口值：w 本来是就用它，不是时从指针造一个（只造一次）
fn chain_writer(b: *Body, c: *WriteChain) *hir.Expr {
    if (c.writer) |x| return x;
    const ws = std_decl(b.x.c.w, "std.core.io", "Writer");
    const wi = if (ws != null and ws.?.kind == .type) ws.?.ty else null;
    if (wi == null or wi.?.data != .interface_) {
        rep(b, "S004", c.at, $"formatting holes needs std.core.io.Writer (import std.core.io)");
        c.writer = error_expr(b, c.at);
        return c.writer.?;
    }
    if (c.iface) |it| {
        if (it == wi.?) {
            c.writer = c.w;
            return c.w;
        }
        rep(b, "S002", c.w_span, $"the holes are written through io.Writer, and this is {tname(b, it)}");
        c.writer = error_expr(b, c.at);
        return c.writer.?;
    }
    const v = make_iface(b, c.w, wi.?, c.at, n_text(b, c.w_span));
    const tmp = hidden_local(b, "__writer", v.ty, c.at);
    c.pre.stmts.push(b.al(), var_stmt(b, c.at, tmp, v)).!;
    c.writer = local_ref(b, tmp, c.at);
    return c.writer.?;
}

// 一个洞：值先存进隐藏变量（按写的先后算），按类型调 std.core.fmt 的 write_*（枚举、错误写名字），写了 format 的调它
fn chain_hole(b: *Body, c: *WriteChain, v0: *hir.Expr, ps: FmtSpec, at: ast.Span) void {
    var v = v0;
    if (is_err(v.ty)) return;
    const tt = b.tt();
    if (!v.ty.is_untyped() and !is_place(v) and !types.comptime_only(v.ty)) {
        const h = hidden_local(b, "__hole", v.ty, at);
        c.body.stmts.push(b.al(), var_stmt(b, at, h, v)).!;
        v = local_ref(b, h, at);
    }
    var t = v.ty;
    const hex = ps.radix == 'x' or ps.radix == 'X';
    if (t.data == .array or (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .array) or t.data == .meta or t.data == .vector) {
        mark_todo(b); // 字节数组的十六进制、类型名、向量：那一步
        return;
    }
    if (ps.radix != 0 and !t.is_int() and t.data != .untyped_int and !(hex and types.is_string(t))) {
        const what = if (hex) "'x' formats integers and bytes ([]const u8, [N]u8)" else "'b', 'o' format integers";
        rep(b, "S002", at, $"{what}, this is {tname(b, t)}");
        return;
    }
    if (ps.precision >= 0 and !t.is_float() and t.data != .untyped_float and !types.is_string(t)) {
        rep(b, "S002", at, $"a precision ('.N') is for floats and strings, this is {tname(b, t)}");
        return;
    }
    if (t.data == .untyped_int) v = coerce(b, v, if (fits(v.data.int, tt.int_t(64, true, false))) tt.int_t(64, true, false) else tt.int_t(64, false, false));
    if (t.data == .untyped_float) v = coerce(b, v, tt.f64_t);
    if (v.ty.data == .error_set) v = mk_at(b, tt.slice(tt.u8_t(), true), v.span, .{ .error_name = v });
    if (v.ty.data == .enum_ and !v.ty.data.enum_.flags) v = mk_at(b, tt.slice(tt.u8_t(), true), v.span, .{ .enum_name = v });
    t = v.ty;
    var name: []const u8 = "";
    var arg_t = t;
    if (t.is_int() and t.data.int.bits <= 64) {
        name = if (t.data.int.is_signed) "write_int" else "write_uint";
        arg_t = tt.int_t(64, t.data.int.is_signed, false);
    } else if (t.is_int() and t.data.int.bits <= 128) {
        name = if (t.data.int.is_signed) "write_int128" else "write_uint128";
        arg_t = tt.int_t(128, t.data.int.is_signed, false);
    } else if (t.is_int()) {
        mark_todo(b); // 更宽的：泛型的 write_int_wide（那一步）
        return;
    } else if (t.is_float()) {
        name = if (t.data.float == 32) "write_f32" else "write_f64";
    } else if (t.data == .bool_) {
        name = "write_bool";
    } else if (types.is_string(t)) {
        name = "write_str";
        arg_t = tt.slice(tt.u8_t(), true);
    }
    const spec = spec_value(b, ps, at);
    if (is_err(spec.ty)) return;
    if (name.len != 0) {
        const fs = std_decl(b.x.c.w, "std.core.fmt", name);
        const func = if (fs != null and fs.?.kind == .fn_) fs.?.func else null;
        if (func == null or func.?.ty == null) {
            rep(b, "S004", at, $"formatting needs std.core.fmt.{name} (import std.core.fmt)");
            return;
        }
        const arg = if (t.is_int() and t != arg_t) mk(b, arg_t, at, .{ .cast = .{ .kind = .int_resize, .value = v } }) else coerce(b, v, arg_t);
        var args: List(*hir.Expr) = .{};
        args.push(b.al(), chain_writer(b, c)).!;
        args.push(b.al(), arg).!;
        args.push(b.al(), spec).!;
        chain_step(b, c, mk(b, func.?.ty.?.data.function.ret, at, .{ .call = .{ .callee = func.?, .args = args.to_owned_slice(b.al()).! } }));
        return;
    }
    // 写了 format 的类型：p.format(w, spec)
    const fmt_fn = if (t.named() != null) method_of(b.x.c.w, t, "format") else null;
    const f = fmt_fn orelse {
        if (t.named() != null and t.named().?.attrs.len != 0) {
            mark_todo(b); // @derive(.format)：属性那一步
            return;
        }
        rep(b, "S002", at, $"can't format {tname(b, t)} in a string (give it 'pub fn format(self: {tname(b, t)}, w: io.Writer, spec: fmt.Spec) io.Error!void')");
        return;
    };
    const fsig = f.ty orelse return;
    if (fsig.data.function.params.len != 3) {
        rep(b, "S002", at, $"'{f.display}' should be 'fn format(self, w: io.Writer, spec: fmt.Spec) io.Error!void'");
        return;
    }
    const self_arg = self_value(b, v, fsig.data.function.params[0], t, at) orelse return;
    var args: List(*hir.Expr) = .{};
    args.push(b.al(), self_arg).!;
    args.push(b.al(), coerce(b, chain_writer(b, c), fsig.data.function.params[1])).!;
    args.push(b.al(), coerce(b, spec, fsig.data.function.params[2])).!;
    chain_step(b, c, mk(b, fsig.data.function.ret, at, .{ .call = .{ .callee = f, .args = args.to_owned_slice(b.al()).! } }));
}

// #write(w, s)：s 是这个 inline fn 的 fmt.Interp 参数；展开成一串写入，洞在写它之前才在调用处算
fn write_interp(b: *Body, n: *ast.Node, bc: ast.BuiltinCall) *hir.Expr {
    if (bc.args.len != 2) {
        rep(b, "S010", n.span, $"#write takes the writer and this inline fn's fmt.Interp parameter: '#write(w, s)'");
        return error_expr(b, n.span);
    }
    const w = check(b, bc.args[0], null);
    if (is_err(w.ty)) return error_expr(b, n.span);
    var c = open_chain(b, w, bc.args[0].span, n.span) orelse return error_expr(b, n.span);
    const id = if (bc.args[1].data == .ident) bc.args[1].data.ident else "";
    const pf = b.paste;
    const ia = if (pf != null and id.len != 0) find_interp(pf.?, id) else null;
    if (ia == null) {
        // 不在贴入里（inline fn 自己的体按普通函数查）：只查 w，不展开
        const sv = check(b, bc.args[1], null);
        if (!is_interp(sv.ty) and !is_err(sv.ty)) rep(b, "S002", bc.args[1].span, $"#write's second argument is this inline fn's fmt.Interp parameter");
        return mk(b, c.eu, n.span, .undef);
    }
    const arg = ia.?;
    if (arg.value) |v| {
        chain_bytes(b, &c, v);
    } else if (arg.parts) |parts| {
        for (parts) |part| {
            const hole = part.expr orelse {
                if (part.text.len != 0) chain_bytes(b, &c, mk(b, b.tt().slice(b.tt().u8_t(), true), part.span, .{ .str = part.text }));
                continue;
            };
            const ps = if (part.spec.len != 0) (parse_spec(b, part.spec, part.span) orelse continue) else FmtSpec{};
            // 洞在交进插值字符串的那一层的调用处算
            const v = check(pf.?.caller, hole, null);
            if (pf.?.caller.todo) b.todo = true;
            chain_hole(b, &c, v, ps, part.span);
        }
    } else {
        return mk(b, c.eu, n.span, .undef);
    }
    c.loop.body = st(b, n.span, .{ .block = c.body });
    c.pre.stmts.push(b.al(), st(b, n.span, .{ .while_ = c.loop })).!;
    return stmt_expr(b, c.eu, n.span, c.pre, local_ref(b, c.result, n.span));
}

// ---------------------------------------------------------------- 调用、字段、下标

fn call(b: *Body, n: *ast.Node, c: ast.Call) *hir.Expr {
    switch (c.callee.data) {
        .ident => |name| {
            if (b.paste) |pf| { // inline fn 的体里调了交过来的块
                if (b.find_local(name) == null) {
                    if (find_pasted(pf, name)) |pb| return paste_body(b, n, pf, pb, c.args);
                }
            }
            if (bound(b.x, name) != null) return todo(b, n.span);
            if (b.find_local(name) != null or has_outer(b, name)) return call_value(b, n, check(b, c.callee, null), c.args); // 调一个值：Fn / *fn
            const s = lookup(b.x.c, name, b.at(c.callee.span)) orelse return todo(b, n.span); // 内建的类型转换这些
            if (s.kind == .global) resolve(b.x.c, s);
            if (s.kind != .fn_) return todo(b, n.span);
            resolve(b.x.c, s);
            if (s.generic) return generic_call(b, n, s.decl.?.data.fn_decl, s.owner, null, c.args, null);
            const func = s.func orelse return error_expr(b, n.span);
            return call_direct(b, n, func, null, c);
        },
        .field => |f| {
            if (module_named(b.x, f.base)) |m| { // geo.area(…)
                const s = module_member(b.x, m, f.base, f.name, f.name_span, false) orelse return error_expr(b, n.span);
                if (s.kind != .fn_) return todo(b, n.span);
                if (s.generic) return generic_call(b, n, s.decl.?.data.fn_decl, s.owner, null, c.args, null);
                const func = s.func orelse return error_expr(b, n.span);
                return call_direct(b, n, func, null, c);
            }
            if (as_type_name(b.x, f.base)) |t| { // Vec2.len(…)：类型上的函数，self 也要自己传
                if (t.named() == null) return todo(b, n.span);
                if (t.named().?.generic_fns.get(f.name)) |gf| return generic_call(b, n, gf, t.named().?.unit, t, c.args, null);
                const func = method_of(b.x.c.w, t, f.name) orelse return todo(b, n.span);
                return call_direct(b, n, func, null, c);
            }
            const base = check(b, f.base, null);
            if (is_err(base.ty)) return base;
            if (base.ty.data == .interface_) return iface_method_call(b, n, base.ty, base, f, c.args); // 经函数表调
            if (base.ty.data == .pointer and !base.ty.data.pointer.many and base.ty.data.pointer.elem.data == .interface_) {
                const iv = base.ty.data.pointer.elem;
                return iface_method_call(b, n, iv, mk_at(b, iv, base.span, .{ .deref = base }), f, c.args);
            }
            var t = base.ty;
            if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
            const nd = t.named() orelse return todo(b, n.span); // 内建类型上的方法（s.trim()）、Fn 的字段
            if (nd.generic_fns.get(f.name)) |gf| { // 泛型的方法：x 是 self（自动取地址同普通方法）
                const no_self = gf.params.len == 0 or gf.params[0].is_comptime or is_type_kw(gf.params[0].ty) or has_infer(gf.params[0].ty);
                if (no_self) {
                    rep(b, "S012", c.callee.span, $"'{nd.display}.{f.name}' has no self parameter; call it as '{nd.display}.{f.name}(…)'");
                    return error_expr(b, n.span);
                }
                const self_t = resolve_type(Ctx.in_type(b.x.c.w, t), gf.params[0].ty);
                const self_arg = self_value(b, base, self_t, t, f.name_span) orelse return error_expr(b, n.span);
                return generic_call(b, n, gf, nd.unit, t, c.args, self_arg);
            }
            const func = method_of(b.x.c.w, t, f.name) orelse {
                if (t.data == .struct_ and t.data.struct_.field_index(f.name) != null) return call_value(b, n, field(b, c.callee, f, null), c.args); // 字段是 Fn / *fn
                return todo(b, n.span);
            };
            const sig = func.ty orelse return error_expr(b, n.span);
            if (sig.data.function.params.len == 0) return todo(b, n.span);
            const self_arg = self_value(b, base, sig.data.function.params[0], t, f.name_span) orelse return error_expr(b, n.span);
            return call_direct(b, n, func, self_arg, c);
        },
        else => return todo(b, n.span),
    }
}

// 方法的 self：要 T 给值（经指针的解一层），要 *T / *const T 自动取地址；对不上的那一步再细说
fn self_value(b: *Body, base: *hir.Expr, self_t: *Type, t: *Type, at: ast.Span) ?*hir.Expr {
    if (self_t == t) return if (base.ty.data == .pointer) mk_at(b, t, base.span, .{ .deref = base }) else base;
    if (self_t.data != .pointer) return null;
    const sp = self_t.data.pointer;
    if (sp.elem != t or sp.many) return null;
    if (base.ty.data == .pointer) {
        if (base.ty.data.pointer.is_const and !sp.is_const) {
            mark_todo(b);
            return null;
        }
        return coerce(b, base, self_t);
    }
    if (!is_place(base)) {
        mark_todo(b); // 临时值上调要 *T 的方法：那一步
        return null;
    }
    if (!sp.is_const and !is_mutable(base)) {
        mark_todo(b);
        return null;
    }
    _ = at;
    if (base.data == .local) base.data.local.used = true;
    return mk_at(b, self_t, base.span, .{ .addr_of = base });
}

// 直接调一个函数：inline fn 带尾随块、表达式 lambda 时贴进来，别的照普通的调
fn call_direct(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call) *hir.Expr {
    const self_n: usize = if (self_arg != null) 1 else 0;
    if (wants_paste(func, c, self_n)) return paste_call(b, n, func, self_arg, c);
    if (c.trailing) |tb| {
        rep(b, "S010", tb.span, $"a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '{func.display}' isn't one");
        return error_expr(b, n.span);
    }
    return call_fn(b, n, func, self_arg, c.args, self_n);
}

// 调一个定了签名的函数：实参落到参数的类型上，少了的用默认值（默认值是表达式那一步，先记成没移植）
fn call_fn(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, args: []*ast.Node, first: usize) *hir.Expr {
    const sig = func.ty orelse return error_expr(b, n.span);
    const params = sig.data.function.params;
    if (func.comptime_only or func.variadic) return todo(b, n.span);
    for (func.decl.params) |p| {
        if (p.is_comptime or is_type_kw(p.ty)) return todo(b, n.span);
    }
    var out: List(*hir.Expr) = .{};
    if (self_arg) |s| out.push(b.al(), s).!;
    const given = first + args.len;
    if (given > params.len) {
        rep(b, "S010", n.span, $"'{func.display}' takes {params.len - first} arguments, got {args.len}");
        for (args) |a| _ = check(b, a, null);
        return error_expr(b, n.span);
    }
    for (args, 0..) |a, i| out.push(b.al(), expr(b, a, params[first + i])).!;
    for (given..params.len) |i| { // 少了的用默认值（在调用处补上）
        const d = if (i < func.defaults.len) func.defaults[i] else null;
        if (d == null) {
            if (func.decl.params[i].value == null) {
                rep(b, "S010", n.span, $"'{func.display}' needs an argument for '{func.decl.params[i].name}'");
                return error_expr(b, n.span);
            }
            return todo(b, n.span); // #src() 这类每次调用不一样的默认值：那一步
        }
        out.push(b.al(), d.?).!;
    }
    return mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = func, .args = out.to_owned_slice(b.al()).! } });
}

fn field(b: *Body, n: *ast.Node, f: ast.FieldExpr, expected: ?*Type) *hir.Expr {
    if (f.name.len == 0) return error_expr(b, n.span); // . 后面不是名字：语法分析报过了
    if (f.opt) return todo(b, n.span); // a?.b 的链：那一步
    const name = f.name;
    if (is_builtin_module(b.x, f.base)) return builtin_member(b, name, n.span, f.name_span); // builtin.os
    if (module_named(b.x, f.base)) |m| {
        // geo.counter：别的模块 pub 的全局变量；geo.dot 当值；geo.Vec2 类型当值
        const s = module_member(b.x, m, f.base, name, f.name_span, false) orelse return error_expr(b, n.span);
        switch (s.kind) {
            .global => return if (s.global) |g| global_ref(b, g, n.span) else error_expr(b, n.span),
            .fn_ => {
                if (s.generic) {
                    rep(b, "S026", n.span, $"'{name}' is generic; it can't be used as a value (call it, or wrap the call in a lambda)");
                    return error_expr(b, n.span);
                }
                resolve(&b.x.c.w.mods[s.owner], s);
                const func = s.func orelse return error_expr(b, n.span);
                return fn_value_of(b, func, name, n.span, expected);
            },
            .module, .builtin_module => rep(b, "S002", n.span, $"'{name}' is a module, not a value"),
            .type => return type_value(b, s.ty, n.span),
            else => rep(b, "S002", n.span, $"'{name}' is a type, not a value"),
        }
        return error_expr(b, n.span);
    }
    if (as_type_name(b.x, f.base)) |t| {
        // Color.green、Shape.none：类型上取成员；Pool(u8).made：类型里的常量、变量；S.Out：类型里的类型当值
        if (is_err(t)) return error_expr(b, n.span);
        if (type_member(b.x.c.w, t, name)) |m| {
            if (m.kind == .type) return type_value(b, m.ty, n.span);
            return if (m.global) |g| global_ref(b, g, n.span) else error_expr(b, n.span);
        }
        switch (t.data) {
            .enum_ => |et| {
                if (et.member_index(name) != null) return enum_member(b, t, name, n.span);
            },
            .union_ => |ut| {
                if (ut.variant_index(name) != null) return union_void(b, t, name, n.span);
            },
            else => {},
        }
        if (t.named() != null) {
            if (method_of(b.x.c.w, t, name)) |m| return fn_value_of(b, m, name, n.span, expected); // Vec2.add 当值（self 是第一个参数）
        }
        rep(b, "S012", f.name_span, $"'{tname(b, t)}' has no member '{name}'");
        return error_expr(b, n.span);
    }
    const base = check(b, f.base, null);
    return member_of(b, base, name, n.span, f.name_span);
}

// v.name（字段、变体的载荷、len、ptr）：经指针的自动解引用；常量的结构体直接折成字段
fn member_of(b: *Body, base0: *hir.Expr, name: []const u8, span: ast.Span, name_span: ast.Span) *hir.Expr {
    var base = base0;
    var t = base.ty;
    if (is_err(t)) return error_expr(b, span);
    if (t.data == .optional) {
        rep(b, "S002", name_span, $"this is {tname(b, t)}: write '?.{name}' (null when it's empty) or '.?.{name}'");
        return error_expr(b, span);
    }
    if (t.data == .pointer and !t.data.pointer.many) {
        const e = t.data.pointer.elem;
        if (e.data == .struct_ or e.data == .union_ or e.data == .array or (e.data == .enum_ and e.data.enum_.flags)) {
            base = mk_at(b, e, base.span, .{ .deref = base }); // 经指针取字段：自动解引用
            t = e;
        }
    }
    if (t.data == .enum_ and t.data.enum_.flags) return todo(b, span); // m.ctrl：@flags 的一位（属性那一步）
    if (t.named()) |nd| {
        if (nd.attrs.len != 0) return todo(b, span); // 带属性的类型（@layout、@derive……）：属性那一步
    }
    switch (t.data) {
        .union_ => |ut| { // s.circle：读载荷，debug 档先查标签
            if (ut.variant_index(name)) |i| {
                const pt = ut.variants.items[i].payload;
                if (pt.data == .void_) {
                    rep(b, "S002", name_span, $"'.{name}' carries no value");
                    return error_expr(b, span);
                }
                return mk(b, pt, span, .{ .payload = .{ .base, .variant = i as u32, .checked = true } });
            }
            if (ut.named.methods.contains(name)) {
                rep(b, "S012", name_span, $"'{name}' is a method; call it: '{name}(…)'");
            } else {
                rep(b, "S012", name_span, $"'{ut.named.display}' has no variant '{name}'");
            }
            return error_expr(b, span);
        },
        .struct_ => |si| {
            if (si.backing != null and si.field_index(name) != null) return todo(b, span); // packed struct 的位字段：那一步
            if (si.field_index(name)) |i| {
                if (base.data == .struct_init and is_constant(base) and i < base.data.struct_init.len) return base.data.struct_init[i]; // f.name：编译期就知道
                return mk(b, si.fields.items[i].ty, span, .{ .field = .{ .base, .index = i as u32 } });
            }
            if (si.named.methods.contains(name) or si.named.generic_fns.contains(name)) {
                rep(b, "S012", name_span, $"'{name}' is a method; call it: '{name}(…)'");
            } else {
                rep(b, "S012", name_span, $"'{si.named.display}' has no field '{name}'");
            }
            return error_expr(b, span);
        },
        .slice, .array => {
            if (name == "len") {
                // 数组的长度、字符串常量的长度编译期就知道；底下要算的（调用）照旧算
                const no_effect = is_constant(base) or base.data == .local or base.data == .global;
                if (t.data == .array and no_effect) return mk(b, b.tt().usize_t(), span, .{ .int = t.data.array.len as i512 });
                if (base.data == .str) return mk(b, b.tt().usize_t(), span, .{ .int = base.data.str.len as i512 });
                return mk(b, b.tt().usize_t(), span, .{ .len = base });
            }
            if (t.data == .slice and name == "ptr") { // s.ptr：[*]T（[*]const T）；[:0]T 的是 [*:0]T
                const sl = t.data.slice;
                return mk(b, b.tt().pointer(sl.elem, sl.is_const, true, sl.zero_end), span, .{ .cast = .{ .kind = .slice_ptr, .value = base } });
            }
            rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}' (slices have 'len' and 'ptr', arrays have 'len')");
            return error_expr(b, span);
        },
        .vector => |v| {
            if (v.rows == 0) {
                if (swizzle(b, base, t, name, name_span, span)) |sw| return sw;
            }
        },
        else => {},
    }
    rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}'");
    return error_expr(b, span);
}

// builtin.os 这些：编译这个程序的目标和设置
fn builtin_member(b: *Body, name: []const u8, span: ast.Span, name_span: ast.Span) *hir.Expr {
    const tt = b.tt();
    const opts = b.x.c.w.opts;
    if (name == "arch") return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = "x86_64" });
    if (name == "os") return mk(b, tt.os_t(), span, .{ .int = if (builtin.os == .windows) 0 else 1 });
    if (name == "mode") return mk(b, tt.mode_t(), span, .{ .int = if (opts.release) 1 else 0 });
    if (name == "is_test") return mk(b, tt.bool_t, span, .{ .bool_ = opts.tests });
    if (name == "sanitize") return mk(b, tt.sanitize_t(), span, .{ .int = opts.sanitize });
    if (name == "profile") return mk(b, tt.bool_t, span, .{ .bool_ = opts.profile });
    if (name == "Src") return type_value(b, tt.src_t(), span);
    if (name == "Os") return type_value(b, tt.os_t(), span);
    if (name == "Mode") return type_value(b, tt.mode_t(), span);
    if (name == "Sanitize") return type_value(b, tt.sanitize_t(), span);
    rep(b, "S012", name_span, $"builtin has no '{name}' (it has arch, os, mode, is_test, sanitize, profile and the types Src, Os, Mode, Sanitize)");
    return error_expr(b, span);
}

// 类型当值（只在编译期有：f.type == i32、交给 type 参数）
fn type_value(b: *Body, t: ?*Type, span: ast.Span) *hir.Expr {
    const ty = t orelse return error_expr(b, span);
    if (is_err(ty)) return error_expr(b, span);
    return mk(b, b.tt().meta_t, span, .{ .type_value = ty });
}

fn enum_member(b: *Body, t: *Type, name: []const u8, span: ast.Span) *hir.Expr {
    const et = t.data.enum_;
    const i = et.member_index(name) orelse {
        rep(b, "S012", span, $"'{et.named.display}' has no member '{name}'");
        return error_expr(b, span);
    };
    return mk(b, t, span, .{ .int = et.members.items[i].value as i512 });
}

// Shape.none、.none：联合里没有载荷的变体
fn union_void(b: *Body, t: *Type, name: []const u8, span: ast.Span) *hir.Expr {
    const ut = t.data.union_;
    const i = ut.variant_index(name) orelse {
        rep(b, "S012", span, $"'{ut.named.display}' has no variant '{name}'");
        return error_expr(b, span);
    };
    const pt = ut.variants.items[i].payload;
    if (pt.data != .void_) {
        rep(b, "S002", span, $"'.{name}' carries {tname(b, pt)}: write '{ut.named.display}{{ .{name} = … }}'");
        return error_expr(b, span);
    }
    return mk(b, t, span, .{ .union_init = .{ .variant = i as u32, .payload = null } });
}

fn index(b: *Body, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    var base = check(b, ix.base, null);
    if (is_err(base.ty)) return base;
    if (base.ty.data == .pointer and !base.ty.data.pointer.many) {
        const e = base.ty.data.pointer.elem;
        if (e.data == .array or e.data == .vector or e.named() != null) base = mk_at(b, e, base.span, .{ .deref = base });
    }
    const t = base.ty;
    if (t.data == .vector) return vector_index(b, base, n, ix); // v[i]、m[r, c]
    if (t.named() != null) return todo(b, n.span); // operator[]：那一步
    if (ix.more.len != 0) {
        rep(b, "S002", ix.more[0].span, $"only types with 'operator[]' take several indices");
        return error_expr(b, n.span);
    }
    const pre = new_block(b, n.span);
    const i = index_bound(b, ix.index, &base, pre);
    var checked = true;
    const elem_t: ?*Type = switch (t.data) {
        .array => |a| a.elem,
        .slice => |sl| sl.elem,
        .pointer => |pt| if (pt.many) pt.elem else null,
        else => null,
    };
    if (t.data == .pointer) checked = false;
    const elem = elem_t orelse {
        rep(b, "S002", n.span, $"can't index {tname(b, t)} (only arrays, slices and [*]T)");
        return error_expr(b, n.span);
    };
    if (is_err(i.ty)) return error_expr(b, n.span);
    if (t.data == .array) { // 常量下标越界：编译期就报
        if (const_int(i)) |v| {
            if (v >= t.data.array.len as i512) {
                rep(b, "S007", ix.index.span, $"index {v} is out of bounds for {tname(b, t)}");
                return error_expr(b, n.span);
            }
        }
    }
    return with_pre(b, pre, mk(b, elem, n.span, .{ .index = .{ .base, .index = i, .checked } }), n.span);
}

// xs[lo..hi]：数组（要是位置）、切片、[*]T（要写 hi）
fn slice_expr(b: *Body, n: *ast.Node, se: ast.SliceExpr) *hir.Expr {
    var base = check(b, se.base, null);
    if (is_err(base.ty)) return base;
    if (base.ty.data == .pointer and !base.ty.data.pointer.many) {
        const e = base.ty.data.pointer.elem;
        if (e.data == .array or e.named() != null) base = mk_at(b, e, base.span, .{ .deref = base });
    }
    const t = base.ty;
    if (t.named() != null) return todo(b, n.span); // operator[..]：那一步
    const pre = new_block(b, n.span);
    const lo = index_bound(b, se.lo, &base, pre);
    const hi = if (se.hi) |h| index_bound(b, h, &base, pre) else null;
    const tt = b.tt();
    const result: *Type = switch (t.data) {
        .array => |a| blk: {
            if (!is_place(base)) {
                rep(b, "S016", se.base.span, $"can't slice an array value; store it in a variable first");
                return error_expr(b, n.span);
            }
            break :blk tt.slice(a.elem, !is_mutable(base));
        },
        .slice => t,
        .pointer => |pt| blk: {
            if (!pt.many) {
                rep(b, "S002", n.span, $"can't slice {tname(b, t)} (only arrays, slices and [*]T)");
                return error_expr(b, n.span);
            }
            if (hi == null) {
                rep(b, "S002", n.span, $"slicing a [*]T needs the end: 'p[lo..hi]' (its length isn't known)");
                return error_expr(b, n.span);
            }
            break :blk tt.slice(pt.elem, pt.is_const);
        },
        else => {
            rep(b, "S002", n.span, $"can't slice {tname(b, t)} (only arrays, slices and [*]T)");
            return error_expr(b, n.span);
        },
    };
    if (is_err(lo.ty) or (hi != null and is_err(hi.?.ty))) return error_expr(b, n.span);
    return with_pre(b, pre, mk(b, result, n.span, .{ .slice = .{ .base, .lo, .hi } }), n.span);
}

// 下标：usize（有符号的要写 as）
fn usize_index(b: *Body, n: *ast.Node) *hir.Expr {
    const e = check(b, n, b.tt().usize_t());
    if (e.ty.is_int() and e.ty.data.int.is_signed) {
        rep(b, "S008", n.span, $"an index is unsigned (usize); convert {tname(b, e.ty)} with 'as'");
        return error_expr(b, n.span);
    }
    return coerce(b, e, b.tt().usize_t());
}

// 下标、切片的一头；^n 从末尾数：长度 - n（切片不是纯的先存进 pre 里的隐藏变量，只算一次）
fn index_bound(b: *Body, n: *ast.Node, base: **hir.Expr, pre: *hir.Block) *hir.Expr {
    if (n.data != .unary or n.data.unary.op != .caret) return usize_index(b, n);
    const k = usize_index(b, n.data.unary.operand);
    const t = base.*.ty;
    if (is_err(t) or is_err(k.ty)) return error_expr(b, n.span);
    const tt = b.tt();
    const len: *hir.Expr = switch (t.data) {
        .array => |a| mk(b, tt.usize_t(), n.span, .{ .int = a.len as i512 }),
        .slice => blk: {
            if (base.*.data != .local and base.*.data != .global) {
                const h = hidden_local(b, "__base", t, n.span);
                pre.stmts.push(b.al(), var_stmt(b, n.span, h, base.*)).!;
                base.* = local_ref(b, h, n.span);
            }
            break :blk mk(b, tt.usize_t(), n.span, .{ .len = base.* });
        },
        else => {
            rep(b, "S002", n.span, $"'^n' counts from the end, so it needs a length: it works on arrays and slices, not {tname(b, t)}");
            return error_expr(b, n.span);
        },
    };
    if (const_int(len)) |lv| { // 都是常量：编译期就算（数组的越界编译期报）
        if (const_int(k)) |kv| {
            if (kv > lv) {
                rep(b, "S007", n.span, $"'^{kv}' is before the start of {tname(b, t)}");
                return error_expr(b, n.span);
            }
            return mk(b, tt.usize_t(), n.span, .{ .int = lv - kv });
        }
    }
    return mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .sub, .lhs = len, .rhs = k } });
}

// pre 里有语句时套成语句表达式
fn with_pre(b: *Body, pre: *hir.Block, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (pre.stmts.items.len == 0) return e;
    return stmt_expr(b, e.ty, span, pre, e);
}

// ---------------------------------------------------------------- 内建的第二组：原子、提示、类型自省、#compile_error

// 原子操作（syntax.md 第 11 节、std.md 第 3 节）：内存序、运算的名字是枚举字面量，或者编译期就知道的枚举值
// （std.core.atomic.Atomic 的方法收 comptime order: Order 转交进来）
const orders = [_][]const u8{ "relaxed", "acquire", "release", "acq_rel", "seq_cst" };
const rmw_ops = [_][]const u8{ "xchg", "add", "sub", "and_", "or_", "xor", "nand", "min", "max" }; // and / or 是关键字，加 _

fn member_name(b: *Body, n: *ast.Node) []const u8 {
    if (n.data == .enum_lit) return n.data.enum_lit;
    const c = ct_value(b, check(b, n, null));
    if (c.data == .int and c.ty.data == .enum_) {
        for (c.ty.data.enum_.members.items) |m| {
            if (m.value as i512 == c.data.int) return m.name;
        }
    }
    return "";
}

fn order_of(b: *Body, n: *ast.Node) ?u8 {
    const nm = member_name(b, n);
    for (orders, 0..) |o, i| {
        if (o == nm) return i as u8;
    }
    rep(b, "S002", n.span, $"a memory order is one of .relaxed, .acquire, .release, .acq_rel, .seq_cst (known at compile time)");
    return null;
}

// *T：T 是 8 / 16 / 32 / 64 / 128 位的整数、bool、指针、枚举、浮点
fn atomic_target(b: *Body, name: []const u8, n: *ast.Node, write: bool) ?*hir.Expr {
    const p = check(b, n, null);
    if (is_err(p.ty)) return null;
    if (p.ty.data != .pointer or p.ty.data.pointer.many) {
        rep(b, "S002", n.span, $"'#{name}' takes a pointer to the value ('&x'), found {tname(b, p.ty)}");
        return null;
    }
    if (write and p.ty.data.pointer.is_const) {
        rep(b, "S009", n.span, $"'#{name}' writes through a const pointer");
        return null;
    }
    const t = p.ty.data.pointer.elem;
    var ok = t.data == .bool_ or t.data == .pointer or t.data == .enum_ or t.is_float() or (t.data == .optional and pointer_like(t.data.optional));
    if (t.is_int()) {
        const bits = t.data.int.bits;
        ok = bits == 8 or bits == 16 or bits == 32 or bits == 64 or bits == 128;
    }
    if (!ok) {
        rep(b, "S002", n.span, $"atomics take integers of 8 / 16 / 32 / 64 / 128 bits, bool, pointers, enums and floats, found {tname(b, t)}");
        return null;
    }
    return p;
}

fn pointer_like(elem: *const Type) bool {
    return elem.data == .pointer or elem.data == .function;
}

fn atomic_builtin(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) ?*hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const u8_t = tt.u8_t();
    if (name == "spin_hint") return if (takes(b, n, name, args.len, 0)) intrinsic(b, tt.void_t, s, .spin_hint, &.{}) else error_expr(b, s);
    if (name == "fence") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const o = order_of(b, args[0]) orelse return error_expr(b, s);
        if (o == 0) return bad_order(b, name, args[0], "can't be .relaxed (it would order nothing)");
        return intrinsic(b, tt.void_t, s, .fence, &.{mk(b, u8_t, s, .{ .int = o })});
    }
    if (name == "atomic_load") {
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], false) orelse return error_expr(b, s);
        const o = order_of(b, args[1]) orelse return error_expr(b, s);
        if (o == 2 or o == 3) return bad_order(b, name, args[1], "can't be .release or .acq_rel (a load only acquires)");
        return intrinsic(b, p.ty.data.pointer.elem, s, .atomic_load, &.{ p, mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_store") {
        if (!takes(b, n, name, args.len, 3)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true) orelse return error_expr(b, s);
        const v = expr(b, args[1], p.ty.data.pointer.elem);
        if (is_err(v.ty)) return error_expr(b, s);
        const o = order_of(b, args[2]) orelse return error_expr(b, s);
        if (o == 1 or o == 3) return bad_order(b, name, args[2], "can't be .acquire or .acq_rel (a store only releases)");
        return intrinsic(b, tt.void_t, s, .atomic_store, &.{ p, v, mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_rmw") {
        if (!takes(b, n, name, args.len, 4)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true) orelse return error_expr(b, s);
        const t = p.ty.data.pointer.elem;
        const opn = member_name(b, args[1]);
        var op: ?u8 = null;
        for (rmw_ops, 0..) |x, i| {
            if (x == opn) op = i as u8;
        }
        const k = op orelse {
            rep(b, "S002", args[1].span, $"the operation is one of .xchg, .add, .sub, .and_, .or_, .xor, .nand, .min, .max");
            return error_expr(b, s);
        };
        const numeric = t.is_int() or t.is_float();
        const bits = t.is_int() or t.data == .bool_;
        if ((k == 1 or k == 2 or k == 7 or k == 8) and !numeric) return bad_order(b, name, args[1], fmt.alloc_print(b.al(), $"can't .{rmw_ops[k]} a {tname(b, t)}").!);
        if (k >= 3 and k <= 6 and !bits) return bad_order(b, name, args[1], fmt.alloc_print(b.al(), $"can't .{rmw_ops[k]} a {tname(b, t)} (bit operations take integers and bool)").!);
        const v = expr(b, args[2], t);
        if (is_err(v.ty)) return error_expr(b, s);
        const o = order_of(b, args[3]) orelse return error_expr(b, s);
        return intrinsic(b, t, s, .atomic_rmw, &.{ p, mk(b, u8_t, s, .{ .int = k }), v, mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_cmpxchg" or name == "atomic_cmpxchg_weak") {
        if (!takes(b, n, name, args.len, 5)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true) orelse return error_expr(b, s);
        const t = p.ty.data.pointer.elem;
        if (t.is_float()) return bad_order(b, name, args[0], "compares bits: use an integer of the same size (#bit_cast) for floats");
        const e = expr(b, args[1], t);
        const nv = expr(b, args[2], t);
        if (is_err(e.ty) or is_err(nv.ty)) return error_expr(b, s);
        const o1 = order_of(b, args[3]) orelse return error_expr(b, s);
        const o2 = order_of(b, args[4]) orelse return error_expr(b, s);
        if (o2 == 2 or o2 == 3) return bad_order(b, name, args[4], "failure order can't be .release or .acq_rel (a failed compare only loads)");
        const weak = mk(b, tt.bool_t, s, .{ .bool_ = name == "atomic_cmpxchg_weak" });
        return intrinsic(b, tt.optional(t), s, .cmpxchg, &.{ p, e, nv, mk(b, u8_t, s, .{ .int = o1 }), mk(b, u8_t, s, .{ .int = o2 }), weak });
    }
    return null;
}

fn bad_order(b: *Body, name: []const u8, n: *ast.Node, why: []const u8) *hir.Expr {
    rep(b, "S002", n.span, $"'#{name}' {why}");
    return error_expr(b, n.span);
}

// 编译期就知道的字符串（字面量、常量、f.name、洞都知道的插值字符串）；不知道时报 S019
fn ct_string(b: *Body, n: *ast.Node, what: []const u8) ?[]const u8 {
    if (n.data == .istring) return ct_istring(b, n.data.istring, what);
    const e = ct_value(b, check(b, n, null));
    if (e.data == .str) return e.data.str;
    if (is_err(e.ty)) return null;
    if (!types.is_string(e.ty)) {
        rep(b, "S002", n.span, $"{what} is a string ([]const u8), found {tname(b, e.ty)}");
    } else {
        rep(b, "S019", n.span, $"{what} must be known at compile time");
    }
    return null;
}

// 洞都是编译期就知道的插值字符串（$"no argument named '{p.name}'"）：拼成一个字符串常量；有不知道的洞时报 S019
fn ct_istring(b: *Body, parts: []ast.IStringPart, what: []const u8) ?[]const u8 {
    var out: List(u8) = .{};
    for (parts) |part| {
        const hole = part.expr orelse {
            out.append_slice(b.al(), part.text).!;
            continue;
        };
        const e = ct_value(b, check(b, hole, null));
        if (is_err(e.ty)) return null;
        switch (e.data) {
            .str => |x| out.append_slice(b.al(), x).!,
            .int => |x| out.append_slice(b.al(), fmt.alloc_print(b.al(), $"{x}").!).!,
            .bool_ => |x| out.append_slice(b.al(), if (x) "true" else "false").!,
            .type_value => |t| out.append_slice(b.al(), tname(b, t)).!,
            else => {
                rep(b, "S019", hole.span, $"{what} must be known at compile time, and this hole isn't");
                return null;
            },
        }
    }
    return out.to_owned_slice(b.al()).!;
}

// 类型自省（第五批）：都是检查时就知道的常量
fn type_query(b: *Body, name: []const u8, t: *Type, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    if (name == "type_kind") {
        const k: []const u8 = switch (t.data) {
            .void_ => "void",
            .noreturn => "noreturn",
            .bool_ => "bool",
            .int => "int",
            .float => "float",
            .pointer => "pointer",
            .slice => "slice",
            .array => "array",
            .struct_ => "struct_",
            .enum_ => "enum_",
            .union_ => "union_",
            .optional => "optional",
            .error_set => "error_set",
            .error_union => "error_union",
            .function => "function",
            .interface_ => "interface_",
            .closure => "closure",
            else => "type",
        };
        return enum_member(b, tt.type_kind_t(), k, s);
    }
    if (name == "elem") {
        const e: ?*Type = switch (t.data) {
            .pointer => |p| p.elem,
            .slice => |x| x.elem,
            .array => |x| x.elem,
            .optional => |x| x,
            .error_union => |x| x.payload,
            else => null,
        };
        if (e == null) {
            rep(b, "S002", s, $"#elem takes a pointer, slice, array, optional or error union, found {tname(b, t)}");
            return error_expr(b, s);
        }
        return type_value(b, e, s);
    }
    if (name == "return_type") { // #return_type(F)：函数类型（Fn(…) R、*fn (…) R）的 R
        var sig: ?*Type = null;
        if (t.data == .function) sig = t;
        if (t.data == .closure) sig = t.data.closure;
        if (t.data == .pointer and t.data.pointer.elem.data == .function) sig = t.data.pointer.elem;
        const f = sig orelse {
            rep(b, "S002", s, $"#return_type takes a function type ('Fn(…) R' or '*fn (…) R'), found {tname(b, t)}");
            return error_expr(b, s);
        };
        return type_value(b, f.data.function.ret, s);
    }
    if (name == "bits") {
        var bits: u32 = 0;
        if (types.int_repr(t)) |it| {
            bits = it.data.int.bits;
        } else if (t.is_float()) {
            bits = t.data.float;
        } else if (t.data == .bool_) {
            bits = 1;
        } else {
            rep(b, "S002", s, $"#bits takes an integer, float, bool or enum, found {tname(b, t)}");
            return error_expr(b, s);
        }
        return mk(b, tt.untyped_int_t, s, .{ .int = bits });
    }
    const it = types.int_repr(t) orelse { // is_signed
        rep(b, "S002", s, $"#is_signed takes an integer, found {tname(b, t)}");
        return error_expr(b, s);
    };
    return mk(b, tt.bool_t, s, .{ .bool_ = it.data.int.is_signed });
}

fn builtin2(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node, expected: ?*Type) ?*hir.Expr {
    _ = expected;
    const s = n.span;
    const tt = b.tt();
    if (name.starts_with("atomic_") or name == "fence" or name == "spin_hint") return atomic_builtin(b, n, name, args);
    if (name == "type_kind" or name == "elem" or name == "bits" or name == "is_signed" or name == "return_type") { // 类型自省：编译期常量
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        if (is_err(t)) return error_expr(b, s);
        return type_query(b, name, t, s);
    }
    if (name == "type_name") { // #type_name(T)：报错里的那个名字（Point、Partial(Style)、?u32）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        return if (is_err(t)) error_expr(b, s) else mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = tname(b, t) });
    }
    if (name == "has_default") { // #has_default(T, 名字)：结构体的这个字段写了默认值没有（编译期常量）
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        const nm = ct_string(b, args[1], "the name") orelse return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        const i = if (t.data == .struct_) t.data.struct_.field_index(nm) else null;
        const k = i orelse {
            rep(b, "S012", args[1].span, $"{tname(b, t)} has no field '{nm}'");
            return error_expr(b, s);
        };
        return mk(b, tt.bool_t, s, .{ .bool_ = t.data.struct_.fields.items[k].default != null });
    }
    if (name == "field") { // #field(v, 名字)：v.名字，能读能写
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const base = check(b, args[0], null);
        const nm = ct_string(b, args[1], "the name") orelse return error_expr(b, s);
        return member_of(b, base, nm, s, args[1].span);
    }
    if (name == "has_field") { // #has_field(T, 名字)：结构体的字段、联合的变体
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        const nm = ct_string(b, args[1], "the name") orelse return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        var has = false;
        switch (t.data) {
            .struct_ => |si| has = si.field_index(nm) != null,
            .union_ => |ut| has = ut.variant_index(nm) != null,
            else => rep(b, "S002", args[0].span, $"#has_field takes a struct or a tagged union type, found {tname(b, t)}"),
        }
        return mk(b, tt.bool_t, s, .{ .bool_ = has });
    }
    if (name == "has_method") { // #has_method(T, 名字)：类型上有没有这个函数（泛型的也算）；不是具名类型就是 false
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        const nm = ct_string(b, args[1], "the name") orelse return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        var has = false;
        if (t.named()) |nd| {
            has = method_of(b.x.c.w, t, nm) != null or nd.generic_fns.contains(nm);
        }
        return mk(b, tt.bool_t, s, .{ .bool_ = has });
    }
    if (name == "union_init") { // #union_init(T, 名字, 载荷)：按编译期的名字造联合的一个变体（没有载荷的不写第三个）
        if (args.len != 2 and args.len != 3) {
            rep(b, "S010", s, $"#union_init takes (T, \"variant\", payload), or (T, \"variant\") for a variant without one");
            return error_expr(b, s);
        }
        const t = resolve_type(b.x, args[0]);
        const nm = ct_string(b, args[1], "the variant's name") orelse return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        if (t.data != .union_ or t.data.union_.tag == null) {
            rep(b, "S002", args[0].span, $"#union_init takes a tagged union type, found {tname(b, t)}");
            return error_expr(b, s);
        }
        const ut = t.data.union_;
        const vi = ut.variant_index(nm) orelse {
            rep(b, "S012", args[1].span, $"{tname(b, t)} has no variant '{nm}'");
            return error_expr(b, s);
        };
        const pt = ut.variants.items[vi].payload;
        const empty = pt.data == .void_;
        if (empty != (args.len == 2)) {
            if (empty) {
                rep(b, "S010", s, $"variant '{nm}' has no payload: write #union_init(T, \"{nm}\")");
            } else {
                rep(b, "S010", s, $"variant '{nm}' needs a payload ({tname(b, pt)})");
            }
            return error_expr(b, s);
        }
        const payload = if (empty) null else expr(b, args[2], pt);
        return mk(b, t, s, .{ .union_init = .{ .variant = vi as u32, .payload } });
    }
    if (name == "offset_of") { // #offset_of(T, "字段")：C 的 offsetof（照生成时的布局算）
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        const nm = ct_string(b, args[1], "the field name") orelse return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        const i = if (t.data == .struct_ and t.data.struct_.backing == null) t.data.struct_.field_index(nm) else null;
        const k = i orelse {
            rep(b, "S012", s, $"#offset_of takes a struct type and the name of one of its fields ({tname(b, t)} has no field '{nm}')");
            return error_expr(b, s);
        };
        return mk(b, tt.usize_t(), s, .{ .int = types.field_offset(t.data.struct_, k) as i512 });
    }
    if (name == "lanes") { // #lanes(T)：一个向量寄存器装几个 T（默认的 x86-64-v3（AVX2）256 位；多版本的函数各算各的是那一步）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        if (is_err(t)) return error_expr(b, s);
        var bits: u32 = 0;
        if (types.int_repr(t)) |it| {
            bits = it.data.int.bits;
        } else if (t.is_float()) {
            bits = t.data.float;
        }
        if (bits != 8 and bits != 16 and bits != 32 and bits != 64) {
            rep(b, "S002", s, $"#lanes takes an integer or float of 8, 16, 32 or 64 bits, found {tname(b, t)}");
            return error_expr(b, s);
        }
        if (b.func) |f| {
            if (f.decl.attrs.len != 0) return todo(b, s); // @target 的多版本：属性那一步
        }
        return mk(b, tt.untyped_int_t, s, .{ .int = 256 / bits });
    }
    if (name == "error_code") { // #error_code(e)：错误在全程序里的编号（u16）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const e = check(b, args[0], null);
        if (is_err(e.ty)) return error_expr(b, s);
        if (e.ty.data != .error_set) {
            rep(b, "S002", args[0].span, $"'#error_code' takes an error, found {tname(b, e.ty)}");
            return error_expr(b, s);
        }
        return mk(b, tt.int_t(16, false, false), s, .{ .cast = .{ .kind = .reinterpret, .value = e } });
    }
    if (name == "const_cast") { // 去掉指针、切片的 const（表示一样）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        switch (a.ty.data) {
            .pointer => |p| return mk(b, tt.pointer(p.elem, false, p.many, p.zero_end), s, .{ .cast = .{ .kind = .ptr_cast, .value = a } }),
            .slice => |sl| return mk(b, tt.slice_z(sl.elem, false, sl.zero_end), s, .{ .cast = .{ .kind = .ptr_cast, .value = a } }),
            else => {
                rep(b, "S002", args[0].span, $"'#const_cast' takes a pointer or a slice, found {tname(b, a.ty)}");
                return error_expr(b, s);
            },
        }
    }
    if (name == "black_box") { // 值原样给回，但优化器不知道它是什么
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.is_untyped()) {
            rep(b, "S026", args[0].span, $"'#black_box' needs a typed value: write '3 as i32'");
            return error_expr(b, s);
        }
        return intrinsic(b, a.ty, s, .black_box, &.{a});
    }
    if (name == "likely" or name == "unlikely") { // #expect(c, true / false) 的简写
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = expr(b, args[0], tt.bool_t);
        return intrinsic(b, tt.bool_t, s, .expect, &.{ a, mk(b, tt.bool_t, s, .{ .bool_ = name == "likely" }) });
    }
    if (name == "expect" and args.len >= 2) { // #expect(x, v)、#expect(x, v, p)：x 多半是 v（一个参数的是测试里的 #expect）
        if (args.len > 3) return wrong_count(b, n, name, args.len, "2 or 3");
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.data != .bool_ and !a.ty.is_int()) {
            rep(b, "S002", args[0].span, $"'#expect' hints a bool or an integer, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        const c = ct_value(b, expr(b, args[1], a.ty));
        if (!is_constant(c) and !is_err(c.ty)) rep(b, "S019", args[1].span, $"the expected value must be known at compile time");
        if (args.len == 3) {
            const p = ct_value(b, expr(b, args[2], tt.f64_t));
            if (p.data != .float or p.data.float < 0 or p.data.float > 1) rep(b, "S019", args[2].span, $"the probability is a compile-time number between 0 and 1");
            return intrinsic(b, a.ty, s, .expect, &.{ a, c, p });
        }
        return intrinsic(b, a.ty, s, .expect, &.{ a, c });
    }
    if (name == "assume") { // 告诉优化器 c 成立（debug 档查）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .assume, &.{expr(b, args[0], tt.bool_t)});
    }
    if (name == "assume_aligned") { // 告诉优化器指针 p 按 n 字节对齐（debug 档查地址）
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        var p = check(b, args[0], null);
        if (is_err(p.ty)) return error_expr(b, s);
        if (p.ty.data == .slice) {
            const sl = p.ty.data.slice;
            p = mk_at(b, tt.pointer(sl.elem, sl.is_const, true, false), p.span, .{ .cast = .{ .kind = .slice_ptr, .value = p } });
        }
        if (p.ty.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#assume_aligned' takes a pointer or a slice, found {tname(b, p.ty)}");
            return error_expr(b, s);
        }
        const k = const_int(ct_value(b, expr(b, args[1], tt.usize_t())));
        if (k == null or k.? <= 0 or (k.? & (k.? - 1)) != 0 or k.? > 4096) {
            rep(b, "S007", args[1].span, $"'#assume_aligned' takes a power of two up to 4096, known when compiling");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.void_t, s, .assume_aligned, &.{ p, mk(b, tt.usize_t(), args[1].span, .{ .int = k.? }) });
    }
    if (name == "trap" or name == "breakpoint") {
        if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
        return if (name == "trap") intrinsic(b, tt.noreturn_t, s, .trap, &.{}) else intrinsic(b, tt.void_t, s, .breakpoint, &.{});
    }
    if (name == "return_address" or name == "frame_address") {
        if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
        return intrinsic(b, tt.usize_t(), s, if (name == "return_address") .return_address else .frame_address, &.{});
    }
    if (name == "is_constant") { // 优化以后 x 是不是常量
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (is_constant(a)) return mk(b, tt.bool_t, s, .{ .bool_ = true });
        if (!a.ty.is_int() and !a.ty.is_float() and a.ty.data != .bool_ and a.ty.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#is_constant' takes a number, a bool or a pointer, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.bool_t, s, .is_constant, &.{a});
    }
    if (name == "read_mxcsr") { // x86 的 MXCSR（舍入方式、FTZ / DAZ……）：按线程的
        if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
        return intrinsic(b, tt.int_t(32, false, false), s, .read_mxcsr, &.{});
    }
    if (name == "write_mxcsr") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .write_mxcsr, &.{expr(b, args[0], tt.int_t(32, false, false))});
    }
    if (name == "call") return call_builtin(b, n, args);
    if (name == "compile_error" or name == "compile_error_at") return compile_error(b, n, name, args);
    return null;
}

// #call(f, args)：f 是 Fn / *fn 的值，args 是元组（或没写类型的结构体），按字段的顺序展开成实参（同 Zig 的 @call）
fn call_builtin(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    if (!takes(b, n, "call", args.len, 2)) return error_expr(b, s);
    const f = check(b, args[0], null);
    const t = check(b, args[1], null);
    if (is_err(f.ty) or is_err(t.ty)) return error_expr(b, s);
    var sig: ?*Type = null;
    var closure = false;
    if (f.ty.data == .closure) {
        sig = f.ty.data.closure;
        closure = true;
    } else if (f.ty.data == .pointer and f.ty.data.pointer.elem.data == .function) {
        sig = f.ty.data.pointer.elem;
    }
    const fs = sig orelse {
        rep(b, "S011", args[0].span, $"'#call' calls a function value ('Fn(…) R' or '*fn (…) R'), found {tname(b, f.ty)}");
        return error_expr(b, s);
    };
    const params = fs.data.function.params;
    if (t.ty.data != .struct_ or t.ty.data.struct_.fields.items.len != params.len) {
        const plural = if (params.len == 1) "" else "s";
        rep(b, "S010", args[1].span, $"'#call' needs a tuple of {params.len} argument{plural}, found {tname(b, t.ty)}");
        return error_expr(b, s);
    }
    const pre = new_block(b, s); // 元组只算一次
    const tmp = hidden_local(b, "__args", t.ty, args[1].span);
    pre.stmts.push(b.al(), var_stmt(b, args[1].span, tmp, t)).!;
    const xs = mem.alloc(b.al(), *hir.Expr, params.len).!;
    for (t.ty.data.struct_.fields.items, 0..) |fld, i| {
        const field_e = mk(b, fld.ty, args[1].span, .{ .field = .{ .base = local_ref(b, tmp, args[1].span), .index = i as u32 } });
        xs[i] = coerce(b, field_e, params[i]);
        if (is_err(xs[i].ty)) return error_expr(b, s);
    }
    if (closure) return todo(b, s); // 经 Fn 调（要带上下文的签名）：同 call_value，那一步
    const cv = mem.create(b.al(), hir.CallValue).!;
    cv.* = .{ .callee = f, .lowered = fs, .closure = false, .args = xs };
    return stmt_expr(b, fs.data.function.ret, s, pre, mk(b, fs.data.function.ret, s, .{ .call_value = cv }));
}

// #compile_error("…") / #compile_error_at(s, offset, "…")：查到就报（放在编译期就知道条件的 if 里，走不到的那支不查）；
// _at 报在字符串参数在调用处的那个字面量里的第几个字节。报了以后这个函数后面连带的错不再报（check_body 里去掉）
fn compile_error(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const at = name == "compile_error_at";
    if (!takes(b, n, name, args.len, if (at) 3 else 1)) return error_expr(b, s);
    var where = b.at(s);
    if (at) {
        const lit = ct_value(b, check(b, args[0], null));
        const off = const_int(ct_value(b, check(b, args[1], null)));
        if (lit.data != .str or off == null) {
            if (lit.data != .str) {
                rep(b, "S019", args[0].span, $"'#compile_error_at' points into a compile-time string (a 'comptime' string parameter)");
            } else {
                rep(b, "S019", args[1].span, $"the offset must be known at compile time");
            }
            return error_expr(b, s);
        }
        const begin = lit.span.begin + 1 + (off.? as u32); // 跳过开头的引号
        where = lit.span;
        if (begin < lit.span.end) where = .{ .unit = lit.span.unit, .begin, .end = begin + 1 };
    }
    if (ct_string(b, args[if (at) 2 else 0], "the message")) |m| {
        b.x.c.err("S029", where, m);
        if (b.ct_error_mark == null) b.ct_error_mark = b.x.c.w.mark();
    }
    return error_expr(b, s);
}

// ---------------------------------------------------------------- 向量和矩阵（syntax.md 第 6.2、6.3 节；同 C++ 的 check/vectors.cpp）
// 运算符逐个分量（标量广播）、矩阵乘、比较得到 bool 向量、下标和分量（v.x、v.xyz）、as、#where 和向量的内建。
// 矩阵是按列主序的一串分量（同 clang 的 matrix_type）

const max_lanes: u64 = 256;

fn is_matrix(t: *const Type) bool {
    return t.data == .vector and t.data.vector.rows > 0;
}

fn cols_of(v: types.VectorInfo) u32 {
    return if (v.rows > 0) v.len / v.rows else v.len;
}

// 标量广播到每个分量：常量直接做成常量向量（全局变量的初值也能用），别的生成时是 insertelement + shufflevector
fn splat_value(b: *Body, x: *hir.Expr, vt: *Type, s: ast.Span) *hir.Expr {
    const n = vt.data.vector.len;
    if (is_constant(x)) {
        const xs = mem.alloc(b.al(), *hir.Expr, n).!;
        for (xs) |*e| e.* = x;
        return mk(b, vt, s, .{ .array_init = xs });
    }
    return intrinsic(b, vt, s, .splat, &.{x});
}

// 和向量一起算的另一边：同样的向量照旧，标量（含没写类型的字面量）落到分量的类型上再广播
fn broadcast(b: *Body, x: *hir.Expr, vt: *Type) *hir.Expr {
    if (x.ty == vt or is_err(x.ty)) return x;
    if (x.ty.data == .vector) {
        rep(b, "S002", n_span(b, x), $"expected {tname(b, vt)}, found {tname(b, x.ty)}");
        return error_expr(b, n_span(b, x));
    }
    const c = coerce(b, x, vt.data.vector.elem);
    if (is_err(c.ty)) return c;
    return splat_value(b, c, vt, n_span(b, x));
}

// + - * / % 回绕、饱和、位运算、移位：逐个分量算，另一边是标量时广播；矩阵 × 矩阵、矩阵 × 向量、向量 × 矩阵是矩阵乘
fn vector_binary(b: *Body, op: hir.BinOp, x0: *hir.Expr, y0: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    var x = x0;
    var y = y0;
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const va = x.ty.data == .vector;
    const vb = y.ty.data == .vector;
    if (op == .mul and va and vb and (is_matrix(x.ty) or is_matrix(y.ty))) return mat_mul(b, x, y, s, op_span);
    const tt = b.tt();
    if (op == .shl or op == .shr or op == .shl_sat) {
        if (!va) {
            rep(b, "S002", op_span, $"a scalar isn't shifted by a vector; broadcast it first: '#splat({tname(b, y.ty)}, x)'");
            return error_expr(b, s);
        }
        const v = x.ty.data.vector;
        if (!arith_ok(b, op, v.elem, op_span)) return error_expr(b, s);
        // 位数：和左边的分量一样宽的无符号整数——标量广播，或者同样长的无符号整数向量
        const et = v.elem.data.int;
        const at = tt.vector(tt.int_t(et.bits, false, false), v.len, v.rows);
        if (vb) {
            const w = y.ty.data.vector;
            if (w.len != v.len or !w.elem.is_int() or w.elem.data.int.is_signed) {
                rep(b, "S002", n_span(b, y), $"the shift amount of {tname(b, x.ty)} is an unsigned integer or a {tname(b, tt.vector(at.data.vector.elem, v.len, 0))}, found {tname(b, y.ty)}");
                return error_expr(b, s);
            }
            if (y.ty != at) y = mk_at(b, at, y.span, .{ .cast = .{ .kind = .int_resize, .value = y } });
        } else {
            y = shift_amount(b, y, v.elem, op == .shl_sat);
            if (is_err(y.ty)) return error_expr(b, s);
            const ae = at.data.vector.elem;
            if (y.data == .int) {
                y = mk_at(b, ae, y.span, .{ .int = y.data.int });
            } else if (y.ty != ae) {
                y = mk_at(b, ae, y.span, .{ .cast = .{ .kind = .int_resize, .value = y } });
            }
            y = splat_value(b, y, at, n_span(b, y));
        }
        return mk(b, x.ty, s, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
    }
    const vt = if (va) x.ty else y.ty;
    x = broadcast(b, x, vt);
    y = broadcast(b, y, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const bits = op == .band or op == .bor or op == .bxor;
    const elem = vt.data.vector.elem;
    if (!(bits and elem.data == .bool_) and !arith_ok(b, op, elem, op_span)) return error_expr(b, s);
    return mk(b, vt, s, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
}

// 矩阵乘：#Matrix(R, K) × #Matrix(K, C) → #Matrix(R, C)；矩阵 × #Vector(K)（当一列）→ #Vector(R)；#Vector(R)（当一行）× 矩阵 → #Vector(C)
fn mat_mul(b: *Body, x: *hir.Expr, y: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    const va = x.ty.data.vector;
    const vb = y.ty.data.vector;
    const ar: u32 = if (va.rows > 0) va.rows else 1;
    const ak: u32 = if (va.rows > 0) cols_of(va) else va.len;
    const bk: u32 = if (vb.rows > 0) vb.rows else vb.len;
    const bc: u32 = if (vb.rows > 0) cols_of(vb) else 1;
    if (va.elem != vb.elem or ak != bk) {
        const why = if (va.elem != vb.elem) "the element types differ" else fmt.alloc_print(b.al(), $"{ak} columns against {bk} rows").!;
        rep(b, "S002", op_span, $"can't multiply {tname(b, x.ty)} by {tname(b, y.ty)}: {why}");
        return error_expr(b, s);
    }
    const tt = b.tt();
    const rt = if (va.rows > 0 and vb.rows > 0) tt.vector(va.elem, ar * bc, ar) else tt.vector(va.elem, if (va.rows > 0) ar else bc, 0);
    return intrinsic(b, rt, s, .mat_mul, &.{ x, y });
}

// 向量的比较：逐个分量比，得到同样长的 bool 向量（掩码）；矩阵不比
fn vector_compare(b: *Body, c: hir.CmpOp, x0: *hir.Expr, y0: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    if (is_err(x0.ty) or is_err(y0.ty)) return error_expr(b, s);
    const vt = if (x0.ty.data == .vector) x0.ty else y0.ty;
    const x = broadcast(b, x0, vt);
    const y = broadcast(b, y0, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const eq_ne = c == .eq or c == .ne;
    const elem = vt.data.vector.elem;
    if (is_matrix(vt) or !(elem.is_numeric() or (eq_ne and elem.data == .bool_))) {
        const hint = if (is_matrix(vt)) " (compare its elements, or convert it to a #Vector with 'as')" else "";
        rep(b, "S002", op_span, $"can't compare {tname(b, vt)}{hint}");
        return error_expr(b, s);
    }
    const tt = b.tt();
    return mk(b, tt.vector(tt.bool_t, vt.data.vector.len, 0), s, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } });
}

// as：同样形状的向量之间逐个分量转（规则同标量的 as）；[N]T 和 #Vector(N, T) 互转；分量一样、个数一样的向量和矩阵互转
fn vector_cast(b: *Body, e: *hir.Expr, to: *Type, s: ast.Span) *hir.Expr {
    const from = e.ty;
    if (array_like(to, from) or array_like(from, to)) return mk(b, to, s, .{ .cast = .{ .kind = .array_vector, .value = e } });
    if (from.data == .vector and to.data == .vector and from.data.vector.len == to.data.vector.len) {
        const vf = from.data.vector;
        const vt = to.data.vector;
        if (vf.elem == vt.elem) return mk(b, to, s, .{ .cast = .{ .kind = .reinterpret, .value = e } });
        if (vf.rows == vt.rows) {
            const fe = vf.elem;
            const te = vt.elem;
            if (fe.is_int() and te.is_int()) return mk(b, to, s, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = !int_widens(fe, te) } });
            if (fe.is_int() and te.is_float()) return mk(b, to, s, .{ .cast = .{ .kind = .int_to_float, .value = e } });
            if (fe.is_float() and te.is_int()) return mk(b, to, s, .{ .cast = .{ .kind = .float_to_int, .value = e } });
            if (fe.is_float() and te.is_float()) return mk(b, to, s, .{ .cast = .{ .kind = .float_resize, .value = e } });
            if (fe.data == .bool_ and te.is_int()) return mk(b, to, s, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
        }
    }
    const hint = if (to.data == .vector and from.data != .vector and from.data != .array) fmt.alloc_print(b.al(), $" (broadcast a scalar with '#splat({tname(b, to)}, x)')").! else "";
    rep(b, "S002", s, $"can't convert {tname(b, from)} to {tname(b, to)}{hint}");
    return error_expr(b, s);
}

// [N]T 和 #Vector(N, T)：按内存里的样子互转
fn array_like(a: *Type, v: *Type) bool {
    return a.data == .array and v.data == .vector and a.data.array.len == v.data.vector.len and a.data.array.elem == v.data.vector.elem;
}

// v.x、v.xyz、v.wzyx：分量按 x y z w 编号；一个字母是那个分量（是位置，能赋值），几个字母是 shufflevector 出来的新向量（只读）。
// 名字里有别的字母的不是分量：给 null，照旧报没有这个字段
fn swizzle(b: *Body, base: *hir.Expr, vt: *Type, name: []const u8, name_span: ast.Span, span: ast.Span) ?*hir.Expr {
    if (name.len == 0 or name.len > 4) return null;
    for (name) |ch| {
        if (ch != 'x' and ch != 'y' and ch != 'z' and ch != 'w') return null;
    }
    const v = vt.data.vector;
    const tt = b.tt();
    const u32_t = tt.int_t(32, false, false);
    const idx = mem.alloc(b.al(), *hir.Expr, name.len).!;
    for (name, 0..) |ch, k| {
        const i: u32 = if (ch == 'w') 3 else ch - 'x';
        if (i >= v.len) {
            rep(b, "S012", name_span, $"'{name[k..k + 1]}' is lane {i}, but {tname(b, vt)} has {v.len} lanes");
            return error_expr(b, span);
        }
        idx[k] = mk(b, u32_t, name_span, .{ .int = i });
    }
    if (idx.len == 1) return mk(b, v.elem, span, .{ .index = .{ .base, .index = mk(b, tt.usize_t(), name_span, .{ .int = idx[0].data.int }), .checked = false } });
    const mask = mk(b, tt.array(u32_t, idx.len), name_span, .{ .array_init = idx });
    return intrinsic(b, tt.vector(v.elem, name.len as u32, 0), span, .shuffle, &.{ base, mask });
}

// v[i]：一个分量；矩阵 m[r, c]：第 r 行第 c 列，按列主序是第 c * R + r 个。常量下标编译期查；运行时的 debug 档查
fn vector_index(b: *Body, base: *hir.Expr, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    const vt = base.ty;
    const v = vt.data.vector;
    const want: usize = if (v.rows > 0) 2 else 1;
    if (1 + ix.more.len != want) {
        const msg = if (v.rows > 0) "a matrix takes a row and a column: 'm[r, c]'" else "a vector takes one index: 'v[i]'";
        rep(b, "S002", n.span, $"{msg}");
        return error_expr(b, n.span);
    }
    const tt = b.tt();
    if (v.rows == 0) {
        const i = lane_index(b, ix.index, v.len, "index", vt);
        if (is_err(i.ty)) return error_expr(b, n.span);
        return mk(b, v.elem, n.span, .{ .index = .{ .base, .index = i, .checked = false } });
    }
    const r = lane_index(b, ix.index, v.rows, "row", vt);
    const c = lane_index(b, ix.more[0], cols_of(v), "column", vt);
    if (is_err(r.ty) or is_err(c.ty)) return error_expr(b, n.span);
    var flat: *hir.Expr = undefined;
    if (const_int(r) != null and const_int(c) != null) {
        flat = mk(b, tt.usize_t(), n.span, .{ .int = const_int(c).? * (v.rows as i512) + const_int(r).? });
    } else {
        const rows = mk(b, tt.usize_t(), n.span, .{ .int = v.rows as i512 });
        const scaled = mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .mul_wrap, .lhs = c, .rhs = rows } });
        flat = mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .add_wrap, .lhs = scaled, .rhs = r } });
    }
    return mk(b, v.elem, n.span, .{ .index = .{ .base, .index = flat, .checked = false } });
}

// 一个下标：常量查范围；运行时的包一层 bounds（debug 档查，值就是它自己）
fn lane_index(b: *Body, node: *ast.Node, limit: u32, what: []const u8, vt: *Type) *hir.Expr {
    const i = usize_index(b, node);
    if (is_err(i.ty)) return i;
    if (const_int(i)) |v| {
        if (v >= limit as i512) {
            rep(b, "S007", node.span, $"{what} {v} is out of bounds for {tname(b, vt)}");
            return error_expr(b, node.span);
        }
        return i;
    }
    const tt = b.tt();
    return intrinsic(b, tt.usize_t(), node.span, .bounds, &.{ i, mk(b, tt.usize_t(), node.span, .{ .int = limit as i512 }) });
}

// #where (m) { … } else { … }（同 Fortran 的 WHERE）：两个块都跑，块里给向量的赋值只写掩码是 true（else 块里是 false）的分量，
// 就是 v = #select(m, 新的, v)；套着的 #where 和外层的掩码与起来
const Mask = struct { local: *hir.Local, ty: *Type };

fn where_mask(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    if (args.len < 2 or args.len > 3 or args[1].data != .block or (args.len == 3 and args[2].data != .block)) {
        rep(b, "S002", s, $"'#where' takes a mask and a block: '#where (x < 0) {{ y = -x; }} else {{ y = x; }}'");
        return error_expr(b, s);
    }
    const m = check(b, args[0], null);
    if (is_err(m.ty)) return error_expr(b, s);
    const mt = m.ty;
    if (mt.data != .vector or mt.data.vector.rows > 0 or mt.data.vector.elem.data != .bool_) {
        rep(b, "S002", args[0].span, $"the mask of '#where' is a bool vector (a comparison of vectors), found {tname(b, mt)}");
        return error_expr(b, s);
    }
    if (b.masks.items.len > 0 and b.masks.items[b.masks.items.len - 1].ty.data.vector.len != mt.data.vector.len) {
        rep(b, "S002", args[0].span, $"a '#where' inside another works on the same lanes ({b.masks.items[b.masks.items.len - 1].ty.data.vector.len}), found {tname(b, mt)}");
        return error_expr(b, s);
    }
    const pre = new_block(b, s);
    const cond = hidden_local(b, "__where", mt, s);
    pre.stmts.push(b.al(), var_stmt(b, s, cond, m)).!;
    for (args[1..], 1..) |blk, k| {
        var mk_e = local_ref(b, cond, s);
        if (k == 2) mk_e = mk(b, mt, s, .{ .unary = .{ .op = .not, .operand = mk_e } });
        if (b.masks.items.len > 0) mk_e = mk(b, mt, s, .{ .binary = .{ .op = .band, .lhs = mk_e, .rhs = local_ref(b, b.masks.items[b.masks.items.len - 1].local, s) } });
        const l = hidden_local(b, if (k == 1) "__where_then" else "__where_else", mt, s);
        pre.stmts.push(b.al(), var_stmt(b, s, l, mk_e)).!;
        b.masks.push(b.al(), .{ .local = l, .ty = mt }).!;
        pre.stmts.push(b.al(), branch(b, blk)).!;
        _ = b.masks.pop();
    }
    return stmt_expr(b, b.tt().void_t, s, pre, mk(b, b.tt().void_t, s, .undef));
}

// #where 的块里的赋值：v = x、v += x 都只写掩码里的分量（v = #select(m, 新的, v)）
fn masked_assign(b: *Body, n: *ast.Node, a: ast.Assign, lhs: *hir.Expr) ?*hir.Stmt {
    const top = b.masks.items[b.masks.items.len - 1];
    const lanes = top.ty.data.vector.len;
    const vt = lhs.ty;
    if (vt.data != .vector or vt.data.vector.rows > 0 or vt.data.vector.len != lanes) {
        rep(b, "S002", a.lhs.span, $"inside '#where' an assignment goes to a vector of {lanes} lanes, found {tname(b, lhs.ty)}");
        return null;
    }
    if (lhs.data != .local and lhs.data != .global and lhs.data != .field) {
        rep(b, "S002", a.lhs.span, $"inside '#where' assign to a variable or a field (the old value is read back for the lanes that stay)");
        return null;
    }
    var v: *hir.Expr = undefined;
    if (a.op == .eq) {
        v = expr(b, a.rhs, vt);
    } else if (compound_op(a.op)) |op| {
        v = vector_binary(b, op, lhs, check(b, a.rhs, vt), n.span, n.span);
    } else {
        rep(b, "S002", n.span, $"'{tok_text(a.op)}' isn't a compound assignment");
        return null;
    }
    if (is_err(v.ty)) return null;
    const sel = intrinsic(b, vt, n.span, .select, &.{ local_ref(b, top.local, n.span), v, lhs });
    return st(b, n.span, .{ .assign = .{ .lhs, .rhs = sel } });
}

// 向量的内建（syntax.md 第 6.2、6.3 节的表）；不是向量的内建给 null
fn vector_builtin(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) ?*hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (name == "bitmask") { // #bitmask(m)：bool 向量的每个分量一位，第 i 个分量是第 i 位
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const m = vec_arg(b, name, args[0], 0) orelse return error_expr(b, s);
        const mv = m.ty.data.vector;
        if (mv.elem.data != .bool_) {
            rep(b, "S002", args[0].span, $"'#bitmask' takes a bool vector (a comparison of vectors), found {tname(b, m.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.int_t(mv.len, false, false), s, .bitmask, &.{m});
    }
    if (name == "splat") { // #splat(V, x)：x 落到分量的类型上
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const vt = vec_type(b, name, args[0], -1) orelse return error_expr(b, s);
        const x = expr(b, args[1], vt.data.vector.elem);
        if (is_err(x.ty)) return error_expr(b, s);
        return splat_value(b, x, vt, s);
    }
    if (name == "load" or name == "load_aligned") { // #load(V, xs[i..])、#load(M, xs, .{ .stride = n })
        if (args.len < 2 or args.len > 3) return wrong_count(b, n, name, args.len, "2 or 3");
        const vt = vec_type(b, name, args[0], -1) orelse return error_expr(b, s);
        const src = memory(b, args[1], vt.data.vector.elem, false) orelse return error_expr(b, s);
        var xs: List(*hir.Expr) = .{};
        xs.push(b.al(), src).!;
        xs.push(b.al(), mk(b, tt.u8_t(), s, .{ .int = if (name == "load_aligned") 1 else 0 })).!;
        if (args.len == 3 and !stride(b, args[2], vt, &xs)) return error_expr(b, s);
        return intrinsic(b, vt, s, .vec_load, xs.to_owned_slice(b.al()).!);
    }
    if (name == "store" or name == "store_aligned") { // #store(ys[i..], v)、#store(ys, v, .{ .nontemporal = true })、#store(ys, m, .{ .stride = n })
        if (args.len < 2 or args.len > 3) return wrong_count(b, n, name, args.len, "2 or 3");
        const v = vec_arg(b, name, args[1], -1) orelse return error_expr(b, s);
        const vt = v.ty;
        const dst = memory(b, args[0], vt.data.vector.elem, true) orelse return error_expr(b, s);
        // 向量的 .{ .nontemporal = true }：非时序存储，标志放在 aligned 那个常量的第 1 位
        var flags: i512 = if (name == "store_aligned") 1 else 0;
        if (args.len == 3 and !is_matrix(vt)) {
            const o = args[2];
            const ok = o.data == .anon_init and o.data.anon_init.len == 1 and o.data.anon_init[0].name == "nontemporal" and o.data.anon_init[0].value != null and o.data.anon_init[0].value.?.data == .bool_lit;
            if (!ok) {
                rep(b, "S010", o.span, $"a vector's '#store' option is '.{{ .nontemporal = true }}' (a matrix takes '.{{ .stride = n }}')");
                return error_expr(b, s);
            }
            if (o.data.anon_init[0].value.?.data.bool_lit) flags |= 2;
        }
        var xs: List(*hir.Expr) = .{};
        xs.push(b.al(), dst).!;
        xs.push(b.al(), v).!;
        xs.push(b.al(), mk(b, tt.u8_t(), s, .{ .int = flags })).!;
        if (args.len == 3 and is_matrix(vt) and !stride(b, args[2], vt, &xs)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .vec_store, xs.to_owned_slice(b.al()).!);
    }
    if (name == "masked_load" or name == "masked_store" or name == "gather" or name == "scatter") return masked_memory(b, n, name, args);
    if (name == "shuffle") return shuffle(b, n, args);
    if (name == "where") return where_mask(b, n, args);
    if (name == "select") return select(b, n, args);
    if (reduce_op(name)) |op| { // 所有分量合成一个：add / mul / min / max（数），and / or / xor（整数、bool：全部、任一）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const v = vec_arg(b, name, args[0], -1) orelse return error_expr(b, s);
        const e = v.ty.data.vector.elem;
        const bits = op == .reduce_and or op == .reduce_or or op == .reduce_xor;
        if (if (bits) !(e.is_int() or e.data == .bool_) else !e.is_numeric()) {
            const what = if (bits) "integer or bool" else "number";
            rep(b, "S002", args[0].span, $"'#{name}' takes {what} elements, found {tname(b, v.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, e, s, op, &.{v});
    }
    if (name == "transpose") { // #transpose(m)：R × C → C × R
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const m = vec_arg(b, name, args[0], 1) orelse return error_expr(b, s);
        const mv = m.ty.data.vector;
        return intrinsic(b, tt.vector(mv.elem, mv.len, cols_of(mv)), s, .transpose, &.{m});
    }
    if (name == "identity") { // #identity(M)：方阵的单位矩阵（常量）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const mt = vec_type(b, name, args[0], 1) orelse return error_expr(b, s);
        const mv = mt.data.vector;
        if (mv.rows != cols_of(mv)) {
            rep(b, "S002", args[0].span, $"'#identity' takes a square matrix, found {tname(b, mt)}");
            return error_expr(b, s);
        }
        const es = mem.alloc(b.al(), *hir.Expr, mv.len).!;
        for (0..cols_of(mv)) |c| {
            for (0..mv.rows) |r| {
                const one = r == c;
                es[c * mv.rows + r] = if (mv.elem.is_int()) mk(b, mv.elem, s, .{ .int = if (one) 1 else 0 }) else mk(b, mv.elem, s, .{ .float = if (one) 1.0 else 0.0 });
            }
        }
        return mk(b, mt, s, .{ .array_init = es });
    }
    return null;
}

fn wrong_count(b: *Body, n: *ast.Node, name: []const u8, got: usize, want: []const u8) *hir.Expr {
    rep(b, "S010", n.span, $"'#{name}' takes {want} arguments, got {got}");
    return error_expr(b, n.span);
}

fn reduce_op(name: []const u8) ?hir.Intr {
    if (name == "reduce_add") return .reduce_add;
    if (name == "reduce_mul") return .reduce_mul;
    if (name == "reduce_min") return .reduce_min;
    if (name == "reduce_max") return .reduce_max;
    if (name == "reduce_and") return .reduce_and;
    if (name == "reduce_or") return .reduce_or;
    if (name == "reduce_xor") return .reduce_xor;
    return null;
}

// 类型实参：#Vector / #Matrix（matrix：-1 都行、0 只要向量、1 只要矩阵）
fn vec_type(b: *Body, name: []const u8, n: *ast.Node, matrix: i32) ?*Type {
    const t = resolve_type(b.x, n);
    if (t.data == .vector and (matrix < 0 or is_matrix(t) == (matrix == 1))) return t;
    if (!is_err(t)) rep(b, "S002", n.span, $"'#{name}' takes a {vec_what(matrix)} type, found {tname(b, t)}");
    return null;
}

fn vec_arg(b: *Body, name: []const u8, n: *ast.Node, matrix: i32) ?*hir.Expr {
    const e = check(b, n, null);
    if (is_err(e.ty)) return null;
    if (e.ty.data == .vector and (matrix < 0 or is_matrix(e.ty) == (matrix == 1))) return e;
    rep(b, "S002", n.span, $"'#{name}' takes a {vec_what(matrix)}, found {tname(b, e.ty)}");
    return null;
}

fn vec_what(matrix: i32) []const u8 {
    return if (matrix == 1) "#Matrix" else if (matrix == 0) "#Vector" else "#Vector or #Matrix";
}

// 读写的内存：切片（[]T、*[N]T 也行，debug 档查长度够不够）或者 [*]T（不查）
fn memory(b: *Body, n: *ast.Node, elem: *Type, write: bool) ?*hir.Expr {
    const p = check(b, n, null);
    if (is_err(p.ty)) return null;
    if (p.ty.data == .pointer) {
        const pt = p.ty.data.pointer;
        if (pt.many and pt.elem == elem and (!write or !pt.is_const)) return p;
    }
    const sl = coerce(b, p, b.tt().slice(elem, !write));
    return if (is_err(sl.ty)) null else sl;
}

// 矩阵的 .{ .stride = n }：一列 R 个连着，列和列隔 n 个分量（n ≥ R）。编译期就知道的 n 现在查，不然 debug 档查
fn stride(b: *Body, opt: *ast.Node, vt: *Type, out: *List(*hir.Expr)) bool {
    const usage = "a matrix's '#load' / '#store' options are '.{ .stride = n }' (elements from one column to the next, at least the row count)";
    const ok = opt.data == .anon_init and opt.data.anon_init.len == 1 and opt.data.anon_init[0].name == "stride" and opt.data.anon_init[0].value != null;
    if (!is_matrix(vt) or !ok) {
        const msg = if (is_matrix(vt)) usage else "only a #Matrix takes '#load' / '#store' options ('.{ .stride = n }')";
        rep(b, "S010", opt.span, $"{msg}");
        return false;
    }
    const value = opt.data.anon_init[0].value.?;
    const n = expr(b, value, b.tt().usize_t());
    if (is_err(n.ty)) return false;
    const rows = vt.data.vector.rows;
    if (const_int(ct_value(b, n))) |c| {
        if (c < rows as i512) {
            rep(b, "S007", value.span, $"the stride {c} is shorter than a column ({rows} rows)");
            return false;
        }
    }
    out.push(b.al(), n).!;
    return true;
}

// 带 mask 的读写、按下标散着读写：mask 是 #Vector(N, bool)，是的分量才碰内存；读的时候不是的分量取补的值（不写是 0）
fn masked_memory(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const load = name == "masked_load" or name == "gather";
    const scattered = name == "gather" or name == "scatter";
    // masked_load(V, xs, mask[, 补]) / masked_store(ys, v, mask) / gather(V, xs, idx[, mask[, 补]]) / scatter(ys, idx, v[, mask])
    const hi: usize = if (name == "masked_load") 4 else if (name == "masked_store") 3 else if (name == "gather") 5 else 4;
    if (args.len < 3 or args.len > hi) {
        const want = if (hi == 3) "3" else fmt.alloc_print(b.al(), $"3 or {hi}").!;
        return wrong_count(b, n, name, args.len, want);
    }
    var vt: *Type = undefined;
    var val: ?*hir.Expr = null;
    if (load) {
        vt = vec_type(b, name, args[0], 0) orelse return error_expr(b, s);
    } else {
        val = vec_arg(b, name, args[if (scattered) 2 else 1], 0) orelse return error_expr(b, s);
        vt = val.?.ty;
    }
    const elem = vt.data.vector.elem;
    if (elem.data == .bool_ or (elem.is_int() and elem.data.int.bits % 8 != 0)) {
        rep(b, "S002", s, $"'#{name}' takes vectors of floats or whole-byte integers, found {tname(b, vt)}");
        return error_expr(b, s);
    }
    const mem_e = memory(b, args[if (load) 1 else 0], elem, !load) orelse return error_expr(b, s);
    var idx: ?*hir.Expr = null;
    if (scattered) {
        const at: usize = if (load) 2 else 1;
        idx = vec_arg(b, name, args[at], 0) orelse return error_expr(b, s);
        const iv = idx.?.ty.data.vector;
        if (!iv.elem.is_int() or iv.len != vt.data.vector.len) {
            rep(b, "S002", args[at].span, $"the indices of '#{name}' are a #Vector({vt.data.vector.len}, integer), found {tname(b, idx.?.ty)}");
            return error_expr(b, s);
        }
    }
    const mask_at: usize = if (scattered) 3 else 2;
    const mt = tt.vector(tt.bool_t, vt.data.vector.len, 0);
    const mask = if (mask_at < args.len) expr(b, args[mask_at], mt) else splat_value(b, mk(b, tt.bool_t, s, .{ .bool_ = true }), mt, s);
    if (is_err(mask.ty)) return error_expr(b, s);
    if (!load) {
        if (scattered) return intrinsic(b, tt.void_t, s, .scatter, &.{ mem_e, idx.?, val.?, mask });
        return intrinsic(b, tt.void_t, s, .masked_store, &.{ mem_e, val.?, mask });
    }
    const fill = if (mask_at + 1 < args.len) expr(b, args[mask_at + 1], vt) else zero_value(b, vt, s);
    if (is_err(fill.ty)) return error_expr(b, s);
    if (scattered) return intrinsic(b, vt, s, .gather, &.{ mem_e, idx.?, mask, fill });
    return intrinsic(b, vt, s, .masked_load, &.{ mem_e, mask, fill });
}

// #shuffle(a, .{ 3, 2, 1, 0 }) / #shuffle(a, b, mask)：b 的分量接在 a 后面编号（同 LLVM 的 shufflevector）
fn shuffle(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (args.len < 2 or args.len > 3) return wrong_count(b, n, "shuffle", args.len, "2 or 3");
    const a = vec_arg(b, "shuffle", args[0], 0) orelse return error_expr(b, s);
    const vt = a.ty;
    var xs: List(*hir.Expr) = .{};
    xs.push(b.al(), a).!;
    if (args.len == 3) {
        const c = expr(b, args[1], vt);
        if (is_err(c.ty)) return error_expr(b, s);
        xs.push(b.al(), c).!;
    }
    const limit: i512 = (vt.data.vector.len as i512) * (if (args.len == 3) 2 else 1);
    const mn = args[args.len - 1];
    const u32_t = tt.int_t(32, false, false);
    var idx: List(*hir.Expr) = .{};
    var parts: List(*hir.Expr) = .{};
    defer parts.deinit(b.al());
    if (mn.data == .anon_init) {
        for (mn.data.anon_init) |it| parts.push(b.al(), check(b, it.value.?, u32_t)).!;
    } else {
        const arr = ct_value(b, check(b, mn, null));
        if (arr.data != .array_init) {
            rep(b, "S002", mn.span, $"the mask of '#shuffle' is a constant list of indices: '.{{ 3, 2, 1, 0 }}'");
            return error_expr(b, s);
        }
        for (arr.data.array_init) |e| parts.push(b.al(), e).!;
    }
    for (parts.items) |e| {
        const at = if (mn.data == .anon_init) n_span(b, e) else mn.span;
        const v = const_int(ct_value(b, e)) orelse {
            rep(b, "S007", at, $"the indices of '#shuffle' are constants");
            return error_expr(b, s);
        };
        if (v < 0 or v >= limit) {
            rep(b, "S007", at, $"shuffle index {v} is out of range (0..{limit - 1})");
            return error_expr(b, s);
        }
        idx.push(b.al(), mk(b, u32_t, at, .{ .int = v })).!;
    }
    if (idx.items.len == 0 or idx.items.len > max_lanes) {
        rep(b, "S007", mn.span, $"'#shuffle' picks 1 to 256 elements");
        return error_expr(b, s);
    }
    const count = idx.items.len;
    xs.push(b.al(), mk(b, tt.array(u32_t, count), mn.span, .{ .array_init = idx.to_owned_slice(b.al()).! })).!;
    return intrinsic(b, tt.vector(vt.data.vector.elem, count as u32, 0), s, .shuffle, xs.to_owned_slice(b.al()).!);
}

// #select(mask, a, b)：mask 为 true 的分量取 a 的，别的取 b 的（标量广播）
fn select(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (!takes(b, n, "select", args.len, 3)) return error_expr(b, s);
    const m = vec_arg(b, "select", args[0], 0) orelse return error_expr(b, s);
    const mv = m.ty.data.vector;
    if (mv.elem.data != .bool_) {
        rep(b, "S002", args[0].span, $"the mask of '#select' is a bool vector (a comparison of vectors), found {tname(b, m.ty)}");
        return error_expr(b, s);
    }
    var x = check(b, args[1], null);
    var y = check(b, args[2], null);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    var vt: *Type = undefined;
    if (x.ty.data == .vector) {
        vt = x.ty;
    } else if (y.ty.data == .vector) {
        vt = y.ty;
    } else { // 两边都是标量：照有类型的那边造向量
        const e = if (!x.ty.is_untyped()) x.ty else if (!y.ty.is_untyped()) y.ty else {
            rep(b, "S006", s, $"give one of the literals a type before '#select': '{n_text(b, args[1].span)} as f32'");
            return error_expr(b, s);
        };
        if (!e.is_int() and !e.is_float() and e.data != .bool_) {
            rep(b, "S002", args[1].span, $"'#select' picks integers, floats or bool, found {tname(b, e)}");
            return error_expr(b, s);
        }
        vt = tt.vector(e, mv.len, 0);
    }
    if (is_matrix(vt) or vt.data.vector.len != mv.len) {
        rep(b, "S002", s, $"'#select' needs vectors as long as the mask ({mv.len}), found {tname(b, vt)}");
        return error_expr(b, s);
    }
    x = broadcast(b, x, vt);
    y = broadcast(b, y, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    return intrinsic(b, vt, s, .select, &.{ m, x, y });
}

// ---------------------------------------------------------------- 内建（syntax.md 第 11 节的表；第一组：常用的、不碰编译期求值的）

fn intrinsic(b: *Body, ty: *Type, span: ast.Span, op: hir.Intr, args: []const *hir.Expr) *hir.Expr {
    return mk(b, ty, span, .{ .intrinsic = .{ .op, .args = mem.dupe(b.al(), *hir.Expr, args).! } });
}

// 截到整数类型的位宽（有符号的按有符号解释）
fn wrap_int(v: i512, t: *const Type) i512 {
    const i = t.data.int;
    if (i.bits >= 512) return v;
    const full = (1 as i512) << (i.bits as u9);
    var r = v & (full - 1);
    if (i.is_signed and r >= full >> 1) r -= full;
    return r;
}

fn builtin_call(b: *Body, n: *ast.Node, bc: ast.BuiltinCall, expected: ?*Type) *hir.Expr {
    _ = expected;
    const tt = b.tt();
    const name = bc.name;
    const args = bc.args;
    const s = n.span;
    if (name == "write") return write_interp(b, n, bc); // #write(w, s)：插值字符串展开成一串写入
    if (name == "size_of" or name == "align_of") { // #size_of(T)：生成时照 DataLayout 填常量
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return mk(b, tt.usize_t(), s, .{ .size_of = .{ .of = resolve_type(b.x, args[0]), .align = name == "align_of" } });
    }
    if (name == "zero") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return zero_value(b, resolve_type(b.x, args[0]), s);
    }
    if (name == "panic") { // 打消息和调用栈、结束
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const msg = expr(b, args[0], tt.slice(tt.u8_t(), true));
        return intrinsic(b, tt.noreturn_t, s, .panic, &.{msg});
    }
    if (name == "error_name") { // #error_name(e)：错误的名字
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const e = check(b, args[0], null);
        if (is_err(e.ty)) return error_expr(b, s);
        if (e.ty.data != .error_set) {
            rep(b, "S002", args[0].span, $"'#error_name' takes an error, found {tname(b, e.ty)}");
            return error_expr(b, s);
        }
        return mk(b, tt.slice(tt.u8_t(), true), s, .{ .error_name = e });
    }
    if (name == "tag_name") { // 枚举成员、联合标签的名字
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        var a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.data == .union_) a = mk_at(b, a.ty.data.union_.tag.?, a.span, .{ .tag_of = a });
        if (a.ty.data == .enum_ and !a.ty.data.enum_.flags) return mk(b, tt.slice(tt.u8_t(), true), s, .{ .enum_name = a });
        rep(b, "S002", args[0].span, $"'#tag_name' takes an enum or a tagged union, found {tname(b, a.ty)}");
        return error_expr(b, s);
    }
    if (name == "src") { // 写它的地方：builtin.Src{ .file, .line, .func }
        if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
        return src_value(b, s);
    }
    if (name == "min" or name == "max" or name == "checked_add" or name == "checked_sub" or name == "checked_mul") {
        const floats = name == "min" or name == "max";
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        var a = check(b, args[0], null);
        var c = check(b, args[1], null);
        if (a.ty.data == .vector and floats) { // #min / #max 也接向量（逐个分量，另一边是标量时广播）
            c = broadcast(b, c, a.ty);
        } else if (c.ty.data == .vector and floats) {
            a = broadcast(b, a, c.ty);
        }
        if (!unify(b, &a, &c, s)) return error_expr(b, s);
        if (a.ty.is_untyped()) {
            rep(b, "S006", s, $"give one of the literals a type before '#{name}': '{n_text(b, args[0].span)} as i32'");
            return error_expr(b, s);
        }
        const et = if (floats) types.scalar_of(a.ty) else a.ty; // #checked_* 给 ?T，只接标量
        if (!et.is_int() and !(floats and et.is_float())) {
            const what = if (floats) "numbers" else "integers";
            rep(b, "S002", s, $"'#{name}' takes {what}, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        if (floats) return intrinsic(b, a.ty, s, if (name == "min") .min else .max, &.{ a, c });
        const op: hir.Intr = if (name == "checked_add") .checked_add else if (name == "checked_sub") .checked_sub else .checked_mul;
        return intrinsic(b, tt.optional(a.ty), s, op, &.{ a, c });
    }
    if (name == "ctz" or name == "clz" or name == "pop_count") { // 结果是 u32
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = int_arg(b, name, args[0]) orelse return error_expr(b, s);
        const op: hir.Intr = if (name == "ctz") .ctz else if (name == "clz") .clz else .pop_count;
        return intrinsic(b, tt.int_t(32, false, false), s, op, &.{a});
    }
    if (name == "abs") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.is_untyped()) {
            rep(b, "S006", args[0].span, $"give the literal a type before '#abs'");
            return error_expr(b, s);
        }
        if (!types.scalar_of(a.ty).is_numeric()) {
            rep(b, "S002", args[0].span, $"'#abs' takes a number, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, a.ty, s, .abs, &.{a});
    }
    if (float_fn(name)) |ff| return float_math(b, n, name, args, ff.op, ff.arity);
    if (name == "trunc" and args.len == 1) return float_math(b, n, name, args, .trunc, 1);
    if (name == "bit_reverse" or name == "byte_swap") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = int_arg(b, name, args[0]) orelse return error_expr(b, s);
        const bits = a.ty.data.int.bits;
        if (name == "byte_swap" and (bits % 8 != 0 or bits < 16)) {
            rep(b, "S002", args[0].span, $"'#byte_swap' takes whole bytes (16, 32, 64 bits …), found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, a.ty, s, if (name == "bit_reverse") .bit_reverse else .byte_swap, &.{a});
    }
    if (name == "deposit_bits" or name == "extract_bits" or name == "clmul") {
        // #deposit_bits(x, mask)：x 的低位依次放进 mask 置位的地方（pdep）；#extract_bits 反过来（pext）；#clmul(a, b)：无进位乘的低位
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const a = int_arg(b, name, args[0]) orelse return error_expr(b, s);
        const it = a.ty.data.int;
        if (name == "clmul" and it.is_signed) {
            rep(b, "S002", args[0].span, $"'#clmul' takes unsigned integers, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        if (name != "clmul" and (it.is_signed or (it.bits != 32 and it.bits != 64))) {
            rep(b, "S002", args[0].span, $"'#{name}' takes u32 or u64, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        const c = expr(b, args[1], a.ty);
        if (is_err(c.ty)) return error_expr(b, s);
        const op: hir.Intr = if (name == "clmul") .clmul else if (name == "deposit_bits") .deposit_bits else .extract_bits;
        return intrinsic(b, a.ty, s, op, &.{ a, c });
    }
    if (name == "rotl" or name == "rotr") { // 位数按 x 的位宽取模
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const a = int_arg(b, name, args[0]) orelse return error_expr(b, s);
        var c = check(b, args[1], null);
        if (c.ty.is_untyped()) {
            c = coerce(b, c, a.ty);
        } else if (c.ty.is_int()) {
            c = mk_at(b, a.ty, c.span, .{ .cast = .{ .kind = .int_resize, .value = c } });
        } else if (!is_err(c.ty)) {
            rep(b, "S002", args[1].span, $"the amount of '#{name}' is an integer, found {tname(b, c.ty)}");
        }
        if (is_err(c.ty)) return error_expr(b, s);
        return intrinsic(b, a.ty, s, if (name == "rotl") .rotl else .rotr, &.{ a, c });
    }
    if (name == "embed_file") { // #embed_file("路径")：文件的内容当字符串常量（相对这个 .bsl 所在的文件夹）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const pe = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
        if (is_err(pe.ty)) return error_expr(b, s);
        if (pe.data != .str) {
            rep(b, "S019", args[0].span, $"the path must be known at compile time");
            return error_expr(b, s);
        }
        const rel = pe.data.str;
        const absolute = rel.len != 0 and (rel[0] == '/' or rel[0] == '\\' or (rel.len > 1 and rel[1] == ':'));
        const path = if (absolute) rel else fmt.alloc_print(b.al(), $"{dir_of(b.x.c.src().path)}{rel}").!;
        const text = io.read_file(io.blocking(), b.al(), path) catch |e| {
            rep(b, "S004", args[0].span, $"cannot read '{path}': {#error_name(e)}");
            return error_expr(b, s);
        };
        return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = text });
    }
    if (name == "trunc" and args.len == 2) { // #trunc(T, x)：截掉高位，不查
        const t = resolve_type(b.x, args[0]);
        const a = check(b, args[1], null);
        if (is_err(t) or is_err(a.ty)) return error_expr(b, s);
        if (!t.is_int()) {
            rep(b, "S002", args[0].span, $"'#trunc' makes an integer type, found {tname(b, t)}");
            return error_expr(b, s);
        }
        if (a.data == .int and a.ty.is_untyped()) return mk(b, t, s, .{ .int = wrap_int(a.data.int, t) });
        if (!a.ty.is_int() or a.ty.data.int.bits < t.data.int.bits) {
            if (a.ty.is_int()) {
                rep(b, "S002", args[1].span, $"'#trunc' makes an integer narrower; {tname(b, a.ty)} is already narrower than {tname(b, t)} (widen with 'as')");
            } else {
                rep(b, "S002", args[1].span, $"'#trunc' takes an integer, found {tname(b, a.ty)}");
            }
            return error_expr(b, s);
        }
        return mk(b, t, s, .{ .cast = .{ .kind = .int_resize, .value = a } });
    }
    if (name == "int_from_ptr") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#int_from_ptr' takes a pointer, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.usize_t(), s, .int_from_ptr, &.{a});
    }
    if (name == "ptr_from_int") {
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        const a = expr(b, args[1], tt.usize_t());
        if (is_err(t) or is_err(a.ty)) return error_expr(b, s);
        if (t.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#ptr_from_int' makes a pointer type, found {tname(b, t)}");
            return error_expr(b, s);
        }
        return intrinsic(b, t, s, .ptr_from_int, &.{a});
    }
    if (name == "bit_cast") { // 按位重新解释：大小要一样
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.x, args[0]);
        const a = check(b, args[1], null);
        if (is_err(t) or is_err(a.ty)) return error_expr(b, s);
        if (a.ty.is_untyped()) {
            rep(b, "S006", args[1].span, $"give the literal a type before #bit_cast: '{n_text(b, args[1].span)} as u32'");
            return error_expr(b, s);
        }
        if (types.comptime_only(t) or types.comptime_only(a.ty) or t.data == .void_ or t.data == .noreturn) {
            rep(b, "S012", s, $"#bit_cast needs types with a known size, found {tname(b, a.ty)} → {tname(b, t)}");
            return error_expr(b, s);
        }
        const from = types.type_size(a.ty);
        const to = types.type_size(t);
        if (from != to) {
            rep(b, "S012", s, $"#bit_cast needs the same size: {tname(b, a.ty)} is {from} bytes, {tname(b, t)} is {to}");
            return error_expr(b, s);
        }
        if (a.ty == t) return a;
        return intrinsic(b, t, s, .bit_cast, &.{a});
    }
    if (builtin2(b, n, name, args, expected)) |v| return v; // 原子、提示、类型自省、#compile_error ……
    if (vector_builtin(b, n, name, args)) |v| return v; // #splat / #load / #shuffle / #reduce_* ……
    return todo_why(b, s, fmt.alloc_print(b.al(), $"#{name}").!); // 别的内建：一组组补
}

// 浮点的数学函数：名字 → 内建、几个参数
const FloatFn = struct { name: []const u8, op: hir.Intr, arity: u32 };

fn float_fn(name: []const u8) ?FloatFn {
    const table = [_]FloatFn{
        .{ .name = "sqrt", .op = .sqrt, .arity = 1 },   .{ .name = "floor", .op = .floor, .arity = 1 }, .{ .name = "ceil", .op = .ceil, .arity = 1 },
        .{ .name = "round", .op = .round, .arity = 1 }, .{ .name = "fma", .op = .fma, .arity = 3 },     .{ .name = "sin", .op = .sin, .arity = 1 },
        .{ .name = "cos", .op = .cos, .arity = 1 },     .{ .name = "tan", .op = .tan, .arity = 1 },     .{ .name = "asin", .op = .asin, .arity = 1 },
        .{ .name = "acos", .op = .acos, .arity = 1 },   .{ .name = "atan", .op = .atan, .arity = 1 },   .{ .name = "atan2", .op = .atan2, .arity = 2 },
        .{ .name = "exp", .op = .exp, .arity = 1 },     .{ .name = "exp2", .op = .exp2, .arity = 1 },   .{ .name = "log", .op = .log, .arity = 1 },
        .{ .name = "log2", .op = .log2, .arity = 1 },   .{ .name = "log10", .op = .log10, .arity = 1 }, .{ .name = "pow", .op = .pow, .arity = 2 },
    };
    for (table) |e| {
        if (e.name == name) return e;
    }
    return null;
}

// 浮点的数学函数：第一个参数定类型（字面量当 f64），后面的落到它上面
fn float_math(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node, op: hir.Intr, arity: u32) *hir.Expr {
    const s = n.span;
    if (!takes(b, n, name, args.len, arity)) return error_expr(b, s);
    var xs: List(*hir.Expr) = .{};
    var ft: ?*Type = null;
    for (args) |arg| {
        var x = check(b, arg, ft);
        if (is_err(x.ty)) return error_expr(b, s);
        if (ft == null) {
            if (x.ty.data == .untyped_float or x.ty.data == .untyped_int) x = coerce(b, x, b.tt().f64_t);
            if (!types.scalar_of(x.ty).is_float()) {
                rep(b, "S002", arg.span, $"'#{name}' takes a float, found {tname(b, x.ty)} (convert with 'as f64')");
                return error_expr(b, s);
            }
            ft = x.ty;
        }
        x = if (ft.?.data == .vector) broadcast(b, x, ft.?) else coerce(b, x, ft.?); // 向量：逐个分量，标量广播
        if (is_err(x.ty)) return error_expr(b, s);
        xs.push(b.al(), x).!;
    }
    return intrinsic(b, ft.?, s, op, xs.to_owned_slice(b.al()).!);
}

// path 所在的目录（带结尾的 /）；没有目录是 ""
fn dir_of(path: []const u8) []const u8 {
    var cut: usize = 0;
    for (path, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') cut = i + 1;
    }
    return path[0..cut];
}

fn takes(b: *Body, n: *ast.Node, name: []const u8, got: usize, want: usize) bool {
    if (got == want) return true;
    const word = if (want == 1) "argument" else "arguments";
    rep(b, "S010", n.span, $"'#{name}' takes {want} {word}, got {got}");
    return false;
}

// 位运算一类内建的整数实参
fn int_arg(b: *Body, name: []const u8, n: *ast.Node) ?*hir.Expr {
    const e = check(b, n, null);
    if (is_err(e.ty)) return null;
    if (e.ty.is_untyped()) {
        rep(b, "S006", n.span, $"give the literal a type before '#{name}': '{n_text(b, n.span)} as u32'");
        return null;
    }
    if (!e.ty.is_int()) {
        rep(b, "S002", n.span, $"'#{name}' takes an integer, found {tname(b, e.ty)}");
        return null;
    }
    return e;
}

// #zero(T)：全 0 的值（结构体、数组、联合这些是那一步）
fn zero_value(b: *Body, t: *Type, s: ast.Span) *hir.Expr {
    switch (t.data) {
        .error_ => return error_expr(b, s),
        .int => return mk(b, t, s, .{ .int = 0 }),
        .float => return mk(b, t, s, .{ .float = 0 }),
        .bool_ => return mk(b, t, s, .{ .bool_ = false }),
        .optional => return mk(b, t, s, .opt_none),
        .enum_ => |et| {
            for (et.members.items) |m| {
                if (m.value == 0) return mk(b, t, s, .{ .int = 0 });
            }
            rep(b, "S002", s, $"#zero({tname(b, t)}): the enum has no member with the value 0");
            return error_expr(b, s);
        },
        .struct_ => |si| {
            if (si.backing != null) return todo(b, s); // packed struct：那一步
            const fs = mem.alloc(b.al(), *hir.Expr, si.fields.items.len).!;
            for (si.fields.items, 0..) |f, i| {
                fs[i] = zero_value(b, f.ty, s);
                if (is_err(fs[i].ty)) return fs[i];
            }
            return mk(b, t, s, .{ .struct_init = fs });
        },
        .array => |at| {
            const es = mem.alloc(b.al(), *hir.Expr, at.len as usize).!;
            for (es) |*e| {
                e.* = zero_value(b, at.elem, s);
                if (is_err(e.*.ty)) return e.*;
            }
            return mk(b, t, s, .{ .array_init = es });
        },
        .vector => |v| {
            const z = zero_value(b, v.elem, s);
            return if (is_err(z.ty)) z else splat_value(b, z, t, s);
        },
        .void_ => return mk(b, b.tt().void_t, s, .undef), // void 只有一个值（按编译档选成 void 的字段：#zero(Owner)）
        else => {
            rep(b, "S002", s, $"#zero({tname(b, t)}): all zero bits isn't a valid value of this type (pointers, slices, unions and functions)");
            return error_expr(b, s);
        },
    }
}

// builtin.Src{ .file, .line, .func }：这个位置和正在查的函数
fn src_value(b: *Body, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    const str = tt.slice(tt.u8_t(), true);
    const u = b.x.c.src();
    var line: u32 = 1;
    for (u.text[0..#min(s.begin as usize, u.text.len)]) |ch| {
        if (ch == '\n') line += 1;
    }
    const func: []const u8 = if (b.func) |f| f.display else "";
    var fields: List(*hir.Expr) = .{};
    fields.push(b.al(), mk(b, str, s, .{ .str = u.path })).!;
    fields.push(b.al(), mk(b, tt.int_t(32, false, false), s, .{ .int = line as i512 })).!;
    fields.push(b.al(), mk(b, str, s, .{ .str = func })).!;
    return mk(b, tt.src_t(), s, .{ .struct_init = fields.to_owned_slice(b.al()).! });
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
fn calls_function(e: *hir.Expr) bool {
    if (e.data == .call or e.data == .call_value or e.data == .iface_call) return true;
    var found = false;
    hir.each_child(e) |c| {
        found = found or calls_function(c);
    }
    return found;
}

// 编译期知道的整数：常量、读没定类型 / 不可改的常量全局变量、整数之间的转换
fn const_int(e: *const hir.Expr) ?i512 {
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
fn ct_known(e: *hir.Expr) *hir.Expr {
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
fn ct_eval(b: *Body, e: *hir.Expr, at: Span, quiet: bool) ?*hir.Expr {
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

// 不写 comptime 也在编译期算的（全局常量的初值、数组的长度、默认值）：常量和它们不调函数算出来的折成常量；算不了给 null，不报错
fn fold(b: *Body, e: *hir.Expr, at: ast.Span) ?*hir.Expr {
    if (is_constant(e)) return e;
    if (is_err(e.ty) or calls_function(e)) return null;
    return ct_eval(b, e, b.at(at), true);
}

// 编译期就知道的值折成常量（常量、初值是常量的 const 局部变量、常量的全局、它们不调函数算出来的）；不知道的原样返回，不报错
fn ct_value(b: *Body, e: *hir.Expr) *hir.Expr {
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
fn mark_used_in(b: *Body, n: *ast.Node) void {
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

// ---------------------------------------------------------------- switch（syntax.md 第 7、11 节）

// switch 当值：结果放进隐藏的局部变量（有期望的类型就是它，没有就按第一个给值的分支）
fn switch_value(b: *Body, n: *ast.Node, sw: ast.Switch, expected: ?*Type) *hir.Expr {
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

fn addr_of(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (e.data == .local) e.data.local.used = true;
    return mk(b, b.tt().pointer(e.ty, !is_mutable(e), false, false), span, .{ .addr_of = e });
}

fn usize_const(b: *Body, v: i512, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().usize_t(), span, .{ .int = v });
}

// for (xs, 0..) |x, i| body 拆成：
//   { const __n = xs.len; var __i: usize = 0; while (__i < __n) : (__i +%= 1) { const x = xs[__i]; const i = 0 + __i; body } }
// 只有一个区间时下标就是区间的类型：for (lo..hi) |k| → { var __k = lo; const __hi = hi; while (__k < __hi) : (__k +%= 1) { const k = __k; body } }
fn for_loop(b: *Body, n: *ast.Node, f: *ast.For) ?*hir.Stmt {
    if (f.is_inline or f.is_await or f.attrs.len != 0) {
        mark_todo(b); // inline for、for await、循环的属性：那一步
        return null;
    }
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
                if (f.operands.len == 1 and base.named() != null) {
                    mark_todo(b); // 迭代器、有 iter() 的容器、生成器：那一步
                    return null;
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

// ---------------------------------------------------------------- 字面量：结构体、联合、数组（syntax.md 第 5、7、8 节）

// .{ … }：要的类型定了它是什么；没有要的类型的是元组、编译器造的结构体
fn anon_init(b: *Body, n: *ast.Node, items: []ast.InitItem, expected: ?*Type) *hir.Expr {
    const t = expected orelse return anon_literal(b, n, items);
    if (is_err(t)) return error_expr(b, n.span);
    if (t.is_untyped()) return anon_literal(b, n, items);
    return init_value(b, n, t, items);
}

// T{ … } / [_]T{ … }
fn typed_init(b: *Body, n: *ast.Node, ti: ast.TypedInit) *hir.Expr {
    var t: *Type = undefined;
    if (ti.ty.data == .array_type and ti.ty.data.array_type.len.data == .ident and ti.ty.data.array_type.len.data.ident == "_") {
        const elem = resolve_type(b.x, ti.ty.data.array_type.elem); // [_]T{ … }：长度是元素的个数
        t = if (is_err(elem)) elem else b.tt().array(elem, ti.items.len as u64);
    } else {
        t = resolve_type(b.x, ti.ty);
    }
    if (is_err(t)) return error_expr(b, n.span);
    return init_value(b, n, t, ti.items);
}

fn init_value(b: *Body, n: *ast.Node, t: *Type, items: []ast.InitItem) *hir.Expr {
    const tt = b.tt();
    switch (t.data) {
        .union_ => |ut| {
            // Shape{ .circle = 2 }：一个变体和它的载荷
            if (items.len != 1 or items[0].name.len == 0) {
                rep(b, "S002", n.span, $"a union is initialized with one variant: '{ut.named.display}{{ .name = … }}'");
                return error_expr(b, n.span);
            }
            const it = items[0];
            const i = ut.variant_index(it.name) orelse {
                rep(b, "S012", it.name_span, $"'{ut.named.display}' has no variant '{it.name}'");
                return error_expr(b, n.span);
            };
            const pt = ut.variants.items[i].payload;
            if (pt.data == .void_) {
                rep(b, "S002", it.name_span, $"'.{it.name}' carries no value; write '.{it.name}'");
                return error_expr(b, n.span);
            }
            const v = it.value orelse return todo(b, n.span);
            return mk(b, t, n.span, .{ .union_init = .{ .variant = i as u32, .payload = expr(b, v, pt) } });
        },
        .optional => |elem| { // 期望 ?T / E!T：按 T 查再包上
            if (elem.data == .pointer) return todo(b, n.span);
            return coerce(b, init_value(b, n, elem, items), t);
        },
        .error_union => |eu| return coerce(b, init_value(b, n, eu.payload, items), t),
        .struct_ => |si| {
            if (si.shape == .tuple) return tuple_init(b, n, t, si, items);
            if (si.backing != null or (t.named() != null and t.named().?.attrs.len != 0)) return todo(b, n.span); // packed struct、带属性的：那一步
            return struct_init(b, n, t, si, items);
        },
        .array => |arr| {
            var elems: List(*hir.Expr) = .{};
            for (items) |it| {
                if (it.name.len != 0 or it.spread) {
                    rep(b, "S002", it.name_span, $"an array is initialized by position: '.{{ 1, 2, 3 }}'");
                    return error_expr(b, n.span);
                }
                const v = it.value orelse return todo(b, n.span);
                elems.push(b.al(), expr(b, v, arr.elem)).!;
            }
            if (elems.items.len != arr.len) {
                rep(b, "S002", n.span, $"{tname(b, t)} needs {arr.len} elements, got {elems.items.len}");
                return error_expr(b, n.span);
            }
            return mk(b, t, n.span, .{ .array_init = elems.to_owned_slice(b.al()).! });
        },
        .vector => |v| { // 向量、矩阵按列主序写（一列一列，和内存里的样子一样）
            const elems = mem.alloc(b.al(), *hir.Expr, items.len).!;
            for (items, 0..) |it, i| {
                if (it.name.len != 0 or it.spread) {
                    rep(b, "S002", it.name_span, $"a vector is initialized by position: '.{{ 1, 2, 3 }}'");
                    return error_expr(b, n.span);
                }
                elems[i] = expr(b, it.value.?, v.elem);
            }
            if (elems.len != v.len) {
                rep(b, "S002", n.span, $"{tname(b, t)} needs {v.len} elements, got {elems.len}");
                return error_expr(b, n.span);
            }
            return mk(b, t, n.span, .{ .array_init = elems });
        },
        .enum_ => return todo(b, n.span), // 位标志：那一步
        else => {
            _ = tt;
            rep(b, "S002", n.span, $"'.{{ … }}' can't initialize {tname(b, t)}");
            return error_expr(b, n.span);
        },
    }
}

fn struct_init(b: *Body, n: *ast.Node, t: *Type, si: *types.StructInfo, items0: []ast.InitItem) *hir.Expr {
    const nd = t.named().?;
    const items = shorthand(b, items0);
    const fields = mem.alloc(b.al(), ?*hir.Expr, si.fields.items.len).!;
    for (fields) |*f| f.* = null;
    const pre = new_block(b, n.span);
    var base: ?*hir.Expr = null; // ..x：没写的字段照它的（它先算，存进隐藏变量）
    var const_base: ?[]*hir.Expr = null; // x 是常量结构体：直接拿它的字段（全局变量的初值要合成一个常量）
    var had_spread = false;
    for (items, 0..) |it, k| {
        if (it.spread) {
            had_spread = true;
            if (k != 0) rep(b, "S002", it.name_span, $"'..x' goes first in the literal");
            const v = check(b, it.value.?, null);
            if (is_err(v.ty)) continue;
            if (v.ty != t) {
                rep(b, "S002", it.value.?.span, $"'..x' must be the same type as the literal ({tname(b, t)}), found {tname(b, v.ty)}");
                continue;
            }
            const known = ct_known(v);
            if (known.data == .struct_init and is_constant(known)) const_base = known.data.struct_init;
            if (base == null and const_base == null) base = hoist(b, v, pre, "__base");
            continue;
        }
        const value = it.value orelse return todo(b, n.span);
        if (it.name.len == 0) {
            rep(b, "S002", value.span, $"'{nd.display}' is initialized by field name: '.{{ .x = … }}'");
            return error_expr(b, n.span);
        }
        const i = si.field_index(it.name) orelse {
            rep(b, "S012", it.name_span, $"'{nd.display}' has no field '{it.name}'");
            continue;
        };
        if (fields[i] != null) {
            rep(b, "S003", it.name_span, $"field '{it.name}' is initialized twice");
            continue;
        }
        var ft = si.fields.items[i].ty;
        if (t == b.tt().struct_field_t() and i == 2) { // #StructField 的 .default：.type 检查时就知道的话按它查
            if (fields[1]) |f1| {
                if (f1.data == .type_value) ft = f1.data.type_value;
            }
        }
        fields[i] = expr(b, value, ft);
    }
    var out: List(*hir.Expr) = .{};
    const decl_fields: []ast.FieldDecl = if (nd.decl) |d| d.data.container_type.fields else &.{};
    for (fields, 0..) |f, i| {
        if (f) |v| {
            out.push(b.al(), v).!;
            continue;
        }
        if (const_base) |cb| {
            if (i < cb.len) {
                out.push(b.al(), cb[i]).!;
                continue;
            }
        }
        if (base) |x| {
            out.push(b.al(), mk(b, si.fields.items[i].ty, n.span, .{ .field = .{ .base = x, .index = i as u32 } })).!;
            continue;
        }
        if (si.fields.items[i].default) |d| {
            out.push(b.al(), d).!;
            continue;
        }
        if (i < decl_fields.len and decl_fields[i].value != null) return todo(b, n.span); // 默认值还没移植完（带属性、模板里的）
        if (!had_spread) rep(b, "S002", n.span, $"missing field '{si.fields.items[i].name}' of '{nd.display}'");
        out.push(b.al(), error_expr(b, n.span)).!;
    }
    return with_pre(b, pre, mk(b, t, n.span, .{ .struct_init = out.to_owned_slice(b.al()).! }), n.span);
}

// .{ .x }：字段同名的简写（语法上是枚举字面量的元组）换成 .{ .x = x }
fn shorthand(b: *Body, items: []ast.InitItem) []ast.InitItem {
    const out = mem.dupe(b.al(), ast.InitItem, items).!;
    for (out) |*it| {
        if (it.name.len != 0 or it.spread) continue;
        const v = it.value orelse continue;
        if (v.data != .enum_lit) continue;
        const name = v.data.enum_lit;
        const span = ast.Span{ .begin = v.span.end - (name.len as u32), .end = v.span.end };
        const id = mem.create(b.al(), ast.Node).!;
        id.* = .{ .span, .data = .{ .ident = name } };
        it.* = .{ .name, .name_span = span, .value = id };
    }
    return out;
}

// 不是位置（调了函数这些）的值先存进 pre 里的隐藏变量：只算一次
fn hoist(b: *Body, e: *hir.Expr, pre: *hir.Block, name: []const u8) *hir.Expr {
    if (e.data == .local or e.data == .global or is_constant(e)) return e;
    const h = hidden_local(b, name, e.ty, n_span(b, e));
    pre.stmts.push(b.al(), var_stmt(b, n_span(b, e), h, e)).!;
    return local_ref(b, h, n_span(b, e));
}

// 表达式的位置（字节范围；模块是这个函数的）
fn n_span(b: *Body, e: *hir.Expr) ast.Span {
    _ = b;
    return .{ .begin = e.span.begin, .end = e.span.end };
}

// 元组：按位置，个数要对上，元素按它的类型查
fn tuple_init(b: *Body, n: *ast.Node, t: *Type, si: *types.StructInfo, items: []ast.InitItem) *hir.Expr {
    for (items) |it| {
        if (it.name.len != 0 or it.spread) {
            rep(b, "S002", it.name_span, $"a tuple is initialized by position: '.{{ a, b }}'");
            return error_expr(b, n.span);
        }
    }
    if (items.len != si.fields.items.len) {
        rep(b, "S002", n.span, $"{tname(b, t)} has {si.fields.items.len} elements, the literal has {items.len}");
        return error_expr(b, n.span);
    }
    const elems = mem.alloc(b.al(), *hir.Expr, items.len).!;
    for (items, 0..) |it, i| elems[i] = expr(b, it.value.?, si.fields.items[i].ty);
    return mk(b, t, n.span, .{ .struct_init = elems });
}

// 没有期望的类型时的 .{ … }：都按位置是元组，都带名字（和空的 .{}）是编译器造的结构体；元素要自己有类型
fn anon_literal(b: *Body, n: *ast.Node, items0: []ast.InitItem) *hir.Expr {
    const items = shorthand(b, items0); // .{ .n, .id }：没有期望的类型时，单独的 .名字 不会是枚举字面量（它没有类型）
    const named = items.len == 0 or items[0].name.len != 0;
    var tys: List(*Type) = .{};
    var names: List([]const u8) = .{};
    var vals: List(*hir.Expr) = .{};
    var bad = false;
    for (items) |it| {
        if (it.spread) {
            rep(b, "S006", it.name_span, $"'..x' needs the literal's type: write 'T{{ ..x, … }}' or give the variable a type");
            bad = true;
            continue;
        }
        const value = it.value orelse return todo(b, n.span);
        if ((it.name.len == 0) == named) {
            rep(b, "S002", value.span, $"a struct literal names every field (or none: a tuple)");
            bad = true;
            continue;
        }
        if (named) {
            var dup = false;
            for (names.items) |x| dup = dup or x == it.name;
            if (dup) {
                rep(b, "S003", it.name_span, $"field '{it.name}' is given twice");
                bad = true;
                continue;
            }
        }
        const v = expr(b, value, null);
        if (is_err(v.ty)) {
            bad = true;
            continue;
        }
        if (v.ty.is_untyped() or v.ty.data == .void_ or v.ty.data == .noreturn) {
            const what = if (named) "give the field a type" else "give the tuple element a type";
            if (v.ty.is_untyped()) {
                const as_t = if (v.ty.data == .untyped_float) "f64" else "i32";
                rep(b, "S006", value.span, $"{what}: write '{n_text(b, value.span)} as {as_t}'");
            } else {
                rep(b, "S006", value.span, $"{what}");
            }
            bad = true;
            continue;
        }
        tys.push(b.al(), v.ty).!;
        names.push(b.al(), it.name).!;
        vals.push(b.al(), v).!;
    }
    if (bad) return error_expr(b, n.span);
    const elem_tys = tys.to_owned_slice(b.al()).!;
    const t = if (named) b.tt().anon_struct(names.to_owned_slice(b.al()).!, elem_tys) else b.tt().tuple(elem_tys);
    return mk(b, t, n.span, .{ .struct_init = vals.to_owned_slice(b.al()).! });
}

// ---------------------------------------------------------------- 可选和错误（syntax.md 第 9、10 节）

// 编译器自己加的局部变量（存一次的值）：不进作用域、不进调试信息
fn hidden_local(b: *Body, name: []const u8, ty: *Type, span: ast.Span) *hir.Local {
    const l = mem.create(b.al(), hir.Local).!;
    l.* = .{ .name, .ty, .span = b.at(span), .hidden = true };
    return l;
}

fn local_ref(b: *Body, l: *hir.Local, span: ast.Span) *hir.Expr {
    return mk(b, l.ty, span, .{ .local = l });
}

// 先跑一段语句再取值
fn stmt_expr(b: *Body, ty: *Type, span: ast.Span, body: *hir.Block, value: ?*hir.Expr) *hir.Expr {
    return mk(b, ty, span, .{ .stmt_expr = .{ .body, .value } });
}

fn var_stmt(b: *Body, span: ast.Span, l: *hir.Local, init: ?*hir.Expr) *hir.Stmt {
    return st(b, span, .{ .var_ = .{ .local = l, .init } });
}

// x.?：取可选的值，没有值就停（debug 档查）
fn unwrap(b: *Body, n: *ast.Node, base: *ast.Node) *hir.Expr {
    const o = check(b, base, null);
    if (o.ty.data != .optional) {
        if (!is_err(o.ty)) rep(b, "S002", n.span, $"'.?' needs an optional, found {tname(b, o.ty)}");
        return error_expr(b, n.span);
    }
    return mk(b, o.ty.data.optional, n.span, .{ .opt_value = .{ .opt = o } });
}

// x.!：取 E!T 的值，出错就停（所有档都查，先打错误返回追踪）
fn unwrap_error(b: *Body, n: *ast.Node, base: *ast.Node) *hir.Expr {
    const a = check(b, base, null);
    if (a.ty.data != .error_union) {
        if (!is_err(a.ty)) rep(b, "S002", n.span, $"'.!' needs an error union, found {tname(b, a.ty)}");
        return error_expr(b, n.span);
    }
    const eu = a.ty.data.error_union;
    const tt = b.tt();
    const tmp = hidden_local(b, "__res", a.ty, base.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, base.span, tmp, a)).!;
    const code = mk(b, eu.set, n.span, .{ .err_code = local_ref(b, tmp, base.span) });
    const name = mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .error_name = code });
    var args: List(*hir.Expr) = .{};
    args.push(b.al(), name).!;
    const stop = mk(b, tt.noreturn_t, n.span, .{ .intrinsic = .{ .op = .panic_error, .args = args.to_owned_slice(b.al()).! } });
    const is_e = mk(b, tt.bool_t, n.span, .{ .err_is_err = local_ref(b, tmp, base.span) });
    pre.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = is_e, .then = st(b, n.span, .{ .expr = stop }), .otherwise = null } })).!;
    if (eu.payload.data == .void_) return stmt_expr(b, tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
    return stmt_expr(b, eu.payload, n.span, pre, mk(b, eu.payload, n.span, .{ .err_value = local_ref(b, tmp, base.span) }));
}

fn body_ret(b: *Body) *Type {
    return b.func.?.ty.?.data.function.ret;
}

// try x：x 出错时把错误交给调用方（函数要返回 !T），不出错时是 x 的值
fn try_expr(b: *Body, n: *ast.Node, value: *ast.Node) *hir.Expr {
    if (value.data == .builtin_call and value.data.builtin_call.name == "fn_box") return todo(b, n.span);
    if (b.paste != null) return todo(b, n.span); // 贴进来的 inline fn 里的 try：写结果、跳出（那一步）
    const a = check(b, value, null);
    if (a.ty.data != .error_union) {
        if (!is_err(a.ty)) rep(b, "S002", n.span, $"'try' needs an error union, found {tname(b, a.ty)}");
        return error_expr(b, n.span);
    }
    const eu = a.ty.data.error_union;
    const tt = b.tt();
    const ret = body_ret(b);
    if (ret.data != .error_union and !is_err(ret)) rep(b, "S020", n.span, $"'try' passes the error on: the function must return an error union ('!T')");
    if (b.defer_depth > 0) rep(b, "S013", n.span, $"'try' can't leave a defer block");
    const tmp = hidden_local(b, "__res", a.ty, value.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, value.span, tmp, a)).!;
    if (ret.data == .error_union) {
        const fu = ret.data.error_union;
        const code = coerce(b, mk(b, eu.set, n.span, .{ .err_code = local_ref(b, tmp, value.span) }), fu.set);
        const up = new_block(b, n.span);
        up.stmts.push(b.al(), st(b, n.span, .{ .err_trace = false })).!;
        up.stmts.push(b.al(), st(b, n.span, .{ .return_ = .{ .value = mk(b, ret, n.span, .{ .err_wrap_err = code }), .path = .err } })).!;
        const is_e = mk(b, tt.bool_t, n.span, .{ .err_is_err = local_ref(b, tmp, value.span) });
        pre.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = is_e, .then = st(b, n.span, .{ .block = up }), .otherwise = null } })).!;
    }
    const v = if (eu.payload.data == .void_) mk(b, tt.void_t, n.span, .undef) else mk(b, eu.payload, n.span, .{ .err_value = local_ref(b, tmp, value.span) });
    return stmt_expr(b, eu.payload, n.span, pre, v);
}

// x orelse y / x catch y 的结果类型：一般是 x 的值的类型；x 是 []T、y 是 []const T 时是 []const T
fn peer_slice(b: *Body, payload: *Type, rhs: *hir.Expr) *Type {
    if (payload.data != .slice or rhs.ty.data != .slice) return payload;
    const ps = payload.data.slice;
    const rs = rhs.ty.data.slice;
    if (!ps.is_const and rs.is_const and rs.elem == ps.elem) return b.tt().slice_z(ps.elem, true, ps.zero_end and rs.zero_end);
    return payload;
}

// e catch b / e catch |err| b
fn catch_expr(b: *Body, n: *ast.Node, c: ast.Catch, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    const a = check(b, c.lhs, null);
    if (a.ty.data != .error_union) {
        if (!is_err(a.ty)) rep(b, "S002", c.op_span, $"'catch' needs an error union on the left, found {tname(b, a.ty)}");
        return error_expr(b, n.span);
    }
    const eu = a.ty.data.error_union;
    const tmp = hidden_local(b, "__res", a.ty, c.lhs.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, c.lhs.span, tmp, a)).!;
    const is_e = mk(b, tt.bool_t, n.span, .{ .err_is_err = local_ref(b, tmp, c.lhs.span) });
    const code = mk(b, eu.set, n.span, .{ .err_code = local_ref(b, tmp, c.lhs.span) });
    if (eu.payload.data == .void_) {
        const eb = if (c.capture) |cap| st(b, c.rhs.span, .{ .block = capture_body(b, c.rhs, cap, code) }) else branch(b, c.rhs);
        pre.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = is_e, .then = eb, .otherwise = null } })).!;
        return stmt_expr(b, tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
    }
    b.push_scope();
    const eb = new_block(b, c.rhs.span);
    if (c.capture) |cap| bind_capture(b, cap, code, eb);
    // x catch null、要的是 ?T 的地方：结果是 ?T
    const want_opt = expected != null and expected.?.data == .optional and expected.?.data.optional == eu.payload;
    const to_opt = eu.payload.data != .optional and (c.rhs.data == .null_lit or want_opt);
    const bv = check(b, c.rhs, if (to_opt) tt.optional(eu.payload) else eu.payload);
    const res_t = if (to_opt) tt.optional(eu.payload) else peer_slice(b, eu.payload, bv);
    var r = coerce(b, bv, res_t);
    b.pop_scope();
    if (eb.stmts.items.len != 0) r = mk_at(b, r.ty, r.span, .{ .stmt_expr = .{ .body = eb, .value = r } });
    const val = coerce(b, mk(b, eu.payload, n.span, .{ .err_value = local_ref(b, tmp, c.lhs.span) }), res_t);
    const res = mk(b, res_t, n.span, .{ .if_expr = .{ .cond = is_e, .then = r, .otherwise = val } });
    return stmt_expr(b, res_t, n.span, pre, res);
}

// a orelse b：a 没有值时是 b（b 可以是 return / continue 这类走不到后面的，也可以是同样的 ?T）；a 只算一次
fn orelse_expr(b: *Body, n: *ast.Node, bin: ast.Binary) *hir.Expr {
    const tt = b.tt();
    const a = check(b, bin.lhs, null);
    if (a.ty.data != .optional) {
        if (!is_err(a.ty)) rep(b, "S002", bin.op_span, $"'orelse' needs an optional on the left, found {tname(b, a.ty)}");
        return error_expr(b, n.span);
    }
    const ot = a.ty;
    const tmp = hidden_local(b, "__opt", ot, bin.lhs.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, bin.lhs.span, tmp, a)).!;
    var y = check(b, bin.rhs, ot.data.optional);
    const has = mk(b, tt.bool_t, n.span, .{ .opt_has = local_ref(b, tmp, bin.lhs.span) });
    var res: *hir.Expr = undefined;
    if (y.ty == ot) {
        res = mk(b, ot, n.span, .{ .if_expr = .{ .cond = has, .then = local_ref(b, tmp, bin.lhs.span), .otherwise = y } });
    } else {
        const res_t = peer_slice(b, ot.data.optional, y);
        y = coerce(b, y, res_t);
        const v = coerce(b, mk(b, ot.data.optional, n.span, .{ .opt_value = .{ .opt = local_ref(b, tmp, bin.lhs.span), .checked = false } }), res_t);
        res = mk(b, res_t, n.span, .{ .if_expr = .{ .cond = has, .then = v, .otherwise = y } });
    }
    return stmt_expr(b, res.ty, n.span, pre, res);
}

// error.x
fn error_lit(b: *Body, n: *ast.Node, name: []const u8) *hir.Expr {
    if (!b.x.c.w.named_errors.put(b.al(), name).!) check_name(b.x.c, name, b.at(n.span), "error", false);
    return mk(b, b.tt().error_literal(name), n.span, .{ .error_const = name });
}

// return / break / continue / unreachable 当表达式（x orelse return null、catch break）：值是 noreturn
fn diverging(b: *Body, n: *ast.Node) *hir.Expr {
    const tt = b.tt();
    const blk = new_block(b, n.span);
    if (stmt(b, n)) |s| blk.stmts.push(b.al(), s).!;
    return stmt_expr(b, tt.noreturn_t, n.span, blk, mk(b, tt.noreturn_t, n.span, .undef));
}

// 不带标签的块当值：走不到末尾的（x catch { log(); return; }）是 noreturn；带标签的是表达式那一步
fn block_value(b: *Body, n: *ast.Node, blk: ast.Block) *hir.Expr {
    if (blk.label.len != 0) return todo(b, n.span);
    const body = block(b, n, blk.stmts);
    const whole = hir.Stmt{ .span = b.at(n.span), .data = .{ .block = body } };
    if (diverges(&whole)) return stmt_expr(b, b.tt().noreturn_t, n.span, body, mk(b, b.tt().noreturn_t, n.span, .undef));
    rep(b, "S002", n.span, $"a block used as a value needs a label: 'blk: {{ …; break :blk x; }}' (or must leave with return / break / continue)");
    return error_expr(b, n.span);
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
fn cond_capture(b: *Body, cond: *ast.Node, c: ?*ast.Capture, else_c: ?*ast.Capture, pre: *hir.Block, payload: *?*hir.Expr, err: *?*hir.Expr) ?*hir.Expr {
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
fn bind_capture(b: *Body, c: *ast.Capture, payload: ?*hir.Expr, into: *hir.Block) void {
    if (c.destructure) {
        mark_todo(b);
        return;
    }
    if (c.name == "_") return;
    const ok = payload != null and !is_err(payload.?.ty);
    const l = declare_local(b, c.name, c.span, if (ok) payload.?.ty else b.tt().error_t, false);
    if (ok) into.stmts.push(b.al(), var_stmt(b, c.span, l, payload)).!;
}

fn capture_body(b: *Body, body: *ast.Node, c: *ast.Capture, payload: ?*hir.Expr) *hir.Block {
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

// ---------------------------------------------------------------- 落地和统一

fn ptr_ok(from: types.PointerInfo, to: types.PointerInfo) bool {
    return from.elem == to.elem and from.many == to.many and (to.is_const or !from.is_const) and (from.zero_end or !to.zero_end);
}

fn slice_ok(from: types.SliceInfo, to: types.SliceInfo) bool {
    return from.elem == to.elem and (to.is_const or !from.is_const) and (from.zero_end or !to.zero_end);
}

// 只差 const（[]u8 → []const u8、*T → *const T）、表示一样：包在 ?、E! 里面也能直接转
fn const_only(from: *Type, to: *Type) bool {
    if (from.data == .slice and to.data == .slice) return slice_ok(from.data.slice, to.data.slice);
    if (from.data == .pointer and to.data == .pointer) return ptr_ok(from.data.pointer, to.data.pointer);
    return false;
}

// 错误集 → 装得下它的错误集
fn error_set_to(b: *Body, e: *hir.Expr, to: *Type, ts: *types.ErrorSetInfo) *hir.Expr {
    const fs = e.ty.data.error_set;
    if (fs.subset_of(ts)) return cast_to(b, e, to, .error_set);
    var missing: List(u8) = .{};
    defer missing.deinit(b.al());
    var n: u32 = 0;
    if (fs.any) {
        missing.append_slice(b.al(), "any error").!;
        n = 1;
    } else {
        for (fs.names) |name| {
            if (ts.has(name)) continue;
            if (n != 0) missing.append_slice(b.al(), ", ").!;
            missing.append_slice(b.al(), "error.").!;
            missing.append_slice(b.al(), name).!;
            n += 1;
        }
    }
    const verb = if (n == 1) "is" else "are";
    b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"{missing.items} {verb} not in {tname(b, to)}").!);
    return mk_at(b, b.tt().error_t, e.span, .undef);
}

// 不丢信息的整数加宽：同符号变宽；无符号到更宽的有符号
fn int_widens(from: *Type, to: *Type) bool {
    const f = from.data.int;
    const t = to.data.int;
    if (f.is_signed == t.is_signed) return t.bits >= f.bits;
    return !f.is_signed and t.is_signed and t.bits > f.bits;
}

// 整数能不能不丢精度地变成这种浮点（尾数位数）
fn int_fits_float(from: *Type, to: *Type) bool {
    const mant: u32 = if (to.data.float == 32) 24 else 53;
    const f = from.data.int;
    return (if (f.is_signed) f.bits - 1 else f.bits) <= mant;
}

// 没落地的常量（有符号）在不在整数类型的范围里
fn fits(v: i512, t: *const Type) bool {
    const i = t.data.int;
    if (i.bits >= 512) return if (i.is_signed) true else v >= 0;
    if (i.is_signed) {
        const half = (1 as i512) << ((i.bits - 1) as u9);
        return v >= -half and v < half;
    }
    return v >= 0 and v < (1 as i512) << (i.bits as u9);
}

fn mismatch(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    const from = e.ty;
    const hint = if (from.is_int() and to.is_int()) " (narrowing or changing the sign needs 'as')" else if (from.is_numeric() and to.is_numeric()) " (convert with 'as')" else "";
    b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"expected {tname(b, to)}, found {tname(b, from)}{hint}").!);
    return mk_at(b, b.tt().error_t, e.span, .undef);
}

fn cast_to(b: *Body, e: *hir.Expr, to: *Type, kind: hir.CastKind) *hir.Expr {
    return mk_at(b, to, e.span, .{ .cast = .{ .kind, .value = e } });
}

// 隐式的转换（syntax.md 第 2.2 节）：不丢信息的才行；不行时报 S002 / S007
fn coerce(b: *Body, e: *hir.Expr, to0: ?*Type) *hir.Expr {
    const to = to0 orelse return e;
    const from = e.ty;
    if (from == to or is_err(to) or is_err(from) or to.data == .anyval or from.data == .noreturn) return e;
    if ((from.distinct_name != null or to.distinct_name != null) and !from.is_untyped()) {
        b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"expected {tname(b, to)}, found {tname(b, from)}: a distinct type doesn't mix with others (convert with 'as')").!);
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    switch (to.data) {
        .error_set => |ts| {
            if (from.data == .error_set) return error_set_to(b, e, to, ts);
        },
        .error_union => |tu| {
            if (from.data == .error_union) {
                // E1!T → E2!T：值一样（或只差一个 const）、错误装得下
                const fu = from.data.error_union;
                if (fu.payload == tu.payload or const_only(fu.payload, tu.payload)) {
                    const c = coerce(b, mk_at(b, fu.set, e.span, .undef), tu.set); // 只为了照错误集的说法报
                    if (is_err(c.ty)) return c;
                    return cast_to(b, e, to, .error_set);
                }
                return mismatch(b, e, to);
            }
            if (from.data == .error_set) { // return error.x
                const c = coerce(b, e, tu.set);
                if (is_err(c.ty)) return c;
                return mk_at(b, to, e.span, .{ .err_wrap_err = c });
            }
            const inner = coerce(b, e, tu.payload); // T → E!T
            if (is_err(inner.ty)) return inner;
            return mk_at(b, to, e.span, .{ .err_wrap_ok = inner });
        },
        .optional => |elem| {
            if (from.data == .optional) { // ?*T → ?*const T、?[]u8 → ?[]const u8（表示一样）
                if (const_only(from.data.optional, elem)) return cast_to(b, e, to, .slice_to_const);
                return mismatch(b, e, to);
            }
            const inner = coerce(b, e, elem); // T → ?T：先落到 T 上再包
            if (is_err(inner.ty)) return inner;
            return mk_at(b, to, e.span, .{ .opt_wrap = inner });
        },
        else => {},
    }
    if (e.data == .str and to.data == .pointer and to.data.pointer.many and to.data.pointer.is_const and to.data.pointer.elem == b.tt().u8_t()) return cast_to(b, e, to, .slice_ptr);
    if (e.data == .str and to.data == .slice and to.data.slice.zero_end and to.data.slice.is_const and to.data.slice.elem == b.tt().u8_t()) return cast_to(b, e, to, .slice_to_const);
    if (from.data == .untyped_int) {
        if (e.data != .int) {
            mark_todo(b);
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
        const v = e.data.int;
        if (to.is_int()) {
            if (!fits(v, to)) {
                b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant {v} doesn't fit in {tname(b, to)}").!);
                return mk_at(b, b.tt().error_t, e.span, .{ .int = v });
            }
            return mk_at(b, to, e.span, .{ .int = v });
        }
        if (to.is_float()) return mk_at(b, to, e.span, .{ .float = v as f64 });
    }
    if (from.data == .untyped_float and to.is_float()) {
        if (e.data != .float) {
            mark_todo(b);
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
        return mk_at(b, to, e.span, .{ .float = e.data.float });
    }
    if (from.is_int()) {
        if (to.is_int() and int_widens(from, to)) return cast_to(b, e, to, .int_resize);
        if (to.is_float() and int_fits_float(from, to)) return cast_to(b, e, to, .int_to_float);
    }
    if (from.is_float() and to.is_float() and to.data.float > from.data.float) return cast_to(b, e, to, .float_resize);
    switch (from.data) {
        .pointer => |fp| {
            switch (to.data) {
                .pointer => |tp| {
                    if (tp.many and !fp.many and fp.elem.data == .array and fp.elem.data.array.elem == tp.elem and (tp.is_const or !fp.is_const)) return cast_to(b, e, to, .ptr_cast);
                    if (ptr_ok(fp, tp)) return cast_to(b, e, to, .slice_to_const);
                    if (!tp.many and !fp.many and tp.elem == b.tt().anyopaque() and (tp.is_const or !fp.is_const) and fp.elem.data != .function) return cast_to(b, e, to, .ptr_cast);
                },
                .slice => |ts| {
                    if (!fp.many and fp.elem.data == .array and fp.elem.data.array.elem == ts.elem and (ts.is_const or !fp.is_const)) return cast_to(b, e, to, .array_ptr_to_slice);
                },
                else => {},
            }
        },
        .slice => |fs| {
            if (to.data == .slice and slice_ok(fs, to.data.slice)) return cast_to(b, e, to, .slice_to_const);
        },
        else => {},
    }
    if (from.data == .error_set or from.data == .error_union or from.data == .optional or from.named() != null or from.data == .vector) {
        mark_todo(b); // 这些类型之间的转换：各自那一步
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    return mismatch(b, e, to);
}

// 二元运算两边落到同一个类型上（字面量跟着另一边；同符号的窄的加宽）
fn unify(b: *Body, x: **hir.Expr, y: **hir.Expr, op_span: ast.Span) bool {
    const ta = x.*.ty;
    const tb = y.*.ty;
    if (is_err(ta) or is_err(tb)) return false;
    if (ta == tb) return true;
    if (ta.data == .noreturn or tb.data == .noreturn) return true;
    if ((ta.distinct_name != null or tb.distinct_name != null) and !ta.is_untyped() and !tb.is_untyped()) {
        rep(b, "S002", op_span, $"this mixes {tname(b, ta)} and {tname(b, tb)} (a distinct type doesn't mix with others; convert one with 'as')");
        return false;
    }
    if (ta.data == .error_set and tb.data == .error_set) { // e == error.x：小的落到大的上
        const sa = ta.data.error_set;
        const sb = tb.data.error_set;
        if (sa.subset_of(sb) and !sb.subset_of(sa)) x.* = coerce(b, x.*, tb) else y.* = coerce(b, y.*, ta);
        return !is_err(x.*.ty) and !is_err(y.*.ty);
    }
    if (ta.is_untyped() and tb.is_untyped()) { // 一个整数一个小数：整数变小数
        if (ta.data == .untyped_int) {
            x.* = mk_at(b, b.tt().untyped_float_t, x.*.span, .{ .float = x.*.data.int as f64 });
        } else {
            y.* = mk_at(b, b.tt().untyped_float_t, y.*.span, .{ .float = y.*.data.int as f64 });
        }
        return true;
    }
    if (ta.is_untyped()) {
        x.* = coerce(b, x.*, tb);
        return !is_err(x.*.ty);
    }
    if (tb.is_untyped()) {
        y.* = coerce(b, y.*, ta);
        return !is_err(y.*.ty);
    }
    if (ta.data == .slice and tb.data == .slice and ta.data.slice.elem == tb.data.slice.elem) {
        if (ta.data.slice.is_const) y.* = coerce(b, y.*, ta) else x.* = coerce(b, x.*, tb);
        return true;
    }
    if (ta.data == .pointer and tb.data == .pointer) {
        const pa = ta.data.pointer;
        const pb = tb.data.pointer;
        if (pa.elem == pb.elem and pa.many == pb.many and pa.is_const != pb.is_const) {
            if (pa.is_const) y.* = coerce(b, y.*, ta) else x.* = coerce(b, x.*, tb);
            return !is_err(x.*.ty) and !is_err(y.*.ty);
        }
    }
    if (ta.is_int() and tb.is_int()) {
        if (ta.data.int.is_signed != tb.data.int.is_signed) {
            rep(b, "S008", op_span, $"signed and unsigned integers don't mix ({tname(b, ta)} and {tname(b, tb)}); convert one side with 'as'");
            return false;
        }
        if (ta.data.int.bits >= tb.data.int.bits) y.* = coerce(b, y.*, ta) else x.* = coerce(b, x.*, tb);
        return true;
    }
    if (ta.is_float() and tb.is_float()) {
        if (ta.data.float >= tb.data.float) y.* = coerce(b, y.*, ta) else x.* = coerce(b, x.*, tb);
        return true;
    }
    if (ta.data == .slice or tb.data == .slice or ta.data == .optional or tb.data == .optional) {
        mark_todo(b); // 切片和指向数组的指针、可选的指针：那一步
        return false;
    }
    rep(b, "S002", op_span, $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)}");
    return false;
}
