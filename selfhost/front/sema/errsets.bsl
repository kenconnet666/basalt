// 错误种类按函数推断（syntax.md 第 10.3 节），只用来核对“对错误的 switch”和文档注释的 @error。
// 默认是“任意”，认得出的来源才收窄：漏掉一个来源会让没有 else 的 switch 走到兜底的 panic。
// 函数体全部查完以后跑：返回值带不带错误要看类型，不能在语法树上猜。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap, RawList, Set};
import basalt.syntax.ast;
import .hir;
import .body.{is_err};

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
    pasted: RawList(struct { to: *hir.Local, value: *hir.Expr }) = .{}, // 贴进来的函数的 return：往哪个结果里存了什么
    names: RawList([]const u8) = .{},
    calls: RawList(*hir.Function) = .{}, // 错误会传出来的调用（return / try 到的）：它们的错误也是这里的，沿着调用收在 Kinds 里
    // 有认不出的来源
    any: bool = false,
    // 正在扫的函数的返回值；函数里有认不出的出错出口时 hidden_exit
    returned: RawList(*hir.Expr) = .{},
    hidden_exit: bool = false,
    broken: bool = false, // 走到了查出错的地方（报过了）：会出哪些错误说不准
    refs: ?*Set(*hir.Function) = null, // 不为空时顺手记下当值用到的函数（check_infallible）

    fn deinit(self: *Walk) void {
        self.inits.deinit(self.a);
        self.pasted.deinit(self.a);
        self.names.deinit(self.a);
        self.calls.deinit(self.a);
        self.returned.deinit(self.a);
    }

    fn block(self: *Walk, b: *hir.Block) void {
        for s in b.stmts.items { self.stmt(s); }
    }

    fn stmt(self: *Walk, s: *hir.Stmt) void {
        switch (s.data) {
            .var_ => |v| {
                if (v.init) |e| {
                    if (!v.local.is_mut) self.inits.put(self.a, v.local, e);
                }
            },
            .assign => |x| {
                if (x.lhs.data is .local l and l.pasted_result) self.pasted.push(self.a, .{ .to = l, .value = x.rhs });
            },
            .return_ => |r| {
                if (r.value) |v| self.returned.push(self.a, v);
            },
            else => {},
        }
        hir.each_part(s, |e| => self.expr(e), |x| => self.stmt(x));
    }

    fn expr(self: *Walk, e: *hir.Expr) void {
        if (is_err(e.ty)) self.broken = true;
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

    // f 自己的体里有哪些来源；调到的函数记在 calls 里，不进去
    fn function(self: *Walk, f: *hir.Function) void {
        if (f.has_errors) self.broken = true;
        const body = if (f.is_extern) null else f.body;
        if (body) |b| self.block(b) else self.any = true;
        if (self.hidden_exit) self.any = true;
        for e in self.returned.items { self.result(e); }
    }

    // 一个“值或错误”可能带着哪些错误
    fn result(self: *Walk, e: *hir.Expr) void {
        if (self.any) return;
        switch (e.data) {
            .err_wrap_ok, .undef => {},
            .err_wrap_err => |c| self.code(c),
            .call => |c| self.calls.push(self.a, c.callee),
            .stmt_expr => |s| {
                if (s.value) |v| self.result(v) else self.any = true;
            },
            .if_expr => |i| {
                self.result(i.then);
                self.result(i.otherwise);
            },
            .cast => |c| self.result(c.value),
            .local => |l| if (l.pasted_result) {
                for x in self.pasted.items { if (x.to == l) self.result(x.value); }
            } else {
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
            .local => |l| if (l.pasted_result) {
                for x in self.pasted.items { if (x.to == l) self.code(x.value); }
            } else {
                const init = self.inits.get(l);
                if (init != null and init != e) self.code(init) else self.any = true;
            },
            else => self.any = true,
        }
    }
};

// 一个函数自己的来源（不含调到的函数里的）
pub const Own = struct {
    names: []const []const u8, calls: []const *hir.Function, any: bool, broken: bool = false,

    pub fn same(self: *const Own, o: *const Own) bool {
        return self.any == o.any
            and self.calls.eql(o.calls)
            and self.names.len == o.names.len
            and self.names.all(|n| => o.names.contains(n));
    }
};

/// f 的体现在的错误来源：增量检查拿改前改后的比，不一样时别处跟着它走的（switch、没用的 !）要重新核对
pub fn own_sources(@arena a: mem.Allocator, f: *hir.Function) Own {
    @allow(.deinit) // 里面的名字给出去了，跟 arena 一起放
    var kinds = Kinds{ .a };
    return kinds.of(f);
}

// 每个函数体只走一遍，结果记着；调到的函数沿着调用找。全程序查一遍（check_infallible）时共用一份：
// 以前每问一个函数都把它调得到的函数体从头走一遍，调用套得深的程序（basalt-query 的测试）查这一条提醒占了整次检查的八分之一
const Kinds = struct {
    a: mem.Allocator,
    own: HashMap(*hir.Function, Own) = .{},
    broken: bool = false, // follow 走到的函数里有查出错的
    refs: ?*Set(*hir.Function) = null, // 不为空时走函数体顺手记下当值用到的函数

    fn deinit(self: *Kinds) void {
        var it = self.own.iter();
        while (it.next()) |e| {
            mem.free(self.a, e.value.names);
            mem.free(self.a, e.value.calls);
        }
        self.own.deinit(self.a);
    }

    fn of(self: *Kinds, f: *hir.Function) Own {
        if (self.own.get(f)) |x| return x;
        var walk = Walk{ .a = self.a, .refs = self.refs };
        defer walk.deinit();
        walk.function(f);
        const x = Own{
            .names = mem.dupe(self.a, []const u8, walk.names.items),
            .calls = mem.dupe(self.a, *hir.Function, walk.calls.items),
            .any = walk.any, .broken = walk.broken
        };
        self.own.put(self.a, f, x);
        return x;
    }

    // 从 calls 起一路调下去的函数里的错误并进 names；有认不出的来源给 false
    fn follow(self: *Kinds, calls: []const *hir.Function, names: *RawList([]const u8)) bool {
        var seen: Set(*hir.Function) = .{};
        defer seen.deinit(self.a);
        var todo: RawList(*hir.Function) = .{};
        defer todo.deinit(self.a);
        todo.append_slice(self.a, calls);
        while (todo.pop()) |f| {
            if (!seen.put(self.a, f)) continue;
            const x = self.of(f);
            if (x.broken) self.broken = true;
            if (x.any) return false;
            for n in x.names { if (!names.items.contains(n)) names.push(self.a, n); }
            todo.append_slice(self.a, x.calls);
        }
        return true;
    }
};

// f 推得出的错误种类；推不出（有“任意”的来源）是 null
pub fn kinds_of(w: *World, f: *hir.Function) ?[]const []const u8 {
    var kinds = Kinds{ .a = w.a };
    defer kinds.deinit();
    var names: RawList([]const u8) = .{};
    defer names.deinit(w.a);
    return if (kinds.follow(&.{f}, &names)) mem.dupe(w.a, []const u8, names.items) else null;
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
        walk.broken = false; // 这个函数里别处的错不碍事
        walk.code(p.subject);
        var kinds = Kinds{ .a = w.a };
        defer kinds.deinit();
        if (!walk.any and !kinds.follow(walk.calls.items, &walk.names)) walk.any = true;
        if (walk.broken or kinds.broken) continue; // 那边的错改好了再核对：不说“这个错误不会发生”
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
        missing = if (missing.len == 0) fmt.alloc_print(w.a, $"error.{name}")
            else fmt.alloc_print(w.a, $"{missing}, error.{name}");
    }
    return if (missing.len == 0) ""
        else fmt.alloc_print(w.a, $"switch doesn't handle {missing} (or add an 'else' prong)");
}

