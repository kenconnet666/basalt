//*
给 LSP 的索引（同 C++ 版的 CodeIndex，compiler/sema/check/index.cpp）：Options.index 给了时检查顺手记，不开不花钱。
- 表达式的类型（悬停）；名字用到的地方 → 声明的地方，带种类（语义着色）和悬停的说明（找引用、跳转、改名）；
- 声明（名字着色：没用到的也着色）；行内提示（没写类型的 const / var 推出来的类型）。
泛型实例、贴进来的 fn 里同一处代码会记几次：查的时候取第一个、去重。查（悬停、跳转……）在 commands/queries.bsl。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..syntax.ast;
import .hir;
import .types;
import .types.{Type};
import .checker.{Span, Checker};
import .body.{Body};

// 名字是什么（LSP 的语义着色、补全的图标；同 C++ 的 SymbolKind）
pub const SymbolKind = enum { local, param, constant, variable, function, method, field, struct_, enum_, union_, interface_, type, enum_member, module, type_param, operator }; // operator：调了 operator 函数的运算符

pub const ExprType = struct { span: Span, ty: []const u8 };

pub const Ref = struct {
    use: Span, // 名字写在哪（字段、方法是 . 后面的名字）
    decl: Span, // 声明（它的名字）在哪
    detail: []const u8, // 悬停时显示的：x: u32、fn add(i32, i32) i32、field x: f32
    kind: SymbolKind = .local,
    is_mut: bool = false, // var 的局部 / 全局变量（着色时别的是 readonly）
    shorthand: bool = false, // 解构的简写 .x：既是字段名又是绑定的同名局部变量（改名时拆成 .x = 名字）
    of_type: Span = .{}, // 值（变量、参数、字段）的类型是结构体 / 枚举 / 联合时它的声明（剥掉指针、可选）：悬停时展开它的成员
};

pub const Decl = struct { name: Span, kind: SymbolKind, is_mut: bool = false };

pub const Hint = struct { at: Span, label: []const u8 };

pub const CodeIndex = struct {
    a: mem.Allocator, // 说明的字符串都从它分配（检查的 arena 放掉以后还在）
    types: List(ExprType) = .{},
    refs: List(Ref) = .{},
    decls: List(Decl) = .{},
    hints: List(Hint) = .{},

    pub fn deinit(self: *CodeIndex) void {
        for t in self.types.items { mem.free(self.a, t.ty); }
        for r in self.refs.items { mem.free(self.a, r.detail); }
        for h in self.hints.items { mem.free(self.a, h.label); }
        self.types.deinit(self.a);
        self.refs.deinit(self.a);
        self.decls.deinit(self.a);
        self.hints.deinit(self.a);
    }

    fn ref(self: *CodeIndex, use: Span, at: Span, detail: []const u8, kind: SymbolKind, is_mut: bool, shorthand: bool) void {
        self.refs.push(self.a, .{ .use, .decl = at, .detail = mem.dupe(self.a, u8, detail).!, .kind, .is_mut, .shorthand }).!;
    }

    // 刚记的那条引用的值的类型（悬停时展开）
    fn typed(self: *CodeIndex, c: *Checker, t: ?*Type) void {
        const d = type_decl(c, t orelse return);
        if (d == null) return;
        const items = self.refs.items;
        items[^1].of_type = d;
    }
};

// 值的类型的声明：剥掉单个指针和可选；写在源码里的结构体、枚举、联合才有（编译器造的、元组没有）
pub fn type_decl(c: *Checker, t0: *Type) ?Span {
    var t = t0;
    while (true) {
        switch (t.data) {
            .pointer => |p| {
                if (p.many) return null;
                t = p.elem;
            },
            .optional => |o| t = o,
            else => break,
        }
    }
    const nt = t.named();
    if (nt == null) return null;
    if (nt.name_span.end <= nt.name_span.begin) return null;
    return c.at_unit(nt.unit, nt.name_span);
}

pub fn kind_of_type(t: *const Type) SymbolKind {
    return switch (t.data) {
        .struct_ => .struct_,
        .enum_ => .enum_,
        .union_ => .union_,
        .interface_ => .interface_,
        else => .type,
    };
}

fn tname(c: *const Checker, t: *const Type) []u8 {
    return types.type_name(c.al(), t);
}

// span 里的名字 name（在开头或者结尾，前后不连着别的字母）：声明的位置常是整个声明，名字在它里面
pub fn index_name_in(c: *const Checker, span: Span, name: []const u8) ?Span {
    if (name.len == 0) return null;
    const t = c.span_text(span);
    const n = name.len as u32;
    const ident: Fn(u8) bool = |ch| => (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch >= 0x80;
    if (t.starts_with(name) and (t.len == name.len or !ident(t[name.len]))) return .{ .unit = span.unit, .begin = span.begin, .end = span.begin + n };
    if (t.ends_with(name) and (t.len == name.len or !ident(t[t.len - name.len - 1]))) return .{ .unit = span.unit, .begin = span.end - n, .end = span.end };
    return null;
}

// 一个声明：名字在 span 里
pub fn index_decl(c: *Checker, span: Span, name: []const u8, kind: SymbolKind, is_mut: bool) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    if (name.len == 0 or name == "_") return;
    if (index_name_in(c, span, name)) |at| ix.decls.push(ix.a, .{ .name = at, .kind, .is_mut }).!;
}

pub fn index_decl_type(c: *Checker, t: *Type) void {
    const nt = t.named();
    if (nt == null) return;
    if (nt.name_span.end > nt.name_span.begin) index_decl(c, c.at(nt.name_span), c.span_text(c.at(nt.name_span)), kind_of_type(t), false);
}

