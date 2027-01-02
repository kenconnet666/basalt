//*
模块：收名字（每个模块的符号表、import 绑的名字、`import x.*`、顶层的 comptime 块和测试块、@allow 管的范围；和收名字时报的诊断）、
别的模块的名字、命名约定（S107）。
名字的解析（别名走到声明、按类型 / 函数 / 全局变量定下来）在 resolve.bsl。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.text.{LineIndex};
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList};
import ..load;
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.syntax.doc;
import .code_index;
import .from_zig;

// 名字拆成词：下划线分开，小写 / 数字后面的大写开新词（parseJson），连着的大写后面跟小写时最后一个大写开新词（HTTPServer → HTTP Server）；
// 数字跟着前面的词（Vec2、utf8）。词是 s 的切片
fn name_words(a: mem.Allocator, s: []const u8, out: *RawList([]const u8)) void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_') {
            if (i > start) out.push(a, s[start..i]);
            start = i + 1;
            continue;
        }
        if (ascii.is_upper(c)
                and i > start
                and (!ascii.is_upper(s[i - 1]) or (i + 1 < s.len and ascii.is_lower(s[i + 1])))) {
            out.push(a, s[start..i]);
            start = i;
        }
    }
    if (s.len > start) out.push(a, s[start..]);
}

// 按约定改好的名字（开头的下划线照留：_ctx 是故意不用的）；结果从 a 分配
pub fn conventional_name(a: mem.Allocator, name: []const u8, pascal: bool) []const u8 {
    var lead: usize = 0;
    while (lead < name.len and name[lead] == '_') lead += 1;
    if (lead == name.len) return name;
    var out = List(u8).init(a);
    for _ in [0..lead) { out.push('_'); }
    var words: RawList([]const u8) = .{};
    defer words.deinit(a);
    name_words(a, name[lead..], &words);
    for w in words.items {
        if (!pascal and out.items.len > lead) out.push('_');
        for c, i in w, [0..) {
            const x = if (pascal and i == 0) (if (ascii.is_lower(c)) c - 32 else c)
                else (if (ascii.is_upper(c)) c + 32 else c);
            out.push(x);
        }
    }
    return out.to_owned_slice();
}

// ---------------------------------------------------------------- 收名字（三步的第一步，所有模块都收完再解析）

pub fn collect_names(c: *Checker) void {
    if (!c.external()) collect_allows(c); // 先于收名字：收名字时就报命名的警告（@allow 只管警告，外部包的警告最后都丢掉）
    collect(c);
}

// @allow(.种类)：按写法记下它管的范围——函数、常量 / 变量（顺带类型）、import、test、字段 / 变体 / 成员、循环，
// 连同上面的属性和文档注释。实参不对的在查属性时报（allow_attr）
pub fn collect_allows(c: *Checker) void {
    var lines: ?LineIndex = null;
    const look: Fn(*ast.Node) void = |n| => {
        switch (n.data) {
            .fn_decl => |f| add_allow(c, &lines, f.attrs, n.span.begin, n.span.end),
            .var_decl => |v| add_allow(c, &lines, v.attrs, n.span.begin, n.span.end),
            .import_decl => |i| add_allow(c, &lines, i.attrs, n.span.begin, n.span.end),
            .test_decl => |t| add_allow(c, &lines, t.attrs, n.span.begin, n.span.end),
            .while_loop => |w| add_allow(c, &lines, w.attrs, n.span.begin, n.span.end),
            .for_loop => |l| add_allow(c, &lines, l.attrs, n.span.begin, n.span.end),
            .container_type => |ct| for fd in ct.fields {
                var e = fd.span.end;
                if (fd.ty) |t| e = #max(e, t.span.end);
                if (fd.value) |v| e = #max(e, v.span.end);
                add_allow(c, &lines, fd.attrs, fd.span.begin, e);
            },
            else => {},
        }
    };
    for d in c.src().module.decls { ast.visit(c.al(), d, look); }
}

