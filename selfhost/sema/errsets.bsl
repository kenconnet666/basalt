// 错误种类按函数推断（syntax.md 第 10.3 节），只用来核对“对错误的 switch”和文档注释的 @error。
// 默认是“任意”，认得出的来源才收窄：漏掉一个来源会让没有 else 的 switch 走到兜底的 panic。
// 函数体全部查完以后跑：返回值带不带错误要看类型，不能在语法树上猜。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap};
import .hir;

// 一处对任意错误的 switch，等函数体都查完再核对
pub const PendingSwitch = struct {
    func: *hir.Function,
    subject: *hir.Expr,
    handled: []const []const u8,
    has_else: bool,
    span: Span,
};

const Walk = struct {
    a: mem.Allocator,
    inits: HashMap(*hir.Local, *hir.Expr) = .{}, // 不可变局部变量的初值
    names: List([]const u8) = .{},
    seen: List(*hir.Function) = .{},
    // 有认不出的来源
    any: bool = false,
    // 正在扫的函数的返回值；函数里有认不出的出错出口时 hidden_exit
    returned: List(*hir.Expr) = .{},
    hidden_exit: bool = false,

    fn deinit(self: *Walk) void {
        self.inits.deinit(self.a);
        self.names.deinit(self.a);
        self.seen.deinit(self.a);
        self.returned.deinit(self.a);
    }

    fn block(self: *Walk, b: *hir.Block) void {
        for s in b.stmts.items { self.stmt(s); }
    }

    fn stmt(self: *Walk, s: *hir.Stmt) void {
        switch (s.data) {
            .expr, .yield_ => |e| self.expr(e),
            .var_ => |v| {
                if (v.init) |e| {
                    if (!v.local.is_mut) self.inits.put(self.a, v.local, e).!;
                    self.expr(e);
                }
            },
            .assign => |x| {
                self.expr(x.lhs);
                self.expr(x.rhs);
            },
            .compound_assign => |x| {
                self.expr(x.lhs);
                self.expr(x.rhs);
            },
            .block => |b| self.block(b),
            .if_ => |i| {
                self.expr(i.cond);
                self.stmt(i.then);
                if (i.otherwise) |o| self.stmt(o);
            },
            .while_ => |w| {
                if (w.cond) |c| self.expr(c);
                if (w.cont) |c| self.stmt(c);
                if (w.body) |b| self.stmt(b);
            },
            .return_ => |r| {
                if (r.value) |v| {
                    self.returned.push(self.a, v).!;
                    self.expr(v);
                }
            },
            .scope_exit => |x| self.stmt(x.action),
            .switch_ => |sw| {
                self.expr(sw.subject);
                for c in sw.cases {
                    if (c.body) |x| self.stmt(x);
                }
                if (sw.otherwise) |o| self.stmt(o);
            },
            .same_len => |l| {
                self.expr(l.a);
                self.expr(l.b);
            },
            .break_, .continue_, .unreachable_, .err_trace => {},
        }
    }

    fn expr(self: *Walk, e: *hir.Expr) void {
        if (e.data == .stmt_expr) self.block(e.data.stmt_expr.body);
        if (e.data == .expect) self.hidden_exit = true; // 测试断言失败时从这里带错误返回
        hir.each_child(e, |c| => self.expr(c));
    }

    // f 能返回哪些错误，并进 names
    fn function(self: *Walk, f: *hir.Function) void {
        if (self.any) return;
        for g in self.seen.items {
            if (g == f) return; // 递归：它的来源已经在算了
        }
        self.seen.push(self.a, f).!;
        if (f.is_extern or f.body == null or f.yields != null or f.promise != null) {
            self.any = true;
            return;
        }
        const mark = self.returned.items.len;
        const outer = self.hidden_exit;
        self.hidden_exit = false;
        self.block(f.body.!);
        if (self.hidden_exit) self.any = true;
        self.hidden_exit = outer;
        var i = mark;
        while (i < self.returned.items.len) : (i += 1) { self.result(self.returned.items[i]); }
        self.returned.items = self.returned.items[0..mark];
    }

    // 一个“值或错误”可能带着哪些错误
    fn result(self: *Walk, e: *hir.Expr) void {
        if (self.any) return;
        switch (e.data) {
            .err_wrap_ok, .undef => {},
            .err_wrap_err => |c| self.code(c),
            .call => |c| self.function(c.callee),
            .stmt_expr => |s| {
                if (s.value) |v| self.result(v) else self.any = true;
            },
            .if_expr => |i| {
                self.result(i.then);
                self.result(i.otherwise);
            },
            .cast => |c| self.result(c.value),
            .local => |l| {
                const init = self.inits.get(l);
                if (init != null and init != e) self.result(init) else self.any = true;
            },
            else => self.any = true,
        }
    }

    // 一个错误值可能是哪些错误
    fn code(self: *Walk, e: *hir.Expr) void {
        if (self.any) return;
        switch (e.data) {
            .error_const => |name| {
                if (!self.names.items.contains(name)) self.names.push(self.a, name).!;
            },
            .cast => |c| self.code(c.value),
            .err_code => |u| self.result(u),
            .stmt_expr => |s| {
                if (s.value) |v| self.code(v) else self.any = true;
            },
            .if_expr => |i| {
                self.code(i.then);
                self.code(i.otherwise);
            },
            .local => |l| {
                const init = self.inits.get(l);
                if (init != null and init != e) self.code(init) else self.any = true;
            },
            else => self.any = true,
        }
    }
};

// f 推得出的错误种类；推不出（有“任意”的来源）是 null
pub fn kinds_of(w: *World, f: *hir.Function) ?[]const []const u8 {
    var walk = Walk{ .a = w.a };
    defer walk.deinit();
    walk.function(f);
    if (walk.any) return null;
    return mem.dupe(w.a, []const u8, walk.names.items).!;
}

pub fn check_error_switches(w: *World) void {
    var reported: List(Span) = .{}; // 泛型的几个实例查到同一处时只报一次
    defer reported.deinit(w.a);
    for p in w.error_switches.items {
        var walk = Walk{ .a = w.a };
        defer walk.deinit();
        if (p.func.body) |body| walk.block(body); // 只为收局部变量的初值
        walk.returned.clear();
        walk.hidden_exit = false;
        walk.code(p.subject);
        var message: []const u8 = "";
        if (walk.any) {
            if (!p.has_else) message = "switch on any error needs an 'else' prong";
        } else {
            message = mismatch(w, p, walk.names.items);
        }
        if (message.len == 0) continue;
        var again = false;
        for s in reported.items { again = again or (s.begin == p.span.begin and s.unit == p.span.unit); }
        if (again) continue;
        reported.push(w.a, p.span).!;
        w.add(.error_, "S021", p.span, message);
    }
}

// 种类认得出时：漏了哪些、写了哪些不可能出现的
fn mismatch(w: *World, p: PendingSwitch, possible: []const []const u8) []const u8 {
    for name in p.handled {
        if (!possible.contains(name)) return fmt.alloc_print(w.a, $"'error.{name}' can't happen here").!;
    }
    if (p.has_else) return "";
    var missing: []const u8 = "";
    for name in possible {
        if (p.handled.contains(name)) continue;
        missing = if (missing.len == 0) fmt.alloc_print(w.a, $"error.{name}").! else fmt.alloc_print(w.a, $"{missing}, error.{name}").!;
    }
    return if (missing.len == 0) "" else fmt.alloc_print(w.a, $"switch doesn't handle {missing} (or add an 'else' prong)").!;
}