// 一个表达式查完（同 C++ 的 index_expr）：它的类型；名字（局部变量、全局变量、函数、类型）用到的地方 → 声明
// （字段、枚举成员、变体在查到它们的地方记：exprs.bsl 的 member_use）
pub fn index_expr(b: *Body, n: *ast.Node, e: *hir.Expr) void {
    const c = b.x.c;
    const ix = c.w.opts.index;
    if (ix == null) return;
    if (e.ty.data != .error_) ix.types.push(ix.a, .{ .span = b.at(n.span), .ty = mem.dupe(ix.a, u8, tname(c, e.ty)).! }).!;
    if (n.data == .binary and e.data == .call) { // 重载的运算符、符号运算符：运算符本身指到它调的 operator 函数（悬停、跳到定义、着色）
        const f = e.data.call.callee;
        const sig = if (f.ty) |t| tname(c, t) else "?";
        ix.ref(b.at(n.data.binary.op_span), c.at_unit(f.unit, f.decl.name_span), fmt.alloc_print(c.al(), $"fn {f.display}: {sig}").!, .operator, false, false);
        return;
    }
    const callee = if (n.data == .call) n.data.call.callee else n;
    const name: ?ast.Span = switch (callee.data) {
        .ident => callee.span,
        .field => |f| f.name_span,
        else => null,
    };
    const at = b.at(name orelse return);
    var x = e;
    // f(x)、ops[op](…)：经 Fn / *fn 调，名字是被调的那个值
    if (x.data == .call_value and n.data == .call) {
        x = x.data.call_value.callee;
        while (x.data == .deref) x = x.data.deref;
        if (x.data == .field and callee.data != .field) return;
    }
    // 分支缩小后的名字仍指向同一声明，悬停和资源提示显示当前位置真正能用的类型。
    const visible = x.ty;
    if (callee.data == .ident and x.data == .payload and x.data.payload.base.data == .local) {
        x = x.data.payload.base;
    }
    switch (x.data) {
        .local => |l| {
            if (l.hidden) return;
            var detail = fmt.alloc_print(c.al(), $"{l.name}: {tname(c, visible)}").!;
            if (body_resource(visible)) detail = fmt.alloc_print(c.al(), $"{detail}\n// a resource (has 'deinit'): release it with '{l.name}.deinit(…)', or hand it on").!;
            ix.ref(at, l.span, detail, if (l.is_param) .param else .local, l.is_mut, false);
            ix.typed(c, visible);
        },
        .global => |g| {
            ix.ref(at, c.at_unit(g.unit, g.span), fmt.alloc_print(c.al(), $"{if (g.is_mut) "var " else "const "}{g.name}: {if (g.ty) |t| tname(c, t) else "?"}").!, if (g.is_mut) .variable else .constant, g.is_mut, false);
            ix.typed(c, g.ty);
        },
        .call => |cl| if (n.data == .call) fn_ref(c, ix, at, cl.callee),
        .fn_ref => |f| fn_ref(c, ix, at, f),
        .type_value => |t| {
            const nt = t.named();
            if (nt == null) return;
            ix.ref(at, c.at_unit(nt.unit, if (nt.name_span.end > nt.name_span.begin) nt.name_span else nt.span), fmt.alloc_print(c.al(), $"type {tname(c, t)}").!, kind_of_type(t), false, false);
        },
        else => {},
    }
}

fn fn_ref(c: *Checker, ix: *CodeIndex, at: Span, f: *hir.Function) void {
    const decl_at = c.at_unit(f.unit, f.decl.name_span);
    const sig = if (f.ty) |t| tname(c, t) else "?";
    ix.ref(at, decl_at, fmt.alloc_print(c.al(), $"fn {f.display}: {sig}").!, if (f.owner != null) .method else .function, false, false);
}

// 成员用到的地方：字段、枚举的成员、联合的变体（同 C++ 的 index_member）
pub fn index_member(c: *Checker, use: Span, t: *Type, name: []const u8, shorthand: bool) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    const unit = info_unit(t);
    // 编译器造的类型（builtin.Os、#StructField）的成员没有写在源码里：只着色、悬停，没有跳过去的地方
    const where: Fn(ast.Span) Span = |sp| => if (sp.end == 0) Span{} else c.at_unit(unit, sp);
    switch (t.data) {
        .struct_ => |info| {
            const i = info.field_index(name);
            if (i == null) return;
            const f = info.fields.items[i];
            ix.ref(use, where (f.span), fmt.alloc_print(c.al(), $"field {f.name}: {tname(c, f.ty)}").!, .field, false, shorthand);
            ix.typed(c, f.ty);
        },
        .enum_ => |info| {
            const i = info.member_index(name);
            if (i == null) return;
            ix.ref(use, where (info.members.items[i].span), fmt.alloc_print(c.al(), $"{t.named().!.display}.{name}").!, .enum_member, false, false);
        },
        .union_ => |info| {
            const i = info.variant_index(name);
            if (i == null) return;
            const v = info.variants.items[i];
            const payload = if (v.payload.data == .void_) "" else fmt.alloc_print(c.al(), $": {tname(c, v.payload)}").!;
            ix.ref(use, where (v.span), fmt.alloc_print(c.al(), $"{t.named().!.display}.{v.name}{payload}").!, .enum_member, false, false);
        },
        else => {},
    }
}

