//*
模块（第十三批“自举”的 ③ 的检查器，第三块，移植中）：照 C++ 版的 compiler/sema/check/module.cpp 改写——收名字、import、
别的模块的名字、命名约定（S107）。做了：命名约定、收名字（每个模块的符号表、import 绑的名字、`import x.*`、顶层的 comptime 块和测试块、
@allow 管的范围；和收名字时报的诊断）。C 接口 bs_names 给 C++ 版收完名字的转储，包里的测试逐行对照。
名字的解析（别名走到声明、按类型 / 函数 / 全局变量定下来）在 resolve.bsl。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.text.{LineIndex};
import std.core.fmt;
import std.core.collections.{List};
import ..load;
import ..syntax.ast;
import ..syntax.lexer;
import ..syntax.doc;
import .code_index;

// 名字拆成词：下划线分开，小写 / 数字后面的大写开新词（parseJson），连着的大写后面跟小写时最后一个大写开新词（HTTPServer → HTTP Server）；
// 数字跟着前面的词（Vec2、utf8）。词是 s 的切片
fn name_words(a: mem.Allocator, s: []const u8, out: *List([]const u8)) void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_') {
            if (i > start) out.push(a, s[start..i]).!;
            start = i + 1;
            continue;
        }
        if (ascii.is_upper(c) and i > start and (!ascii.is_upper(s[i - 1]) or (i + 1 < s.len and ascii.is_lower(s[i + 1])))) {
            out.push(a, s[start..i]).!;
            start = i;
        }
    }
    if (s.len > start) out.push(a, s[start..]).!;
}

// 按约定改好的名字（开头的下划线照留：_ctx 是故意不用的）；结果从 a 分配
pub fn conventional_name(a: mem.Allocator, name: []const u8, pascal: bool) []const u8 {
    var lead: usize = 0;
    while (lead < name.len and name[lead] == '_') lead += 1;
    if (lead == name.len) return name;
    var out: List(u8) = .{};
    for (0..lead) |_| out.push(a, '_').!;
    var words: List([]const u8) = .{};
    name_words(a, name[lead..], &words);
    for (words.items) |w| {
        if (!pascal and out.items.len > lead) out.push(a, '_').!;
        for (w, 0..) |c, i| {
            const x = if (pascal and i == 0) (if (ascii.is_lower(c)) c - 32 else c) else (if (ascii.is_upper(c)) c + 32 else c);
            out.push(a, x).!;
        }
    }
    const exit_value: []const u8 = out.to_owned_slice(a).!;
    words.deinit(a);
    return exit_value;
}

// ---------------------------------------------------------------- 收名字（三步的第一步，所有模块都收完再解析）

// 同 C++ 的 Checker::collect_names
pub fn collect_names(c: *Checker) void {
    if (!c.external()) collect_allows(c); // 先于收名字：收名字时就报命名的警告（@allow 只管警告，外部包的警告最后都丢掉）
    collect(c);
}

// @allow(.种类)：按写法记下它管的范围——函数、常量 / 变量（顺带类型）、import、test、字段 / 变体 / 成员、循环，
// 连同上面的属性和文档注释。实参不对的在查属性时报（allow_attr）
fn collect_allows(c: *Checker) void {
    var lines: ?LineIndex = null;
    var nodes: List(*ast.Node) = .{};
    for (c.src().module.decls) |d| ast.walk(c.al(), d, &nodes).!;
    for (nodes.items) |n| {
        switch (n.data) {
            .fn_decl => |f| add_allow(c, &lines, f.attrs, n.span.begin, n.span.end),
            .var_decl => |v| add_allow(c, &lines, v.attrs, n.span.begin, n.span.end),
            .import_decl => |i| add_allow(c, &lines, i.attrs, n.span.begin, n.span.end),
            .test_decl => |t| add_allow(c, &lines, t.attrs, n.span.begin, n.span.end),
            .while_loop => |w| add_allow(c, &lines, w.attrs, n.span.begin, n.span.end),
            .for_loop => |l| add_allow(c, &lines, l.attrs, n.span.begin, n.span.end),
            .container_type => |ct| for (ct.fields) |fd| {
                var e = fd.span.end;
                if (fd.ty) |t| e = #max(e, t.span.end);
                if (fd.value) |v| e = #max(e, v.span.end);
                add_allow(c, &lines, fd.attrs, fd.span.begin, e);
            },
            else => {},
        }
    }
    nodes.deinit(c.al());
}

