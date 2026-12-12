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

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap};
import ..syntax.ast;
import ..syntax.lexer.{Tok};
import .hir;
import .types;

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
    defer_depth: u32 = 0,
    todo: bool = false, // 碰到了还没移植的写法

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

// 还没移植的写法：整段记成没移植，给一个报过错的值（不连着报）
fn todo(b: *Body, span: ast.Span) *hir.Expr {
    b.todo = true;
    return error_expr(b, span);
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
    var b = Body{ .x = .{ .c, .owner = func.owner, .env = func.env, .self_t = func.self_t }, .func };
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
        b.todo = true;
    } else if (f.is_arrow) {
        const v = expr(&b, body, if (ret.data == .void_) null else ret);
        blk.stmts.push(c.al(), if (ret.data == .void_) st(&b, body.span, .{ .expr = v }) else make_return(&b, body.span, v)).!;
    } else {
        push_stmts(&b, blk, body.data.block.stmts);
    }
    func.body = blk;
    finish_body(&b, func, body.span, errors);
    func.todo = b.todo;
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
    switch (n.data) {
        .var_decl => |v| return local_var(b, n, v),
        .defer_stmt => |d| {
            if (d.capture != null) {
                b.todo = true;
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
            if (cond.data == .bool_) { // 条件编译期就知道：只查走得到的那支（不查的那支在表达式那一步移植）
                b.todo = true;
                return null;
            }
            const then = branch(b, i.then);
            const otherwise: ?*hir.Stmt = if (i.otherwise) |o| branch(b, o) else null;
            return st(b, n.span, .{ .if_ = .{ .cond, .then, .otherwise } });
        },
        .while_loop => |w| return while_loop(b, n, w),
        .return_expr => |value| return return_stmt(b, n, value),
        .break_expr => |br| {
            if (br.value != null) {
                b.todo = true;
                return null;
            }
            const l = find_loop(b, br.label, n.span, true) orelse return null;
            return st(b, n.span, .{ .break_ = .{ .target = l.w } });
        },
        .continue_expr => |cn| {
            if (cn.value != null) {
                b.todo = true;
                return null;
            }
            const l = find_loop(b, cn.label, n.span, false) orelse return null;
            return st(b, n.span, .{ .continue_ = l.w });
        },
        .unreachable_lit => return st(b, n.span, .unreachable_),
        .for_loop, .switch_expr, .comptime_expr, .yield_expr => {
            b.todo = true;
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
        b.todo = true; // 循环的属性：属性那一步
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
        b.todo = true;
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
        b.todo = true;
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
        b.todo = true; // 类型存进变量：类型函数那一步
        return null;
    }
    if (resource_type(ty)) {
        b.todo = true; // 资源的检查（S106 / S112）：资源那一步
        return null;
    }
    const l = declare_local(b, v.name, v.name_span, ty, !v.is_const);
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
        b.todo = true;
        return null;
    }
    if (a.lhs.data == .ident and a.lhs.data.ident == "_" and a.op == .eq) {
        var e = check(b, a.rhs, null);
        if (resource_type(e.ty)) {
            b.todo = true;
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
    if (a.op == .eq) return st(b, n.span, .{ .assign = .{ .lhs, .rhs = expr(b, a.rhs, lhs.ty) } });
    if (lhs.ty.named() != null or lhs.ty.data == .vector) {
        b.todo = true; // 运算符重载、向量的复合赋值
        return null;
    }
    const op = compound_op(a.op) orelse {
        b.todo = true;
        return null;
    };
    if (lhs.ty.data == .enum_ and lhs.ty.data.enum_.flags) {
        b.todo = true;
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

// 能不能赋值、取地址：局部变量、全局变量、字段、元素、解引用
fn is_place(e: *hir.Expr) bool {
    return switch (e.data) {
        .local, .global, .deref => true,
        .field => |f| is_place(f.base) or f.base.ty.data == .pointer,
        .index => |ix| ix.base.ty.data != .array or is_place(ix.base),
        else => false,
    };
}

fn is_mutable(e: *hir.Expr) bool {
    return switch (e.data) {
        .local => |l| l.is_mut,
        .global => |g| g.is_mut,
        .deref => |p| !p.ty.data.pointer.is_const,
        .field => |f| if (f.base.ty.data == .pointer) !f.base.ty.data.pointer.is_const else is_mutable(f.base),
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
        .ident => |name| return ident(b, n, name),
        .binary => |bin| return binary(b, n, bin, expected),
        .unary => |u| return unary(b, n, u, expected),
        .as_expr => |a| return as_expr(b, n, a),
        .call => |c| return call(b, n, c),
        .field => |f| return field(b, n, f),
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
        .typed_init => |ti| return typed_init(b, n, ti),
        .if_expr => |i| {
            if (i.capture != null or i.else_capture != null or i.otherwise == null) return todo(b, n.span);
            const cond = expr(b, i.cond, tt.bool_t);
            if (cond.data == .bool_) return todo(b, n.span);
            var x = check(b, i.then, expected);
            var y = check(b, i.otherwise.?, expected);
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
        else => return todo(b, n.span),
    }
}

// 整数字面量：原样（带 _ 和 0x / 0o / 0b）；最多 511 位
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

fn ident(b: *Body, n: *ast.Node, name: []const u8) *hir.Expr {
    if (b.find_local(name)) |l| {
        l.used = true;
        if (b.ct_values.get(l)) |v| return mk(b, v.ty, n.span, v.data); // 没定类型的局部常量：值，位置换成这里
        return mk(b, l.ty, n.span, .{ .local = l });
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
            .ty => todo(b, n.span), // 类型当值：类型函数那一步
        };
    }
    if (member_here(b.x, name)) |m| {
        if (m.kind == .type) return todo(b, n.span);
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
                    return todo(b, n.span); // 函数当值：*fn / Fn 那一步
                }
            },
            .type => return todo(b, n.span),
            .builtin_module, .module => rep(b, "S002", n.span, $"'{name}' is a module, not a value"),
            .alias => {},
        }
        return error_expr(b, n.span);
    }
    if (b.tt().builtin(name) != null) return todo(b, n.span);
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
            const i = et.member_index(name) orelse {
                rep(b, "S012", n.span, $"'{et.named.display}' has no member '{name}'");
                return error_expr(b, n.span);
            };
            return mk(b, t, n.span, .{ .int = et.members.items[i].value as i512 });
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
        if (x.ty.named() != null or y.ty.named() != null or x.ty.data == .vector or y.ty.data == .vector) return todo(b, n.span);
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
    if (x.ty.named() != null or x.ty.data == .vector or x.ty.data == .pointer) return todo(b, n.span); // 运算符重载、位标志、[*]T 挪、向量
    const wrap = op == .add_wrap or op == .sub_wrap or op == .mul_wrap;
    if (wrap and x.ty.data == .untyped_int and hint != null and hint.?.is_int()) x = coerce(b, x, hint.?);
    if (!x.ty.is_untyped() and !arith_ok(b, op, x.ty, bin.op_span)) return error_expr(b, n.span);
    var y = check(b, bin.rhs, if (x.ty.is_untyped()) hint else x.ty);
    if (y.ty.named() != null or y.ty.data == .vector) return todo(b, n.span);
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
    if (x.ty.named() != null or x.ty.data == .vector or x.ty.data == .optional) return todo(b, n.span);
    var y = check(b, bin.rhs, if (x.ty.is_untyped()) null else x.ty);
    if (y.ty.named() != null or y.ty.data == .vector or y.ty.data == .optional) return todo(b, n.span);
    if (!unify(b, &x, &y, bin.op_span)) return false_;
    const t = x.ty;
    if (t.data == .meta) return todo(b, n.span);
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
            if (e.ty.named() != null or e.ty.data == .vector) return todo(b, n.span);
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
            if (e.ty.named() != null or e.ty.data == .vector) return todo(b, n.span);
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
            const e = check(b, u.operand, null);
            if (is_err(e.ty)) return e;
            if (!is_place(e)) return todo(b, n.span); // 临时值的地址（&.{ … }）：那一步
            if (e.data == .local) e.data.local.used = true;
            return mk(b, tt.pointer(e.ty, !is_mutable(e), false, false), n.span, .{ .addr_of = e });
        },
        else => return todo(b, n.span),
    }
}