// 行内提示：没写类型的 const / var 推出来的类型，显示在名字后面
pub fn index_hint(c: *Checker, name: Span, t: *Type) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    if (t.data == .error_) return;
    ix.hints.push(ix.a, .{ .at = .{ .unit = name.unit, .begin = name.end, .end = name.end }, .label = mem.dupe(ix.a, u8, fmt.alloc_print(c.al(), $": {tname(c, t)}").!).! }).!;
}

// 类型是在哪个模块里声明的（字段、成员的位置在它的模块里）
fn info_unit(t: *Type) u32 {
    return if (t.named()) |nt| nt.unit else 0;
}

fn body_resource(t: *Type) bool {
    return body.resource_type(t);
}

import .body;

// ---------------------------------------------------------------- 声明

// 模块里的一个名字解析完（resolve.bsl 的 resolve_symbol）：类型、类型构造器、泛型函数、函数和类型的别名记成声明
// （普通函数、全局变量在 new_function、resolve_global 里记）；import 绑的名字记成用到目标的地方
pub fn index_symbol(c: *Checker, s: *Symbol) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    _ = ix;
    if (s.is_auto) return;
    const d = s.decl;
    if (d == null) return;
    switch (d.data) {
        .fn_decl => if (s.generic) index_decl(c, s.span, s.name, .function, false),
        .var_decl => |v| switch (s.kind) {
            .type => if (s.ty) |t| index_decl(c, s.span, s.name, kind_of_type(t), false),
            .fn_, .alias => index_decl(c, s.span, s.name, .function, false),
            .ctor => { // 类型构造器：名字和参数（List(T: type, comptime n: usize) 的 T、n）
                index_decl(c, s.span, s.name, ctor_kind(v), false);
                for p in v.params { param_self(c, c.at_unit(s.owner, p.span), p); }
            },
            else => {},
        },
        .import_decl => if (s.kind == .alias) import_alias(c, s),
        else => {},
    }
}

fn ctor_kind(v: *ast.VarDecl) SymbolKind {
    const val = v.value;
    if (val == null) return .type;
    if (val.data != .container_type) return .type;
    return if (val.data.container_type.kind == .enum_) .enum_ else .struct_;
}

// import .geo.{Vec2}、import .geo.Vec2：名字 → 目标模块里的声明（import .geo.area as a 的名字不在末尾，不记）
fn import_alias(c: *Checker, s: *Symbol) void {
    const ix = c.w.opts.index.!;
    const t = s.target;
    if (t == null) return;
    if (t.span.end <= t.span.begin) return;
    const n = #min(s.member.len as u32, s.span.end - s.span.begin);
    const name = Span{ .unit = s.span.unit, .begin = s.span.end - n, .end = s.span.end };
    if (c.span_text(name) != s.member) return;
    const k: SymbolKind = switch (t.kind) {
        .fn_ => .function,
        .global => if (t.global) |g| (if (g.is_mut) .variable else .constant) else .constant,
        .type => if (t.ty) |ty| kind_of_type(ty) else .type,
        else => .type,
    };
    ix.ref(name, t.span, s.member, k, false, false);
}

// 函数（方法）的名字和参数；编译期的类型参数（T: type）记成 type_param
pub fn index_fn(c: *Checker, f: *ast.FnDecl, is_method: bool) void {
    if (c.w.opts.index == null) return;
    index_decl(c, c.at(f.name_span), f.name, if (is_method) .method else .function, false);
    for p in f.params { index_decl(c, c.at(p.span), p.name, if (type_param(p)) .type_param else .param, false); }
}

// 只有签名的参数（接口的方法）：声明，悬停是源码里写的 名字: 类型
pub fn index_sig_params(c: *Checker, f: *ast.FnDecl) void {
    if (c.w.opts.index == null) return;
    for p in f.params { param_self(c, c.at(p.span), p); }
}

// 一个参数的声明 + 指向自己的引用（悬停显示 名字: 类型；用到它的地方各自另记）
fn param_self(c: *Checker, span: Span, p: ast.Param) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    if (p.name.len == 0 or p.name == "_") return;
    const at = index_name_in(c, span, p.name);
    if (at == null) return;
    const kind: SymbolKind = if (type_param(p)) .type_param else .param;
    ix.decls.push(ix.a, .{ .name = at, .kind }).!;
    const ty = if (p.ty) |t| c.span_text(.{ .unit = span.unit, .begin = t.span.begin, .end = t.span.end }) else "";
    ix.ref(at, at, fmt.alloc_print(c.al(), $"{if (p.is_comptime) "comptime " else ""}{p.name}: {ty}").!, kind, false, false);
}

fn type_param(p: ast.Param) bool {
    const t = p.ty;
    if (t == null) return false;
    return t.data == .ident and t.data.ident == "type";
}

