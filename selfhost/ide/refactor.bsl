//*
重构（LSP 的 codeAction 的 refactor.*、给代理的 actions）：看语法树和索引出的改动，不改行为。
  抽成常量：选中的正好是一个表达式；
  抽成函数：选中的正好是几条挨着的语句——用到的外面的局部变量当参数（里面改了的传指针），里面声明、后面还用的那一个当返回值；
  就地展开常量：光标在 const 的局部上——用它的地方都换成它的初值，声明去掉；
  反过来写 if：光标在带 else 的 if 上——条件取反，两支对调。
拿不准会不会改变行为的一律不给（中间有 return、跳到外面的 break、抽出去就提前算了的）。诊断带的改法、加文档注释在 actions.bsl。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import basalt.syntax.lexer.{Tok};
import basalt.front.checker.{Span};
import basalt.front.code_index.{Ref};
import basalt.front.module.{is_generic_fn};
import basalt.front.types;
import basalt.front.types.{Type};
import .actions.{Change};
import .analysis.{Analysis};
import .rename.{RenameEdit};
import .type_names.{type_here};

/// [begin, end) 上能做的重构
pub fn refactorings(
    an: *const Analysis, a: mem.Allocator, unit: u32, begin: u32, end: u32, out: *RawList(Change)
) void {
    const text = an.text_of(unit).bytes;
    var from = begin;
    var to = #min(end as usize, text.len) as u32;
    while (from < to and ascii.is_space(text[from])) from += 1;
    while (to > from and ascii.is_space(text[to - 1])) to -= 1;
    const s = Site{ .an, .a, .unit, .text };
    if (from < to) {
        s.extract_constant(from, to, out);
        s.extract_function(from, to, out);
    }
    s.inline_constant(begin, out);
    s.invert_if(begin, out);
}

/// 位置所在行的开头；从行首到 at 是缩进（只有空白）时给出它
pub const LineIndent = struct { bol: u32, indent: []const u8 };

pub fn line_indent(text: []const u8, at: u32) ?LineIndent {
    var bol = at;
    while (bol > 0 and text[bol - 1] != '\n') bol -= 1;
    const indent = text[bol..at];
    for c in indent {
        if (c != ' ' and c != '\t') return null;
    }
    return .{ .bol, .indent };
}

// 抽成函数时，用到的一个外面的局部变量
const Taken = struct {
    decl: Span, name: []const u8, ty: *Type,
    by_pointer: bool = false, // 里面改了它：传指针
    narrowed: bool = false // 用的地方判过空：声明上写的类型不对，按推出来的写
};

