//*
补全的探针：在现成的分析上只把探针所在的那一小段查一遍，看那里能写什么。

    if (glimpse.probe(w, unit, text, decls, at)) …   // text 是放了探针的文字，decls 是探针所在的顶层声明解析出来的，at 是探针在哪

w 不改，也就不用改回去：函数体里的拿那个函数一份影子、换上现在的体试查（body.trial_body），函数体以外的——顶层常量的初值
（界面库里成片的 comptime css(…)）、字段的类型和默认值、函数的签名——当“试查”的一段查（body.shadow_typed）；报的错、带出来的函数都丢掉。
查的时候不记索引，位置照新文字读，查完换回来。前后的文字差多少、函数是不是在编译期跑过都没关系（update.edit 那条路要管这些）。

在哪儿查：从顶层往里找到装着探针的那个声明；在类型里的，按原来的树里同名的那个 struct { … } 找到它造出来的类型
（泛型的、类型函数里的有几个实例就用头一个），名字、绑定都照那个类型的来；泛型函数一个个实例试，先试真的、再试占位的。

这里不管的（false，调的人另起一份分析）：import、comptime 块、签名也改了的函数、一个实例都没有的泛型。
*//

import std.core.mem;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import .body;
import .constants;
import .generic_calls;
import .code_index;
import .hir;
import .module;
import .resolve;
import .resolve.{Ctx};

/// 探到了是 true（w.opts.probe 里有了）
pub fn probe(w: *World, unit: u32, text: []const u8, decls: []const *ast.Node, at: u32) bool {
    const p = w.opts.probe ?? return false;
    const c = &w.mods[unit];
    const u = c.src();
    if (u.is_c or u.lazy or w.cancelled()) return false;
    w.failed.clear();
    const was = u.text;
    const index = w.opts.index;
    u.text = text;
    w.opts.index = null;
    p.unit = unit;
    p.at = at;
    defer {
        u.text = was;
        w.opts.index = index;
    }
    var f = Finder{ .w, .at, .was, .now = text };
    f.among(.{ .c }, u.module.decls, decls);
    return p.hit;
}

