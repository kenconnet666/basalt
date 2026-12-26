//*
重构：去掉没用到的参数，连着各处的调用一起改（同 JetBrains 的 Safe Delete）。光标在参数的名字上时给。

拿不准的不给：函数被当值用（传给别处、存进字段）、经管道调（x |> f()）、带属性的（签名可能是别处定的）、编译期的参数、实现着接口的方法；
有一处的实参不是现成的值（里面调了函数、赋了值）——去掉它那一步就不做了，得人来看。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.ascii;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import basalt.front.checker.{Span};
import .actions.{Change};
import .analysis.{Analysis};
import .rename.{RenameEdit};

pub fn drop_param_action(an: *const Analysis, a: mem.Allocator, unit: u32, at: u32, out: *RawList(Change)) void {
    const m = Drop.at(an, a, unit, at) ?? return;
    @allow(.deinit) // 交出去
    var edits: RawList(RenameEdit) = .{};
    if (!m.declaration(&edits)) return;
    const calls = m.calls(&edits) ?? return;
    const s = if (calls == 1) "" else "s";
    out.push(a, .{
        .title = fmt.alloc_print(a, $"Remove the parameter '{m.f.params[m.i].name}' ({calls} call{s})"),
        .kind = "refactor.rewrite",
        .edits = edits.items
    });
}