// import 的路径：每段指到那个模块的文件开头（悬停显示模块的文档）；找不到模块的段（std 这样只是名字的一段）只着色、悬停。
// last_is_module：最后一段是模块（import .geo.Vec2 的 Vec2 是声明，由 import_alias 记）
pub fn index_import_path(c: *Checker, imp: *ast.Import, target: u32, last_is_module: bool) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    const at = c.at(imp.path_span);
    const text = c.span_text(at);
    var parts: List(Span) = .{};
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '{') break; // .{ List, HashMap }：后面是导入的名字，不是路径（以前当成一段，各段的模块错开一位）
        if (text[i] == '.' or text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r') {
            i += 1;
            continue;
        }
        var j = i;
        while (j < text.len and text[j] != '.' and text[j] != ' ' and text[j] != '\t' and text[j] != '\n' and text[j] != '\r') j += 1;
        parts.push(c.al(), .{ .unit = at.unit, .begin = at.begin + i as u32, .end = at.begin + j as u32 }).!;
        i = j;
    }
    if (!last_is_module and parts.items.len != 0) _ = parts.pop();
    const units = c.w.prog.units.items;
    var name: []const u8 = if (target < units.len) units[target].prefix else "";
    var k = parts.items.len;
    while (k > 0) {
        k -= 1;
        var to = Span{ .unit = 0, .begin = 0, .end = 0 };
        var found = false;
        if (name.len != 0) {
            for u, n in units, [0..) {
                if (u.prefix == name) {
                    to = .{ .unit = n as u32, .begin = 0, .end = 0 };
                    found = true;
                }
            }
        }
        const shown = if (name.len == 0) c.span_text(parts.items[k]) else name;
        ix.ref(parts.items[k], if (found) to else .{}, fmt.alloc_print(c.al(), $"module {shown}").!, .module, false, false);
        name = if (name.last_index_of(".")) |dot| name[0..dot] else "";
    }
    if (last_is_module and imp.alias.len != 0) ix.decls.push(ix.a, .{ .name = c.at(imp.alias_span), .kind = .module }).!;
    parts.deinit(c.al());
}

// 类型名用到的地方（类型的位置上写的 Vec2、geo.Vec2、List(u8) 的 List）→ 声明
pub fn index_type_use(c: *Checker, use: Span, s: *Symbol) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    if (s.span.end <= s.span.begin) return;
    switch (s.kind) {
        .type => {
            const t = s.ty;
            if (t == null) return;
            const shown = tname(c, t);
            // 别名（const Md = llvm.Metadata;、const Selector = []Filter;）：悬停写出它自己的名字和指到的类型
            const detail = if (s.name.len != 0 and s.name != shown) fmt.alloc_print(c.al(), $"type {s.name} = {shown}").! else fmt.alloc_print(c.al(), $"type {shown}").!;
            ix.ref(use, s.span, detail, kind_of_type(t), false, false);
        },
        .ctor => ix.ref(use, s.span, fmt.alloc_print(c.al(), $"type {c.span_text(s.span)}(…)").!, .type, false, false),
        else => {},
    }
}

// 没有声明的名字（内建的 len、builtin.os、Fn、error.x）：着色、悬停；decl 是有的话跳过去的地方
pub fn index_builtin(c: *Checker, use: Span, detail: []const u8, kind: SymbolKind, at: Span) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    ix.ref(use, at, detail, kind, false, false);
}

// import builtin 和 builtin.x 的悬停
pub const builtin_detail = "module builtin: the target and the build's settings, known at compile time (arch, libc, os, endian, mode, is_test, sanitize, profile; the types Src, Os, Mode, Sanitize)";

// 贴进来的调用（收 fmt.Interp 的 fn、带回调的……：calls.bsl 的 paste_call）：HIR 里留下的是贴进来的体、没有调用，
// 被调的名字在这里记进索引 → 它的声明（着色、跳转、引用；io.println、fmt.alloc_print 这些以前没有）
pub fn index_fn_use(c: *Checker, use: Span, f: *hir.Function) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    ix.ref(use, c.at_unit(f.unit, f.decl.name_span), fmt.alloc_print(c.al(), $"fn {f.display}").!, if (f.owner != null) .method else .function, false, false);
}

// 出错的调用：被调的名字记进索引（模块里的函数、模块.函数；同 C++ 的 index_callee）。找名字时报的错丢掉
pub fn index_callee(b: *Body, callee: *ast.Node) void {
    const c = b.x.c;
    const ix = c.w.opts.index;
    if (ix == null) return;
    const mark = c.w.mark();
    var found: ?*Symbol = null;
    var use = ast.Span{};
    switch (callee.data) {
        .ident => |name| {
            if (b.find_local(name) == null and resolve.bound(b.ctx(), name) == null) {
                found = resolve.lookup(c, name, c.at(callee.span));
                use = callee.span;
            }
        },
        .field => |f| {
            if (resolve.module_named(b.ctx(), f.base)) |m| {
                found = resolve.module_member(b.x, m, f.base, f.name, f.name_span, true);
                use = f.name_span;
            }
        },
        else => {},
    }
    const found_s = found;
    if (found_s == null) { c.w.rewind(mark); return; }
    var s = found_s;
    if (s.kind == .alias) s = s.target orelse { c.w.rewind(mark); return; };
    if (s.kind != .fn_) { c.w.rewind(mark); return; };
    const d = s.decl;
    if (d == null) { c.w.rewind(mark); return; }
    if (d.data != .fn_decl) { c.w.rewind(mark); return; };
    ix.ref(c.at(use), c.at_unit(s.owner, d.data.fn_decl.name_span), fmt.alloc_print(c.al(), $"fn {d.data.fn_decl.name}").!, .function, false, false);
    c.w.rewind(mark);
}

// 接口的方法用到的地方（s.name()、Shape.name(&x)）→ 接口里的声明
pub fn index_iface_method(c: *Checker, use: Span, it: *types.InterfaceInfo, m: types.InterfaceMethod) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    ix.ref(use, c.at_unit(m.owner_unit, m.decl.name_span), fmt.alloc_print(c.al(), $"fn {it.display}.{m.name}").!, .method, false, false);
}

// 表达式里的模块名（geo.len2 的 geo）：跳到那个模块的文件（同 import 路径的段：IDE 里点模块名到模块，不到 import 那一行）
pub fn index_module_use(c: *Checker, use: Span, name: []const u8, s: *Symbol) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    const units = c.w.prog.units.items;
    const known = s.unit < units.len;
    const to = if (known) Span{ .unit = s.unit, .begin = 0, .end = 0 } else Span{};
    ix.ref(use, to, fmt.alloc_print(c.al(), $"module {if (known) units[s.unit].prefix else name}").!, .module, false, false);
}