const Site = struct {
    an: *const Analysis, a: mem.Allocator, unit: u32, text: []const u8,

    // ---------------------------------------------------------------- 找地方

    // 盖着 [begin, end) 的节点，从顶层声明到最里面的
    fn covering(self: Site, begin: u32, end: u32) []const *ast.Node {
        @allow(.deinit) // 从 a 分配
        var out: RawList(*ast.Node) = .{};
        var level: []const *ast.Node = self.an.prog.units.items[self.unit].module.decls;
        while (true) {
            var next: ?*ast.Node = null;
            for n in level { if (n.span.begin <= begin and n.span.end >= end) next = n; }
            const n = next ?? return out.items;
            out.push(self.a, n);
            @allow(.deinit) // 同上
            var kids: RawList(*ast.Node) = .{};
            ast.children(self.a, n, &kids);
            level = kids.items;
        }
    }

    // 最里面的那个函数 / 测试块
    fn function_of(_: Site, path: []const *ast.Node) ?*ast.Node {
        var out: ?*ast.Node = null;
        for n in path { if (n.data == .fn_decl or n.data == .test_decl) out = n; }
        return out;
    }

    fn walk(self: Site, n: *ast.Node) []const *ast.Node {
        @allow(.deinit) // 从 a 分配
        var out: RawList(*ast.Node) = .{};
        ast.walk(self.a, n, &out);
        return out.items;
    }

    // 写在 at（正好是名字的开头）的名字指到哪
    fn ref_at(self: Site, at: u32) ?*const Ref {
        for *r in self.an.index.refs.items { if (r.use.unit == self.unit and r.use.begin == at) return r; }
        return null;
    }

    fn slice(self: Site, s: ast.Span) []const u8 {
        return self.text[s.begin..s.end];
    }

    fn edit(self: Site, begin: u32, end: u32, text: []const u8) RenameEdit {
        return .{ .at = .{ .unit = self.unit, .begin, .end }, .text };
    }

    // stem 起头、这个文件里还没有的名字
    fn fresh_name(self: Site, stem: []const u8, where: []const u8) []const u8 {
        var name = stem;
        var n: u32 = 2;
        while (where.contains_word(name)) : (n += 1) name = fmt.alloc_print(self.a, $"{stem}{n}");
        return name;
    }

    // ---------------------------------------------------------------- 抽成常量

    // 从 n 往下找正好是 [begin, end) 的、能抽出去的最里面那个表达式：best 是从顶层声明到它的一串节点
    fn find_path(
        self: Site, n: *ast.Node, begin: u32, end: u32, path: *RawList(*ast.Node), best: *RawList(*ast.Node)
    ) void {
        if (n.span.begin > begin or n.span.end < end) return;
        path.push(self.a, n);
        if (n.span.begin == begin and n.span.end == end and extractable(n)) { // 同一段的取最里面的
            best.clear();
            best.append_slice(self.a, path.items);
        }
        var kids: RawList(*ast.Node) = .{};
        ast.children(self.a, n, &kids);
        for k in kids.items { self.find_path(k, begin, end, path, best); }
        _ = path.pop();
        kids.deinit(self.a);
    }

    // 在选中的表达式所在的语句前面加 const value = …;，原处换成 value。抽出去就是提前算一次，会改变行为的不抽：
    // 循环的条件 / 序列、短路的右边（and / or / ?? / catch）、if / switch 表达式的分支、表达式体的 lambda、
    // 查询里（每个元素算一次）、赋值的左边和取地址的操作数（抽出去就是另一个地方了）
    fn extract_constant(self: Site, begin: u32, end: u32, out: *RawList(Change)) void {
        const a = self.a;
        const text = self.text;
        var path: RawList(*ast.Node) = .{};
        defer path.deinit(a);
        var best: RawList(*ast.Node) = .{};
        defer best.deinit(a);
        for d in self.an.prog.units.items[self.unit].module.decls { self.find_path(d, begin, end, &path, &best); }
        const nodes = best.items;
        var stmt: usize = 0; // 最里面的「块里的一条语句」
        for i in [1..nodes.len) {
            if (nodes[i - 1].data == .block and nodes[i - 1].data.block.stmts.contains(nodes[i])) stmt = i;
        }
        if (stmt == 0 or stmt + 1 >= nodes.len) return; // 不在函数体里，或者选中的就是整条语句
        const s = nodes[stmt];
        if (nodes[nodes.len - 1].data == .istring) return; // 插值的字符串不是值：直接给 print、fmt 才行
        switch (s.data) {
            .while_loop, .for_loop => return,
            else => {},
        }
        for k in [stmt .. nodes.len - 1) {
            const p = nodes[k];
            const c = nodes[k + 1];
            switch (p.data) {
                .binary => |b| if (c == b.rhs and (b.op == .kw_and or b.op == .kw_or or b.op == .question2)) return,
                .catch_expr => |ct| if (c == ct.rhs) return,
                .if_expr => |i| if (c != i.cond) return,
                .switch_expr => |sw| if (c != sw.operand) return,
                .lambda, .query, .while_loop, .for_loop => return,
                .assign => |asg| if (c == asg.lhs) return,
                .unary => |u| if (u.op == .amp) return,
                else => {},
            }
        }
        const name = self.fresh_name("value", self.slice(nodes[0].span)); // 所在的声明里已经有这个词就加个数
        const expr_text = text[begin..end];
        var edits = List(RenameEdit).init(a);
        if (line_indent(text, s.span.begin)) |li| {
            edits.push(self.edit(li.bol, li.bol, fmt.alloc_print(a, $"{li.indent}const {name} = {expr_text};\n")));
        } else { // 语句前面同一行还有别的
            edits.push(self.edit(s.span.begin, s.span.begin, fmt.alloc_print(a, $"const {name} = {expr_text}; ")));
        }
        edits.push(self.edit(begin, end, name));
        out.push(a, .{
            .title = fmt.alloc_print(a, $"Extract into a constant '{name}'"),
            .kind = "refactor.extract",
            .edits = edits.to_owned_slice(), .fresh = name
        });
    }

    // ---------------------------------------------------------------- 抽成函数

    // 正好是选中的那几条挨着的语句；不是（切到半条、不在一个块里）是空的
    fn chosen(_: Site, path: []const *ast.Node, begin: u32, end: u32) []const *ast.Node {
        var block: ?*ast.Node = null;
        for n in path { if (n.data == .block) block = n; }
        const stmts = (block ?? return &.{}).data.block.stmts;
        var from: usize = stmts.len;
        var to: usize = 0;
        for s, i in stmts, [0..) {
            if (s.span.end <= begin or s.span.begin >= end) continue;
            if (s.span.begin < begin or s.span.end > end) return &.{};
            from = #min(from, i);
            to = i + 1;
        }
        return if (from < to) stmts[from..to] else &.{};
    }

    fn extract_function(self: Site, begin: u32, end0: u32, out: *RawList(Change)) void {
        const a = self.a;
        var end = end0;
        while (end < self.text.len as u32 and self.text[end] == ';') end += 1; // 没选上末尾的分号
        const path = self.covering(begin, end0);
        const stmts = self.chosen(path, begin, end);
        const home = self.function_of(path) ?? return;
        if (stmts.len == 0) return;
        if (home.data == .fn_decl and is_generic_fn(home.data.fn_decl)) return; // 类型参数要跟着传，先不管
        var fallible = false;
        for s in stmts {
            if (s.data == .defer_stmt) return; // 抽出去就提前放掉了
            if (!self.stays(s, 0, &fallible)) return;
        }
        const taken = self.taken(stmts, home, begin, end) ?? return;
        // 里面声明、后面还用的：一个当返回值，几个就不抽
        var result: ?*const Ref = null;
        for *r in self.an.index.refs.items {
            if (r.use.unit != self.unit or r.use.begin < end or r.use.begin >= home.span.end) continue;
            if (r.decl.unit != self.unit or r.decl.begin < begin or r.decl.begin >= end) continue;
            if (result) |x| { if (x.decl.begin != r.decl.begin) return; }
            result = r;
        }
        var result_type: []const u8 = "void";
        if (result) |r| result_type = self.type_text(r.decl, r.detail.ty ?? return) ?? return;
        // 参数、实参：在类型里的、用到 self 的写成方法
        var inside = false;
        for n in path { inside = inside or n.data == .container_type; }
        var params: []const u8 = "";
        var args: []const u8 = "";
        var call: []const u8 = "";
        const name = self.fresh_name("extracted", self.text);
        for t in taken {
            const ty = (if (t.narrowed) type_here(self.an, a, self.unit, t.ty)
                else self.type_text(t.decl, t.ty)) ?? return;
            const star = if (t.by_pointer) "*" else "";
            const gap = if (params.len == 0) "" else ", ";
            params = fmt.alloc_print(a, $"{params}{gap}{t.name}: {star}{ty}");
            if (t.name == "self" and inside) { call = "self."; continue; }
            const amp = if (t.by_pointer) "&" else "";
            args = fmt.alloc_print(a, $"{args}{if (args.len == 0) "" else ", "}{amp}{t.name}");
        }
        const at = line_indent(self.text, home.span.begin) ?? self.first_on_line(home.span.begin);
        const base = (line_indent(self.text, stmts[0].span.begin) ?? return).indent;
        const inner = fmt.alloc_print(a, $"{at.indent}    ");
        var code = self.moved_text(stmts, taken, begin, end, base, inner);
        if (result) |r| code = fmt.alloc_print(a, $"{code}\n{inner}return {self.slice_of(r.decl)};");
        const bang = if (fallible) "!" else "";
        const again = if (fallible) "try " else "";
        const keeps = if (result) |r| fmt.alloc_print(
            a, $"{if (r.is_mut) "var" else "const"} {self.slice_of(r.decl)} = "
        ) else "";
        const edits = mem.alloc(a, RenameEdit, 2);
        edits[0] = self.edit(begin, end, fmt.alloc_print(a, $"{keeps}{again}{call}{name}({args});"));
        edits[1] = self.edit(home.span.end, home.span.end, fmt.alloc_print(
            a, $"\n\n{at.indent}fn {name}({params}) {bang}{result_type} {{\n{code}\n{at.indent}}}"
        ));
        out.push(a, .{
            .title = fmt.alloc_print(a, $"Extract into a function '{name}'"), .kind = "refactor.extract", .edits,
            .fresh = name
        });
    }

    // 正好写在 s 的表达式的类型（判过空的是缩小以后的）
    fn type_at(self: Site, s: Span) ?*Type {
        for x in self.an.index.types.items {
            if (x.span.unit == s.unit and x.span.begin == s.begin and x.span.end == s.end)
                return #const_cast(x.ty);
        }
        return null;
    }

    fn slice_of(self: Site, s: Span) []const u8 {
        return self.text[s.begin..s.end];
    }

    // 声明前面同一行还有东西（pub fn 的 pub 在节点外面）：缩进取那一行的
    fn first_on_line(self: Site, at: u32) LineIndent {
        var bol = at;
        while (bol > 0 and self.text[bol - 1] != '\n') bol -= 1;
        var i = bol;
        while (i < at and (self.text[i] == ' ' or self.text[i] == '\t')) i += 1;
        return .{ .bol, .indent = self.text[bol..i] };
    }

    // 控制流不跑到外面去：没有 return、跳到外面循环的 break / continue；loops 是里面套了几层循环。遇到 try 记下来
    fn stays(self: Site, n: *ast.Node, loops: u32, fallible: *bool) bool {
        var deeper = loops;
        switch (n.data) {
            .return_expr => return false,
            .break_expr => |label| return label.len == 0 and loops != 0,
            .continue_expr => |x| return x.label.len == 0 and loops != 0,
            .lambda => return true, // 里面的 return 是它自己的
            .try_expr => { fallible.* = true; },
            .while_loop, .for_loop => { deeper += 1; },
            .fn_decl => return true,
            else => {},
        }
        var kids: RawList(*ast.Node) = .{};
        defer kids.deinit(self.a);
        ast.children(self.a, n, &kids);
        for k in kids.items { if (!self.stays(k, deeper, fallible)) return false; }
        return true;
    }

    // 里面用到的外面的局部变量，按声明的先后；弄不清的（类型推不出、改了简写着用的）是 null
    fn taken(self: Site, stmts: []const *ast.Node, home: *ast.Node, begin: u32, end: u32) ?[]const Taken {
        const a = self.a;
        @allow(.deinit) // 从 a 分配
        var list: RawList(Taken) = .{};
        for *r in self.an.index.refs.items {
            if (r.use.unit != self.unit or r.use.begin < begin or r.use.begin >= end) continue;
            if (r.kind != .local and r.kind != .param) continue;
            if (r.decl.unit != self.unit or r.decl.begin < home.span.begin or r.decl.begin >= home.span.end) continue;
            if (r.decl.begin >= begin and r.decl.begin < end) continue; // 里面自己声明的
            var known = false;
            for x in list.items { known = known or x.decl.begin == r.decl.begin; }
            if (known) continue;
            const ty = r.detail.ty ?? return null;
            if (types.has_error(ty) or ty.data == .meta) return null;
            const by_pointer = r.is_mut and self.changes(stmts, r.decl);
            // 可空的在外面判过空（用的地方类型缩小了）：里面改了它，外面接着用时编译器就不知道它非空了；只读的照缩小以后的类型传
            const seen = self.type_at(r.use);
            if (ty.data == .optional and seen == null) return null; // 用的地方是不是判过空，看不出来（k as i32）
            const now = seen ?? ty;
            if (by_pointer and (ty.data == .optional or now != ty)) return null;
            list.push(a, .{
                .decl = r.decl,
                .name = self.slice_of(r.decl),
                .ty = now,
                .by_pointer,
                .narrowed = now != ty
            });
        }
        list.items.sort_by(|x, y| => x.decl.begin < y.decl.begin);
        return list.items;
    }

    // 语句里改没改 decl 这个变量：赋值、取地址、切一段（xs[a..b] 能经它改）、按引用捕获、当方法的接收者（方法可能收指针）
    fn changes(self: Site, stmts: []const *ast.Node, decl: Span) bool {
        for s in stmts {
            for n in self.walk(s) {
                if (n.data is .for_loop loop) { // for *x in xs
                    for cap, i in loop.captures, [0..) {
                        if (cap.by_ref and i < loop.operands.len and self.is_root(loop.operands[i], decl)) return true;
                    }
                }
                const touched: ?*ast.Node = switch (n.data) {
                    .assign => |x| x.lhs,
                    .slice => |x| x.base,
                    .unary => |x| if (x.op == .amp) x.operand else null,
                    .call => |x| if (x.callee.data is .field f) f.base else null,
                    else => null,
                };
                if (touched) |x| { if (self.is_root(x, decl)) return true; }
            }
        }
        return false;
    }

    // x、x.f、x[i].g 这些：最里面的名字是 decl
    fn is_root(self: Site, n0: *ast.Node, decl: Span) bool {
        var n = n0;
        while (true) {
            switch (n.data) {
                .field => |f| { n = f.base; },
                .index => |x| { n = x.base; },
                .slice => |x| { n = x.base; },
                .ident => {
                    const r = self.ref_at(n.span.begin) ?? return false;
                    return r.decl.unit == decl.unit and r.decl.begin == decl.begin;
                },
                else => return false,
            }
        }
    }

    // 变量的类型写成字：声明上写了的照抄（里面用到局部的名字的不行：[head.len]u8），没写的按推出来的写；写不出来（匿名的、编译期才有的）是 null
    fn type_text(self: Site, decl: Span, ty: *Type) ?[]const u8 {
        if (self.written_type(decl)) |t| {
            var local = false;
            for r in self.an.index.refs.items {
                local = local or r.use.unit == self.unit and r.use.begin >= t.begin and r.use.end <= t.end
                    and (r.kind == .local or r.kind == .param);
            }
            if (!local) return self.slice(t);
        }
        return type_here(self.an, self.a, self.unit, ty);
    }

    // 声明上写的类型在哪
    fn written_type(self: Site, decl: Span) ?ast.Span {
        for n in self.covering(decl.begin, decl.end) {
            switch (n.data) {
                .var_decl => |v| if (v.name_span.begin == decl.begin) if (v.ty) |t| return t.span,
                .fn_decl => |f| for p in f.params {
                    const t = p.ty ?? continue;
                    if (self.text[decl.begin..].starts_with(p.name) and t.span.begin > decl.begin
                        and self.text[decl.end..t.span.begin].trim() == ":") return t.span;
                },
                else => {},
            }
        }
        return null;
    }

    // 搬过去的字：缩进换成新函数里的，传指针的变量改成经指针用
    fn moved_text(
        self: Site, stmts: []const *ast.Node, taken: []const Taken, begin: u32, end: u32, base: []const u8,
        inner: []const u8
    ) []const u8 {
        const a = self.a;
        var spots: RawList(u32) = .{}; // 后面要加 .* 的位置
        defer spots.deinit(a);
        var amps: RawList(u32) = .{}; // 要去掉的 &
        defer amps.deinit(a);
        var short: RawList(ast.Span) = .{}; // 简写的字段 .{ .n }：写全成 .n = n.*
        defer short.deinit(a);
        for s in stmts {
            for n in self.walk(s) {
                var kids: RawList(*ast.Node) = .{};
                defer kids.deinit(a);
                ast.children(a, n, &kids);
                for k in kids.items {
                    if (k.data == .enum_lit) { // 简写的字段 .{ .n }
                        const name = ast.Span{ .begin = k.span.begin + 1, .end = k.span.end };
                        if (self.passed_by_pointer(name.begin, taken) == null) continue;
                        short.push(a, name);
                        spots.push(a, name.end);
                        continue;
                    }
                    if (k.data != .ident) continue;
                    const t = self.passed_by_pointer(k.span.begin, taken) ?? continue;
                    // x.f：指针上取字段自己解一层；x 本来就是指针的要先解开这一层
                    if (n.data == .field and t.ty.data != .pointer) continue;
                    if (n.data is .unary u and u.op == .amp) { amps.push(a, n.span.begin); continue; }
                    spots.push(a, k.span.end);
                }
            }
            if (s.data == .ident and self.passed_by_pointer(s.span.begin, taken) != null) spots.push(a, s.span.end);
        }
        var text = List(u8).init(a);
        text.append_slice(inner);
        var i = begin;
        while (i < end) : (i += 1) {
            if (spots.items.contains(i)) text.append_slice(".*");
            if (amps.items.contains(i)) continue;
            for s in short.items { if (s.begin == i) text.append_slice(fmt.alloc_print(a, $"{self.slice(s)} = ")); }
            const ch = self.text[i];
            text.push(ch);
            if (ch != '\n') continue;
            const rest = self.text[i + 1 .. end];
            if (rest.len == 0 or rest[0] == '\n' or rest[0] == '\r') continue; // 空行不加缩进
            text.append_slice(inner);
            if (rest.starts_with(base)) i += base.len as u32;
        }
        if (spots.items.contains(end)) text.append_slice(".*");
        return text.to_owned_slice();
    }

    // 写在 at 的名字是传指针进去的哪个变量
    fn passed_by_pointer(self: Site, at: u32, taken: []const Taken) ?Taken {
        for r in self.an.index.refs.items { // 简写的字段在同一处还有字段名那一条，要都看
            if (r.use.unit != self.unit or r.use.begin != at or r.decl.unit != self.unit) continue;
            for t in taken { if (t.by_pointer and t.decl.begin == r.decl.begin) return t; }
        }
        return null;
    }

    // ---------------------------------------------------------------- 就地展开

    fn inline_constant(self: Site, at: u32, out: *RawList(Change)) void {
        const a = self.a;
        // 光标在声明的名字上，或者在一处用它的地方
        var decl = Span{ .unit = self.unit, .begin = at, .end = at };
        for r in self.an.index.refs.items {
            if (r.use.unit == self.unit and r.use.begin <= at and at <= r.use.end and r.kind == .local
                and r.decl.unit == self.unit) decl = r.decl;
        }
        const path = self.covering(decl.begin, decl.end);
        var found: ?*ast.Node = null;
        for n, i in path, [0..) {
            if (n.data != .var_decl or i == 0 or path[i - 1].data != .block) continue;
            const s = n.data.var_decl.name_span;
            if (s.begin <= decl.begin and decl.end <= s.end) found = n;
        }
        const n = found ?? return;
        const v = n.data.var_decl;
        const value = v.value ?? return;
        if (!v.is_const or v.pattern != null or v.is_comptime or v.attrs.len != 0) return;
        var uses: usize = 0;
        for r in self.an.index.refs.items {
            if (r.use.unit != self.unit or r.decl.unit != self.unit or r.decl.begin != v.name_span.begin) continue;
            uses += 1;
        }
        if (uses == 0) return;
        for x in self.walk(value) {
            switch (x.data) {
                .call, .builtin_call => { if (uses > 1) return; }, // 展开就多算几遍
                .try_expr, .return_expr, .break_expr, .continue_expr, .lambda, .block => return,
                else => {},
            }
        }
        var given = self.slice(value.span);
        if (v.ty) |t| { // 类型写在声明上的：跟着值走
            switch (value.data) {
                .anon_init => { given = fmt.alloc_print(a, $"{self.slice(t.span)}{given[1..]}"); },
                .enum_lit, .null_lit, .undefined_lit => return,
                else => { given = fmt.alloc_print(a, $"({given} as {self.slice(t.span)})"); },
            }
        }
        const single = v.ty != null or atom(value);
        var edits = List(RenameEdit).init(a);
        for r in self.an.index.refs.items {
            if (r.use.unit != self.unit or r.decl.unit != self.unit or r.decl.begin != v.name_span.begin) continue;
            if (self.in_text(r.use.begin) and (given.contains("\"") or !single)) return; // 插值里的洞：放不下引号、冒号
            const put: []const u8 = if (self.short(r.use.begin)) fmt.alloc_print(a, $"{v.name} = {given}")
                else if (single or self.alone(r.use)) given
                else fmt.alloc_print(a, $"({given})");
            edits.push(self.edit(r.use.begin, r.use.end, put));
        }
        const li = self.first_on_line(n.span.begin);
        const whole = li.bol + li.indent.len as u32 == n.span.begin;
        var from = if (whole) li.bol else n.span.begin;
        var to = n.span.end;
        if (whole and to < self.text.len as u32 and self.text[to] == '\n') to += 1;
        edits.push(self.edit(from, to, ""));
        out.push(a, .{
            .title = fmt.alloc_print(a, $"Inline '{v.name}'"), .kind = "refactor.inline",
            .edits = edits.to_owned_slice()
        });
    }

    // 简写的字段 .{ .x }：x 这个局部变量写在点后面（0..n 的不是）；换成别的就得写全 .x = …
    fn short(self: Site, at: u32) bool {
        return at > 0 and self.text[at - 1] == '.' and (at == 1 or self.text[at - 2] != '.');
    }

    // 位置在插值字符串里
    fn in_text(self: Site, at: u32) bool {
        for n in self.covering(at, at + 1) { if (n.data == .istring) return true; }
        return false;
    }

    // 用的地方两边是括号、逗号、等号、分号：换成表达式不用再加括号
    fn alone(self: Site, s: Span) bool {
        var b = s.begin;
        while (b > 0 and ascii.is_space(self.text[b - 1])) b -= 1;
        var e = s.end;
        while (e < self.text.len as u32 and ascii.is_space(self.text[e])) e += 1;
        const before = if (b == 0) '\n' else self.text[b - 1];
        const after = if (e == self.text.len as u32) '\n' else self.text[e];
        const opened = before in .{ '(', ',', '[', '{' }
            or (before == '=' and b >= 2 and !(self.text[b - 2] in .{ '=', '!', '<', '>' }))
            or self.text[0..b].ends_with("return");
        return opened and after in .{ ')', ',', ']', '}', ';' };
    }

    // ---------------------------------------------------------------- 反过来写 if

    fn invert_if(self: Site, at: u32, out: *RawList(Change)) void {
        const path = self.covering(at, at);
        var found: ?*ast.Node = null;
        for n in path { if (n.data is .if_expr i and at <= i.cond.span.end) found = n; }
        const n = found ?? return;
        const i = n.data.if_expr;
        const other = i.otherwise ?? return;
        if (i.capture != null or i.else_capture != null or other.data == .if_expr or i.then.data == .if_expr) return;
        for x in self.walk(i.cond) { if (x.data == .is_bind) return; } // 条件里取的名字只有 then 那支有
        // 只有一支是 { … } 的（当语句用的）：不带花括号的那支换到后面要有分号，换到前面就没有
        var end = other.span.end;
        var last = self.slice(i.then.span);
        if (other.data == .block and i.then.data != .block) {
            if (self.text[end..].trim_start().starts_with("else")) return;
            last = fmt.alloc_print(self.a, $"{last};");
        } else if (other.data != .block and i.then.data == .block and self.text[end..].starts_with(";")) end += 1;
        const edits = mem.alloc(self.a, RenameEdit, 3);
        edits[0] = self.edit(i.cond.span.begin, i.cond.span.end, self.negated(i.cond));
        edits[1] = self.edit(i.then.span.begin, i.then.span.end, self.slice(other.span));
        edits[2] = self.edit(other.span.begin, end, last);
        out.push(self.a, .{ .title = "Invert this 'if'", .kind = "refactor.rewrite", .edits });
    }

    // 条件取反：== 和 != 互换，整数的大小比较反过来，!x 去掉 !，a and b 是 !a or !b（每一段各自取反），别的外面加 !
    fn negated(self: Site, n: *ast.Node) []const u8 {
        const a = self.a;
        const text = self.slice(n.span);
        switch (n.data) {
            .bool_lit => |on| return if (on) "false" else "true",
            .unary => |u| if (u.op == .bang) return self.slice(u.operand.span),
            .binary => |b| {
                if (b.op in .{ .kw_and, .kw_or }) {
                    const before = self.text[b.lhs.span.end..b.op_span.begin].replace(a, ")", "");
                    const after = self.text[b.op_span.end..b.rhs.span.begin].replace(a, "(", "");
                    const word = if (b.op == .kw_and) "or" else "and";
                    return fmt.alloc_print(a, $"{self.part(b.lhs, b.op)}{before}{word}{after}{self.part(b.rhs, b.op)}");
                }
                const op: []const u8 = switch (b.op) {
                    .eq_eq => "!=",
                    .bang_eq => "==",
                    .lt => ">=",
                    .gt_eq => "<",
                    .gt => "<=",
                    .lt_eq => ">",
                    else => "",
                };
                const ordered = b.op in .{ .lt, .gt, .lt_eq, .gt_eq };
                if (op.len != 0 and (!ordered or self.whole_number(b.lhs))) {
                    const left = self.text[n.span.begin..b.op_span.begin];
                    return fmt.alloc_print(a, $"{left}{op}{self.text[b.op_span.end..n.span.end]}");
                }
            },
            else => {},
        }
        return if (atom(n)) fmt.alloc_print(a, $"!{text}") else fmt.alloc_print(a, $"!({text})");
    }

    // and / or 的一段取反；里面是另一种的要括起来
    fn part(self: Site, n: *ast.Node, op: Tok) []const u8 {
        if (n.data is .binary b) if (b.op in .{ .kw_and, .kw_or } and b.op != op) {
            return fmt.alloc_print(self.a, $"({self.negated(n)})");
        };
        return self.negated(n);
    }

    // 是整数（浮点有 NaN，!(a < b) 不是 a >= b）
    fn whole_number(self: Site, n: *ast.Node) bool {
        const t = self.type_at(.{ .unit = self.unit, .begin = n.span.begin, .end = n.span.end }) ?? return false;
        return t.data == .int;
    }
};