fn add_allow(c: *Checker, lines: *?LineIndex, attrs: []ast.Attr, decl_begin: u32, end: u32) void {
    var kinds: u32 = 0;
    for (attrs) |a| {
        if (a.name != "allow") continue;
        for (a.args) |x| {
            switch (x.data) {
                .enum_lit => |name| if (kind_index(name)) |k| {
                    kinds |= (1 as u32) << (k as u5);
                },
                else => {},
            }
        }
    }
    if (kinds == 0) return;
    var begin = decl_begin;
    for (attrs) |a| begin = #min(begin, a.span.begin);
    if (lines.* == null) lines.* = LineIndex.init(c.al(), c.src().text).!;
    if (doc.doc_before(c.al(), &lines.*.?, begin)) |d| begin = #min(begin, d.span.begin);
    c.w.allows[c.unit].push(c.al(), .{ .begin, .end, .kinds }).!;
}

fn collect(c: *Checker) void {
    const opts = c.w.opts;
    for (c.src().module.decls) |n| {
        switch (n.data) {
            .var_decl => |v| {
                if (v.is_test and !opts.tests) continue; // test const：只在测试构建里有
                if (v.pattern != null) {
                    c.err("S005", c.at(n.span), "destructuring goes inside a function");
                    continue;
                }
                collect_var(c, n, v);
            },
            .fn_decl => |f| {
                if (f.is_test and !opts.tests) continue;
                const sym = Symbol{ .name = f.name, .kind = .fn_, .decl = n, .is_pub = f.is_pub, .generic = is_generic_fn(f) };
                if (is_operator_name(f.name) and symbol_op(f.name[8..])) {
                    add_op(c, .{ ..sym, .span = c.at(f.name_span) });
                } else {
                    add_symbol(c, false, f.name, c.at(f.name_span), sym);
                }
            },
            .import_decl => |imp| import_one(c, n, imp),
            .comptime_expr => c.ct_decls.push(c.al(), n).!,
            .test_decl => |t| {
                for (t.attrs) |a| { // 认 @allow、@tag(.名字, …)（slow、serial 是运行器认的标签）
                    if (a.name == "tag") {
                        var names = a.args.len != 0;
                        for (a.args) |x| names = names and x.data == .enum_lit;
                        if (!names) c.err("S025", c.at(a.span), "'@tag' takes tag names: '@tag(.ci, .net)'");
                    } else if (a.name == "slow" or a.name == "serial") { // 用户 2026-12-12 定统一成 @tag
                        c.err("S025", c.at(a.span), fmt.alloc_print(c.al(), $"'@{a.name}' is a tag now: write '@tag(.{a.name})'").!);
                        c.fix(fmt.alloc_print(c.al(), $"write @tag(.{a.name})").!, c.at(a.span), fmt.alloc_print(c.al(), $"@tag(.{a.name})").!);
                    } else {
                        other_attr(c, a, "a test");
                    }
                }
                // 普通构建里没有测试的代码，也不查；测试构建里只要根包的
                const mine = opts.test_modules.len == 0 or (c.unit < opts.test_modules.len and opts.test_modules[c.unit]);
                if (opts.tests and mine) {
                    c.test_decls.push(c.al(), t).!;
                    new_test(c, t, c.test_decls.items.len - 1);
                }
            },
            .unsupported => |what| c.unsupported(c.at(n.span), what),
            else => {},
        }
    }
}

// 模块里的 const / var（类型、类型构造器、全局变量）：按写法看像不像类型，查名字的约定，登记
fn collect_var(c: *Checker, n: *ast.Node, v: *ast.VarDecl) void {
    const is_type = v.is_const and v.value != null and makes_type(v.value.?);
    var s = Symbol{ .name = v.name, .kind = if (v.is_ctor) .ctor else if (is_type) .type else .global, .decl = n, .is_pub = v.is_pub };
    if (v.is_ctor) s.state = .done; // 模板：用到时按实参展开
    const type_name = is_type or v.is_ctor or (v.is_const and v.ty == null and looks_like_type(c, v.value));
    const c_name = type_name and v.name.starts_with("c_"); // c_int、c_long：照 C 起名的类型别名，同 C 的名字不查
    if (!v.is_extern and !c_name) check_name(c, v.name, c.at(v.name_span), if (type_name) "type" else if (v.is_const) "constant" else "variable", type_name);
    add_symbol(c, false, v.name, c.at(v.name_span), s);
}