// S117：返回 !T，推断下来一种错误都不会出（只因分配失败才写 ! 的，用户 2026-12-17 定分配失败直接停以后就是这样）。
// 不报的：测试块、main、extern / export；当值用过的（函数指针、Fn、接口表）、和接口方法同名的方法（签名要对得上）；
// 体里有 errdefer 的；泛型按声明看所有实例，都推不出错误才报
pub fn check_infallible(w: *World) void {
    var refs: Set(*hir.Function) = .{};
    defer refs.deinit(w.a);
    var kinds = Kinds{ .a = w.a, .refs = &refs };
    defer kinds.deinit();
    var iface_methods: Set([]const u8) = .{};
    defer iface_methods.deinit(w.a);
    for *m in w.mods {
        for d in m.src().module.decls { interface_methods(w, d, &iface_methods); }
    }
    // 先只看返回 !T 的函数（别的本来就没有 ! 可去）：自己没有错误来源、调的也都去得掉的才是人选。多数程序里一个人选也剩不下，
    // 这时别的函数体不用走（原来每个体都走一遍，大的包里占整个检查的百分之五）
    var verdict: HashMap(*ast.FnDecl, bool) = .{}; // 声明 → 能报（所有实例自己都没有错误来源）
    defer verdict.deinit(w.a);
    for f in w.functions.items {
        const ret = f.decl.ret ?? continue;
        if (ret.data != .error_union_type) continue;
        var ok = may_drop_bang(w, f, &iface_methods);
        if (ok) {
            const x = kinds.of(f);
            ok = !x.any and x.names.len == 0;
        }
        if (verdict.get_ptr(f.decl)) |v| {
            v.* = v.* and ok;
        } else {
            verdict.put(w.a, f.decl, ok);
        }
    }
    if (!settle(w, &kinds, &verdict)) return;
    // 有人选：当值用过的（函数指针、Fn、接口表）去不掉，这要把所有的体和全局的初值都看过才知道
    for f in w.functions.items { _ = kinds.of(f); }
    var walk = Walk{ .a = w.a, .refs = &refs };
    defer walk.deinit();
    for g in w.globals.items {
        if (g.init) |e| walk.expr(e);
    }
    for f in w.functions.items {
        if (!refs.contains(f)) continue;
        if (verdict.get_ptr(f.decl)) |v| v.* = false;
    }
    if (!settle(w, &kinds, &verdict)) return;
    var reported: Set(*ast.FnDecl) = .{};
    defer reported.deinit(w.a);
    for f in w.functions.items {
        if (!(verdict.get(f.decl) ?? false) or !reported.put(w.a, f.decl)) continue;
        const ret = f.decl.ret.!;
        const c = &w.mods[f.unit];
        c.warn(
            "S117", c.at(f.decl.name_span),
            fmt.alloc_print(
                w.a,
                $"'{f.display}' can't return an error (nothing in it fails), so its return type doesn't need the '!'"
            )
        );
        c.fix(
            "drop the '!' (callers then drop their 'try')",
            c.at(.{ .begin = ret.span.begin, .end = ret.span.begin + 1 }),
            ""
        );
    }
}