// 能当一个值抽出去的表达式
fn extractable(n: *const ast.Node) bool {
    return switch (n.data) {
        .ident, .int_lit, .float_lit, .char_lit, .string_lit, .istring, .bool_lit, .enum_lit, .anon_init, .typed_init,
        .field, .index, .slice, .deref,
        .unwrap_error, .error_lit, .catch_expr, .call, .builtin_call, .binary, .unary, .as_expr, .in_expr, .lambda,
        .comptime_expr, .query, .if_expr, .switch_expr => true,
        else => false,
    };
}

// 不用加括号的：名字、字面量、调用、取字段
fn atom(n: *const ast.Node) bool {
    return switch (n.data) {
        .ident, .int_lit, .float_lit, .char_lit, .string_lit, .istring, .bool_lit, .enum_lit, .typed_init, .field,
        .index, .slice, .deref, .unwrap_error, .call, .builtin_call, .null_lit => true,
        else => false,
    };
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

// source 里 «…» 是选中的（«» 是光标）；套上标题以 title 开头的那个重构，给改完的字。没给这一个是 "-"
test fn refactored(a: mem.Allocator, source: []const u8, title: []const u8) ![]const u8 {
    const from = source.index_of("«").!;
    const to = source.index_of("»").! - "«".len;
    const text = source.replace(a, "«", "").replace(a, "»", "");
    const files = [_][2][]const u8{.{ "app.bsl", text }};
    var f = try Fixture.init(testing.allocator(), "refactorings", files[0..], "app.bsl");
    defer f.deinit();
    if (f.an.w.errors != 0) return "the source has errors";
    @allow(.deinit) // 在 f 的区里
    var out: RawList(Change) = .{};
    refactorings(f.an, f.arena.allocator(), f.unit("app.bsl"), from as u32, to as u32, &out);
    for x in out.items {
        if (!x.title.starts_with(title)) continue;
        const edits = mem.dupe(a, RenameEdit, x.edits);
        edits.sort_by(|p, q| => p.at.begin < q.at.begin);
        @allow(.deinit) // 交出去
        var done = List(u8).init(a);
        var at: usize = 0;
        for e in edits {
            done.append_slice(text[at..e.at.begin]);
            done.append_slice(e.text);
            at = e.at.end;
        }
        done.append_slice(text[at..]);
        return done.items;
    }
    return "-";
}

test "抽成函数：用到的当参数，里面改了的传指针，后面还用的当返回值；带 try 的函数返回错误、调用前面写 try" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try refactored(a,
        \\import std.io;
        \\
        \\pub fn main() void {
        \\    const xs = [_]u32{ 1, 2, 3 };
        \\    var calls: u32 = 0;
        \\    «var sum: u32 = 0;
        \\    for x in &xs {
        \\        sum += x;
        \\    }
        \\
        \\    calls += 1;»
        \\    io.println($"{sum} {calls}");
        \\}
        \\
        , "Extract into a function");
    try #expect(plain ==
        \\import std.io;
        \\
        \\pub fn main() void {
        \\    const xs = [_]u32{ 1, 2, 3 };
        \\    var calls: u32 = 0;
        \\    var sum = extracted(xs, &calls);
        \\    io.println($"{sum} {calls}");
        \\}
        \\
        \\fn extracted(xs: [3]u32, calls: *u32) u32 {
        \\    var sum: u32 = 0;
        \\    for x in &xs {
        \\        sum += x;
        \\    }
        \\
        \\    calls.* += 1;
        \\    return sum;
        \\}
        \\
    );
    const failing = try refactored(a,
        \\import std.core.fmt;
        \\
        \\const Total = struct {
        \\    n: i32 = 0,
        \\
        \\    fn add(self: *Total, s: []const u8) !void {
        \\        «const n = try fmt.parse_int(i32, s, 10);
        \\        self.n += n;»
        \\    }
        \\};
        \\
        \\pub fn main() !void {
        \\    var t = Total{};
        \\    try t.add("3");
        \\}
        \\
        , "Extract into a function");
    try #expect(failing.contains("        try self.extracted(s);\n    }\n\n    fn extracted(self: *Total, s: []const u8) !void {\n"));
    try #expect(failing.contains("        const n = try fmt.parse_int(i32, s, 10);\n        self.n += n;\n    }\n};"));
}