// 泛型里的 T、comptime n 用到的地方 → 它在模板的参数里的声明（按位置找：use 所在的泛型函数 / 类型构造器的参数）。
// 悬停显示绑的是什么
pub fn index_binding(c: *Checker, use: Span, name: []const u8, v: hir.Value) void {
    const ix = c.w.opts.index;
    if (ix == null) return;
    const at = param_decl(c, use, name) orelse Span{};
    switch (v) {
        .ty => |t| {
            const shown = tname(c, t);
            const detail = if (shown == name) fmt.alloc_print(c.al(), $"type parameter {name}").! else fmt.alloc_print(c.al(), $"type parameter {name} = {shown}").!;
            ix.ref(use, at, detail, .type_param, false, false);
        },
        .int => |n| ix.ref(use, at, fmt.alloc_print(c.al(), $"comptime {name} = {n.v}").!, .param, false, false),
        .bool_ => |b| ix.ref(use, at, fmt.alloc_print(c.al(), $"comptime {name} = {b}").!, .param, false, false),
        else => ix.ref(use, at, fmt.alloc_print(c.al(), $"comptime {name}").!, .param, false, false),
    }
}

// use 所在的声明（模块里的函数、类型构造器，类型里的方法）里叫 name 的参数
fn param_decl(c: *Checker, use: Span, name: []const u8) ?Span {
    if (use.unit >= c.w.prog.units.items.len) return null;
    return params_in(c, use, name, c.w.prog.units.items[use.unit].module.decls);
}

fn params_in(c: *Checker, use: Span, name: []const u8, decls: []*ast.Node) ?Span {
    for n in decls {
        if (use.begin < n.span.begin or use.end > n.span.end) continue;
        switch (n.data) {
            .fn_decl => |f| return param_named(use.unit, f.params, name),
            .var_decl => |v| {
                if (v.value) |val| {
                    if (val.data == .container_type) {
                        if (params_in(c, use, name, val.data.container_type.decls)) |s| return s;
                    }
                }
                return param_named(use.unit, v.params, name);
            },
            else => return null,
        }
    }
    return null;
}

fn param_named(unit: u32, params: []ast.Param, name: []const u8) ?Span {
    for p in params {
        if (p.name == name) return .{ .unit, .begin = p.span.begin, .end = p.span.begin + name.len as u32 };
    }
    return null;
}

import .checker.{Symbol};

// ---------------------------------------------------------------- 补全的探针

// 补全时光标处打了一半的名字换成探针名再查一遍：第一次碰到它时记下那里能写的名字（同 C++ 的 CompletionProbe）。
// 单独的名字：作用域里的局部（里层的先）、泛型绑定、所在类型里的成员、模块的名字；x.探针：值的字段和方法；
// T.探针：变体、常量、方法；模块.探针：它 pub 的声明；.探针：按期望的类型
pub const ProbeItem = struct {
    label: []const u8,
    kind: SymbolKind,
    detail: []const u8 = "", // 类型、签名
    decl: Span = .{}, // 声明在哪（补全里显示它的文档；内建的、编译器造的没有）
};

pub const Probe = struct {
    a: mem.Allocator, // 名字、说明从它分配（比分析活得长）
    name: []const u8,
    hit: bool = false,
    member: bool = false, // 在 . 后面：只给成员
    types_only: bool = false, // 类型的位置（x: 探针）
    items: List(ProbeItem) = .{}, // 里层的先；同名的只留第一个

    pub fn deinit(self: *Probe) void {
        self.items.deinit(self.a);
    }
};

pub fn probing(c: *const Checker, name: []const u8) bool {
    const p = c.w.opts.probe;
    if (p == null) return false;
    return !p.hit and name == p.name;
}

fn probe_add(c: *Checker, label: []const u8, kind: SymbolKind, detail: []const u8, at: Span) void {
    const p = c.w.opts.probe.!;
    // 探针自己、运算符方法（写不出 x.operator+）、编译器造的（名字里有 . 或 $）不列
    if (label.len == 0 or label == p.name or (label.starts_with("operator") and label.len > 8) or label.index_of(".") != null or label.index_of("$") != null) return;
    for it in p.items.items {
        if (it.label == label) return; // 里层的先加：同名的外层被遮住
    }
    p.items.push(p.a, .{ .label = mem.dupe(p.a, u8, label).!, .kind, .detail = mem.dupe(p.a, u8, detail).!, .decl = at }).!;
}

// 模块里的一个名字（声明或者 import 绑的；import 的跟到真正的声明）
fn probe_symbol(c: *Checker, name: []const u8, s0: *Symbol) void {
    var s = s0;
    if (s.kind == .alias) {
        resolve.resolve(c, s);
        const found_s2 = s.target;
        if (found_s2 == null) return;
        s = found_s2;
    }
    switch (s.kind) {
        .type => probe_add(c, name, if (s.ty) |t| kind_of_type(t) else .type, if (s.ty) |t| tname(c, t) else "", s.span),
        .ctor => probe_add(c, name, .type, fmt.alloc_print(c.al(), $"{name}(…)").!, s.span),
        .fn_ => probe_add(c, name, .function, if (s.func) |f| (if (f.ty) |t| tname(c, t) else "") else if (s.generic) "generic" else "", s.span),
        .global => probe_add(c, name, if (s.global) |g| (if (g.is_mut) .variable else .constant) else .constant, if (s.global) |g| (if (g.ty) |t| tname(c, t) else "") else "", s.span),
        .module, .builtin_module => probe_add(c, name, .module, "module", .{}),
        .alias => {},
    }
}

