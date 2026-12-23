//*
按作用域找一个名字的声明，不靠索引：索引为了省内存不登记依赖包函数体里的用处（泛型的签名每个实例定一次，也算在里面），
悬停的签名里写着的 Bound(Q)、Row、Self 就查不到（用户 2026-12-23：很多不能继续点开）。规则同编译器：里层的盖住外层，
再是这个模块的声明和 import、同文件夹 pub 的、各层 index.bsl 的 auto import。只读，不记“用到过”。
*//
import std.core.mem;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import basalt.front.checker.{Span, World, Symbol, no_unit};
import basalt.front.code_index.{SymbolKind, kind_of_type};
import .analysis.{Analysis};

pub const Found = struct { decl: Span, kind: SymbolKind };

/// 写在 at 那个地方的 name 指的是谁；Self 是套着它的类型
pub fn find(an: *const Analysis, a: mem.Allocator, at: Span, name: []const u8) ?Found {
    if (at.unit >= an.unit_count()) return null;
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    for d in an.prog.units.items[at.unit].module.decls { if (holds(d, at.begin)) ast.walk(a, d, &nodes); }
    var best: ?Found = null;
    var type_name: ?ast.Span = null; // 最近的、值或者返回值是类型的声明：里面的 Self 就是它
    for n in nodes.items { // 外层在前：后面的盖住前面的
        if (!holds(n, at.begin)) continue;
        switch (n.data) {
            .fn_decl => |f| {
                type_name = f.name_span;
                for *p in f.params { if (in_param(a, p, name)) |s| best = local(at.unit, s); }
            },
            .var_decl => |v| {
                if (v.value) |x| {
                    if (x.data == .container_type or x.data == .interface_type) type_name = v.name_span;
                }
                if (at.begin >= v.name_span.begin and at.begin < v.name_span.end) { // 就在类型自己的名字上：它的轮廓里写的，按里面的算
                    if (name == "Self") best = .{ .decl = span(at.unit, v.name_span), .kind = .struct_ };
                    if (v.value) |x| {
                        if (x.data == .container_type) {
                            const inside = x.data.container_type.decls;
                            if (declared(inside, name)) |m| best = .{ .decl = span(at.unit, m.span), .kind = m.kind }
                            else if (method_param(a, inside, name)) |m| best = local(at.unit, m);
                        }
                    }
                }
                for *p in v.params { if (in_param(a, p, name)) |s| best = local(at.unit, s); }
            },
            .container_type => |c| {
                if (name == "Self") {
                    if (type_name) |s| best = .{ .decl = span(at.unit, s), .kind = .struct_ };
                }
                if (declared(c.decls, name)) |x| best = .{ .decl = span(at.unit, x.span), .kind = x.kind };
            },
            .interface_type => if (name == "Self") {
                if (type_name) |s| best = .{ .decl = span(at.unit, s), .kind = .interface_ };
            },
            .block => |b| if (declared(b.stmts, name)) |x| best = .{ .decl = span(at.unit, x.span), .kind = x.kind },
            else => {},
        }
    }
    return best ?? in_module(&an.w, at.unit, name, 0);
}

/// 写成 of.name 的：of 是模块的名字时在那个模块里找，是类型时在它里面找
pub fn find_in(
    an: *const Analysis, a: mem.Allocator, at: Span, of: []const u8, name: []const u8, depth: u32 = 0
) ?Found {
    if (depth > 6) return null;
    if (module_symbol(&an.w, at.unit, of)) |s| {
        if (s.unit != no_unit and s.member.len == 0) return in_module(&an.w, s.unit, name, 0); // import query; 的 query
    }
    const t = (find(an, a, at, of) ?? return null).decl;
    if (t.unit >= an.unit_count()) return null;
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    for d in an.prog.units.items[t.unit].module.decls { if (holds(d, t.begin)) ast.walk(a, d, &nodes); }
    for n in nodes.items { // const A = query.Adapter(…)：到等号右边的那个类型函数里找
        if (n.data != .var_decl or n.data.var_decl.name_span.begin != t.begin) continue;
        var v = n.data.var_decl.value ?? break;
        if (v.data == .call) v = v.data.call.callee;
        const next = Span{ .unit = t.unit, .begin = v.span.begin, .end = v.span.end };
        if (v.data == .ident) return find_in(an, a, next, v.data.ident, name, depth + 1);
        if (v.data != .field or v.data.field.base.data != .ident) break;
        const x = find_in(an, a, next, v.data.field.base.data.ident, v.data.field.name, depth + 1) ?? return null;
        return find_in(an, a, x.decl, an.span_text(x.decl), name, depth + 1);
    }
    for n in nodes.items { // 名字是 t 的那个声明后面的第一个类型
        if (n.data != .container_type or n.span.begin < t.begin) continue;
        const x = declared(n.data.container_type.decls, name) ?? return null;
        return .{ .decl = span(t.unit, x.span), .kind = x.kind };
    }
    return null;
}

