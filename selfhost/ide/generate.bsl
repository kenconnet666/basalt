//*
生成代码：光标在一个结构体的声明里（不在它的函数里）、字段里有要放的、还没写 deinit 时，给出 “Generate 'deinit' for 'X'”（同 JetBrains 的 Alt+Insert）。

    pub fn deinit(self: *X, a: mem.Allocator) void {
        for *x in self.kids.items { x.deinit(a); }     // 容器里装的也有要放的：先一个个放
        self.kids.deinit(a);
        if (self.extra) |*x| x.deinit();
    }

看类型就知道该放的才写：自己有 deinit 的（按它要不要分配器）、装着这样东西的容器 / 数组 / 可选。切片和指针说不准归谁，不写。
分配器从哪来：结构体里有 Allocator 的字段就用它，没有就多一个参数 a。标了 @arena 的字段里的分配器是一起放的：只要分配器的那几样不必放。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import basalt.front.calls.{mem_allocator};
import basalt.front.regions.{takes_allocator};
import basalt.front.types.{Type};
import .actions.{Change};
import .analysis.{Analysis};
import .hover.{type_of_decl};
import .refactor.{line_indent};
import .rename.{RenameEdit};
import .type_names.{type_here};

pub fn generate_action(an: *const Analysis, a: mem.Allocator, unit: u32, at: u32, out: *RawList(Change)) void {
    for d in an.prog.units.items[unit].module.decls {
        if (at < d.span.begin or at > d.span.end or d.data != .var_decl) continue;
        const v = d.data.var_decl;
        const value = v.value ?? return;
        if (value.data != .container_type) return;
        const c = value.data.container_type;
        if (c.kind != .struct_ or c.fields.len == 0) return;
        for f in c.decls { if (f.span.begin <= at and at <= f.span.end) return; } // 在它的函数里
        const t = type_of_decl(an, .{ .unit, .begin = v.name_span.begin, .end = v.name_span.end }) ?? return;
        if (t.data != .struct_) return;
        const alloc = mem_allocator(#const_cast(&an.w)) ?? return;
        const g = Gen{ .an, .a, .unit, .text = an.text_of(unit).bytes, .t, .alloc };
        return g.deinit_for(v.name, c, d.span, out);
    }
}

const Gen = struct {
    an: *const Analysis, @arena a: mem.Allocator, unit: u32, text: []const u8, t: *Type,
    alloc: *Type, // std.core.mem 的 Allocator

    fn deinit_for(
        self: *const Gen, name: []const u8, c: *const ast.Container, whole: ast.Span, out: *RawList(Change)
    ) void {
        const st = self.t.data.struct_;
        if (st.named.methods.contains("deinit")) return;
        // 自己带着分配器的用它
        var give: []const u8 = "";
        var region = false;
        for f in st.fields.items {
            if (f.ty != self.alloc) continue;
            give = fmt.alloc_print(self.a, $"self.{f.name}");
            region = f.arena;
            break;
        }
        var need = false; // 要多一个参数
        var lines = List([]const u8).init(self.a);
        for f in st.fields.items {
            const from = lines.items.len;
            var takes = false;
            self.release(
                fmt.alloc_print(self.a, $"self.{f.name}"), f.ty, if (give.len != 0) give else "a", 0, &takes, &lines
            );
            if (takes and region) lines.truncate(from) // 内存在区里：一起放
            else if (give.len == 0) need = need or takes;
        }
        if (lines.items.len == 0) return;
        var param: []const u8 = "";
        if (need) param = fmt.alloc_print(
            self.a, $", a: {type_here(self.an, self.a, self.unit, self.alloc) ?? "mem.Allocator"}"
        );
        // 放在字段后面、第一个函数前面
        const indent = fmt.alloc_print(self.a, $"{(line_indent(self.text, whole.begin) ?? return).indent}    ");
        const last = c.fields[^1];
        var after = if (last.value) |v| v.span.end else if (last.ty) |x| x.span.end else last.span.end;
        const comma = self.text[after..].starts_with(",");
        if (comma) after += 1;
        while (after as usize < self.text.len and self.text[after] == ' ') after += 1;
        if (self.text[after..].starts_with("//")) { // 字段后面的注释跟着字段
            while (after as usize < self.text.len and self.text[after] != '\n') after += 1;
        }
        var s = List(u8).init(self.a);
        s.append_slice(fmt.alloc_print(self.a, $"\n\n{indent}pub fn deinit(self: *{name}{param}) void {{\n"));
        for x in lines.items { s.append_slice(fmt.alloc_print(self.a, $"{indent}    {x}\n")); }
        s.append_slice(fmt.alloc_print(self.a, $"{indent}}}"));
        if (self.text[after..].trim_start().starts_with("}") and !self.text[after..].starts_with("\n")) s.push('\n'); // 写在一行里的
        var edits = List(RenameEdit).init(self.a);
        if (!comma) {
            const end = if (last.value) |v| v.span.end else if (last.ty) |x| x.span.end else last.span.end;
            edits.push(.{ .at = .{ .unit = self.unit, .begin = end, .end }, .text = "," });
        }
        edits.push(.{ .at = .{ .unit = self.unit, .begin = after, .end = after }, .text = s.items });
        out.push(self.a, .{
            .title = fmt.alloc_print(self.a, $"Generate 'deinit' for '{name}'"), .kind = "refactor.rewrite",
            .edits = edits.items
        });
    }

    // place 上的一个 t 该怎么放，写成几行。takes：用到了分配器；deep：第几层循环（里面的名字不重）
    fn release(
        self: *const Gen, place: []const u8, t: *Type, with: []const u8, deep: usize, takes: *bool,
        out: *List([]const u8)
    ) void {
        const a = self.a;
        const item = if (deep == 0) "x" else fmt.alloc_print(a, $"x{deep + 1}");
        switch (t.data) {
            .optional => |of| {
                const inner = self.inside(item, of, with, deep + 1, takes) ?? return;
                out.push(fmt.alloc_print(a, $"if ({place}) |*{item}| {inner}"));
            },
            .array => |x| {
                const inner = self.inside(item, x.elem, with, deep + 1, takes) ?? return;
                out.push(fmt.alloc_print(a, $"for *{item} in &{place} {{ {inner} }}"));
            },
            .struct_ => |st| {
                const f = st.named.methods.get("deinit") ?? return;
                if (elements(t)) |elem| {
                    if (self.inside(item, elem, with, deep + 1, takes)) |inner|
                        out.push(fmt.alloc_print(a, $"for *{item} in {place}.items {{ {inner} }}"));
                }
                const ps = f.decl.params;
                if (ps.len == 1) return out.push(fmt.alloc_print(a, $"{place}.deinit();"));
                if (ps.len != 2) return;
                if (!takes_allocator(f.decl)) return;
                takes.* = true;
                out.push(fmt.alloc_print(a, $"{place}.deinit({with});"));
            },
            else => {},
        }
    }

    // 里面的一个该怎么放：一行写得下的才写（几层套着的用花括号括起来）；没有要放的是 null
    fn inside(self: *const Gen, item: []const u8, t: *Type, with: []const u8, deep: usize, takes: *bool) ?[]const u8 {
        var lines = List([]const u8).init(self.a);
        self.release(item, t, with, deep, takes, &lines);
        if (lines.items.len == 0) return null;
        if (lines.items.len == 1) return lines.items[0];
        var s = List(u8).init(self.a);
        s.append_slice("{ ");
        for x in lines.items { s.append_slice(x); s.push(' '); }
        s.push('}');
        return s.items;
    }
};

// List、RawList 这样的：东西在 items 里
fn elements(t: *Type) ?*Type {
    for f in t.data.struct_.fields.items {
        if (f.name == "items" and f.ty.data == .slice) return f.ty.data.slice.elem;
    }
    return null;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .actions.{changes};
import .queries.{Fixture};

// 把 deinit 加上以后的源码；没给这一项是 "-"。光标在 « 那里
test fn with_deinit(@arena a: mem.Allocator, marked: []const u8) ![]const u8 {
    const at = marked.index_of("«").!;
    const source = marked.replace(a, "«", "");
    const files = [_][2][]const u8{.{ "app.bsl", source }};
    var f = try Fixture.init(testing.allocator(), "generate", files[0..], "app.bsl");
    defer f.deinit();
    const u = f.unit("app.bsl");
    for c in changes(f.an, a, u, at as u32, at as u32) {
        if (!c.title.starts_with("Generate 'deinit'")) continue;
        var out = List(u8).init(a);
        var from: usize = 0;
        for e in c.edits {
            out.append_slice(source[from..e.at.begin]);
            out.append_slice(e.text);
            from = e.at.end;
        }
        out.append_slice(source[from..]);
        return out.items;
    }
    return "-";
}

test "生成 deinit：自己有 deinit 的字段、容器里装着这样东西的先一个个放、可选的判过再放；没有分配器的字段就多一个参数" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const got = try with_deinit(a,
        \\import std.core.mem;
        \\import std.core.collections.{RawList};
        \\
        \\const Row = struct {
        \\    cells: RawList(u8) = .{},
        \\
        \\    pub fn deinit(self: *Row, a: mem.Allocator) void {
        \\        self.cells.deinit(a);
        \\    }
        \\};
        \\
        \\pub const Sheet = struct {
        \\    «name: []const u8, // 不归它
        \\    rows: RawList(Row) = .{},
        \\    last: ?Row = null,
        \\    pair: [2]Row = .{ .{}, .{} }
        \\};
        \\
    );
    try #expect(got.ends_with(
        \\    pair: [2]Row = .{ .{}, .{} },
        \\
        \\    pub fn deinit(self: *Sheet, a: mem.Allocator) void {
        \\        for *x in self.rows.items { x.deinit(a); }
        \\        self.rows.deinit(a);
        \\        if (self.last) |*x| x.deinit(a);
        \\        for *x in &self.pair { x.deinit(a); }
        \\    }
        \\};
        \\
    ));
}

test "生成 deinit：带着分配器的用它；有了的、没有要放的、光标在函数里的不给；内存在区里的只放别的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const own = try with_deinit(a,
        \\import std.core.mem;
        \\import std.core.collections.{RawList, List};
        \\const Box = struct {
        \\    «a: mem.Allocator,
        \\    xs: RawList(u8) = .{},
        \\    ys: List(u32),
        \\
        \\    fn len(self: *const Box) usize { return self.xs.items.len; }
        \\};
        \\
    );
    try #expect(own.contains(
        \\    ys: List(u32),
        \\
        \\    pub fn deinit(self: *Box) void {
        \\        self.xs.deinit(self.a);
        \\        self.ys.deinit();
        \\    }
        \\
        \\    fn len(
    ));
    try #expect(try with_deinit(a, "const P = struct { «x: i32, name: []const u8 };\n") == "-");
    try #expect(try with_deinit(
        a,
        "import std.core.collections.{List};\nconst P = struct {\n    xs: List(u8),\n    fn n(self: *const P) usize { return «self.xs.items.len; }\n};\n"
    ) == "-");
}