fn as_expr(b: *Body, n: *ast.Node, a: ast.AsExpr) *hir.Expr {
    const to = resolve_type(b.x, a.ty);
    const numeric = to.is_numeric();
    const e = check(b, a.value, if (numeric and a.value.data != .if_expr and a.value.data != .switch_expr) to else null);
    const from = e.ty;
    if (is_err(to) or is_err(from)) return error_expr(b, n.span);
    if (from == to) return e;
    if (to.data == .interface_ or from.data == .vector or to.data == .vector) return todo(b, n.span);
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

// ---------------------------------------------------------------- 调用、字段、下标

fn call(b: *Body, n: *ast.Node, c: ast.Call) *hir.Expr {
    if (c.trailing != null) return todo(b, n.span);
    switch (c.callee.data) {
        .ident => |name| {
            if (b.find_local(name) != null or bound(b.x, name) != null) return todo(b, n.span); // 调一个值：Fn / *fn 那一步
            const s = lookup(b.x.c, name, b.at(c.callee.span)) orelse return todo(b, n.span); // 内建的类型转换这些
            if (s.kind == .global) resolve(b.x.c, s);
            if (s.kind != .fn_) return todo(b, n.span);
            resolve(b.x.c, s);
            if (s.generic) return todo(b, n.span);
            const func = s.func orelse return error_expr(b, n.span);
            return call_fn(b, n, func, null, c.args, 0);
        },
        .field => |f| {
            if (module_named(b.x, f.base)) |m| { // geo.area(…)
                const s = module_member(b.x, m, f.base, f.name, f.name_span, false) orelse return error_expr(b, n.span);
                if (s.kind != .fn_) return todo(b, n.span);
                if (s.generic) return todo(b, n.span);
                const func = s.func orelse return error_expr(b, n.span);
                return call_fn(b, n, func, null, c.args, 0);
            }
            if (as_type_name(b.x, f.base)) |t| { // Vec2.len(…)：类型上的函数，self 也要自己传
                if (t.named() == null) return todo(b, n.span);
                if (t.named().?.generic_fns.contains(f.name)) return todo(b, n.span);
                const func = method_of(b.x.c.w, t, f.name) orelse return todo(b, n.span);
                return call_fn(b, n, func, null, c.args, 0);
            }
            const base = check(b, f.base, null);
            if (is_err(base.ty)) return base;
            var t = base.ty;
            if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
            const nd = t.named() orelse return todo(b, n.span); // 内建类型上的方法（s.trim()）、接口、Fn 的字段
            if (nd.generic_fns.contains(f.name)) return todo(b, n.span);
            const func = method_of(b.x.c.w, t, f.name) orelse return todo(b, n.span);
            const sig = func.ty orelse return error_expr(b, n.span);
            if (sig.data.function.params.len == 0) return todo(b, n.span);
            const self_arg = self_value(b, base, sig.data.function.params[0], t, f.name_span) orelse return error_expr(b, n.span);
            return call_fn(b, n, func, self_arg, c.args, 1);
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
            b.todo = true;
            return null;
        }
        return coerce(b, base, self_t);
    }
    if (!is_place(base)) {
        b.todo = true; // 临时值上调要 *T 的方法：那一步
        return null;
    }
    if (!sp.is_const and !is_mutable(base)) {
        b.todo = true;
        return null;
    }
    _ = at;
    if (base.data == .local) base.data.local.used = true;
    return mk_at(b, self_t, base.span, .{ .addr_of = base });
}

// 调一个定了签名的函数：实参落到参数的类型上，少了的用默认值（默认值是表达式那一步，先记成没移植）
fn call_fn(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, args: []*ast.Node, first: usize) *hir.Expr {
    const sig = func.ty orelse return error_expr(b, n.span);
    const params = sig.data.function.params;
    if (func.comptime_only or func.variadic or func.decl.is_inline) return todo(b, n.span);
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
    if (given < params.len) return todo(b, n.span); // 默认值
    return mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = func, .args = out.to_owned_slice(b.al()).! } });
}