fn probe_table(c: *Checker, m: *Checker, table: *const HashMap([]const u8, u32), only_pub: bool, no_imports: bool) void {
    _ = c;
    var it = table.iter();
    while (it.next()) |e| {
        const s = &m.symbols.items[e.value];
        if (only_pub and !s.is_pub) continue;
        if (no_imports and s.is_import) continue;
        probe_symbol(m, e.key, s);
    }
}

// 单独的名字：作用域里的局部（里层的先）→ 泛型绑定 → 所在类型里的常量和类型别名 → 这个模块的声明和 import →
// 同文件夹别的文件 pub 的、index.bsl 的 auto import、import x.* 带进来的（同 lookup 的先后）
pub fn probe_names(x: resolve.Ctx, b: ?*Body, types_only: bool) void {
    const c = x.c;
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.types_only = types_only;
    if (b != null) {
        var i = b.names.items.len;
        while (i > 0) {
            i -= 1;
            const l = b.names.items[i].local;
            if (!l.hidden) probe_add(c, b.names.items[i].name, if (l.is_param) .param else .local, tname(c, l.ty), l.span);
        }
    }
    if (x.env) |env| {
        var it = env.iter();
        while (it.next()) |e| probe_add(c, e.key, if (e.value == .ty) .type else .constant, if (e.value == .ty) tname(c, e.value.ty) else "", .{});
    }
    var owner = x.owner;
    while (owner) |t| {
        const nd = t.named();
        if (nd == null) break;
        for *m in nd.members.items { probe_symbol(&c.w.mods[if (m.owner == checker.no_unit) c.unit else m.owner], m.name, m); }
        owner = nd.outer;
    }
    probe_table(c, c, &c.syms, false, false);
    for s in c.src().siblings.items { probe_table(c, &c.w.mods[s], &c.w.mods[s].syms, true, true); }
    probe_table(c, c, &c.auto_syms, false, false);
    for g in c.globs.items {
        if (g.unit != checker.no_unit) probe_table(c, &c.w.mods[g.unit], &c.w.mods[g.unit].syms, true, false);
    }
    // 普通声明优先；只有能挂起的函数才补全这些调用。
    if (b != null) {
        if (!types_only and b.func != null and b.func.!.promise != null and b.ct_block_depth == 0 and b.paste == null) {
            for form in calls.wait_forms { probe_add(c, form.name, .function, form.signature, .{}); }
        }
    }
}

// 模块.探针：它 pub 的声明（pub import 转出的也在里面）
pub fn probe_module(c: *Checker, m: *Symbol, types_only: bool) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    if (types_only) p.types_only = true;
    if (m.unit == checker.no_unit) return;
    const mc = &c.w.mods[m.unit];
    probe_table(c, mc, &mc.syms, true, false);
}

// error. 只补能原样提交的成员。多个错误枚举中的同名成员须用枚举名限定。
pub fn probe_errors(c: *Checker, result: *Type) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    if (result.error_base != null) {
        probe_error_members(c, result, result);
        return;
    }
    for variant in result.data.union_.variants.items {
        if (variant.payload.error_base != null) probe_error_members(c, result, variant.payload);
    }
}

fn probe_error_members(c: *Checker, result: *Type, t: *Type) void {
    const unit = info_unit(t);
    const detail = tname(c, t);
    for m in t.data.enum_.members.items {
        const unique = result.error_member(m.name);
        if (unique == .found and unique.found == t) probe_add(c, m.name, .enum_member, detail, c.at_unit(unit, m.span));
    }
}

// x.探针（on_type 为假：值的字段、变体、方法）、T.探针 / .探针（on_type：枚举的成员、没有载荷的变体、类型里的常量、所有方法）
pub fn probe_type(c: *Checker, t0: ?*Type, on_type: bool) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    const found_t = t0;
    if (found_t == null) return;
    var t = found_t;
    if (on_type) { // .探针：?E、E!T 上的落到里面
        if (t.data == .optional) t = t.data.optional;
        if (t.data == .error_union) t = t.data.error_union.payload;
    }
    if (t.data == .pointer and !t.data.pointer.many and !on_type) t = t.data.pointer.elem; // 经指针取字段：自动解引用
    const unit = info_unit(t);
    switch (t.data) {
        .enum_ => |et| {
            if (on_type or et.flags) { // @flags 的值上一位是一个 bool 字段
                for m in et.members.items { probe_add(c, m.name, if (on_type) .enum_member else .field, if (on_type) et.named.display else "bool", c.at_unit(unit, m.span)); }
            }
        },
        .union_ => |ut| {
            for v in ut.variants.items {
                if (!on_type or v.payload.data == .void_) probe_add(c, v.name, if (on_type) .enum_member else .field, if (v.payload.data == .void_) "" else tname(c, v.payload), c.at_unit(unit, v.span));
            }
        },
        .struct_ => |st| {
            if (!on_type) {
                for f in st.fields.items { probe_add(c, f.name, .field, tname(c, f.ty), c.at_unit(unit, f.span)); }
            }
        },
        .interface_ => |it| {
            for m in it.methods.items { probe_add(c, m.name, .method, "", .{}); }
        },
        .slice => |sl| {
            if (!on_type) {
                probe_add(c, "len", .field, "usize", .{});
                probe_add(c, "ptr", .field, tname(c, c.w.types.pointer(sl.elem, sl.is_const, true, sl.zero_end)), .{});
            }
        },
        .array => if (!on_type) probe_add(c, "len", .field, "usize", .{}),
        else => {},
    }
    const nd = t.named();
    if (nd == null) return;
    var it = nd.methods.iter();
    while (it.next()) |e| {
        const f = e.value;
        if (on_type or (f.decl.params.len != 0 and f.decl.params[0].name == "self")) probe_add(c, e.key, .method, if (f.ty) |ft| tname(c, ft) else "", c.at_unit(f.unit, f.decl.name_span));
    }
    var gi = nd.generic_fns.iter();
    while (gi.next()) |e| {
        if (on_type or (e.value.params.len != 0 and e.value.params[0].name == "self")) probe_add(c, e.key, .method, "generic", c.at_unit(nd.unit, e.value.name_span));
    }
    if (on_type) {
        for *m in nd.members.items { probe_symbol(&c.w.mods[if (m.owner == checker.no_unit) c.unit else m.owner], m.name, m); }
    }
}