// 造类型的写法：struct / enum / union、error { … }、interface、distinct
fn makes_type(n: *const ast.Node) bool {
    return switch (n.data) {
        .container_type, .error_set_type, .interface_type, .distinct_type => true,
        else => false,
    };
}

fn is_pascal(name: []const u8) bool {
    return name.len > 0 and ascii.is_upper(name[0]);
}

// 模块里 const X = 值 的值按写法看像不像类型（查名字时按类型名查 PascalCase；这时还没解析，只看写法）：同 C++ 的 looks_like_type
pub fn looks_like_type(c: *Checker, n0: ?*ast.Node) bool {
    const n = n0 orelse return false;
    switch (n.data) {
        .container_type, .error_set_type, .interface_type, .distinct_type => return true,
        .ptr_type, .slice_type, .array_type, .optional_type, .error_enum_type, .error_union_type, .fn_type => return true,
        .call => |x| {
            return switch (x.callee.data) {
                .ident => |name| is_pascal(name),
                .field => |f| is_pascal(f.name),
                else => false,
            };
        },
        .builtin_call => |b| return b.name == "Vector" or b.name == "Matrix" or b.name == "Int" or b.name == "Fixed",
        .ident => |name| return is_pascal(name) or c.w.types.builtin(name) != null,
        .field => |f| return is_pascal(f.name),
        .unary => |op| return op.op == .bang and looks_like_type(c, op.operand),
        .binary => |op| return op.op == .pipe and (op.lhs.data == .null_lit or looks_like_type(c, op.lhs)) and (op.rhs.data == .null_lit or looks_like_type(c, op.rhs)),
        .if_expr => |i| return i.otherwise != null and looks_like_type(c, i.then) and looks_like_type(c, i.otherwise),
        else => return false,
    }
}

// 命名约定（S107）：同 C++ 的 check_name
pub fn check_name(c: *Checker, name: []const u8, span: Span, what: []const u8, want_pascal: bool) void {
    if (name.len == 0 or name == "_") return;
    if (c.w.prog.units.items[c.unit].is_c) return; // C 头文件翻出来的：名字照 C 的
    for (name) |b| {
        if (b >= 0x80) return;
    }
    // 撞上关键字、基本类型名的后面加 _（error_、type_）
    if (name.len > 1 and name[^1] == '_') {
        const base = name[0..^1];
        if (lexer.keyword_kind(base) != .identifier or c.w.types.builtin(base) != null) return;
    }
    const want = conventional_name(c.al(), name, want_pascal);
    if (want == name) return;
    const style = if (want_pascal) "PascalCase" else "snake_case";
    c.warn("S107", span, fmt.alloc_print(c.al(), $"{what} '{name}' should be {style}: '{want}'").!);
}

// 泛型函数：有 $T、comptime 参数或者类型参数（T: type）——同 C++ 的 is_generic_fn
pub fn is_generic_fn(f: *const ast.FnDecl) bool {
    if (is_type_kw(f.ret)) return true;
    for (f.params) |p| {
        if (p.is_comptime or is_type_kw(p.ty) or has_infer(p.ty)) return true;
    }
    return false;
}

pub fn is_type_kw(n0: ?*ast.Node) bool {
    const n = n0 orelse return false;
    return switch (n.data) {
        .ident => |name| name == "type",
        else => false,
    };
}