fn field(b: *Body, n: *ast.Node, f: ast.FieldExpr) *hir.Expr {
    if (f.name.len == 0) return error_expr(b, n.span); // 语法分析报过了
    if (f.opt) return todo(b, n.span);
    if (is_builtin_module(b.x, f.base)) return todo(b, n.span);
    if (module_named(b.x, f.base)) |m| { // geo.origin
        const s = module_member(b.x, m, f.base, f.name, f.name_span, false) orelse return error_expr(b, n.span);
        if (s.kind == .global) {
            const g = s.global orelse return error_expr(b, n.span);
            return global_ref(b, g, n.span);
        }
        return todo(b, n.span);
    }
    if (as_type_name(b.x, f.base) != null) return todo(b, n.span); // Color.red、T.capacity
    const base = check(b, f.base, null);
    if (is_err(base.ty)) return base;
    var t = base.ty;
    var via_ptr = false;
    if (t.data == .pointer and !t.data.pointer.many) {
        t = t.data.pointer.elem;
        via_ptr = true;
    }
    if (t.named()) |nd| {
        if (nd.attrs.len != 0) return todo(b, n.span); // 带属性的类型（@layout、@derive……）：属性那一步
    }
    switch (t.data) {
        .struct_ => |s| {
            if (s.backing != null) return todo(b, n.span); // packed struct 的位字段：那一步
            const i = s.field_index(f.name) orelse return todo(b, n.span); // 方法当值、找不到的报错在那一步
            const at = if (via_ptr) mk_at(b, t, base.span, .{ .deref = base }) else base;
            return mk(b, s.fields.items[i].ty, n.span, .{ .field = .{ .base = at, .index = i as u32 } });
        },
        .slice => {
            if (via_ptr) return todo(b, n.span);
            if (f.name == "len") return mk(b, b.tt().usize_t(), n.span, .{ .len = base });
            return todo(b, n.span);
        },
        .array => |arr| {
            if (f.name == "len") return mk(b, b.tt().usize_t(), n.span, .{ .int = arr.len as i512 });
            return todo(b, n.span);
        },
        else => return todo(b, n.span),
    }
}