const Drop = struct {
    an: *const Analysis, a: mem.Allocator, unit: u32, f: *const ast.FnDecl,
    i: usize, // 第几个参数

    fn at(an: *const Analysis, a: mem.Allocator, unit: u32, at: u32) ?Drop {
        var home: ?*const ast.FnDecl = null;
        var i: usize = 0;
        for d in an.prog.units.items[unit].module.decls {
            if (at < d.span.begin or at > d.span.end) continue;
            ast.visit(a, d, |n| => {
                if (n.data != .fn_decl) return;
                const f = n.data.fn_decl;
                for *p, k in f.params, [0..) { if (p.span.begin <= at and at <= p.span.end) { home = f; i = k; } }
            });
        }
        const f = home ?? return null;
        const p = &f.params[i];
        if (p.name.len == 0 or p.name == "self" or p.is_comptime or p.attrs.len != 0) return null;
        if (f.is_extern or f.is_export or f.is_variadic or f.attrs.len != 0 or f.body == null) return null;
        const out = Drop{ .an, .a, .unit, .f, .i };
        // 用到了的（函数体里、后面参数的类型里）、实现着接口的不给
        for *r in an.index.refs.items {
            if (r.decl.unit == unit and r.decl.begin == p.span.begin and r.use.begin != p.span.begin) return null;
        }
        for x in an.index.impl_methods.items {
            if (x.have.unit == unit and x.have.begin == f.name_span.begin) return null;
        }
        return out;
    }

    // 参数表里的那一个，和文档注释里的 @param 那一行
    fn declaration(self: *const Drop, edits: *RawList(RenameEdit)) bool {
        const t = self.an.text_of(self.unit).bytes;
        const p = &self.f.params[self.i];
        const end = if (p.value) |v| v.span.end else if (p.ty) |x| x.span.end else return false;
        var from = p.span.begin;
        while (from > 0 and t[from - 1] != ',' and t[from - 1] != '(') from -= 1; // noalias 这些写在前面的
        const cut = self.piece(self.unit, from, end, self.i == 0) ?? return false;
        const doc = self.doc_line(t);
        if (doc) |d| edits.push(self.a, .{ .at = d, .text = "" });
        edits.push(self.a, .{ .at = cut, .text = "" });
        return true;
    }

    // 函数上面连着的注释里写着 “@param 名字” 的那一行
    fn doc_line(self: *const Drop, t: []const u8) ?Span {
        const mark = fmt.alloc_print(self.a, $"@param {self.f.params[self.i].name}");
        var bol = self.f.name_span.begin;
        while (bol > 0 and t[bol - 1] != '\n') bol -= 1;
        while (bol > 0) {
            var up = bol - 1;
            while (up > 0 and t[up - 1] != '\n') up -= 1;
            const line = t[up..bol];
            if (!line.trim().starts_with("//")) return null;
            if (line.index_of(mark)) |k| {
                const after = k + mark.len;
                if (after >= line.len or !(ascii.is_alnum(line[after]) or line[after] == '_'))
                    return .{ .unit = self.unit, .begin = up, .end = bol };
            }
            bol = up;
        }
        return null;
    }

    // 逗号隔开的一段里的 [from, end)：连着一个逗号去掉。后面不是逗号、右括号的（写法特别）是 null
    fn piece(self: *const Drop, unit: u32, from: u32, end: u32, first: bool) ?Span {
        const t = self.an.text_of(unit).bytes;
        var to = end as usize;
        while (to < t.len and ascii.is_space(t[to])) to += 1;
        if (to >= t.len or (t[to] != ',' and t[to] != ')')) return null;
        var begin = from as usize;
        if (first) { // 头一个：带走后面的逗号和空白
            while (begin < end as usize and ascii.is_space(t[begin])) begin += 1;
            if (t[to] == ',') {
                to += 1;
                while (to < t.len and ascii.is_space(t[to])) to += 1;
            } else to = end as usize;
            return .{ .unit, .begin = begin as u32, .end = to as u32 };
        }
        while (begin > 0 and t[begin - 1] != ',') begin -= 1; // 别的：带走前面的逗号
        return if (begin == 0) null else .{ .unit, .begin = begin as u32 - 1, .end };
    }

    // 各处的调用去掉那个实参，给有几处；有一处拿不准的是 null
    fn calls(self: *const Drop, edits: *RawList(RenameEdit)) ?usize {
        var n: usize = 0;
        for *r in self.an.index.refs.items {
            if (r.decl.unit != self.unit or r.decl.begin != self.f.name_span.begin) continue;
            if (r.use.unit == self.unit and r.use.begin == self.f.name_span.begin) continue;
            if (self.in_import(r.use)) continue; // import .geo.{f}：名字还在
            const call = self.call_at(r.use) ?? return null;
            // 方法写成 x.f(…) 时 self 不在实参里
            const method = self.f.params[0].name == "self"
                and call.callee.data == .field
                and call.args.len < self.f.params.len;
            const skip: usize = if (method) 1 else 0;
            if (self.i < skip) return null;
            const k = self.i - skip;
            n += 1;
            if (k >= call.args.len) continue; // 有默认值，这里没给
            const x = call.args[k];
            if (!ready(self.a, x)) return null;
            const from = if (k == 0) x.span.begin else call.args[k - 1].span.end;
            const t = self.an.text_of(r.use.unit).bytes;
            if (k != 0 and t[from..x.span.begin].trim() != ",") return null; // 有括号、注释夹着的
            edits.push(self.a, .{
                .at = self.piece(r.use.unit, x.span.begin, x.span.end, k == 0) ?? return null,
                .text = ""
            });
        }
        return n;
    }

    fn in_import(self: *const Drop, use: Span) bool {
        for n in self.an.prog.units.items[use.unit].module.decls {
            if (n.data == .import_decl and use.begin >= n.span.begin and use.begin < n.span.end) return true;
        }
        return false;
    }

    // 名字写在 use、直接调它的那个调用；不是直接调（当值用、经管道）是 null
    fn call_at(self: *const Drop, use: Span) ?*const ast.Call {
        var found: ?*const ast.Call = null;
        var piped = false;
        for d in self.an.prog.units.items[use.unit].module.decls {
            if (use.begin < d.span.begin or use.begin >= d.span.end) continue;
            ast.visit(self.a, d, |n| => {
                if (n.data is .binary b) {
                    if (b.op == .pipe_gt and b.rhs.span.begin <= use.begin and use.begin < b.rhs.span.end) piped = true;
                }
                if (n.data != .call) return;
                const c = &n.data.call;
                const name = switch (c.callee.data) {
                    .ident => c.callee.span.begin,
                    .field => |f| f.name_span.begin,
                    else => return
                };
                if (name == use.begin) found = c;
            });
        }
        return if (piped) null else found;
    }
};