pub fn has_infer(n0: ?*ast.Node) bool {
    const n = n0 orelse return false;
    switch (n.data) {
        .infer_type => return true,
        .ptr_type => |p| return has_infer(p.elem),
        .slice_type => |x| return has_infer(x.elem),
        .array_type => |x| return has_infer(x.elem),
        .optional_type, .error_enum_type => |e| return has_infer(e),
        .error_union_type => |eu| return has_infer(eu.payload),
        .call => |x| {
            for (x.args) |a| {
                if (has_infer(a)) return true;
            }
            return false;
        },
        .builtin_call => |x| { // #Vector($N, $T)
            for (x.args) |a| {
                if (has_infer(a)) return true;
            }
            return false;
        },
        .fn_type => |ft| {
            if (has_infer(ft.ret)) return true;
            for (ft.params) |a| {
                if (has_infer(a)) return true;
            }
            return false;
        },
        else => return false,
    }
}

// import 的一条（build.md 第 1 节）：绑一个模块、模块里的声明（别名），或者记下 x.*；auto import 绑进这个文件夹的自动导入
// （只在 index.bsl 里），pub import 是转出。同 C++ 的 Checker::import
fn import_one(c: *Checker, n: *ast.Node, imp: *ast.Import) void {
    for (imp.attrs) |a| other_attr(c, a, "an import"); // 只认 @allow
    if (imp.path.len == 0 or imp.path[^1].len == 0) return; // 语法错，报过了
    const u = c.src();
    if (imp.is_auto and !u.is_index) {
        c.err("S023", c.at(n.span), "'auto import' goes in a folder's index.bsl (it applies to every file in the folder)");
        return;
    }
    if (imp.is_auto and imp.is_pub) {
        c.err("S023", c.at(n.span), "'auto import' is for this folder's files; to export, write 'pub import'");
        return;
    }
    const in_auto = imp.is_auto;
    // 转出的、自动导入的是给别人用的，不报没用到
    const base = Symbol{ .name = "", .kind = .module, .decl = n, .is_pub = imp.is_pub, .is_import = !imp.is_auto and !imp.is_pub, .span = c.at(if (imp.alias.len == 0) imp.path_span else imp.alias_span) };
    if (imp.dots == 0 and imp.path.len == 1 and imp.path[0] == "builtin" and !imp.glob and imp.items.len == 0) {
        // import builtin;：编译器给的编译期常量（arch、os、mode、is_test）和类型（Src、Os、Mode）
        add_symbol(c, in_auto, bound_name(imp), base.span, .{ ..base, .kind = .builtin_module, .module = "builtin", .state = .done });
        code_index.index_builtin(c, base.span, code_index.builtin_detail, .module, base.span); // 着色、悬停
        return;
    }
    var target = load.ImportTarget{};
    for (u.imports.items) |e| {
        if (e.decl == imp) target = e.target;
    }
    const member = target.member;
    code_index.index_import_path(c, imp, target.unit, member.len == 0); // LSP：路径的每段指到模块
    if (imp.glob) {
        if (member.len != 0) {
            c.err("S004", c.at(imp.path_span), fmt.alloc_print(c.al(), $"'.*' brings in what a module exports; '{member}' is a declaration").!);
        } else {
            c.globs.push(c.al(), .{ .unit = target.unit, .decl = imp }).!;
        }
        return;
    }
    if (imp.items.len != 0) {
        if (member.len != 0) {
            c.err("S004", c.at(imp.path_span), fmt.alloc_print(c.al(), $"'{member}' is a declaration; '.{{ … }}' picks names from a module").!);
            return;
        }
        for (imp.items) |item| {
            const at = c.at(item.span);
            if (is_operator_name(item.name)) { // import sets.{operator∪}：用到 ∪ 时也到那个模块的运算符里挑
                if (in_auto) {
                    c.err("S023", at, "operators are imported by each file ('auto import' doesn't bring them in)");
                    continue;
                }
                add_op(c, .{ ..base, .name = item.name, .kind = .alias, .unit = target.unit, .member = item.name, .span = at });
                continue;
            }
            add_symbol(c, in_auto, item.name, at, .{ ..base, .kind = .alias, .unit = target.unit, .member = item.name, .span = at });
        }
        return;
    }
    if (member.len == 0) {
        add_symbol(c, in_auto, bound_name(imp), base.span, .{ ..base, .unit = target.unit, .kind = .module, .state = .done });
    } else {
        add_symbol(c, in_auto, bound_name(imp), base.span, .{ ..base, .unit = target.unit, .kind = .alias, .member });
    }
}