import std.core.collections.{HashMap, Set};
import .checker;
import .resolve;

// ---------------------------------------------------------------- 没人用到的类型成员

// 类型里的 const / var 用到才解析（resolve.bsl 的 register_member_vars）：没人用的（pub const Params = InitializeParams;、
// pub const field_decl: i32 = 6;）声明处没有着色、悬停。LSP 时打开的包的模块里的类型（连套着的）都解析一遍，报的错丢掉
pub fn resolve_unused_members(m: *Checker) void {
    if (m.src().lazy) return; // 依赖包里的不管（只看打开的这个包）
    for *s in m.symbols.items {
        if (s.kind != .type) continue;
        if (s.ty) |t| members_of(m, t, 0);
    }
}

fn members_of(m: *Checker, t: *Type, depth: u32) void {
    if (depth > 8) return;
    const nd = t.named();
    if (nd == null) return;
    for *ms in nd.members.items {
        if (ms.owner != m.unit) continue;
        if (ms.state == .unresolved) resolve.resolve(m, ms);
        if (ms.kind == .type) {
            if (ms.ty) |inner| members_of(m, inner, depth + 1);
        }
    }
}

// ---------------------------------------------------------------- 没人实例化的泛型

// 泛型的体只在实例里查：没人用的泛型、泛型类型里没人调的方法从来没查过，跳转、悬停、着色都没有。LSP 时给它们造占位的实例：
// 类型参数和推断变量是没有字段的结构体（显示成参数名 K、V），编译期的整数给 1、布尔给 false、字符串给空的，别的给不出就不造。
// 照 rust-analyzer 拿占位类型查泛型体的做法（同 C++ 版 generics.cpp 的 instantiate_unused）；不同的是占位的类型什么都不能做
// （basalt 的泛型不写约束），用到 K 的方法、运算的地方必然报错，所以这些实例里报的错 check_world 都丢掉，只要索引

fn placeholder_type(c: *Checker, name: []const u8) *Type {
    const t = c.w.types.new_struct();
    const nd = t.named().!;
    c.placeholders += 1;
    nd.name = fmt.alloc_print(c.al(), $"{c.src().prefix}.<{name}#{c.placeholders}>").!;
    nd.display = name;
    nd.unit = c.unit;
    nd.state = .resolved;
    return t;
}

// 一个编译期参数的占位绑定；给不出的是 null
fn placeholder_value(x: resolve.Ctx, p: ast.Param) ?hir.Value {
    if (module.is_type_kw(p.ty)) return .{ .ty = placeholder_type(x.c, p.name) };
    if (!p.is_comptime or module.has_infer(p.ty)) return null;
    const t = resolve.resolve_type(x, p.ty);
    return switch (t.data) {
        .int => .{ .int = .{ .v = 1, .ty = t } },
        .bool_ => .{ .bool_ = false },
        .slice => |sl| if (sl.elem.data == .int) hir.Value{ .str = .{ .text = "" } } else null,
        else => null,
    };
}

fn placeholder_fn(m: *Checker, f: *ast.FnDecl, owner: ?*Type) void {
    const a = m.al();
    const env = mem.create(a, hir.Env).!;
    env.* = .{};
    if (owner != null) {
        if (owner.named().!.env) |te| {
            var it = te.iter();
            while (it.next()) |e| env.put(a, e.key, e.value).!;
        }
    }
    const x = resolve.Ctx{ .c = m, .owner, .env };
    for p in f.params {
        if (!p.is_comptime and !module.is_type_kw(p.ty)) continue;
        if (placeholder_value(x, p)) |v| env.put(a, p.name, v).!;
    }
    var vars: List([]const u8) = .{};
    for p in f.params { calls.infer_vars(p.ty, &vars, a); }
    for v in vars.items {
        if (!env.contains(v)) env.put(a, v, .{ .ty = placeholder_type(m, v) }).!;
    }
    const fp: u64 = #int_from_ptr(f);
    const op: u64 = if (owner != null) #int_from_ptr(owner) else 0;
    const key = fmt.alloc_print(a, $"{fp}/{op}<placeholder>").!;
    if (m.fn_instances.contains(key)) { vars.deinit(a); return; };
    const func = resolve.new_function(x, f, owner, true);
    func.symbol = fmt.alloc_print(a, $"{func.symbol}<placeholder>").!;
    m.fn_instances.put(a, key, func).!;
    resolve.resolve_signature(m.w, func);
    vars.deinit(a);
}

