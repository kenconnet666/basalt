// 错误种类按函数推断（syntax.md 第 10.3 节），只用来核对“对错误的 switch”和文档注释的 @error。
// 默认是“任意”，认得出的来源才收窄：漏掉一个来源会让没有 else 的 switch 走到兜底的 panic。
// 函数体全部查完以后跑：返回值带不带错误要看类型，不能在语法树上猜。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap, RawList, Set};
import basalt.syntax.ast;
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
    names: RawList([]const u8) = .{},
    seen: RawList(*hir.Function) = .{},
    // 有认不出的来源
    any: bool = false,
    // 正在扫的函数的返回值；函数里有认不出的出错出口时 hidden_exit
    returned: RawList(*hir.Expr) = .{},
    hidden_exit: bool = false,
    refs: ?*Set(*hir.Function) = null, // 不为空时顺手记下当值用到的函数（check_infallible）
    calls: ?*RawList(*hir.Function) = null, // 不为空时顺手记下错误会传出来的调用（return / try 到的）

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
            .expr => |e| self.expr(e),
            .var_ => |v| {
                if (v.init) |e| {
                    if (!v.local.is_mut) self.inits.put(self.a, v.local, e);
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
                    self.returned.push(self.a, v);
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
        if (self.refs) |r| { // 当值用到的函数（函数指针、Fn、接口表）：签名要和别处对得上
            switch (e.data) {
                .fn_ref => |f| _ = r.put(self.a, f),
                .make_closure => |c| _ = r.put(self.a, c.func),
                .make_iface => |m| {
                    for s in m.slots {
                        if (s) |f| _ = r.put(self.a, f);
                    }
                },
                else => {},
            }
        }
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
        self.seen.push(self.a, f);
        if (f.is_extern or f.body == null) {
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
            .call => |c| {
                if (self.calls) |cs| cs.push(self.a, c.callee); // 错误会传出来的调用（check_infallible 的不动点）
                self.function(c.callee);
            },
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
                if (!self.names.items.contains(name)) self.names.push(self.a, name);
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
    return mem.dupe(w.a, []const u8, walk.names.items);
}

pub fn check_error_switches(w: *World) void {
    check_error_switches_from(w, 0);
}

// 只核对第 from 个以后登记的（增量检查重查的函数里的）
pub fn check_error_switches_from(w: *World, from: usize) void {
    var reported = List(Span).init(w.a); // 泛型的几个实例查到同一处时只报一次
    defer reported.deinit();
    for p in w.error_switches.items[from..] {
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
        reported.push(p.span);
        w.add(.error_, "S021", p.span, message);
    }
}

// 种类认得出时：漏了哪些、写了哪些不可能出现的
fn mismatch(w: *World, p: PendingSwitch, possible: []const []const u8) []const u8 {
    for name in p.handled {
        if (!possible.contains(name)) return fmt.alloc_print(w.a, $"'error.{name}' can't happen here");
    }
    if (p.has_else) return "";
    var missing: []const u8 = "";
    for name in possible {
        if (p.handled.contains(name)) continue;
        missing = if (missing.len == 0) fmt.alloc_print(w.a, $"error.{name}") else fmt.alloc_print(w.a, $"{missing}, error.{name}");
    }
    return if (missing.len == 0) "" else fmt.alloc_print(w.a, $"switch doesn't handle {missing} (or add an 'else' prong)");
}

// S117：返回 !T，推断下来一种错误都不会出（只因分配失败才写 ! 的，用户 2026-12-17 定分配失败直接停以后就是这样）。
// 不报的：测试块、main、extern / export；当值用过的（函数指针、Fn、接口表）、和接口方法同名的方法（签名要对得上）；
// 体里有 errdefer 的；泛型按声明看所有实例，都推不出错误才报
pub fn check_infallible(w: *World) void {
    var refs: Set(*hir.Function) = .{};
    defer refs.deinit(w.a);
    var walk = Walk{ .a = w.a, .refs = &refs };
    defer walk.deinit();
    for f in w.functions.items {
        if (f.body) |b| walk.block(b);
    }
    for g in w.globals.items {
        if (g.init) |e| walk.expr(e);
    }
    var iface_methods: Set([]const u8) = .{};
    defer iface_methods.deinit(w.a);
    for *m in w.mods {
        for d in m.src().module.decls { interface_methods(w, d, &iface_methods); }
    }
    var verdict: HashMap(*ast.FnDecl, bool) = .{}; // 声明 → 能报（所有实例都推不出错误）
    defer verdict.deinit(w.a);
    for f in w.functions.items {
        const ok = may_drop_bang(w, f, &refs, &iface_methods);
        if (verdict.get_ptr(f.decl)) |v| {
            v.* = v.* and ok;
        } else {
            verdict.put(w.a, f.decl, ok);
        }
    }
    // 错误会传出来的调用（return / try 到的）里有去不掉 ! 的，自己也去不掉：传到不再变
    var callees: HashMap(*hir.Function, RawList(*hir.Function)) = .{};
    defer {
        var it = callees.iter();
        while (it.next()) |e| e.value.deinit(w.a);
        callees.deinit(w.a);
    }
    for f in w.functions.items {
        if (!(verdict.get(f.decl) ?? false)) continue;
        var cs: RawList(*hir.Function) = .{};
        var cw = Walk{ .a = w.a, .calls = &cs };
        cw.function(f);
        cw.deinit();
        callees.put(w.a, f, cs);
    }
    var changed = true;
    while (changed) {
        changed = false;
        var it = callees.iter();
        while (it.next()) |e| {
            const v = verdict.get_ptr(e.key.decl).!;
            if (!v.*) continue;
            for g in e.value.items {
                if (!(verdict.get(g.decl) ?? false)) {
                    v.* = false;
                    changed = true;
                    break;
                }
            }
        }
    }
    var reported: Set(*ast.FnDecl) = .{};
    defer reported.deinit(w.a);
    for f in w.functions.items {
        if (!(verdict.get(f.decl) ?? false) or reported.put(w.a, f.decl)) continue;
        const ret = f.decl.ret.!;
        const c = &w.mods[f.unit];
        c.warn("S117", c.at(f.decl.name_span), fmt.alloc_print(w.a, $"'{f.display}' can't return an error (nothing in it fails), so its return type doesn't need the '!'"));
        c.fix("drop the '!' (callers then drop their 'try')", c.at(.{ .begin = ret.span.begin, .end = ret.span.begin + 1 }), "");
    }
}

fn may_drop_bang(w: *World, f: *hir.Function, refs: *Set(*hir.Function), iface_methods: *Set([]const u8)) bool {
    const ret = f.decl.ret ?? return false;
    if (ret.data != .error_union_type) return false;
    if (f.test_decl != null or f.is_extern or f.is_export or f.comptime_only) return false;
    if (f.self_t != null or f.iface != null or f.version_of != null or f.versions.items.len != 0) return false;
    if (f.owner == null and f.decl.name == "main") return false;
    if (w.prog.units.items[f.unit].has_variants) return false; // 按平台各写一份的（x.bsl、x.windows.bsl）：签名要一样
    if (f.pruned) return false; // if (builtin.os == …) 的另一支没查：别的目标上可能会出错
    if (refs.contains(f)) return false;
    if (f.owner != null and iface_methods.contains(f.decl.name)) return false;
    const body = f.decl.body ?? return false;
    if (has_errdefer(w, body)) return false;
    const kinds = kinds_of(w, f) ?? return false;
    return kinds.len == 0;
}

fn has_errdefer(w: *World, body: *ast.Node) bool {
    var all: RawList(*ast.Node) = .{};
    defer all.deinit(w.a);
    ast.walk(w.a, body, &all);
    for n in all.items {
        if (n.data is .defer_stmt d) {
            if (d.on_error) return true;
        }
    }
    return false;
}

// 接口里声明的方法名（实现它的类型的同名方法签名要对得上，不能改）
fn interface_methods(w: *World, n: *ast.Node, out: *Set([]const u8)) void {
    if (n.data != .var_decl) return;
    const v = n.data.var_decl.value ?? return;
    switch (v.data) {
        .interface_type => |it| {
            for m in it.methods {
                if (m.data is .fn_decl fd) _ = out.put(w.a, fd.name);
            }
        },
        .container_type => |ct| {
            for d in ct.decls { interface_methods(w, d, out); }
        },
        else => {},
    }
}