// import 绑的名字：as 的别名，没有就是路径的最后一段
pub fn bound_name(imp: *const ast.Import) []const u8 {
    if (imp.alias.len != 0) return imp.alias;
    return if (imp.path.len == 0) "" else imp.path[^1];
}

// 模块里写的运算符函数、import 进来的运算符：不进名字表（同一个运算符按参数的类型能写几份、几个模块的能一起 import），登记在 ops
fn add_op(c: *Checker, given: Symbol) void {
    var s = given;
    s.owner = c.unit;
    s.op = true;
    if (c.ops.get_ptr(s.name) == null) c.ops.put(c.al(), s.name, .{}).!;
    c.ops.get_ptr(s.name).?.push(c.al(), c.symbols.items.len as u32).!;
    c.symbols.push(c.al(), s).!;
}

// 登记一个名字（in_auto：index.bsl 的 auto import 那一份）；重名报 S003，附注指到先登记的那个
fn add_symbol(c: *Checker, in_auto: bool, name: []const u8, span: Span, given: Symbol) void {
    if (name.len == 0) return;
    var s = given;
    if (s.span.unit == no_unit) s.span = span;
    s.owner = c.unit;
    s.name = name;
    s.is_auto = in_auto;
    const space = if (in_auto) &c.auto_syms else &c.syms;
    if (space.get(name)) |i| {
        c.err("S003", span, fmt.alloc_print(c.al(), $"'{name}' is declared twice in this module").!);
        c.note(c.symbols.items[i].span, "the other declaration is here");
        return;
    }
    space.put(c.al(), name, c.symbols.items.len as u32).!;
    c.symbols.push(c.al(), s).!;
}

// ---------------------------------------------------------------- 属性（C++ 的 attrs.cpp 里收名字用到的几个）

pub fn known_attr(name: []const u8) bool {
    for (attribute_names) |n| {
        if (n == name) return true;
    }
    return false;
}

// 各处自己认的属性以外的：@allow 哪里都能写（这里只查实参）；剩下的是用错了地方的、不认识的：S025
pub fn other_attr(c: *Checker, a: ast.Attr, site: []const u8) void {
    if (a.name == "allow") {
        allow_attr(c, a);
        return;
    }
    const name = a.name;
    if (known_attr(name)) {
        c.err("S025", c.at(a.span), fmt.alloc_print(c.al(), $"'@{name}' doesn't apply to {site}").!);
    } else {
        c.err("S025", c.at(a.span), fmt.alloc_print(c.al(), $"unknown attribute '@{name}'").!);
    }
}

// @allow(.unused, .naming)：实参是警告的种类（同 package.jsonc 的 "warnings"）
fn allow_attr(c: *Checker, a: ast.Attr) void {
    var ok = a.args.len > 0;
    for (a.args) |x| {
        switch (x.data) {
            .enum_lit => |name| ok = ok and kind_index(name) != null,
            else => ok = false,
        }
    }
    if (ok) return;
    var kinds: List(u8) = .{};
    for (warning_kinds) |k| {
        kinds.append_slice(c.al(), if (kinds.items.len == 0) "." else ", .").!;
        kinds.append_slice(c.al(), k).!;
    }
    const list = kinds.items;
    c.err("S025", c.at(a.span), fmt.alloc_print(c.al(), $"'@allow' takes kinds of warning: '@allow(.unused, .naming)' ({list})").!);
    kinds.deinit(c.al());
}

// ---------------------------------------------------------------- 收完名字的转储（同 C++ 的 dump_collected / C 接口 bs_names）

const kind_names = [_][]const u8{ "type", "fn", "global", "builtin_module", "module", "alias", "ctor" };
const severity_names = [_][]const u8{ "error", "warning", "note", "hint" };