// 占位的类型实例：方法都定下签名（之后查体），套着的类型（它的方法）也一样
fn force_members(w: *checker.World, t: *Type, seen: *Set(u64)) void {
    if (seen.put(w.a, #int_from_ptr(t)).!) return;
    const nd = t.named();
    if (nd == null) return;
    var names: List([]const u8) = .{};
    var it = nd.methods.iter();
    while (it.next()) |e| names.push(w.a, e.key).!;
    for n in names.items { _ = resolve.method_of(w, t, n); }
    names.clear();
    for mb in nd.members.items { names.push(w.a, mb.name).!; }
    for n in names.items {
        const s = resolve.type_member(w, t, n);
        if (s == null) continue;
        if (s.kind != .type) continue;
        const inner = s.ty;
        if (inner == null) continue;
        const ind = inner.named();
        if (ind == null) continue;
        if (ind.outer == t) force_members(w, inner, seen);
    }
    names.deinit(w.a);
}

// 这个模块里没人实例化的泛型造一份占位的实例；造了的是 true（要再查一轮体）
pub fn instantiate_unused(m: *Checker) bool {
    if (m.src().lazy) return false; // 依赖包里的不管（只看打开的这个包）
    const a = m.al();
    var made: Set(u64) = .{}; // 已经有实例的泛型（声明的地址）
    var ti = m.instances.iter();
    while (ti.next()) |e| {
        if (e.value.named()) |nd| {
            if (nd.ctor) |v| _ = made.put(a, #int_from_ptr(v)).!;
        }
    }
    var fi = m.fn_instances.iter();
    while (fi.next()) |e| _ = made.put(a, #int_from_ptr(e.value.decl)).!;
    var any = false;
    var seen: Set(u64) = .{};
    for n in m.src().module.decls {
        switch (n.data) {
            .var_decl => |v| {
                const val = v.value;
                if (val == null) continue;
                if (v.params.len == 0 or v.is_test or val.data != .container_type) continue;
                if (m.placeholder_done.put(a, #int_from_ptr(v)).!) continue;
                any = true;
                if (made.contains(#int_from_ptr(v))) { // 有实例：方法都在一个实例上定下来（没人调的也查）
                    var it = m.instances.iter();
                    while (it.next()) |e| {
                        const nd = e.value.named();
                        if (nd == null) continue;
                        if (nd.ctor == v) {
                            force_members(m.w, e.value, &seen);
                            break;
                        }
                    }
                    continue;
                }
                var given: List(hir.Value) = .{};
                var ok = true;
                for p in v.params {
                    const b = placeholder_value(.{ .c = m }, p);
                    if (b == null) {
                        ok = p.value != null; // 给不出的有默认值：它和后面的都用默认值
                        break;
                    }
                    given.push(a, b).!;
                }
                if (!ok) { given.deinit(a); continue; };
                const t = resolve.type_instance(m, v, &given, m.at(v.name_span));
                if (t.named() != null) force_members(m.w, t, &seen);
                given.deinit(a);
            },
            .fn_decl => |f| {
                if (f.is_test or f.body == null or !module.is_generic_fn(f) or made.contains(#int_from_ptr(f))) continue;
                if (m.placeholder_done.put(a, #int_from_ptr(f)).!) continue;
                placeholder_fn(m, f, null); // 类型函数（返回 type 的）也造：只查体记索引，不跑它
                any = true;
            },
            else => {},
        }
    }
    // 泛型的方法（pub fn map(self, f: Fn(T) $R)）：挂在一个实例（或者普通的类型）上造一份
    var owners: List(*Type) = .{};
    var oi = m.instances.iter();
    while (oi.next()) |e| owners.push(a, e.value).!;
    for *s in m.symbols.items {
        if (s.kind == .type and s.state == .done) {
            if (s.ty) |t| owners.push(a, t).!;
        }
    }
    // 接口的默认实现：哪个类型都没用到的按 Self = 接口本身展开一份（同 inline 的默认实现经接口值调时的做法）
    var b = body.Body{ .x = .{ .c = m } };
    for *s in m.symbols.items {
        if (s.kind != .type) continue;
        const t = s.ty;
        if (t == null) continue;
        if (t.data != .interface_) continue;
        const it = t.data.interface_;
        for im, slot in it.methods.items, [0..) {
            if (im.owner_unit != m.unit or im.decl.body == null) continue;
            if (m.placeholder_done.put(a, #int_from_ptr(im.decl)).!) continue;
            if (default_made(m, im.decl)) continue;
            _ = ifaces.iface_default(&b, it, slot, t);
            any = true;
        }
    }
    for t in owners.items {
        const nd = t.named();
        if (nd == null) continue;
        var gi = nd.generic_fns.iter();
        while (gi.next()) |e| {
            const f = e.value;
            if (f.body == null or made.contains(#int_from_ptr(f))) continue;
            if (m.placeholder_done.put(a, #int_from_ptr(f)).!) continue;
            placeholder_fn(m, f, t);
            any = true;
        }
    }
    const exit_value = any;
    owners.deinit(a);
    seen.deinit(a);
    made.deinit(a);
    return exit_value;
}

// 接口的这个默认实现展开过没有（ifaces.bsl 的 iface_default 按“声明/类型”记在 defaults 里）
fn default_made(m: *Checker, decl: *ast.FnDecl) bool {
    const prefix = fmt.alloc_print(m.al(), $"{#int_from_ptr(decl) as u64}/").!;
    var it = m.defaults.iter();
    while (it.next()) |e| {
        if (e.key.starts_with(prefix)) return true;
    }
    return false;
}

import .calls;
import .module;
import .ifaces;