test "抽成函数：中间有 return、跳到外面的 break、defer，后面用到两个，切到半条的，都不给" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for body in [_][]const u8{
        "«if (n == 0) return;»", "«defer n += 1;»\n    n += 2;", "for i in [0..3) { «if (i == n) break;» }",
        "«const a = n;\n    const b = n + 1;»\n    n = a + b;", "«n += 1» + 2;"
    } {
        const source = fmt.alloc_print(a, $"pub fn main() void {{\n    var n: usize = 1;\n    {body}\n}}\n");
        try #expect(try refactored(a, source, "Extract into a function") == "-");
    }
    // 循环整个抽走：里面的 break 是它自己的
    const whole = try refactored(
        a,
        "pub fn main() void {\n    var n: usize = 1;\n    «for i in [0..3) { if (i == n) break; }\n    n = 2;»\n    _ = n;\n}\n",
        "Extract into a function"
    );
    try #expect(whole.contains("    extracted(&n);\n") and whole.contains("if (i == n.*) break; }\n    n.* = 2;\n}"));
}

test "抽成函数：改的变量本来就是指针，取字段前先解开传进去的那一层；类型照这个文件里看得到的名字写" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const got = try refactored(
        arena.allocator(),
        "const Node = struct { next: ?*Node = null, n: u32 = 0 };\n\npub fn main() void {\n    var b = Node{ .n = 1 };\n    var a = Node{ .next = &b };\n    var p = &a;\n    «p = p.next ?? p;»\n    _ = p.n;\n}\n",
        "Extract into a function"
    );
    try #expect(got.contains("    extracted(&p);\n"));
    try #expect(got.contains("fn extracted(p: **Node) void {\n    p.* = p.*.next ?? p.*;\n}"));
}