fn add_allow(c: *Checker, lines: *?LineIndex, attrs: []ast.Attr, decl_begin: u32, end: u32) void {
    var kinds: u32 = 0;
    for a in attrs {
        if (a.name != "allow") continue;
        for x in a.args {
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
    for a in attrs { begin = #min(begin, a.span.begin); }
    if (lines.* == null) lines.* = LineIndex.init(c.al(), c.src().text);
    if (doc.doc_before(c.al(), &lines.*.!, begin)) |d| begin = #min(begin, d.span.begin);
    c.w.allows[c.unit].push(c.al(), .{ .begin, .end, .kinds });
}

fn collect(c: *Checker) void {
    const opts = c.w.opts;
    for n in c.src().module.decls {
        switch (n.data) {
            .var_decl => |v| {
                if (v.is_test and !opts.tests) continue; // test const：只在测试构建里有
                if (v.is_test) c.test_spans.push(c.al(), n.span);
                if (v.pattern != null) {
                    c.err("S005", c.at(n.span), "destructuring goes inside a function");
                    continue;
                }
                if (from_zig.zig_alias(c, n, v)) { // const Allocator = std.mem.Allocator;：报过了，用它的地方不连着报
                    add_symbol(c, false, v.name, c.at(v.name_span), .{ .name = v.name, .kind = .alias, .decl = n });
                    continue;
                }
                collect_var(c, n, v);
            },
            .fn_decl => |f| {
                if (f.is_test and !opts.tests) continue;
                if (f.is_test) c.test_spans.push(c.al(), n.span);
                const sym = Symbol{
                    .name = f.name,
                    .kind = .fn_,
                    .decl = n,
                    .is_pub = f.is_pub,
                    .generic = is_generic_fn(f)
                };
                if (is_operator_name(f.name) and symbol_op(f.name[8..])) {
                    add_op(c, .{ ..sym, .span = c.at(f.name_span) });
                } else {
                    add_symbol(c, false, f.name, c.at(f.name_span), sym);
                }
            },
            .import_decl => |imp| import_one(c, n, imp),
            .comptime_expr => c.ct_decls.push(c.al(), n),
            .test_decl => |t| {
                c.test_spans.push(c.al(), n.span);
                for a in t.attrs { // 认 @allow、@tag(.名字, …)（slow、serial 是运行器认的标签）
                    if (a.name == "tag") {
                        var names = a.args.len != 0;
                        for x in a.args { names = names and x.data == .enum_lit; }
                        if (!names) c.err("S025", c.at(a.span), "'@tag' takes tag names: '@tag(.ci, .net)'");
                    } else if (a.name == "slow" or a.name == "serial") { // 用户 2026-12-12 定统一成 @tag
                        c.err(
                            "S025", c.at(a.span),
                            fmt.alloc_print(c.al(), $"'@{a.name}' is a tag now: write '@tag(.{a.name})'")
                        );
                        c.fix(
                            fmt.alloc_print(c.al(), $"write @tag(.{a.name})"), c.at(a.span),
                            fmt.alloc_print(c.al(), $"@tag(.{a.name})")
                        );
                    } else {
                        other_attr(c, a, "a test");
                    }
                }
                // 普通构建里没有测试的代码，也不查；测试构建里只要根包的
                const mine = if (opts.test_modules.len == 0) !c.src().lazy
                    else c.unit < opts.test_modules.len and opts.test_modules[c.unit];
                if (opts.tests and mine) {
                    c.test_decls.push(c.al(), t);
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
    const is_type = v.is_const and v.value != null and makes_type(v.value);
    var s = Symbol{
        .name = v.name,
        .kind = if (v.is_ctor) .ctor else if (is_type) .type else .global,
        .decl = n,
        .is_pub = v.is_pub
    };
    if (v.is_ctor) s.state = .done; // 模板：用到时按实参展开
    const type_name = is_type or v.is_ctor or (v.is_const and v.ty == null and looks_like_type(c, v.value))
        or is_tuple_alias(c, v);
    const c_name = type_name and v.name.starts_with("c_"); // c_int、c_long：照 C 起名的类型别名，同 C 的名字不查
    if (!v.is_extern and !c_name and !named_by_value(v))
        check_name(
            c, v.name, c.at(v.name_span), if (type_name) "type" else if (v.is_const) "constant" else "variable",
            type_name
        );
    add_symbol(c, false, v.name, c.at(v.name_span), s);
}

// vk.SUCCESS、vk.A_BIT | vk.B_BIT：别的模块里全大写的名字，或者几个用 | 连着的
fn all_caps(n: *const ast.Node) bool {
    if (n.data is .binary b) return b.op == .pipe and all_caps(b.lhs) and all_caps(b.rhs);
    const f = if (n.data is .field x) x else return false;
    for ch in f.name { if (ascii.is_lower(ch)) return false; }
    return true;
}

// const Topic = table("t_topic").fields(.{ … });：链的末尾可能返回类型；const ok = vk.SUCCESS、const F32 = math.F32：全大写的可能是
// C 的常量、也可能是类型。看写法分不出，解析到它、知道了再查名字
pub fn named_by_value(v: *const ast.VarDecl) bool {
    if (!v.is_const or v.ty != null) return false;
    const n = v.value ?? return false;
    if (all_caps(n)) return true;
    if (n.data != .call or n.data.call.callee.data != .field) return false;
    return !is_pascal(n.data.call.callee.data.field.name);
}

// 造类型的写法：struct / enum / union、interface、distinct
fn makes_type(n: *const ast.Node) bool {
    return switch (n.data) {
        .container_type, .interface_type, .distinct_type => true,
        else => false,
    };
}

fn is_pascal(name: []const u8) bool {
    return name.len > 0 and ascii.is_upper(name[0]);
}

// 模块里 const X = 值 的值按写法看像不像类型（查名字时按类型名查 PascalCase；这时还没解析，只看写法）
pub fn looks_like_type(c: *Checker, n0: ?*ast.Node) bool {
    const n = n0 ?? return false;
    switch (n.data) {
        .container_type, .interface_type, .distinct_type => return true,
        .ptr_type, .slice_type, .array_type, .optional_type, .error_union_type, .fn_type => return true,
        .call => |x| {
            for a in x.args { if (a.data == .float_lit or a.data is .unary u and u.op == .minus) return false; } // Vec3(0, -9.8, 0)：想的是一个值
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
        .binary => |op| return op.op == .pipe
            and (op.lhs.data == .null_lit or looks_like_type(c, op.lhs))
            and (op.rhs.data == .null_lit or looks_like_type(c, op.rhs)),
        .if_expr => |i| return i.otherwise != null and looks_like_type(c, i.then) and looks_like_type(c, i.otherwise),
        else => return false,
    }
}

// const Row = .{ i32, []const u8 };：元组类型的别名。写法和“几个类型组成的元组值”一样（const kinds = .{ u8, u16 };），照名字分：
// 大写开头的是类型（2026-12-26 自己定的，同命名约定）
pub fn is_tuple_alias(c: *Checker, v: *const ast.VarDecl) bool {
    if (!v.is_const or v.ty != null or !is_pascal(v.name)) return false;
    const n = v.value ?? return false;
    const items = if (n.data is .anon_init xs) xs else return false;
    for x in items { if (x.name.len != 0 or x.spread or !looks_like_type(c, x.value)) return false; }
    return items.len != 0;
}

// 字段名（S107）：导入了 json 的，说一声怎么和里面的驼峰名字对上——不用为它放过警告
pub fn check_field_name(c: *Checker, name: []const u8, span: Span) void {
    if (!check_name(c, name, span, "field", false)) return;
    if (name[0] == '_' or name.contains("_") or !c.syms.contains("json")) return;
    c.note(
        span, "to match JSON's camelCase keys, keep snake_case here and pass '.{ .case = .camel }' to json's functions"
    );
}

// 命名约定（S107）；报了是 true
@discardable
pub fn check_name(c: *Checker, name: []const u8, span: Span, what: []const u8, want_pascal: bool) bool {
    if (name.len == 0 or name == "_") return false;
    if (c.w.prog.units.items[c.unit].is_c) return false; // C 头文件翻出来的：名字照 C 的
    for b in name {
        if (b >= 0x80) return false;
    }
    // 撞上关键字、基本类型名、这个模块里的名字（import std.io 以后一个 Io 叫 io_）的后面加 _（error_、type_）
    if (name.len > 1 and name[^1] == '_') {
        const base = name[0..^1];
        if (lexer.keyword_kind(base) != .identifier or c.w.types.builtin(base) != null or base == "Fn"
                or c.syms.contains(base))
            return false;
    }
    if (name.len == 1) return false; // 一个字母的：N 是牛顿、K 是开尔文、R 是半径，照数学、物理的写法
    if (clearly_conventional(name, want_pascal)) return false; // 泛型的每个实例都来一遍，几乎都对：不分配
    const want = conventional_name(c.al(), name, want_pascal);
    if (want == name) return false;
    const style = if (want_pascal) "PascalCase" else "snake_case";
    c.warn("S107", span, fmt.alloc_print(c.al(), $"{what} '{name}' should be {style}: '{want}'"));
    return true;
}

/// S107 的那句话里说该叫什么（check_name 写的，末尾引号里的）
pub fn name_wanted(message: []const u8) ?[]const u8 {
    if (!message.ends_with("'")) return null;
    const rest = message[0..^1];
    return rest[(rest.last_index_of("'") ?? return null) + 1 ..];
}

// 一眼看得出合约定（看不出的再照 conventional_name 改一遍比）：全小写、下划线不连着也不在末尾；或者大写开头、没有下划线、大写不连着
fn clearly_conventional(name: []const u8, pascal: bool) bool {
    var i: usize = 0;
    while (i < name.len and name[i] == '_') i += 1;
    const from = i;
    if (from == name.len) return true;
    if (pascal and ascii.is_lower(name[from])) return false;
    while (i < name.len) : (i += 1) {
        const last = i + 1 == name.len;
        if (name[i] == '_') {
            if (pascal or last or name[i + 1] == '_') return false;
        } else if (ascii.is_upper(name[i])) {
            if (!pascal or (!last and ascii.is_upper(name[i + 1]))) return false;
        }
    }
    return true;
}

// 泛型函数：有 $T、comptime 参数或者类型参数（T: type）
pub fn is_generic_fn(f: *const ast.FnDecl) bool {
    if (is_type_kw(f.ret)) return true;
    for p in f.params {
        if (p.is_comptime or is_type_kw(p.ty) or has_infer(p.ty)) return true;
    }
    return false;
}

pub fn is_type_kw(n0: ?*ast.Node) bool {
    const n = n0 ?? return false;
    return switch (n.data) {
        .ident => |name| name == "type",
        else => false,
    };
}

pub fn has_infer(n0: ?*ast.Node) bool {
    const n = n0 ?? return false;
    switch (n.data) {
        .infer_type => return true,
        .ptr_type => |p| return has_infer(p.elem),
        .slice_type => |x| return has_infer(x.elem),
        .array_type => |x| return has_infer(x.len) or has_infer(x.elem),
        .optional_type, .error_union_type => |e| return has_infer(e),
        .call => |x| {
            for a in x.args {
                if (has_infer(a)) return true;
            }
            return false;
        },
        .builtin_call => |x| { // #Vector($N, $T)
            for a in x.args {
                if (has_infer(a)) return true;
            }
            return false;
        },
        .fn_type => |ft| {
            if (has_infer(ft.ret)) return true;
            for a in ft.params {
                if (has_infer(a)) return true;
            }
            return false;
        },
        else => return false,
    }
}

// member 其实是 unit（别的包的一个文件夹的 index.bsl）旁边的文件或子文件夹、index.bsl 没把它当模块转出，或者 index.bsl 里根本没有它
// （在更里面的文件夹里：basalt.front.regions 其实是 sema/regions.bsl）：给那个文件夹的名字。这时说“member 是个声明”是错的
fn unexported_file(c: *Checker, unit: u32, member: []const u8) ?[]const u8 {
    if (unit == no_unit) return null;
    const u = &c.w.prog.units.items[unit];
    if (!u.is_index) return null;
    const here = c.w.prog.list_dir(io.path.parent(u.path));
    const beside = here.dirs.items.contains(member)
        or here.files.items.contains(fmt.alloc_print(c.al(), $"{member}.bsl"));
    if (!beside and declares(u.text, member)) return null;
    return u.prefix;
}

// std.core.math 里没有 rand：上面哪一级转出的模块名字拿它开头（std.core.random）；不是标准库的不猜
fn longer_above(c: *Checker, from: []const u8, name: []const u8) ?[]const u8 {
    var at = from;
    while (at.starts_with("std.")) {
        for u, i in c.w.prog.units.items, [0 as u32 ..) {
            if (!u.is_index or u.prefix != at) continue;
            if (c.w.prog.starting(i, name)) |own| return fmt.alloc_print(c.al(), $"{at}.{own}");
        }
        at = at[0 .. at.last_index_of(".") ?? return null];
    }
    return null;
}

// .{ A, B as C } 写了哪几个；多的说头三个
fn picked(@arena a: mem.Allocator, imp: *const ast.Import) []const u8 {
    var out: []const u8 = "";
    for x, i in imp.items, [0..) {
        if (i == 3) return fmt.alloc_print(a, $"{out}, …");
        out = fmt.alloc_print(a, $"{out}{if (i == 0) "" else ", "}{x.name}");
    }
    return out;
}

// import std.core.math.random.{Random} 该从哪拿：上一级自己就有这些名字（std.core.math）；
// 或者上面哪一级把这个模块转出了（std.core 里写着 pub import .math.random; → std.core.random）
fn who_exports(c: *Checker, unit: u32, imp: *const ast.Import) ?[]const u8 {
    const near = &c.w.prog.units.items[unit];
    var all = true;
    for x in imp.items { all = all and declares(near.text, x.name); }
    if (all) return near.prefix;
    return given_out_as(c, imp.path);
}

/// 模块 path（一段一段的）从包外面按什么名字 import：离它最近、转出它的那一级 index.bsl 的名字接上它的；谁也没转出是 null
pub fn given_out_as(c: *Checker, path: []const []const u8) ?[]const u8 {
    for back in [1 as usize .. path.len) {
        const k = path.len - back;
        const up = path[0..k].join(c.al(), ".");
        const line = fmt.alloc_print(c.al(), $"pub import .{path[k..].join(c.al(), ".")};");
        for *u in c.w.prog.units.items {
            if (u.is_index and u.prefix == up and u.text.contains(line))
                return fmt.alloc_print(c.al(), $"{up}.{path[^1]}");
        }
    }
    return null;
}

// import 的一条（build.md 第 1 节）：绑一个模块、模块里的声明（别名），或者记下 x.*；auto import 绑进这个文件夹的自动导入
// （只在 index.bsl 里），pub import 是转出
fn import_one(c: *Checker, n: *ast.Node, imp: *ast.Import) void {
    for a in imp.attrs { other_attr(c, a, "an import"); } // 只认 @allow
    if (imp.path.len == 0 or imp.path[^1].len == 0) return; // 语法错，报过了
    const u = c.src();
    if (imp.is_auto and !u.is_index) {
        c.err(
            "S023", c.at(n.span), "'auto import' goes in a folder's index.bsl (it applies to every file in the folder)"
        );
        return;
    }
    if (imp.is_auto and imp.is_pub) {
        c.err("S023", c.at(n.span), "'auto import' is for this folder's files; to export, write 'pub import'");
        return;
    }
    const in_auto = imp.is_auto;
    // 转出的、自动导入的是给别人用的，不报没用到
    const base = Symbol{
        .name = "",
        .kind = .module,
        .decl = n,
        .is_pub = imp.is_pub,
        .is_import = !imp.is_auto and !imp.is_pub,
        .span = c.at(if (imp.alias.len == 0) imp.path_span else imp.alias_span)
    };
    if (imp.dots == 0 and imp.path.len == 1 and imp.path[0] == "builtin" and !imp.glob and imp.items.len == 0) {
        // import builtin;：编译器给的编译期常量（arch、os、mode、is_test）和类型（Src、Os、Mode）
        add_symbol(c, in_auto, bound_name(imp), base.span, .{
            ..base,
            .kind = .builtin_module,
            .module = "builtin",
            .state = .done
        });
        code_index.index_builtin(c, base.span, code_index.builtin_detail, .module, base.span); // 着色、悬停
        return;
    }
    var target = load.ImportTarget{};
    for e in u.imports.items {
        if (e.decl == imp) target = e.target;
    }
    const member = target.member;
    code_index.index_import_path(c, imp, target.unit, member.len == 0); // LSP：路径的每段指到模块
    if (imp.glob) {
        if (member.len != 0) {
            c.err(
                "S004", c.at(imp.path_span),
                fmt.alloc_print(c.al(), $"'.*' brings in what a module exports; '{member}' is a declaration")
            );
        } else {
            c.globs.push(c.al(), .{ .unit = target.unit, .decl = imp });
        }
        return;
    }
    if (imp.items.len != 0) {
        if (member.len != 0) {
            const from = unexported_file(c, target.unit, member) ?? {
                c.err(
                    "S004", c.at(imp.path_span),
                    fmt.alloc_print(c.al(), $"'{member}' is a declaration; '.{{ … }}' picks names from a module")
                );
                return;
            };
            const said = fmt.alloc_print(
                c.al(),
                $"'{from}' doesn't export a module '{member}' (other packages only see what its index.bsl exports)"
            );
            const where = who_exports(c, target.unit, imp);
            c.err("S004", c.at(imp.path_span), if (where) |w|
                fmt.alloc_print(c.al(), $"{said}: write 'import {w}.{{{picked(c.al(), imp)}}};'")
                else if (longer_above(c, from, member)) |w| fmt.alloc_print(c.al(), $"{said}: it's 'import {w}'")
                else fmt.alloc_print(c.al(), $"{said}: pick the names from '{from}' itself"));
            if (where) |w| {
                var path = c.at(imp.path_span); // 连着后面的 .{ … }：只换路径，名字留着
                if (c.span_text(path).index_of(".{")) |k| path.end = path.begin + k as u32;
                c.fix(fmt.alloc_print(c.al(), $"import from '{w}'"), path, w);
            }
            // 名字照样记下（哪个模块不知道）：用到的地方不再一处处报“没有这个名字”
            for item in imp.items { if (is_operator_name(item.name)) continue; add_symbol(c,
                in_auto,
                item.bound(),
                c.at(item.span),
                .{
                    ..base,
                    .kind = .alias,
                    .unit = load.no_unit,
                    .member = item.name,
                    .span = c.at(item.span)
                }); }
            return;
        }
        for item in imp.items {
            const at = c.at(item.span);
            if (is_operator_name(item.name)) { // import sets.{operator∪}：用到 ∪ 时也到那个模块的运算符里挑
                if (in_auto) {
                    c.err("S023", at, "operators are imported by each file ('auto import' doesn't bring them in)");
                    continue;
                }
                add_op(c, .{
                    ..base,
                    .name = item.name,
                    .kind = .alias,
                    .unit = target.unit,
                    .member = item.name,
                    .span = at
                });
                continue;
            }
            add_symbol(c, in_auto, item.bound(), at, .{
                ..base,
                .kind = .alias,
                .unit = target.unit,
                .member = item.name,
                .span = at
            });
        }
        return;
    }
    if (member.len == 0) {
        add_symbol(c, in_auto, bound_name(imp), base.span, .{
            ..base,
            .unit = target.unit,
            .kind = .module,
            .state = .done
        });
    } else {
        add_symbol(c, in_auto, bound_name(imp), base.span, .{ ..base, .unit = target.unit, .kind = .alias, .member });
    }
}

// 符号 s 是这条 import 的列表里的哪一项（按名字的位置认）；不是列表里的给 null
pub fn import_item(imp: *const ast.Import, at: Span) ?*const ast.NameSpan {
    for *it in imp.items { if (it.span.begin == at.begin) return it; }
    return null;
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
    if (c.ops.get_ptr(s.name) == null) c.ops.put(c.al(), s.name, .{});
    c.ops.get_ptr(s.name).!.push(c.al(), c.symbols.items.len as u32);
    c.symbols.push(c.al(), s);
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
        c.err("S003", span, fmt.alloc_print(c.al(), $"'{name}' is declared twice in this module"));
        c.note(c.symbols.items[i].span, "the other declaration is here");
        return;
    }
    space.put(c.al(), name, c.symbols.items.len as u32);
    c.symbols.push(c.al(), s);
}

// ---------------------------------------------------------------- 属性（收名字用到的几个）

pub fn known_attr(name: []const u8) bool {
    for n in attribute_names {
        if (n == name) return true;
    }
    return false;
}

// @positional、@option：别的语言的命令行库给字段标的；std.io.process.cli 照字段的类型、默认值认，不用标
fn said_as_argument(c: *Checker, a: ast.Attr) bool {
    const how = if (a.name in .{ "positional", "arg", "argument", "Argument", "required" })
        "a field without a default is given by its place; '@cli.Place' marks one that can also be left out, '@cli.Named' one given as --name"
        else if (a.name in .{ "option", "flag", "named", "long", "Option", "Parameter", "param" })
        "a field with a default is an option, '--its-name'; '@cli.Named' makes one that has to be given"
        else if (a.name in .{
            "short", "shorthand", "alias"
        }) "a one-letter option is '@cli.Short('p')', or a field with a one-letter name"
        else if (a.name in .{ "command", "subcommand", "Command" }) "the commands are the variants of a 'union(enum)'"
        else return false;
    c.err(
        "S025", c.at(a.span),
        fmt.alloc_print(
            c.al(),
            $"unknown attribute '@{a.name}': for a command line read by 'cli.parse(Args)' (import std.io.process.cli), {how}"
        )
    );
    return true;
}

// @doc("the port")、@help、@description：别处把说明写成属性、装饰器，这里是上面的 /// 注释。是这种的报一句（带改法）
pub fn said_as_doc(c: *Checker, a: ast.Attr) bool {
    if (a.name not in .{ "doc", "help", "description", "about", "desc", "comment", "summary", "Description", "docs" })
        return said_as_argument(c, a);
    if (a.args.len != 1 or a.args[0].data != .string_lit) return false;
    c.err(
        "S025", c.at(a.span),
        fmt.alloc_print(
            c.al(), $"unknown attribute '@{a.name}': what a declaration is for goes in a '///' comment above it"
        )
    );
    const text = a.args[0].data.string_lit;
    const after = c.span_text(c.at(.{ .begin = a.args[0].span.end, .end = a.args[0].span.end + 1 })); // a.span 只到名字
    if (!text.contains("\n") and after == ")") c.fix(
        "write it as a '///' comment",
        c.at(.{ .begin = a.span.begin, .end = a.args[0].span.end + 1 }),
        fmt.alloc_print(c.al(), $"/// {text}")
    );
    return true;
}

// 各处自己认的属性以外的：@allow 哪里都能写（这里只查实参）；剩下的是用错了地方的、不认识的：S025
pub fn other_attr(c: *Checker, a: ast.Attr, site: []const u8) void {
    if (a.name == "allow") {
        allow_attr(c, a);
        return;
    }
    const name = a.name;
    if (known_attr(name)) {
        c.err("S025", c.at(a.span), fmt.alloc_print(c.al(), $"'@{name}' doesn't apply to {site}"));
    } else {
        if (!said_as_doc(c, a)) c.err("S025", c.at(a.span), fmt.alloc_print(c.al(), $"unknown attribute '@{name}'"));
    }
}

// @allow(.unused, .naming)：实参是警告的种类（同 package.jsonc 的 "warnings"）
fn allow_attr(c: *Checker, a: ast.Attr) void {
    var ok = a.args.len > 0;
    for x in a.args {
        switch (x.data) {
            .enum_lit => |name| ok = ok and kind_index(name) != null,
            else => ok = false,
        }
    }
    if (ok) return;
    var kinds: RawList(u8) = .{};
    for k in warning_kinds {
        kinds.append_slice(c.al(), if (kinds.items.len == 0) "." else ", .");
        kinds.append_slice(c.al(), k);
    }
    const list = kinds.items;
    c.err(
        "S025", c.at(a.span),
        fmt.alloc_print(c.al(), $"'@allow' takes kinds of warning: '@allow(.unused, .naming)' ({list})")
    );
    kinds.deinit(c.al());
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "命名约定：改好的名字" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(conventional_name(a, "bad_type", true) == "BadType");
    try #expect(conventional_name(a, "HTTPServer", true) == "HttpServer");
    try #expect(conventional_name(a, "Vec2", true) == "Vec2");
    try #expect(conventional_name(a, "T", true) == "T");
    try #expect(conventional_name(a, "maxDepth", false) == "max_depth");
    try #expect(conventional_name(a, "parseURL", false) == "parse_url");
    try #expect(conventional_name(a, "utf8Decode", false) == "utf8_decode");
    try #expect(conventional_name(a, "value_2", false) == "value_2");
    try #expect(conventional_name(a, "_ctx", false) == "_ctx");
    try #expect(conventional_name(a, "__initValue", false) == "__init_value");
}