fn holds(n: *const ast.Node, offset: u32) bool {
    return n.span.begin <= offset and offset < n.span.end;
}

fn span(unit: u32, s: ast.Span) Span {
    return .{ .unit, .begin = s.begin, .end = s.end };
}

fn local(unit: u32, s: ast.Span) Found {
    return .{ .decl = span(unit, s), .kind = .type_param };
}

// 参数叫这个名字，或者它的类型里有 $名字
fn in_param(a: mem.Allocator, p: *const ast.Param, name: []const u8) ?ast.Span {
    if (p.name == name) return .{ .begin = p.span.begin, .end = p.span.begin + p.name.len as u32 };
    const t = p.ty ?? return null;
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    ast.walk(a, t, &nodes);
    for n in nodes.items {
        if (n.data != .infer_type or n.data.infer_type != name) continue;
        return .{ .begin = n.span.end - name.len as u32, .end = n.span.end }; // 不要前面的 $
    }
    return null;
}

// 轮廓里几个方法的签名各有各的类型参数（map(self, K: type, V: type)）：头一个叫这个名字的
fn method_param(a: mem.Allocator, decls: []*ast.Node, name: []const u8) ?ast.Span {
    for d in decls {
        if (d.data != .fn_decl) continue;
        for *p in d.data.fn_decl.params { if (in_param(a, p, name)) |s| return s; }
    }
    return null;
}

/// 接口、distinct 这些类型上只记着全名（std.core.mem.Allocator）：前面是模块，最后一段是名字
pub fn by_full_name(an: *const Analysis, full: []const u8) ?Found {
    const dot = full.last_index_of(".") ?? return null;
    for *u, i in an.prog.units.items, [0..) {
        if (u.prefix != full[0..dot]) continue;
        return in_module(&an.w, i as u32, full[dot + 1 ..], 0);
    }
    return null;
}

const Named = struct { span: ast.Span, kind: SymbolKind };

fn declared(decls: []*ast.Node, name: []const u8) ?Named {
    for d in decls {
        switch (d.data) {
            .fn_decl => |f| if (f.name == name) return .{ .span = f.name_span, .kind = .function },
            .var_decl => |v| if (v.name == name) return .{ .span = v.name_span, .kind = .type },
            else => {},
        }
    }
    return null;
}

/// 悬停里写出来的名字不带前缀（Keyed(…)），源码里是 sql.Keyed(…)、这个文件里直接看不见它：
/// 到这个文件 import 的各个模块里找。只有一处叫这个名字才给——两个模块都有就分不清是哪个
pub fn find_imported(an: *const Analysis, at: Span, name: []const u8) ?Found {
    if (at.unit >= an.w.mods.len) return null;
    var hit: ?Found = null;
    for *s in an.w.mods[at.unit].symbols.items {
        if (!s.is_import or s.unit == no_unit or s.member.len != 0) continue; // 只看 import 绑的模块
        const x = in_module(&an.w, s.unit, name, 0) ?? continue;
        if (hit) |h| {
            if (h.decl.unit != x.decl.unit or h.decl.begin != x.decl.begin) return null;
        }
        hit = x;
    }
    return hit;
}

fn in_module(w: *const World, unit: u32, name: []const u8, depth: u32) ?Found {
    return if (depth > 8) null else followed(w, module_symbol(w, unit, name) ?? return null, depth);
}

fn module_symbol(w: *const World, unit: u32, name: []const u8) ?*const Symbol {
    if (symbol(w, unit, name)) |s| return s;
    if (unit >= w.mods.len) return null;
    const u = &w.prog.units.items[unit];
    for x in u.siblings.items {
        const s = symbol(w, x, name) ?? continue;
        if (s.is_pub and !s.is_import) return s;
    }
    for x in u.index_chain.items {
        const s = symbol(w, x, name) ?? continue;
        if (s.is_auto) return s;
    }
    for *g in w.mods[unit].globs.items { // import x.*
        const s = symbol(w, g.unit, name) ?? continue;
        if (s.is_pub) return s;
    }
    return null;
}

fn symbol(w: *const World, unit: u32, name: []const u8) ?*const Symbol {
    if (unit >= w.mods.len) return null;
    const c = &w.mods[unit];
    return &c.symbols.items[c.syms.get(name) ?? return null];
}

// import 的别名跟到真正的声明
fn followed(w: *const World, s: *const Symbol, depth: u32) ?Found {
    if (s.kind == .alias) {
        if (s.target) |t| return followed(w, t, depth + 1);
        return if (s.unit == no_unit) null else in_module(w, s.unit, s.member, depth + 1);
    }
    if (s.span.end <= s.span.begin) return null;
    const kind: SymbolKind = switch (s.kind) {
        .type => if (s.ty) |t| kind_of_type(t) else .type,
        .fn_ => .function,
        else => .type,
    };
    return .{ .decl = s.span, .kind };
}