// 装 path 的程序、每个模块收名字，转储成 bs_names 的写法；结果从 a 分配
pub fn names_dump(a: mem.Allocator, path: []const u8) mem.Error![]u8 {
    var p = load.Program.init(a);
    if (!p.load(path)) { const exit_value: mem.Error![]u8 = mem.dupe(a, u8, "failed\n"); p.deinit(); return exit_value; };
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    var tt = TypeTable.init(al);
    var w = World{ .a = al, .prog = &p, .types = &tt };
    w.setup();
    for (w.mods) |*m| collect_names(m);
    var out: List(u8) = .{};
    const outcome: mem.Error![]u8 = finish: {
        for (w.mods, 0..) |*m, i| {
            const prefix = p.units.items[i].prefix;
            out.append_slice(al, fmt.alloc_print(al, $"unit {i} {prefix}\n") catch |cause| break :finish cause) catch |cause| break :finish cause;
            for (m.symbols.items) |s| {
                const kind = kind_names[s.kind as usize];
                out.append_slice(al, fmt.alloc_print(al, $"  {s.name} {kind}") catch |cause| break :finish cause) catch |cause| break :finish cause;
                if (s.is_pub) (out.append_slice(al, " pub") catch |cause| break :finish cause);
                if (s.is_auto) (out.append_slice(al, " auto") catch |cause| break :finish cause);
                if (s.is_import) (out.append_slice(al, " import") catch |cause| break :finish cause);
                if (s.generic) (out.append_slice(al, " generic") catch |cause| break :finish cause);
                if (s.state == .done) (out.append_slice(al, " done") catch |cause| break :finish cause);
                if (s.unit != no_unit) (out.append_slice(al, fmt.alloc_print(al, $" unit={s.unit}") catch |cause| break :finish cause) catch |cause| break :finish cause);
                if (s.member.len != 0) (out.append_slice(al, fmt.alloc_print(al, $" member={s.member}") catch |cause| break :finish cause) catch |cause| break :finish cause);
                out.append_slice(al, fmt.alloc_print(al, $" {s.span.begin}-{s.span.end}\n") catch |cause| break :finish cause) catch |cause| break :finish cause;
            }
            for (m.globs.items) |g| {
                const unit = if (g.unit == no_unit) "-" else fmt.alloc_print(al, $"{g.unit}") catch |cause| break :finish cause;
                out.append_slice(al, fmt.alloc_print(al, $"  glob {unit}{if (g.decl.is_pub) " pub" else ""}\n") catch |cause| break :finish cause) catch |cause| break :finish cause;
            }
            if (m.ct_decls.items.len != 0) (out.append_slice(al, fmt.alloc_print(al, $"  comptime {m.ct_decls.items.len}\n") catch |cause| break :finish cause) catch |cause| break :finish cause);
        }
        for (w.diags.items) |d| {
            const sev = severity_names[d.severity as usize];
            out.append_slice(al, fmt.alloc_print(al, $"! {sev} {d.code} {d.span.begin} {d.span.end} {d.message}\n") catch |cause| break :finish cause) catch |cause| break :finish cause;
            for (d.notes.items) |n| (out.append_slice(al, fmt.alloc_print(al, $"  note {n.span.begin} {n.span.end} {n.message}\n") catch |cause| break :finish cause) catch |cause| break :finish cause);
        }
        break :finish mem.dupe(a, u8, out.items);
    };
    out.deinit(al);
    tt.deinit();
    arena.deinit();
    p.deinit();
    return outcome;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "命名约定：改好的名字（C++ 的用例照搬）" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        #expect(conventional_name(a, "bad_type", true) == "BadType") catch |cause| break :finish cause;
        #expect(conventional_name(a, "HTTPServer", true) == "HttpServer") catch |cause| break :finish cause;
        #expect(conventional_name(a, "Vec2", true) == "Vec2") catch |cause| break :finish cause;
        #expect(conventional_name(a, "T", true) == "T") catch |cause| break :finish cause;
        #expect(conventional_name(a, "maxDepth", false) == "max_depth") catch |cause| break :finish cause;
        #expect(conventional_name(a, "parseURL", false) == "parse_url") catch |cause| break :finish cause;
        #expect(conventional_name(a, "utf8Decode", false) == "utf8_decode") catch |cause| break :finish cause;
        #expect(conventional_name(a, "value_2", false) == "value_2") catch |cause| break :finish cause;
        #expect(conventional_name(a, "_ctx", false) == "_ctx") catch |cause| break :finish cause;
        #expect(conventional_name(a, "__initValue", false) == "__init_value") catch |cause| break :finish cause;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}