// 现成的值：算它没有别的作用，去掉了也一样
fn ready(a: mem.Allocator, n: *ast.Node) bool {
    var ok = true;
    ast.visit(a, n, |x| => {
        switch (x.data) {
            .ident, .int_lit, .float_lit, .char_lit, .string_lit, .bool_lit, .null_lit, .undefined_lit, .enum_lit,
            .error_lit,
            .field, .unary, .binary, .as_expr, .anon_init, .array_type, .slice_type, .ptr_type => {},
            else => { ok = false; },
        }
    });
    return ok;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .actions.{changes};
import .queries.{Fixture};

// 两个文件套上改动以后的样子；没有这一项是 null
test fn dropped(f: *Fixture, at: []const u8) ?[2][]const u8 {
    const a = f.arena.allocator();
    const u = f.unit("geo.bsl");
    const p = f.pos(u, at);
    for c in changes(f.an, a, u, p, p) {
        if (!c.title.starts_with("Remove the parameter")) continue;
        var out: [2][]const u8 = .{ f.an.text_of(u).bytes, f.an.text_of(f.unit("main.bsl")).bytes };
        const edits = mem.dupe(a, RenameEdit, c.edits);
        edits.sort_by(|x, y| => x.at.begin > y.at.begin); // 从后往前套
        for e in edits {
            const t = &out[if (e.at.unit == u) 0 else 1];
            t.* = fmt.alloc_print(a, $"{t.*[0..e.at.begin]}{e.text}{t.*[e.at.end..]}");
        }
        return out;
    }
    return null;
}

test "去掉没用到的参数：声明、文档、几个文件里的调用一起改；方法的 self 不算；用到的、当值传的、实参里调了函数的不给" {
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "geo.bsl",
            "/// 面积\n/// @param w 宽\n/// @param tag 记号\n/// @param h 高\npub fn area(w: i32, tag: []const u8, h: i32) i32 {\n    return w * h;\n}\n\npub fn one(only: i32) i32 {\n    return 1;\n}\n\npub fn kept(n: i32) i32 {\n    return 1;\n}\n\npub fn costly(n: i32) i32 {\n    return 1;\n}\n\npub const Box = struct {\n    w: i32,\n\n    pub fn grow(self: *Box, why: u8, by: i32 = 1) void {\n        self.w += by;\n    }\n};\n"
        },
        .{
            "main.bsl",
            "import .geo.{area};\nimport .geo;\n\nfn run(f: *fn (i32) i32) i32 {\n    return f(1);\n}\n\npub fn main() void {\n    var b = geo.Box{ .w = area(1, \"x\", 2) };\n    b.grow('a');\n    b.grow('b', 3);\n    _ = geo.area(area(3, \"y, z\", 4), \"q\", 5) + geo.one(6) + run(geo.kept) + geo.costly(geo.one(1));\n}\n"
        },
    };
    var f = try Fixture.init(testing.allocator(), "drop-param", files[0..], "main.bsl");
    defer f.deinit();
    try #expect(f.an.loaded and f.an.w.errors == 0);
    const area = dropped(&f, "tag: []const u8").!;
    try #expect(area[0].starts_with("/// 面积\n/// @param w 宽\n/// @param h 高\npub fn area(w: i32, h: i32) i32 {\n"));
    try #expect(area[1].contains(".w = area(1, 2) }") and area[1].contains("geo.area(area(3, 4), 5) + geo.one(6)"));
    const grow = dropped(&f, "why: u8").!;
    try #expect(grow[0].contains("grow(self: *Box, by: i32 = 1) void")
        and grow[1].contains("b.grow();\n    b.grow(3);"));
    const one = dropped(&f, "only: i32").!;
    try #expect(one[0].contains("pub fn one() i32")
        and one[1].contains("geo.one() +")
        and one[1].contains("geo.costly(geo.one())"));
    try #expect(dropped(&f, "w: i32, tag") == null
        and dropped(&f, "n: i32) i32 {\n    return 1;\n}\n\npub fn costly") == null);
    try #expect(dropped(&f, "n: i32) i32 {\n    return 1;\n}\n\npub const Box") == null
        and dropped(&f, "by: i32") == null);
}