fn index(b: *Body, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    if (ix.more.len != 0) return todo(b, n.span);
    const base = check(b, ix.base, null);
    if (is_err(base.ty)) return base;
    const elem: *Type = switch (base.ty.data) {
        .array => |a| a.elem,
        .slice => |s| s.elem,
        .pointer => |p| if (p.many) p.elem else return todo(b, n.span),
        else => return todo(b, n.span),
    };
    if (ix.index.data == .unary and ix.index.data.unary.op == .caret) return todo(b, n.span); // xs[^1]
    const i = expr(b, ix.index, b.tt().usize_t());
    return mk(b, elem, n.span, .{ .index = .{ .base, .index = i } });
}

// ---------------------------------------------------------------- 字面量：结构体、联合、数组（syntax.md 第 5、7、8 节）

// .{ … }：要的类型定了它是什么；没有要的类型的（元组、编译器造的结构体）是那一步
fn anon_init(b: *Body, n: *ast.Node, items: []ast.InitItem, expected: ?*Type) *hir.Expr {
    const t = expected orelse return todo(b, n.span);
    if (is_err(t)) return error_expr(b, n.span);
    if (t.is_untyped()) return todo(b, n.span);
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
            if (si.structural() or si.backing != null or (t.named() != null and t.named().?.attrs.len != 0)) return todo(b, n.span); // 元组、packed struct、带属性的：那一步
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
        .enum_, .vector => return todo(b, n.span), // 位标志、向量：那一步
        else => {
            _ = tt;
            rep(b, "S002", n.span, $"'.{{ … }}' can't initialize {tname(b, t)}");
            return error_expr(b, n.span);
        },
    }
}

fn struct_init(b: *Body, n: *ast.Node, t: *Type, si: *types.StructInfo, items: []ast.InitItem) *hir.Expr {
    const nd = t.named().?;
    const fields = mem.alloc(b.al(), ?*hir.Expr, si.fields.items.len).!;
    for (fields) |*f| f.* = null;
    for (items) |it0| {
        var it = it0;
        if (it.spread) return todo(b, n.span); // ..x：那一步
        if (it.name.len == 0) {
            // .{ .x }：字段同名的简写（语法上是枚举字面量的元组，按要的类型定）
            const v = it.value orelse return todo(b, n.span);
            if (v.data != .enum_lit) {
                rep(b, "S002", v.span, $"'{nd.display}' is initialized by field name: '.{{ .x = … }}'");
                return error_expr(b, n.span);
            }
            const name = v.data.enum_lit;
            const span = ast.Span{ .begin = v.span.end - (name.len as u32), .end = v.span.end };
            const id = mem.create(b.al(), ast.Node).!;
            id.* = .{ .span, .data = .{ .ident = name } };
            it = .{ .name, .name_span = span, .value = id };
        }
        const i = si.field_index(it.name) orelse {
            rep(b, "S012", it.name_span, $"'{nd.display}' has no field '{it.name}'");
            continue;
        };
        if (fields[i] != null) {
            rep(b, "S003", it.name_span, $"field '{it.name}' is initialized twice");
            continue;
        }
        const v = it.value orelse return todo(b, n.span);
        fields[i] = expr(b, v, si.fields.items[i].ty);
    }
    var out: List(*hir.Expr) = .{};
    const decl_fields = nd.decl.?.data.container_type.fields;
    for (fields, 0..) |f, i| {
        if (f) |v| {
            out.push(b.al(), v).!;
            continue;
        }
        if (i < decl_fields.len and decl_fields[i].value != null) return todo(b, n.span); // 字段的默认值：那一步
        rep(b, "S002", n.span, $"missing field '{si.fields.items[i].name}' of '{nd.display}'");
        out.push(b.al(), error_expr(b, n.span)).!;
    }
    return mk(b, t, n.span, .{ .struct_init = out.to_owned_slice(b.al()).! });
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
        b.todo = true;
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
            b.todo = true;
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
            b.todo = true;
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
        b.todo = true; // 这些类型之间的转换：各自那一步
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
        b.todo = true; // 切片和指向数组的指针、可选的指针：那一步
        return false;
    }
    rep(b, "S002", op_span, $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)}");
    return false;
}