const Finder = struct {
    w: *World,
    at: u32,
    was: []const u8, // 原来的文字
    now: []const u8,

    fn has(self: *const Finder, s: ast.Span) bool {
        return s.begin <= self.at and self.at <= s.end;
    }

    // 同一层的声明：old 是原来的，new 是现在的；x 是它们在哪
    fn among(self: *Finder, x: Ctx, old: []const *ast.Node, new: []const *ast.Node) void {
        for n in new {
            if (!self.has(n.span)) continue;
            switch (n.data) {
                .var_decl => |v| self.variable(x, old, v),
                .fn_decl => |f| self.function(x, old, n, f),
                .test_decl => |t| self.in_test(old, t),
                else => {},
            }
            return;
        }
    }

    fn variable(self: *Finder, x: Ctx, old: []const *ast.Node, v: *ast.VarDecl) void {
        if (v.ty) |t| { if (self.has(t.span)) return self.type_at(x, t); }
        const value = v.value ?? return;
        if (value.data != .container_type) return self.value_at(x, value, v.ty);
        for o in old {
            if (o.data != .var_decl or o.data.var_decl.name != v.name) continue;
            return self.container(o.data.var_decl.value ?? return, value);
        }
    }

    // was、now：同一个 struct { … } / enum / union 原来的和现在的
    fn container(self: *Finder, was: *ast.Node, now: *ast.Node) void {
        if (was.data != .container_type) return;
        const t = self.made_from(was) ?? return;
        const x = Ctx.in_type(self.w, t);
        const ct = now.data.container_type;
        if (ct.tag) |n| { if (self.has(n.span)) return self.type_at(x, n); }
        for f in ct.fields {
            if (f.ty) |n| { if (self.has(n.span)) return self.type_at(x, n); }
            if (f.value) |n| { if (self.has(n.span)) return self.value_at(x, n, f.ty); }
        }
        self.among(x, was.data.container_type.decls, ct.decls);
    }

    fn made_from(self: *Finder, decl: *ast.Node) ?*Type {
        for t in self.w.types.named_types.items {
            const nd = t.named() ?? continue;
            if (nd.decl == decl) return t;
        }
        return null;
    }

    fn function(self: *Finder, x: Ctx, old: []const *ast.Node, n0: *const ast.Node, f: *ast.FnDecl) void {
        if (f.body) |b| if (self.has(b.span)) return self.in_body(x, old, n0, f);
        var in = x;
        in.env = params(x, f);
        for p in f.params {
            if (p.ty) |n| { if (self.has(n.span)) return self.type_at(in, n); }
            if (p.value) |n| { if (self.has(n.span)) return self.value_at(in, n, p.ty); }
        }
        if (f.ret) |n| { if (self.has(n.span)) return self.type_at(in, n); }
        for i in f.where {
            if (i.subject) |n| { if (self.has(n.span)) return self.type_at(in, n); }
            if (i.iface) |n| { if (self.has(n.span)) return self.type_at(in, n); }
        }
    }

    // 函数体里：签名没变的，拿它的实例试
    fn in_body(self: *Finder, x: Ctx, old: []const *ast.Node, n: *const ast.Node, f: *ast.FnDecl) void {
        const body_now = f.body.!;
        for o in old {
            if (o.data != .fn_decl or o.data.fn_decl.name != f.name) continue;
            const g = o.data.fn_decl;
            const body_was = g.body ?? continue;
            const head = self.was[o.span.begin..body_was.span.begin];
            if (head.trim() != self.now[n.span.begin..body_now.span.begin].trim()) continue; // 同名的运算符有几个
            if (self.made_types(body_was, body_now)) return;
            if (self.instances(f, null, |i| => i.decl == g)) return;
            // 泛型类型的方法没人调过：造一个
            const t = x.owner ?? continue;
            const m = resolve.method_of(self.w, t, f.name) ?? continue;
            if (m.decl == g and m.ty != null) constants.trial_body(x.c, m, f, null);
            return;
        }
    }

    fn in_test(self: *Finder, old: []const *ast.Node, t: *ast.TestDecl) void {
        for o in old {
            if (o.data != .test_decl or o.data.test_decl.name != t.name) continue;
            const was = o.data.test_decl;
            _ = self.instances(null, t, |i| => i.test_decl == was);
            return;
        }
    }

    // 对得上的函数一个个试，探到为止：先真的，再占位的（类型参数是猜的）；实例很多的试头几个就够
    fn instances(
        self: *Finder, decl: ?*ast.FnDecl, test_block: ?*ast.TestDecl, same: Fn(*const hir.Function) bool
    ) bool {
        const p = self.w.opts.probe.!;
        var tried: usize = 0;
        for guessed in [_]bool{ false, true } {
            var i: usize = 0;
            while (i < self.w.functions.items.len and tried < 8) : (i += 1) { // 试查会往后面添
                const f = self.w.functions.items[i];
                if (f.guessed != guessed or f.sig_pending or f.ty == null or f.thunk_of != null or !same(f)) continue;
                tried += 1;
                constants.trial_body(&self.w.mods[f.unit], f, decl ?? f.decl, test_block);
                if (p.hit) return true;
            }
        }
        return false;
    }

    // 类型函数（fn Rows(S: type) type { return struct { … }; }）的体：探针在它造的类型里的，钻进去；是 true
    fn made_types(self: *Finder, was: *ast.Node, now: *ast.Node) bool {
        var xs: RawList(*ast.Node) = .{};
        defer xs.deinit(self.w.a);
        var ys: RawList(*ast.Node) = .{};
        defer ys.deinit(self.w.a);
        made_in(self.w.a, was, &xs);
        made_in(self.w.a, now, &ys);
        for n, i in ys.items, [0..) {
            if (!self.has(n.span)) continue;
            if (xs.items.len == ys.items.len) self.container(xs.items[i], n);
            return true;
        }
        return false;
    }

    // 签名里能写的类型参数（T: type、$T）：是什么不知道，名字认得就行
    fn params(x: Ctx, f: *const ast.FnDecl) *hir.Env {
        const a = x.c.al();
        const env = mem.create(a, hir.Env);
        env.* = if (x.env) |e| e.* else .{};
        const unknown = code_index.unknown_type(x.c);
        var names: RawList([]const u8) = .{};
        defer names.deinit(a);
        for p in f.params {
            if (module.is_type_kw(p.ty)) names.push(a, p.name) else generic_calls.infer_vars(p.ty, &names, a);
        }
        for n in names.items { env.put(a, n, .{ .ty = unknown }); }
        return env;
    }

    fn type_at(self: *Finder, x: Ctx, n: *ast.Node) void {
        const mark = self.w.mark();
        _ = resolve.resolve_type(x, n);
        self.w.rewind(mark);
    }

    fn value_at(self: *Finder, x: Ctx, n: *ast.Node, ty: ?*ast.Node) void {
        const mark = self.w.mark();
        const want = if (ty) |t| resolve.resolve_type(x, t) else null;
        self.w.rewind(mark);
        var b = body.Body{ .x };
        constants.shadow_typed(&b, n, want);
    }
};

// 体里最外层的 struct { … } 这些，照写的先后
fn made_in(a: mem.Allocator, n: *ast.Node, out: *RawList(*ast.Node)) void {
    if (n.data == .container_type) return out.push(a, n);
    var kids: RawList(*ast.Node) = .{};
    defer kids.deinit(a);
    ast.children(a, n, &kids);
    for k in kids.items { made_in(a, k, out); }
}