// 错误会传出来的调用里有去不掉 ! 的，自己也去不掉：传到不再变。还有人选是 true
fn settle(w: *World, kinds: *Kinds, verdict: *HashMap(*ast.FnDecl, bool)) bool {
    var changed = true;
    while (changed) {
        changed = false;
        for f in w.functions.items {
            const v = verdict.get_ptr(f.decl) ?? continue;
            if (!v.*) continue;
            for g in kinds.of(f).calls {
                if (verdict.get(g.decl) ?? false) continue;
                v.* = false;
                changed = true;
                break;
            }
        }
    }
    var it = verdict.iter();
    while (it.next()) |e| { if (e.value) return true; }
    return false;
}

// 函数自己的样子许不许去掉 !（当值用过没有另查：要看遍所有的体）
fn may_drop_bang(w: *World, f: *hir.Function, iface_methods: *Set([]const u8)) bool {
    const ret = f.decl.ret ?? return false;
    if (ret.data != .error_union_type) return false;
    if (f.test_decl != null or f.is_extern or f.is_export or f.comptime_only) return false;
    if (f.self_t != null or f.iface != null or f.version_of != null or f.versions.items.len != 0) return false;
    if (f.owner == null and f.decl.name == "main") return false;
    if (w.prog.units.items[f.unit].has_variants) return false; // 按平台各写一份的（x.bsl、x.windows.bsl）：签名要一样
    if (f.pruned) return false; // if (builtin.os == …) 的另一支没查：别的目标上可能会出错
    if (f.owner != null and iface_methods.contains(f.decl.name)) return false;
    return !has_errdefer(w, f.decl.body ?? return false);
}

fn has_errdefer(w: *World, body: *ast.Node) bool {
    // World 上留着的两张表（同 body.mark_used_in）：不用每个函数排一张整棵树的表，找到就停
    const stack = &w.walk_stack;
    const kids = &w.walk_kids;
    stack.clear();
    stack.push(w.a, body);
    while (stack.pop()) |n| {
        if (n.data is .defer_stmt d) {
            if (d.on_error) return true;
        }
        kids.clear();
        ast.children(w.a, n, kids);
        stack.append_slice(w.a, kids.items);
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