test "就地展开、抽成函数：简写的字段 .{ .n } 写全" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const inlined = try refactored(
        a,
        "const P = struct { n: u32 };\n\npub fn main() void {\n    const m: [2]u32 = .{ 1, 2 };\n    const «»n = m[0];\n    const p = P{ .n };\n    _ = m[0..n + 1];\n    _ = p;\n}\n",
        "Inline 'n'"
    );
    try #expect(inlined.contains("P{ .n = m[0] };") and inlined.contains("m[0..m[0] + 1]"));
    const moved = try refactored(
        a,
        "const P = struct { n: u32 };\n\npub fn main() void {\n    var n: u32 = 1;\n    var p = P{ .n };\n    «n += 1;\n    p = P{ .n };»\n    _ = .{ n, p };\n}\n",
        "Extract into a function"
    );
    try #expect(moved.contains("    n.* += 1;\n    p.* = P{ .n = n.* };"));
}

test "就地展开常量：每处换成初值、该加括号的加上，声明去掉；要多算几遍的、var、解构的不给" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const twice = try refactored(
        a,
        "fn f(a: u32, b: u32) u32 {\n    const «»n = a + b;\n    const m = n;\n    return n * 2 + m;\n}\n\npub fn main() void {\n    _ = f(1, 2);\n}\n",
        "Inline 'n'"
    );
    try #expect(twice.starts_with("fn f(a: u32, b: u32) u32 {\n    const m = a + b;\n    return (a + b) * 2 + m;\n}"));
    const typed = try refactored(
        a, "fn f(a: u8) u32 {\n    const n: u32 = a;\n    return «»n;\n}\n\npub fn main() void {\n    _ = f(1);\n}\n",
        "Inline 'n'"
    );
    try #expect(typed.starts_with("fn f(a: u8) u32 {\n    return (a as u32);\n}"));
    for body in [_][]const u8{
        "const «»n = g();\n    _ = n + n;", "var «»n: u32 = 1;\n    n += 1;",
        "const .{ «»n, _ } = .{ 1 as u32, 2 as u32 };\n    _ = n;"
    } {
        const source = fmt.alloc_print(
            a, $"fn g() u32 {{\n    return 1;\n}}\n\npub fn main() void {{\n    {body}\n}}\n"
        );
        try #expect(try refactored(a, source, "Inline") == "-");
    }
}

test "反过来写 if：条件取反、两支对调；整数的大小比较直接反，浮点的外面加 !；没有 else、条件里取名字的不给" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const cond: Fn([]const u8) []const u8 = |s| => {
        const source = fmt.alloc_print(
            a,
            $"fn f(x: u32, y: f32, on: bool) u32 {{\n    «»if ({s}) {{\n        return 1;\n    }} else {{\n        return 2;\n    }}\n}}\n\npub fn main() void {{\n    _ = f(1, 2, true);\n}}\n"
        );
        const got = refactored(a, source, "Invert") catch return "failed";
        const from = (got.index_of("if (") ?? return got) + "if (".len;
        const to = got.index_of(") {\n        return 2;").!;
        return got[from..to];
    };
    try #expect(cond("x < 3") == "x >= 3" and cond("x == 3") == "x != 3" and cond("y < 3") == "!(y < 3)");
    try #expect(cond("on") == "!on" and cond("!on") == "on" and cond("on and x == 1") == "!on or x != 1");
    try #expect(cond("on and (x < 1 or !on) and x == 3") == "!on or (x >= 1 and on) or x != 3");
    const none = try refactored(
        a, "pub fn main() void {\n    var n: u32 = 1;\n    «»if (n == 1) n = 2;\n    _ = n;\n}\n", "Invert"
    );
    try #expect(none == "-");
    // 只有一支带花括号：分号跟着不带的那支走
    const head = "pub fn main() void {\n    var n: u32 = 1;\n    ";
    const tail = "\n    _ = n;\n}\n";
    const first = try refactored(a, $"{head}«»if (n == 1) n = 2 else {{ n = 3; }}{tail}", "Invert");
    try #expect(first == fmt.alloc_print(a, $"{head}if (n != 1) {{ n = 3; }} else n = 2;{tail}"));
    const second = try refactored(a, $"{head}«»if (n == 1) {{ n = 3; }} else n = 2;{tail}", "Invert");
    try #expect(second == fmt.alloc_print(a, $"{head}if (n != 1) n = 2 else {{ n = 3; }}{tail}"));
}

import .queries.{Fixture};
