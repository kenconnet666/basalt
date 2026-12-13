//*
声明的解析（第十三批“自举”的 ③ 的检查器，第四块）：名字的查找（build.md 第 1 节）、类型表达式、每个声明解析成什么——
类型（字段、枚举成员、联合变体、类型里的声明、方法和运算符的签名）、函数的签名、全局变量写了的类型、import 的别名指到的声明；
泛型类型的实例。语义照 C++ 版的 compiler/sema/check/{module,resolve,types}.cpp，写法是自己定的（用户 2026-12-12：
重写不必逐行照 C++，写得更优雅简洁）：

- 解析时“在哪”是显式传的 `Ctx`（哪个模块、哪个类型里、泛型实例的绑定、接口签名的 Self），C++ 版是 cur_struct_ / env_ /
  self_type_ / iface_ctx_ 几个字段存了又恢复；
- 类型的成员、方法、实例的绑定、套在谁里面跟着类型走（types.bsl 的 `Named`），C++ 版是 Checker / World 的几张旁表；
- 编译期的值是 hir.bsl 的 `Value`。

表达式还没移植：数组长度、#Vector 的长度、泛型的值实参先只认字面量和它们的四则运算，枚举成员写的值、默认值、初值、
声明的属性（@derive……）不查（同 C++ 的 decls_only）；碰到要编译期求值的（类型函数、#TypeOf、编译期 if 选类型……）记进
`Checker.todo`，对照的测试跳过那个模块。转储 `decls_dump` 同 C++ 的 `basalt dump decls`（C 接口 bs_decls）。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..load;
import ..syntax.ast;
import .hir;
import .types;
import .code_index;

// 解析时在哪
pub const Ctx = struct {
    c: *Checker, // 名字在哪个模块里查、诊断的位置在哪个文件
    owner: ?*Type = null, // 在哪个类型里：直接写的名字也查它的成员（套在类型里的一层层往外），Self 是它
    env: ?*hir.Env = null, // 泛型实例的绑定
    self_t: ?*Type = null, // 接口的签名、默认实现里的 Self：具体的类型
    iface: ?*types.InterfaceInfo = null, // 接口的签名里：关联类型查 self_t 里同名的
    bounds: []const hir.Bound = &.{}, // 泛型实例的 where 约束
    scope: ?*Body = null, // 函数体里：类型里的长度能写局部常量

    // 具名类型里面（它的字段、方法的签名、成员）：在它声明的模块里、带着它的绑定
    pub fn in_type(w: *World, t: *Type) Ctx {
        const nd = t.named().?;
        return .{ .c = &w.mods[nd.unit], .owner = t, .env = nd.env };
    }

    fn tt(self: Ctx) *TypeTable {
        return self.c.w.types;
    }

    fn al(self: Ctx) mem.Allocator {
        return self.c.al();
    }

    fn error_t(self: Ctx) *Type {
        return self.c.w.types.error_t;
    }

    fn name(self: Ctx, t: *const Type) []u8 {
        return types.type_name(self.c.al(), t);
    }

    fn text(self: Ctx, s: ast.Span) []const u8 {
        return self.c.src().text[s.begin..s.end];
    }
};

// 报错：位置在 x 的模块里
inline fn report(x: Ctx, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    x.c.err(code, x.c.at(span), fmt.alloc_print(x.al(), s).!);
}

// 碰到还没移植的写法（要编译期求值的）：记下，对照的测试跳过写它的模块
fn todo(x: Ctx, at: builtin.Src = #src()) void {
    x.c.todo = true;
    x.c.w.resolve_todos += 1;
    note_todo_site(x.c.w, at);
}

// 整个查（不是只解析声明）时还没移植、没查的一段：记下，对照的测试不看这里
fn skip_range(x: Ctx, s: ast.Span) void {
    if (!x.c.w.opts.decls_only) x.c.w.skipped.push(x.al(), x.c.at(s)).!;
}

// 带属性的声明：属性那一步以前整个不比（属性的诊断报在声明的名字上，@derive 造的方法别处会调）
fn skip_attrs(x: Ctx, attrs: []ast.Attr, decl: ast.Span) void {
    if (attrs.len != 0) skip_range(x, decl);
}

fn is_error(t: *const Type) bool {
    return t.data == .error_;
}

// ---------------------------------------------------------------- 名字的查找（build.md 第 1 节）

pub fn own_symbol(c: *Checker, name: []const u8) ?*Symbol {
    const i = c.syms.get(name) orelse return null;
    return &c.symbols.items[i];
}

// 这个文件的声明和 import → 同文件夹别的文件 pub 的 → 各层 index.bsl 的 auto import（近的先）→ import x.* 带进来的。
// 别名跟着走到真正的声明；指不到的别名给它自己（报过了，用的地方不再连着报）
pub fn lookup(c: *Checker, name: []const u8, at: Span) ?*Symbol {
    if (own_symbol(c, name)) |s| {
        s.used = true;
        if (s.kind != .alias) return s;
        resolve(c, s);
        return s.target orelse s;
    }
    const u = c.src();
    if (pick_exported(c, u.siblings.items, name, at, "declare")) |s| return s;
    for (u.index_chain.items) |idx| {
        if (auto_symbol(&c.w.mods[idx], name)) |s| return s;
    }
    if (c.globs.items.len == 0) return null;
    var units: List(u32) = .{};
    defer units.deinit(c.al());
    for (c.globs.items) |g| units.push(c.al(), g.unit).!;
    const s = pick_exported(c, units.items, name, at, "export") orelse return null;
    for (c.globs.items) |*g| {
        if (g.unit == no_unit) continue;
        if (export_symbol(&c.w.mods[g.unit], name, at, true, "")) |e| {
            if (e == s) g.used = true;
        }
    }
    return s;
}

// 几个模块里找导出的 name：都有、又不是同一个声明时报歧义（只报一次；index.bsl 转出兄弟文件的声明和那个声明算一个）
fn pick_exported(c: *Checker, units: []const u32, name: []const u8, at: Span, verb: []const u8) ?*Symbol {
    var hit: ?*Symbol = null;
    var hit_unit: u32 = no_unit;
    for (units) |u| {
        if (u == no_unit) continue;
        const s = export_symbol(&c.w.mods[u], name, at, true, "") orelse continue;
        if (hit) |h| {
            if (h == s) continue;
            if (!c.ambiguous.put(c.al(), name).!) {
                const first = display_of(c.w, hit_unit);
                const second = display_of(c.w, u);
                const stem = path_stem(second);
                c.err("S003", at, fmt.alloc_print(c.al(), $"'{name}' is ambiguous: both {first} and {second} {verb} it; import the one you mean (e.g. 'import .{stem}.{{{name}}};')").!);
            }
            return h;
        }
        hit = s;
        hit_unit = u;
    }
    return hit;
}

fn display_of(w: *World, unit: u32) []const u8 {
    const u = &w.prog.units.items[unit];
    return if (u.path.len != 0) u.path else u.prefix;
}

// 路径的文件名去掉扩展名（a/b/geo.bsl → geo）
fn path_stem(p: []const u8) []const u8 {
    var b: usize = 0;
    for (p, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') b = i + 1;
    }
    const file = p[b..];
    var e = file.len;
    for (file, 0..) |ch, i| {
        if (ch == '.' and i > 0) e = i;
    }
    return file[0..e];
}

// 别的模块要 m 的 name：自己的声明和 import 里 pub 的（转出的跟着走到真正的声明），在 m 里解析；quiet 时不报错（只是看看有没有）
fn export_symbol(m: *Checker, name: []const u8, at: Span, quiet: bool, shown: []const u8) ?*Symbol {
    const mod = if (shown.len != 0) shown else m.src().prefix;
    const s = own_symbol(m, name) orelse {
        if (glob_export(m, name, at)) |g| return g; // pub import .x.*：x 导出的也转出
        if (!quiet) m.err("S012", at, fmt.alloc_print(m.al(), $"module '{mod}' has no '{name}'").!);
        return null;
    };
    if (!s.is_pub) {
        if (!quiet) {
            m.err("S017", at, fmt.alloc_print(m.al(), $"'{name}' is not pub in module '{mod}'").!);
            m.note(s.span, "declared here");
        }
        return null;
    }
    resolve(m, s);
    return if (s.kind == .alias) s.target else s;
}

// pub import .x.*：x 导出的全部也由 m 转出（自己的声明和具名的 import 优先）；两个模块互相转出对方的 .* 时不绕圈
fn glob_export(m: *Checker, name: []const u8, at: Span) ?*Symbol {
    if (m.exporting_globs) return null;
    var units: List(u32) = .{};
    defer units.deinit(m.al());
    for (m.globs.items) |g| {
        if (g.decl.is_pub) units.push(m.al(), g.unit).!;
    }
    if (units.items.len == 0) return null;
    m.exporting_globs = true;
    defer m.exporting_globs = false;
    return pick_exported(m, units.items, name, at, "export");
}

// m（index.bsl）的 auto import
fn auto_symbol(m: *Checker, name: []const u8) ?*Symbol {
    const i = m.auto_syms.get(name) orelse return null;
    const s = &m.symbols.items[i];
    if (s.kind != .alias) return s;
    resolve(m, s);
    return s.target orelse s;
}

// 名字（或者模块的成员路径 app.shapes）是不是一个模块
// 函数体里这个名字是局部变量（自己的或者 lambda 外层的）
fn is_local(x: Ctx, name: []const u8) bool {
    const sb = x.scope orelse return false;
    return sb.find_local(name) != null or has_outer(sb, name);
}

pub fn module_named(x: Ctx, n: *ast.Node) ?*Symbol {
    switch (n.data) {
        .ident => |name| {
            if (is_local(x, name)) return null;
            const s = lookup(x.c, name, x.c.at(n.span)) orelse return null;
            if (s.kind != .module) return null;
            code_index.index_module_use(x.c, x.c.at(n.span), name, s); // 着色；跳到那个模块的文件
            return s;
        },
        .field => |f| {
            const m = module_named(x, f.base) orelse return null;
            const s = module_member(x, m, f.base, f.name, f.name_span, true) orelse return null;
            return if (s.kind == .module) s else null;
        },
        else => return null,
    }
}

// geo.name：模块 pub 的声明（转出的跟着走），在它自己的检查器里解析
pub fn module_member(x: Ctx, m: *Symbol, path: *ast.Node, name: []const u8, span: ast.Span, quiet: bool) ?*Symbol {
    if (m.unit == no_unit) return null; // 装模块时报过了
    return export_symbol(&x.c.w.mods[m.unit], name, x.c.at(span), quiet, x.text(path.span));
}

// 名字是不是 import builtin 绑的
pub fn is_builtin_module(x: Ctx, n: *ast.Node) bool {
    const name = switch (n.data) {
        .ident => |s| s,
        else => return false,
    };
    const s = lookup(x.c, name, x.c.at(n.span)) orelse return false;
    return s.kind == .builtin_module and s.module == "builtin";
}

fn builtin_type(x: Ctx, name: []const u8) ?*Type {
    if (name == "Src") return x.tt().src_t();
    if (name == "Os") return x.tt().os_t();
    if (name == "Mode") return x.tt().mode_t();
    if (name == "Sanitize") return x.tt().sanitize_t();
    return null;
}

// 泛型实例里绑的名字
pub fn bound(x: Ctx, name: []const u8) ?*hir.Value {
    const e = x.env orelse return null;
    return e.get_ptr(name);
}

// 直接写的名字是不是类型里的常量 / 变量 / 类型别名：查所在的类型（套在类型里的一层层往外）；
// 接口的签名里的关联类型查满足它的那个类型
pub fn member_here(x: Ctx, name: []const u8) ?*Symbol {
    var t = x.owner;
    while (t) |cur| {
        if (type_member(x.c.w, cur, name)) |m| return m;
        t = cur.named().?.outer;
    }
    const it = x.iface orelse return null;
    for (it.assoc.items) |a| {
        if (a == name) {
            const st = x.self_t orelse return null;
            return if (st.named() != null) type_member(x.c.w, st, name) else null;
        }
    }
    return null;
}

// ---------------------------------------------------------------- 符号的解析（用到时、按需；模块里的都解析一遍在 resolve_decls）

// 这个模块的全部声明（三步的第二步：所有模块都收完名字以后）
pub fn resolve_decls(c: *Checker) void {
    for (c.symbols.items) |*s| resolve(c, s);
}

// 别的模块的符号在它自己的检查器里解析
pub fn resolve(c: *Checker, s: *Symbol) void {
    if (s.state == .done) return;
    if (s.owner != no_unit and s.owner != c.unit) {
        resolve(&c.w.mods[s.owner], s);
    } else {
        resolve_symbol(c, s);
    }
}

fn resolve_symbol(c: *Checker, s: *Symbol) void {
    const x = Ctx{ .c }; // 模块里的声明不带谁的泛型绑定
    if (s.state == .resolving) {
        // 结构体的方法、指针字段指回它自己：类型对象已经有了，照用（按值包含自己由 contains_by_value 报）
        if (s.kind == .type and s.ty != null) return;
        // import 的别名绕回来：再找一次目标，有没有环由目标自己的状态管
        if (s.kind == .alias and s.unit != no_unit) {
            s.target = export_symbol(&c.w.mods[s.unit], s.member, s.span, false, c.w.prog.units.items[s.unit].prefix);
            return;
        }
        report(x, "S015", s.decl.?.span, $"this declaration depends on itself");
        return;
    }
    s.state = .resolving;
    defer s.state = .done;
    defer code_index.index_symbol(c, s); // LSP：名字的声明（import 的别名：用到目标）
    switch (s.kind) {
        .type => type_decl(x, s, s.decl.?.data.var_decl), // 类型上的属性在 apply_type_attrs 里
        .fn_ => {
            const f = s.decl.?.data.fn_decl;
            if (is_operator_name(f.name)) report(x, "S005", f.name_span, $"'{f.name}' goes inside a struct, union or enum (an operator belongs to the type on its left)");
            if (!s.generic and f.where.len != 0)
                report(x, "S027", f.where[0].span, $"a 'where' clause constrains the type parameters of a generic function; '{f.name}' has none");
            if (s.generic) return; // 模板：用到时按实参展开
            const func = new_function(x, f, null, true);
            s.func = func;
            resolve_signature(c.w, func);
        },
        .global => {
            const v = s.decl.?.data.var_decl;
            if (v.is_const and v.ty == null) {
                if (alias_type(x, v.value)) |t| { // const V = geo.Vec2;：类型的别名
                    s.kind = .type;
                    s.ty = t;
                    name_instance(c, t, v.name);
                    return;
                }
                // const dot = F.dot;：函数的别名（同 Zig），用它就是用那个函数
                if (v.value) |val| {
                    const fa = alias_fn(x, val);
                    if (fa.sym) |target| { // 模块里的函数（泛型的模板也行）：当 import 绑的那种别名，查名字时直接给它
                        s.kind = .alias;
                        s.target = target;
                        return;
                    }
                    if (fa.func) |func| { // 类型里的函数
                        s.kind = .fn_;
                        s.func = func;
                        return;
                    }
                }
            }
            resolve_global(x, s, null);
        },
        // import .geo.{Vec2}：目标模块里 pub 的那个（找不到、不是 pub 的在这里报）
        .alias => {
            if (s.unit != no_unit) s.target = export_symbol(&c.w.mods[s.unit], s.member, s.span, false, c.w.prog.units.items[s.unit].prefix);
        },
        .ctor, .module, .builtin_module => {},
    }
}

// const Name = struct { … } / error { … } / interface { … } / distinct T;：结构体、枚举、联合先登记到符号上再解析
// （方法、指针字段里写到它自己时拿到的是它）
fn type_decl(x: Ctx, s: *Symbol, v: *ast.VarDecl) void {
    const val = v.value.?;
    switch (val.data) {
        .error_set_type => |names| s.ty = error_set(x, names, v.name),
        .interface_type => |ie| s.ty = new_interface(x, val, ie, v.name),
        .distinct_type => |base_n| s.ty = distinct_type(x, base_n, v.name),
        else => {
            const t = new_named(x.c, val, v.name, v.name_span);
            t.named().?.attrs = v.attrs;
            s.ty = t;
            resolve_named(x.c, t);
        },
    }
}

// 函数体里声明的类型（const Local = struct { … };）、类型函数里造的（return struct { … };）：同模块级的 type_decl。
// symbol 是 C 里的名字（带着所在的函数，不和别处的重名）；泛型 / 类型函数的实例里带着实例的绑定（字段能写 T）。
// 函数里的局部常量、局部类型它看不到（字段、方法按模块和绑定解析），要用的放到模块级
pub fn local_type(x: Ctx, val: *ast.Node, display: []const u8, symbol: []const u8, name_span: ast.Span) *Type {
    switch (val.data) {
        .error_set_type => |names| return error_set(x, names, display),
        .interface_type => |ie| return new_interface(x, val, ie, display),
        .distinct_type => |base_n| return distinct_type(x, base_n, display),
        else => {
            const t = new_named(x.c, val, display, name_span);
            const nd = t.named().?;
            nd.name = symbol;
            nd.env = x.env;
            resolve_named(x.c, t);
            return t;
        },
    }
}

pub fn is_type_decl_node(n: *ast.Node) bool {
    return switch (n.data) {
        .container_type, .distinct_type, .interface_type, .error_set_type => true,
        else => false,
    };
}

// const Meters = distinct f32;
fn distinct_type(x: Ctx, base_n: *ast.Node, name: []const u8) *Type {
    const base = resolve_type(x, base_n);
    if (is_error(base)) return base;
    const ok = switch (base.data) {
        .int, .float, .bool_, .pointer => true,
        else => false,
    };
    if (!ok) {
        report(x, "S002", base_n.span, $"'distinct' needs a number, bool or pointer type, found {x.name(base)}");
        return x.error_t();
    }
    return x.tt().make_distinct(base, prefixed(x.c, name), name);
}

fn prefixed(c: *Checker, name: []const u8) []const u8 {
    const prefix = c.src().prefix;
    return fmt.alloc_print(c.al(), $"{prefix}.{name}").!;
}

// 泛型的实例起了别名（const IntList = List(i32);）：导出给 C 时叫这个名字
fn name_instance(c: *Checker, t: *Type, name: []const u8) void {
    const nd = t.named() orelse return;
    if (nd.alias.len != 0 or nd.name.index_of_byte('(') == null) return;
    const prefix = c.src().prefix;
    if (!nd.name.starts_with(prefix) or nd.name.len <= prefix.len or nd.name[prefix.len] != '.') return;
    nd.alias = prefixed(c, name);
}

// 一个表达式写的是不是类型（类型别名 const Item = T; 的右边）：是就给出类型，不是给 null（不报错）
fn alias_type(x: Ctx, n0: ?*ast.Node) ?*Type {
    const n = n0 orelse return null;
    switch (n.data) {
        .ptr_type, .slice_type, .array_type, .optional_type, .error_union_type, .self_type => return resolve_type(x, n),
        .ident => |name| {
            if (bound(x, name)) |b| return switch (b.*) {
                .ty => |t| t,
                else => null,
            };
            if (x.tt().builtin(name)) |t| return t;
            if (member_here(x, name)) |m| return if (m.kind == .type) m.ty else null;
            const s = lookup(x.c, name, x.c.at(n.span)) orelse return null;
            if (s.kind == .global) resolve(x.c, s);
            return if (s.kind == .type) resolve_type(x, n) else null;
        },
        .field, .call => return as_type_name(x, n),
        .builtin_call => |b| return if (b.name == "Vector" or b.name == "Matrix" or b.name == "Int" or b.name == "Fixed") resolve_type(x, n) else null,
        .if_expr => |i| { // const Slot = if (builtin.profile) On else Off;：编译期求值
            if (i.otherwise == null or i.capture != null or i.else_capture != null) return null;
            if (!looks_like_type(x.c, i.then) or !looks_like_type(x.c, i.otherwise)) return null; // 两支是值的（字符串、数）：是常量，不是类型
            if (x.c.w.opts.decls_only) {
                todo(x);
                return null;
            }
            return type_outside(x, n) orelse {
                todo(x);
                return x.error_t();
            };
        },
        else => return null,
    }
}

// 写的是类型的名字（不报错，不是给 null）：名字、模块的成员、类型里的类型、类型构造器的实例
pub fn as_type_name(x: Ctx, n: *ast.Node) ?*Type {
    switch (n.data) {
        .ident => |name| {
            if (x.scope) |sb| {
                if (sb.local_type(name)) |t| return t; // 函数体里的局部类型、类型别名（const Color = enum { … }; Color.red）
            }
            if (is_local(x, name)) return null; // 局部变量盖住同名的类型（var u1 = …; u1.address）
            if (bound(x, name)) |b| {
                if (b.* != .ty) return null;
                code_index.index_binding(x.c, x.c.at(n.span), name, b.*);
                return b.ty;
            }
            if (member_here(x, name)) |m| {
                if (m.kind != .type) return null;
                code_index.index_type_use(x.c, x.c.at(n.span), m);
                return m.ty;
            }
            const s = lookup(x.c, name, x.c.at(n.span)) orelse return x.tt().builtin(name);
            if (s.kind == .global) resolve(x.c, s);
            if (s.kind != .type) return null;
            resolve(x.c, s);
            code_index.index_type_use(x.c, x.c.at(n.span), s);
            return s.ty;
        },
        .field => |f| {
            var s: ?*Symbol = null;
            if (module_named(x, f.base)) |m| {
                s = module_member(x, m, f.base, f.name, f.name_span, true);
            } else if (as_type_name(x, f.base)) |bt| {
                if (bt.named() != null) s = type_member(x.c.w, bt, f.name);
            }
            const m = s orelse return null;
            if (m.kind != .type) return null;
            code_index.index_type_use(x.c, x.c.at(f.name_span), m);
            return m.ty;
        },
        .call => |call| {
            if (ctor_symbol(x, call.callee)) |s| return instantiate_type(x, s, call.args, n.span);
            if (type_fn_symbol(x, call.callee) != null) return type_fn_type(x, n); // const User = schema.Infer(s);：类型函数，编译期跑
            return null;
        },
        .self_type => return x.owner,
        else => return null,
    }
}

// List / geo.List：类型构造器（不是给 null，不报错）
pub fn ctor_symbol(x: Ctx, n: *ast.Node) ?*Symbol {
    const s = callee_symbol(x, n) orelse return null;
    if (s.kind != .ctor) return null;
    const name: ?ast.Span = switch (n.data) {
        .ident => n.span,
        .field => |f| f.name_span,
        else => null,
    };
    if (name) |at| code_index.index_type_use(x.c, x.c.at(at), s);
    return s;
}

// Partial(Style)：返回 type 的泛型函数（类型函数）
// 类型函数的调用当类型：只解析声明时不跑（对照记成没移植）
fn type_fn_type(x: Ctx, n: *ast.Node) *Type {
    if (x.scope) |sb| return type_of_value(sb, check(sb, n, null), n.span); // 函数体里：实参能用局部变量（First(co.TaskOutput(fs[0].type))）
    if (!x.c.w.opts.decls_only) {
        if (type_outside(x, n)) |t| return t;
    }
    todo(x);
    return x.error_t();
}

fn type_fn_symbol(x: Ctx, n: *ast.Node) ?*Symbol {
    const s = callee_symbol(x, n) orelse return null;
    if (s.kind != .fn_ or !s.generic) return null;
    const f = s.decl.?.data.fn_decl;
    if (!is_type_kw(f.ret)) return null;
    const name: ?ast.Span = switch (n.data) {
        .ident => n.span,
        .field => |fe| fe.name_span,
        else => null,
    };
    if (x.c.w.opts.index != null) { // LSP：跳到类型函数
        if (name) |at| code_index.index_builtin(x.c, x.c.at(at), fmt.alloc_print(x.al(), $"fn {f.name} (type function)").!, .function, s.span);
    }
    return s;
}

fn callee_symbol(x: Ctx, n: *ast.Node) ?*Symbol {
    switch (n.data) {
        .ident => |name| {
            if (bound(x, name) != null) return null;
            return lookup(x.c, name, x.c.at(n.span));
        },
        .field => |f| {
            const m = module_named(x, f.base) orelse return null;
            return module_member(x, m, f.base, f.name, f.name_span, true);
        },
        else => return null,
    }
}

const FnAlias = struct {
    sym: ?*Symbol = null,
    func: ?*hir.Function = null,
};

// const dot = F.dot; / const area = geo.area;：右边是不是函数
fn alias_fn(x: Ctx, n: *ast.Node) FnAlias {
    switch (n.data) {
        .ident => |name| {
            const s = lookup(x.c, name, x.c.at(n.span)) orelse return .{};
            return if (s.kind == .fn_) .{ .sym = s } else .{};
        },
        .field => |f| {
            if (module_named(x, f.base)) |m| { // geo.area
                const s = module_member(x, m, f.base, f.name, f.name_span, true) orelse return .{};
                return if (s.kind == .fn_) .{ .sym = s } else .{};
            }
            const t = alias_type(x, f.base) orelse return .{}; // F.dot：类型里的函数
            if (t.named() == null) return .{};
            return .{ .func = method_of(x.c.w, t, f.name) };
        },
        else => return .{},
    }
}

// 类型上的函数（没有是 null）；泛型类型实例的还没定签名的这时定。取方法都经这里
pub fn method_of(w: *World, t: *Type, name: []const u8) ?*hir.Function {
    const nd = t.named() orelse return null;
    const func = nd.methods.get(name) orelse return null;
    if (func.sig_pending) {
        func.sig_pending = false;
        resolve_signature(w, func);
        w.functions.push(w.a, func).!;
    }
    return func;
}

// ---------------------------------------------------------------- 类型表达式

pub fn resolve_type(x: Ctx, n0: ?*ast.Node) *Type {
    const n = n0 orelse return x.error_t();
    switch (n.data) {
        .ident => |name| {
            if (code_index.probing(x.c, name)) code_index.probe_names(x, x.scope, true); // x: 探针
            if (bound(x, name)) |b| { // 泛型实例里的 T
                switch (b.*) {
                    .ty => |t| {
                        code_index.index_binding(x.c, x.c.at(n.span), name, b.*);
                        return t;
                    },
                    else => {
                        report(x, "S018", n.span, $"'{name}' is a compile-time value, not a type");
                        return x.error_t();
                    },
                }
            }
            if (x.tt().builtin(name)) |t| return t;
            if (x.scope) |sb| {
                if (sb.local_type(name)) |t| return t; // 函数体里的 const W = #Int(.unsigned, 64);
            }
            if (member_here(x, name)) |m| { // const Item = T;
                if (m.kind == .type) {
                    code_index.index_type_use(x.c, x.c.at(n.span), m);
                    return m.ty orelse x.error_t();
                }
            }
            const s = lookup(x.c, name, x.c.at(n.span)) orelse {
                report(x, "S001", n.span, $"unknown type '{name}'");
                return x.error_t();
            };
            if (s.kind == .global) resolve(x.c, s); // 可能是类型的别名
            switch (s.kind) {
                .type => {
                    resolve(x.c, s);
                    code_index.index_type_use(x.c, x.c.at(n.span), s);
                    return s.ty orelse x.error_t();
                },
                .alias => return x.error_t(), // 指不到的 import（报过了）
                .ctor => report(x, "S026", n.span, $"'{name}' is generic: give its parameters, e.g. '{name}(…)'"),
                else => report(x, "S018", n.span, $"'{name}' is not a type"),
            }
            return x.error_t();
        },
        .infer_type => |name| {
            if (bound(x, name)) |b| {
                if (b.* == .ty) {
                    code_index.index_binding(x.c, .{ .unit = x.c.unit, .begin = n.span.end - name.len as u32, .end = n.span.end }, name, b.*); // $T 的 T
                    return b.ty;
                }
            }
            report(x, "S026", n.span, $"'${name}' only goes in a generic function's parameter types");
            return x.error_t();
        },
        .call => |call| { // List(u32)：类型构造器的实例
            if (ctor_symbol(x, call.callee)) |s| return instantiate_type(x, s, call.args, n.span);
            if (type_fn_symbol(x, call.callee) != null) return type_fn_type(x, n); // Partial(Style)：类型函数，编译期跑
            report(x, "S018", n.span, $"a type was expected here");
            return x.error_t();
        },
        .builtin_call => |b| {
            if (b.args.len == 0 and b.name == "StructField") return x.tt().struct_field_t();
            if (b.args.len == 0 and b.name == "EnumField") return x.tt().enum_field_t();
            if (b.name == "Vector" or b.name == "Matrix") return vector_type(x, n, b);
            if (b.name == "Int") return int_type(x, n, b);
            if (b.name == "Fixed") return fixed_type(x, n, b);
            if (x.c.w.opts.decls_only) return x.error_t(); // 只解析声明：类型的值要编译期求值，不算
            if (x.scope) |sb| return type_of_value(sb, check(sb, n, null), n.span); // #TypeOf(x)、#return_type(F)：当值查、要是一个类型
            return type_outside(x, n) orelse {
                todo(x);
                return x.error_t();
            };
        },
        .self_type => {
            if (x.self_t) |t| return t; // 接口的签名、默认实现里：具体的类型
            if (x.owner) |t| return t;
            report(x, "S018", n.span, $"'Self' is only valid inside a struct");
            return x.error_t();
        },
        .ptr_type => |p| {
            if (p.elem.data == .fn_type and !p.elem.data.fn_type.closure) return x.tt().pointer(fn_sig(x, p.elem.data.fn_type), false, false, false); // *fn (A) R：C 的函数指针
            return x.tt().pointer(resolve_type(x, p.elem), p.is_const, p.many, p.zero_end);
        },
        .fn_type => |ft| {
            if (!ft.closure) {
                report(x, "S018", n.span, $"a function type is written '*fn (…) R' (a C function pointer) or 'Fn(…) R' (a function with its context)");
                return x.error_t();
            }
            code_index.index_builtin(x.c, .{ .unit = x.c.unit, .begin = n.span.begin, .end = n.span.begin + 2 }, "Fn(…) R: a function with its context (a lambda, a method bound to a value, a named function)", .type, .{});
            return x.tt().closure(fn_sig(x, ft));
        },
        .slice_type => |s| return x.tt().slice_z(resolve_type(x, s.elem), s.is_const, s.zero_end),
        .array_type => |a| {
            const elem = resolve_type(x, a.elem);
            if (a.len.data == .ident and a.len.data.ident == "_") {
                report(x, "S002", a.len.span, $"'[_]T' takes its length from an array literal: write '[_]T{{ … }}', or give the length");
                return x.error_t();
            }
            if (!x.c.w.opts.decls_only) {
                const r = if (x.scope) |sb| const_int_in(sb, a.len, x.tt().usize_t()) else const_int_of(x, a.len, x.tt().usize_t());
                if (r.todo) {
                    todo(x); // 要编译期求值的长度：那一步
                    return x.error_t();
                }
                const v = r.v orelse {
                    if (!r.failed) report(x, "S019", a.len.span, $"an array length must be a compile-time constant");
                    return x.error_t();
                };
                return x.tt().array(elem, v as u64);
            }
            const len = const_int(x, a.len, 0) orelse { // 要编译期求值的长度：还没移植
                todo(x);
                return x.error_t();
            };
            return x.tt().array(elem, len as u64);
        },
        .optional_type => |inner| {
            const e = resolve_type(x, inner);
            if (is_error(e)) return e;
            if (e.data == .void_ or e.data == .noreturn) {
                report(x, "S002", n.span, $"'?{x.name(e)}' isn't a type: an optional needs a value type");
                return x.error_t();
            }
            return x.tt().optional(e);
        },
        .container_type => {
            report(x, "S005", n.span, $"an anonymous struct type is only allowed as a function's return type (or a union variant's payload); declare it: 'const Name = struct {{ … }};'");
            return x.error_t();
        },
        .distinct_type => {
            report(x, "S005", n.span, $"'distinct' declares a type: write 'const Name = distinct T;'");
            return x.error_t();
        },
        .error_set_type => |names| {
            var display: List(u8) = .{};
            defer display.deinit(x.al());
            display.append_slice(x.al(), "error{").!;
            for (names, 0..) |nm, i| {
                if (i != 0) display.append_slice(x.al(), ", ").!;
                display.append_slice(x.al(), nm.name).!;
            }
            display.push(x.al(), '}').!;
            return error_set(x, names, display.items);
        },
        .error_union_type => |u| return error_union_type(x, u.set, u.payload),
        .unary => |u| { // 表达式位置上的 !T（类型实参 co.Task(!u32)）：解析成了逻辑非，这里要的是类型
            if (u.op == .bang) return error_union_type(x, null, u.operand);
            todo(x);
            return x.error_t();
        },
        .unsupported => |what| {
            x.c.unsupported(x.c.at(n.span), what);
            return x.error_t();
        },
        .error_node => return x.error_t(),
        .field => |f| return field_type(x, n, f),
        else => {
            report(x, "S018", n.span, $"a type was expected here");
            return x.error_t();
        },
    }
}

// geo.Vec2：别的模块 pub 的类型；Pool(u8).Item：类型里的类型；builtin.Src
fn field_type(x: Ctx, n: *ast.Node, f: ast.FieldExpr) *Type {
    const name = f.name;
    if (is_builtin_module(x, f.base)) {
        code_index.index_builtin(x.c, x.c.at(f.base.span), "module builtin", .module, .{});
        if (builtin_type(x, name)) |t| {
            if (x.c.w.opts.index != null) code_index.index_builtin(x.c, x.c.at(f.name_span), fmt.alloc_print(x.al(), $"type builtin.{name}").!, .type, .{});
            return t;
        }
        report(x, "S018", n.span, $"builtin has no type '{name}' (it has Src, Os, Mode)");
        return x.error_t();
    }
    if (module_named(x, f.base)) |m| {
        if (code_index.probing(x.c, name)) code_index.probe_module(x.c, m, true); // x: geo.探针
        const s = module_member(x, m, f.base, name, f.name_span, false) orelse return x.error_t();
        if (s.kind == .type) {
            if (s.ty) |t| {
                code_index.index_type_use(x.c, x.c.at(f.name_span), s);
                return t;
            }
        }
        if (s.kind == .ctor) {
            report(x, "S026", n.span, $"'{name}' is generic: give its parameters, e.g. '{name}(…)'");
        } else {
            report(x, "S018", n.span, $"'{name}' is not a type");
        }
        return x.error_t();
    }
    if (as_type_name(x, f.base)) |bt| {
        if (bt.named() != null) {
            if (type_member(x.c.w, bt, name)) |m| {
                if (m.kind == .type) {
                    code_index.index_type_use(x.c, x.c.at(f.name_span), m);
                    return m.ty orelse x.error_t();
                }
            }
        }
        if (!is_error(bt)) report(x, "S018", n.span, $"'{x.name(bt)}' has no type named '{name}'");
        return x.error_t();
    }
    // 函数体里 f.type、#fields(T)[0].type（编译期的类型值）：当值查、要是一个类型（同 #TypeOf）
    if (x.scope) |sb| return type_of_value(sb, check(sb, n, null), n.span);
    todo(x); // 函数体以外的编译期类型值
    return x.error_t();
}

// E!T；!T 是“任何错误”
fn error_union_type(x: Ctx, set_node: ?*ast.Node, payload: *ast.Node) *Type {
    var set = x.tt().any_error();
    if (set_node) |sn| {
        const s = resolve_type(x, sn);
        if (s.data == .error_set) {
            set = s;
        } else if (!is_error(s)) {
            report(x, "S002", sn.span, $"'E!T' needs an error set before '!', found {x.name(s)}");
        }
    }
    const p = resolve_type(x, payload);
    if (is_error(p)) return p;
    if (p.data == .noreturn or p.data == .error_union or p.data == .error_set) {
        report(x, "S002", payload.span, $"'!{x.name(p)}' isn't a type: an error union carries a value (or void)");
        return x.error_t();
    }
    return x.tt().error_union(set, p);
}

fn fn_sig(x: Ctx, ft: ast.FnType) *Type {
    var ps: List(*Type) = .{};
    defer ps.deinit(x.al());
    for (ft.params) |p| ps.push(x.al(), resolve_type(x, p)).!;
    const ret = if (ft.ret) |r| resolve_type(x, r) else x.tt().void_t;
    return x.tt().function(ps.items, ret);
}

const max_lanes = 256;

// #Int(.unsigned, 64) / #Int(.signed, n)：按位宽造整数类型（泛型里按 #bits(T) 算出要的宽度用，同 Zig 的 @Int；自己定的，数的类型 ③ 要）
fn int_type(x: Ctx, n: *ast.Node, b: ast.BuiltinCall) *Type {
    const usage = "'#Int' takes .signed or .unsigned and the bit count: '#Int(.unsigned, 64)'";
    if (b.args.len != 2 or b.args[0].data != .enum_lit) {
        report(x, "S010", n.span, usage);
        return x.error_t();
    }
    const which = b.args[0].data.enum_lit;
    if (which != "signed" and which != "unsigned") {
        report(x, "S010", b.args[0].span, usage);
        return x.error_t();
    }
    var bits: ?i128 = null;
    if (x.scope) |sb| { // 函数体里：位数能写局部常量、#bits(T) 这类编译期的式子（同数组的长度）
        const r = const_int_in(sb, b.args[1], x.tt().int_t(32, false, false));
        if (r.todo) {
            todo(x);
            return x.error_t();
        }
        const got = r.v orelse {
            if (!r.failed) report(x, "S019", b.args[1].span, $"the bit count of '#Int' must be a compile-time constant");
            return x.error_t();
        };
        bits = if (got >= 0 and got <= types.max_int_bits) got as i128 else -1; // 越界的照下面报
    }
    const v = bits orelse const_int(x, b.args[1], 0) orelse {
        todo(x);
        return x.error_t();
    };
    const signed = which == "signed";
    const min: i128 = if (signed) 2 else 1;
    if (v < min or v > types.max_int_bits) {
        report(x, "S007", b.args[1].span, $"'#Int' makes {if (signed) "i2" else "u1"} … {if (signed) "i" else "u"}{types.max_int_bits}, not {v} bits");
        return x.error_t();
    }
    return x.tt().int_t(v as u32, signed, false);
}

// #Fixed(i32, 16)：二进制定点（数的类型 ④）——整数类型和小数的位数（0 … 位宽，有符号的少一位）
fn fixed_type(x: Ctx, n: *ast.Node, b: ast.BuiltinCall) *Type {
    if (b.args.len != 2) {
        report(x, "S010", n.span, $"'#Fixed' takes an integer type and the number of fraction bits: '#Fixed(i32, 16)'");
        return x.error_t();
    }
    const it = resolve_type(x, b.args[0]);
    if (is_error(it)) return it;
    if (!it.is_int() or it.data.int.is_size) {
        report(x, "S002", b.args[0].span, $"'#Fixed' is built on an integer type like i32 or u16, found {x.name(it)}");
        return x.error_t();
    }
    var frac: ?i128 = null;
    if (x.scope) |sb| {
        const r = const_int_in(sb, b.args[1], x.tt().int_t(32, false, false));
        if (r.todo) {
            todo(x);
            return x.error_t();
        }
        const got = r.v orelse {
            if (!r.failed) report(x, "S019", b.args[1].span, $"the fraction bits of '#Fixed' must be a compile-time constant");
            return x.error_t();
        };
        frac = if (got >= 0 and got <= 1 << 20) got as i128 else -1;
    }
    const f = frac orelse const_int(x, b.args[1], 0) orelse {
        todo(x);
        return x.error_t();
    };
    const top: i128 = it.data.int.bits - (if (it.data.int.is_signed) 1 else 0);
    if (f < 0 or f > top) {
        report(x, "S007", b.args[1].span, $"'#Fixed({x.name(it)}, …)' takes 0 … {top} fraction bits, not {f}");
        return x.error_t();
    }
    return x.tt().fixed(it, f as u32);
}

// #Vector(8, f32) / #Matrix(4, 4, f32)
fn vector_type(x: Ctx, n: *ast.Node, b: ast.BuiltinCall) *Type {
    const matrix = b.name == "Matrix";
    const dims: usize = if (matrix) 2 else 1;
    if (b.args.len != dims + 1) {
        if (matrix) {
            report(x, "S010", n.span, $"'#Matrix' takes rows, columns and the element type: '#Matrix(4, 4, f32)'");
        } else {
            report(x, "S010", n.span, $"'#Vector' takes a length and the element type: '#Vector(8, f32)'");
        }
        return x.error_t();
    }
    var lens = [2]u32{ 1, 1 };
    for (0..dims) |i| {
        var known: ?i128 = null;
        if (x.scope) |sb| { // 函数体里：长度能写局部常量（const n = #lanes(f32); #Vector(n, f32)），同数组的长度
            const r = const_int_in(sb, b.args[i], x.tt().usize_t()); // 同数组的长度：usize（comptime N: usize 直接能用）
            if (r.todo) {
                todo(x);
                return x.error_t();
            }
            const got = r.v orelse {
                if (!r.failed) report(x, "S019", b.args[i].span, $"the length of '#{b.name}' must be a compile-time constant");
                return x.error_t();
            };
            known = if (got > 0 and got <= max_lanes) got as i128 else 0; // 越界的照下面报
        }
        const v = known orelse const_int(x, b.args[i], 0) orelse {
            todo(x);
            return x.error_t();
        };
        if (v <= 0 or v > max_lanes) {
            const what = if (!matrix) "length" else if (i == 0) "row count" else "column count";
            report(x, "S007", b.args[i].span, $"the {what} of '#{b.name}' is a constant from 1 to 256");
            return x.error_t();
        }
        lens[i] = v as u32;
    }
    const elem = resolve_type(x, b.args[dims]);
    if (is_error(elem)) return elem;
    if (!elem.is_int() and !elem.is_float() and (matrix or elem.data != .bool_)) {
        const holds = if (matrix) "integers or floats" else "integers, floats or bool";
        report(x, "S002", b.args[dims].span, $"'#{b.name}' holds {holds}, found {x.name(elem)}");
        return x.error_t();
    }
    if (elem.data == .float and elem.data.float == .f80) {
        report(x, "S002", b.args[dims].span, $"'#{b.name}' can't hold f80 (x87 values don't pack into vector registers); use f64 or f128");
        return x.error_t();
    }
    if (lens[0] * lens[1] > max_lanes) {
        report(x, "S007", n.span, $"'#Matrix' holds at most 256 elements");
        return x.error_t();
    }
    return if (matrix) x.tt().vector(elem, lens[0] * lens[1], lens[0]) else x.tt().vector(elem, lens[0], 0);
}

// ---------------------------------------------------------------- 编译期的整数（表达式移植过来以前的最小版本）

// 字面量、泛型实例绑定的整数，和它们的 + - * / % << >> & | ^ 和取负；算不了的给 null（调用方记 todo）。
// 常量的名字（const n = 4;）要全局变量的初值，是表达式那一步（C++ 的 decls_only 也不查初值），先不认
fn const_int(x: Ctx, n: *ast.Node, depth: u32) ?i128 {
    if (depth > 64) return null;
    switch (n.data) {
        .int_lit => |s| return parse_int(s),
        .char_lit => |ch| return ch as i128,
        .ident => |name| {
            const b = bound(x, name) orelse return null;
            return switch (b.*) {
                .int => |iv| iv.v,
                else => null,
            };
        },
        .unary => |u| {
            const v = const_int(x, u.operand, depth + 1) orelse return null;
            return if (u.op == .minus) -v else if (u.op == .tilde) ~v else null;
        },
        .binary => |b| {
            const l = const_int(x, b.lhs, depth + 1) orelse return null;
            const r = const_int(x, b.rhs, depth + 1) orelse return null;
            const big: i128 = 1 << 100; // 超出的不算（留给表达式那一步：溢出要按类型报）
            if (l > big or l < -big or r > big or r < -big) return null;
            const lim: i128 = 1 << 60;
            return switch (b.op) {
                .plus => l + r,
                .minus => l - r,
                .star => if (l > lim or l < -lim or r > lim or r < -lim) null else l * r,
                .slash => if (r == 0) null else l / r,
                .percent => if (r == 0) null else l % r,
                .shl => if (r < 0 or r > 64) null else l << (r as u7),
                .shr => if (r < 0 or r > 127) null else l >> (r as u7),
                .amp => l & r,
                .pipe => l | r,
                .caret => l ^ r,
                else => null,
            };
        },
        .builtin_call => |bc| { // #bits(T) / #size_of(T)：签名里按泛型实参的类型算宽度（#Int(.unsigned, 2 * #bits(T))）
            if (bc.args.len != 1 or (bc.name != "bits" and bc.name != "size_of")) return null;
            const t = resolve_type(x, bc.args[0]);
            if (is_error(t)) return null;
            if (bc.name == "size_of") return types.type_size(t) as i128;
            if (types.int_repr(t)) |it| return it.data.int.bits as i128;
            if (t.is_float()) return t.data.float.bits() as i128;
            if (t.is_decimal()) return t.data.decimal.bits() as i128;
            return if (t.data == .bool_) 1 else null;
        },
        else => return null,
    }
}

// 整数字面量的原样（带 _ 和 0x / 0o / 0b）；超出 127 位给 null
fn parse_int(s: []const u8) ?i128 {
    var base: i128 = 10;
    var digits = s;
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'o' or s[1] == 'b')) {
        base = if (s[1] == 'x') 16 else if (s[1] == 'o') 8 else 2;
        digits = s[2..];
    }
    var v: i128 = 0;
    for (digits) |ch| {
        if (ch == '_') continue;
        const d: i128 = if (ch >= '0' and ch <= '9') ch - '0' else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10 else if (ch >= 'A' and ch <= 'F') ch - 'A' + 10 else return null;
        if (d >= base or v > (1 << 120)) return null;
        v = v * base + d;
    }
    return v;
}

// ---------------------------------------------------------------- 泛型类型的实例

// List(u32)、geo.Pair(i32, u8)：实参在调用方这里算，实例在模板所在的模块里造
pub fn instantiate_type(x: Ctx, s: *Symbol, args: []*ast.Node, at: ast.Span) *Type {
    const v = s.decl.?.data.var_decl;
    if (args.len > v.params.len) {
        report(x, "S010", at, $"'{v.name}' takes {v.params.len} parameters, got {args.len}");
        return x.error_t();
    }
    var given: List(hir.Value) = .{};
    defer given.deinit(x.al());
    for (args, 0..) |arg, i| {
        if (is_type_kw(v.params[i].ty)) {
            const t = resolve_type(x, arg);
            if (is_error(t)) return t;
            given.push(x.al(), .{ .ty = t }).!;
        } else {
            given.push(x.al(), comptime_value(x, arg) orelse return x.error_t()).!;
        }
    }
    return type_instance(&x.c.w.mods[s.owner], v, &given, x.c.at(at));
}

// 编译期的实参：整数、bool、字符串（结构体、数组这些要表达式，还没移植）
fn comptime_value(x: Ctx, n: *ast.Node) ?hir.Value {
    switch (n.data) {
        .bool_lit => |b| return .{ .bool_ = b },
        .string_lit => |s| return .{ .str = .{ .text = s, .at = x.c.at(n.span) } },
        else => {},
    }
    if (const_int(x, n, 0)) |v| return .{ .int = .{ .v, .ty = x.tt().untyped_int_t } };
    todo(x);
    return null;
}

// 实参写出来最长多少（超了是泛型拿越来越大的实参实例化自己，S028）
const max_instance_key = 16384;

// 按实参造（或者找到造过的）类型的实例：少了的参数用默认值（能用前面的参数）
pub fn type_instance(m: *Checker, v: *ast.VarDecl, given: *List(hir.Value), at: Span) *Type {
    const tt = m.w.types;
    const decl = v.value orelse return tt.error_t;
    if (decl.data != .container_type) {
        m.err("S005", m.at(v.name_span), "a type constructor makes a struct, a union or an enum: 'const List(T: type) = struct { … };' (type functions come with comptime)");
        return tt.error_t;
    }
    const env = mem.create(m.al(), hir.Env).!;
    env.* = .{};
    const x = Ctx{ .c = m, .env };
    for (v.params, 0..) |p, i| {
        var b: hir.Value = undefined;
        if (i < given.items.len) {
            b = given.items[i];
        } else {
            const dv = p.value orelse {
                m.err("S010", at, fmt.alloc_print(m.al(), $"'{v.name}' takes {v.params.len} parameters, got {given.items.len}").!);
                return tt.error_t;
            };
            if (is_type_kw(p.ty)) {
                b = .{ .ty = resolve_type(x, dv) };
            } else {
                b = comptime_value(x, dv) orelse return tt.error_t;
            }
            given.push(m.al(), b).!;
        }
        if (b == .int and !is_type_kw(p.ty)) b = .{ .int = .{ .v = b.int.v, .ty = resolve_type(x, p.ty) } }; // 落到参数的类型上
        env.put(m.al(), p.name, b).!;
    }
    // 实参里带着报过错的类型不造实例：错报过了，造出来里面的错一层层放大
    for (given.items) |b| {
        if (b == .ty and types.has_error(b.ty)) return tt.error_t;
    }
    const key_args = args_text(m.al(), given.items, true);
    if (key_args.len > max_instance_key) {
        m.err("S028", at, fmt.alloc_print(m.al(), $"the arguments of '{v.name}' keep growing ({key_args.len} characters): a generic that instantiates itself without end?").!);
        return tt.error_t;
    }
    const addr: u64 = #int_from_ptr(v);
    const key = fmt.alloc_print(m.al(), $"{addr}{key_args}").!;
    if (m.instances.get(key)) |t| return t;
    const display = fmt.alloc_print(m.al(), $"{v.name}{args_text(m.al(), given.items, false)}").!;
    const t = new_named(m, decl, display, v.name_span);
    const nd = t.named().?;
    nd.name = fmt.alloc_print(m.al(), $"{prefixed(m, v.name)}{key_args}").!;
    nd.env = env;
    nd.site = at;
    nd.ctor = v;
    nd.attrs = v.attrs;
    m.instances.put(m.al(), key, t).!;
    resolve_named(m, t);
    return t;
}

// 实例的名字：key 时用 type_key（不会撞），显示用 basalt 的写法（太长的截短）
pub fn args_text(a: mem.Allocator, args: []const hir.Value, key: bool) []const u8 {
    var out: List(u8) = .{};
    out.push(a, '(').!;
    for (args, 0..) |b, i| {
        if (i != 0) out.append_slice(a, ", ").!;
        out.append_slice(a, value_text(a, b, key)).!;
    }
    out.push(a, ')').!;
    return out.to_owned_slice(a).!;
}

fn value_text(a: mem.Allocator, b: hir.Value, key: bool) []const u8 {
    const s: []const u8 = switch (b) {
        .ty => |t| return if (key) types.type_key(a, t) else types.type_name(a, t),
        .str => |sv| {
            const str = sv.text;
            return if (key or str.len <= 24) fmt.alloc_print(a, $"\"{str}\"").! else fmt.alloc_print(a, $"\"{str[0..21]}…\"").!;
        },
        .int => |iv| fmt.alloc_print(a, $"{iv.v}").!,
        .bool_ => |v| if (v) "true" else "false",
        .expr => if (key) (const_key(a, hir.value_expr(b)) orelse "?") else fmt.alloc_print(a, $"{types.type_name(a, hir.value_expr(b).ty)}{{…}}").!,
    };
    return if (!key and s.len > 24) fmt.alloc_print(a, $"{s[0..21]}…").! else s;
}

// 编译期常量的键：类型和每个值（两个常量的键一样就是同一个值）；有渲染不了的（指针这些）给空
pub fn const_key(a: mem.Allocator, e: *const hir.Expr) ?[]const u8 {
    return switch (e.data) {
        .int => |v| fmt.alloc_print(a, $"{types.type_key(a, e.ty)}:{v}").!,
        .float => |v| fmt.alloc_print(a, $"{types.type_key(a, e.ty)}:{#bit_cast(u64, v):x}").!,
        .float_bits => |v| fmt.alloc_print(a, $"{types.type_key(a, e.ty)}:{v:x}").!,
        .rat => |r| fmt.alloc_print(a, $"{types.type_key(a, e.ty)}:{r.num.digits(16, false)}/{r.den.digits(16, false)}{if (r.num.neg) "-" else ""}").!,
        .bool_ => |v| if (v) "true" else "false",
        .str => |v| fmt.alloc_print(a, $"\"{v}\"#{v.len}").!,
        .undef => "undefined",
        .opt_none => fmt.alloc_print(a, $"{types.type_key(a, e.ty)}:null").!,
        .type_value => |t| fmt.alloc_print(a, $"type:{types.type_key(a, t)}").!,
        .error_const => |n| fmt.alloc_print(a, $"error.{n}").!,
        .fn_ref => |f| fmt.alloc_print(a, $"fn:{f.symbol}").!,
        .opt_wrap, .const_slice => |x| blk: {
            const k = const_key(a, x) orelse break :blk null;
            break :blk fmt.alloc_print(a, $"{types.type_key(a, e.ty)}({k})").!;
        },
        .struct_init, .array_init => |xs| blk: {
            var out: List(u8) = .{};
            out.append_slice(a, types.type_key(a, e.ty)).!;
            out.push(a, '{').!;
            for (xs, 0..) |x, i| {
                if (i != 0) out.push(a, ',').!;
                out.append_slice(a, const_key(a, x) orelse break :blk null).!;
            }
            out.push(a, '}').!;
            break :blk out.to_owned_slice(a).!;
        },
        .union_init => |u| blk: {
            const p = if (u.payload) |x| (const_key(a, x) orelse break :blk null) else "";
            break :blk fmt.alloc_print(a, $"{types.type_key(a, e.ty)}.{u.variant}({p})").!;
        },
        else => null,
    };
}

// ---------------------------------------------------------------- 具名类型

fn new_named(c: *Checker, decl: *ast.Node, display: []const u8, name_span: ast.Span) *Type {
    const tt = c.w.types;
    const t = switch (decl.data.container_type.kind) {
        .struct_ => tt.new_struct(),
        .enum_ => tt.new_enum(),
        .union_ => tt.new_union(),
    };
    const nd = t.named().?;
    nd.decl = decl;
    nd.display = display;
    nd.name = prefixed(c, display);
    nd.span = decl.span;
    nd.name_span = name_span;
    nd.unit = c.unit;
    return t;
}

// 先定字段 / 成员 / 变体，再定方法的签名（方法里可能用到这个类型自己）
// 具名类型先解析完（它的 @derive 生成的方法用到前要有）
pub fn named_ready(w: *World, t: *Type) void {
    const nd = t.named() orelse return;
    if (nd.state == .unresolved) resolve_named(&w.mods[nd.unit], t);
}

fn resolve_named(c: *Checker, t: *Type) void {
    const nd = t.named().?;
    if (nd.state != .unresolved) return;
    nd.state = .resolving;
    const x = Ctx.in_type(c.w, t);
    // 类型里的 const / var / 套的类型先登记（用到才解析）：字段的类型里能直接写后面声明的里层类型；枚举先定成员（登记时查重名）
    switch (t.data) {
        .struct_ => |st| {
            register_member_vars(x, t);
            resolve_fields(x, t, st);
        },
        .enum_ => |et| {
            resolve_members(x, t, et);
            register_member_vars(x, t);
        },
        .union_ => |ut| {
            register_member_vars(x, t);
            resolve_variants(x, t, ut);
        },
        else => {},
    }
    resolve_type_decls(x, t);
    nd.state = .resolved;
    if (!x.c.w.opts.decls_only) delegates(x, t); // 自己写了的方法都登记了：它们不生成
    apply_type_attrs(x, t);
}

// 类型声明上的属性（类型解析完、方法都登记了以后）：@layout、@align 的位置、@flags 的位置；@derive 和 GPU 的布局是那一步
//（@flags 在排成员时、结构体的 @align 在排字段时就用了）
fn apply_type_attrs(x: Ctx, t: *Type) void {
    const nd = t.named().?;
    if (x.c.w.opts.decls_only) return;
    var udas: List(*hir.Expr) = .{};
    for (nd.attrs) |a| {
        if (a.name == "derive") {
            derive(x, t, a);
        } else if (a.name == "flags") {
            if (t.data != .enum_) report(x, "S025", nd.span, $"'@flags' applies to enums");
        } else if (a.name == "layout") {
            layout_attr(x, t, a);
        } else if (a.name == "deprecated") {
            // 用到时警告（S105）：那一步
        } else if (a.name == "align") {
            if (t.data != .struct_) report(x, "S025", a.span, $"'@align' on a type applies to structs");
        } else if (user_attr(x, a, "a type")) |v| {
            udas.push(x.al(), v).!;
        }
    }
    nd.udas = udas.to_owned_slice(x.al()).!;
}

// @layout(.std430 / .std140 / .scalar)：每个字段在我们这边内存里的样子要和 GPU 上的一样（不一样的报错、说改成什么），才能整块拷给 GPU
fn gpu_layout_attr(x: Ctx, t: *Type, rule: u8, at: ast.Span) void {
    const st = t.data.struct_;
    const name = if (rule == 1) "std430" else if (rule == 2) "std140" else "scalar";
    var aligned = st.align != 0;
    for (st.fields.items) |f| aligned = aligned or f.align != 0;
    if (aligned) {
        report(x, "S025", at, $"'@layout(.{name})' places every field by the GPU's rules; '@align' doesn't apply to it or its fields");
        return;
    }
    var ok = true;
    for (st.fields.items) |f| {
        if (gpu_why(x, f.ty, rule, name)) |w| {
            report(x, "S002", f.span, $"'{f.name}' in a '@layout(.{name})' struct: {w}");
            ok = false;
        }
    }
    if (ok) st.gpu = rule;
}

// 不对的说明（null 是对的）：t 在 GPU 上的样子要和我们这边一样
fn gpu_why(x: Ctx, t: *Type, rule: u8, name: []const u8) ?[]const u8 {
    if (t.data == .bool_) return "a GPU's bool is 4 bytes: use u32";
    if (t.is_int() or t.is_float() or t.data == .enum_) return null;
    switch (t.data) {
        .vector => |v| {
            if (v.rows == 0) return if (v.len <= 4 and v.elem.data != .bool_) null else "a GPU vector has 2 to 4 number lanes";
            const g = types.gpu_slot(t, rule);
            const here = types.type_size(t);
            if (g.size != here) return fmt.alloc_print(x.al(), $"the GPU pads each column of {x.name(t)} ({g.size} bytes there, {here} here): use 4 rows (#Matrix(4, …))").!;
            return null;
        },
        .array => |a| {
            if (gpu_why(x, a.elem, rule, name)) |inner| return inner;
            const stride = types.gpu_slot(t, rule).size / #max(1, a.len);
            const here = types.type_size(a.elem);
            if (stride != here) {
                const hint = if (rule == 2) ": std140 pads array elements to 16 bytes, use an array of #Vector(4, …)" else "";
                return fmt.alloc_print(x.al(), $"the GPU puts the elements of {x.name(t)} every {stride} bytes ({here} here){hint}").!;
            }
            return null;
        },
        .struct_ => |s| return if (s.gpu == rule) null else fmt.alloc_print(x.al(), $"a struct inside needs '@layout(.{name})' too").!,
        else => return fmt.alloc_print(x.al(), $"{x.name(t)} can't go into a GPU buffer (numbers, vectors, matrices, arrays and structs of them)").!,
    }
}

// @layout(.packed)：按字节紧排（字段只收标量、数组和别的紧排的结构体；字段不能取地址，地址可能没对齐）；
// @layout(.std430 / .std140 / .scalar)：按 GPU 缓冲的规则排，那一步
fn layout_attr(x: Ctx, t: *Type, a: ast.Attr) void {
    const nd = t.named().?;
    const el: ?[]const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else null;
    const kind = el orelse "";
    if (kind != "packed" and kind != "std430" and kind != "std140" and kind != "scalar") {
        report(x, "S025", a.span, $"'@layout' takes .packed (bytes without padding), .std430, .std140 or .scalar (laid out like a GPU buffer)");
        return;
    }
    if (t.data != .struct_ or container(t).packed) {
        const msg = if (t.data == .struct_) "a 'packed struct(…)' is laid out by bits already; '@layout' doesn't apply to it" else "'@layout' applies to structs";
        report(x, "S025", nd.span, $"{msg}");
        return;
    }
    if (kind != "packed") {
        gpu_layout_attr(x, t, if (kind == "std430") 1 else if (kind == "std140") 2 else 3, nd.span);
        return;
    }
    const st = t.data.struct_;
    var ok = true;
    var aligned = st.align != 0;
    for (st.fields.items) |f| aligned = aligned or f.align != 0;
    if (aligned) {
        report(x, "S025", nd.span, $"'@layout(.packed)' packs bytes without padding; '@align' doesn't apply to it or its fields");
        ok = false;
    }
    for (st.fields.items) |f| {
        if (!byte_packable(f.ty)) {
            report(x, "S002", f.span, $"a '@layout(.packed)' struct's field is a number, bool, enum, pointer, array or another packed struct; '{f.name}' is {x.name(f.ty)}");
            ok = false;
        }
    }
    st.byte_packed = ok;
}

fn byte_packable(t: *const Type) bool {
    if (t.is_int() or t.is_float() or t.data == .bool_ or t.data == .enum_ or t.data == .pointer) return true;
    return switch (t.data) {
        .array => |arr| byte_packable(arr.elem),
        .struct_ => |s| s.byte_packed or s.backing != null,
        else => false,
    };
}

fn container(t: *Type) ast.Container {
    return t.named().?.decl.?.data.container_type;
}

fn has_member(t: *Type, n: []const u8) bool {
    return switch (t.data) {
        .struct_ => |st| st.field_index(n) != null,
        .enum_ => |et| et.member_index(n) != null,
        .union_ => |ut| ut.variant_index(n) != null,
        else => false,
    };
}

// pub const capacity: usize = 4; pub const Item = T; pub const Guard = struct { … };：先登记，用到时解析
fn register_member_vars(x: Ctx, t: *Type) void {
    const nd = t.named().?;
    for (container(t).decls) |d| {
        if (d.data != .var_decl) continue;
        const v = d.data.var_decl;
        if (t.data == .enum_) {
            const et = t.data.enum_;
            if (et.member_index(v.name)) |i| { // .red 就含糊了
                report(x, "S003", et.members.items[i].span, $"'{v.name}' is both a member and a declaration of '{nd.display}' ('.{v.name}' would be ambiguous)");
                continue;
            }
        }
        if (member_declared(t, v.name)) {
            report(x, "S003", v.name_span, $"'{v.name}' is declared twice in '{nd.display}'");
            continue;
        }
        nd.members.push(x.al(), .{ .name = v.name, .kind = .global, .decl = d, .is_pub = v.is_pub, .owner = x.c.unit, .span = x.c.at(v.name_span) }).!;
    }
}

fn member_declared(t: *Type, name: []const u8) bool {
    for (t.named().?.members.items) |m| {
        if (m.name == name) return true;
    }
    return false;
}

// 类型里的常量、变量、类型别名：在类型所在的模块里、带着实例的绑定解析；没有是 null
pub fn type_member(w: *World, t: *Type, name: []const u8) ?*Symbol {
    const nd = t.named() orelse return null;
    for (nd.members.items) |*s| {
        if (s.name == name) {
            resolve_member(w, t, s);
            return s;
        }
    }
    return null;
}

fn resolve_member(w: *World, t: *Type, s: *Symbol) void {
    if (s.state == .done) return;
    const x = Ctx.in_type(w, t);
    if (s.state == .resolving) {
        report(x, "S015", s.decl.?.span, $"this declaration depends on itself");
        return;
    }
    s.state = .resolving;
    defer s.state = .done;
    const v = s.decl.?.data.var_decl;
    if (v.is_const and v.ty == null and v.value != null and v.value.?.data == .container_type) {
        // pub const Guard = struct { … };：类型里套的类型（Mutex.Guard）。泛型实例里的带着实例的绑定，名字跟着实例
        const nd = t.named().?;
        const nt = new_named(x.c, v.value.?, fmt.alloc_print(x.al(), $"{nd.display}.{v.name}").!, v.name_span);
        const inner = nt.named().?;
        inner.name = fmt.alloc_print(x.al(), $"{nd.name}.{v.name}").!;
        inner.env = x.env;
        inner.outer = t; // 它里面直接写的名字也查外面的类型（self: *Guard）
        s.kind = .type;
        s.ty = nt;
        s.state = .done; // 它的方法里又写到它自己：先登记好
        code_index.index_decl(x.c, x.c.at(v.name_span), v.name, code_index.kind_of_type(nt), false);
        resolve_named(x.c, nt);
    } else {
        const alias: ?*Type = if (v.is_const and v.ty == null) alias_type(x, v.value) else null;
        if (alias) |at| {
            s.kind = .type;
            s.ty = at;
            code_index.index_decl(x.c, x.c.at(v.name_span), v.name, code_index.kind_of_type(at), false);
        } else {
            resolve_global(x, s, t);
        }
    }
}

fn resolve_fields(x: Ctx, t: *Type, st: *types.StructInfo) void {
    const nd = t.named().?;
    const decl = container(t);
    for (nd.attrs) |a| { // 类型上的 @align(n)：布局算大小时就要
        if (a.name == "align") st.align = attr_align(x, a);
    }
    for (decl.fields) |f| {
        if (st.field_index(f.name) != null) {
            report(x, "S003", f.span, $"field '{f.name}' is declared twice");
            continue;
        }
        check_name(x.c, f.name, x.c.at(f.span), "field", false);
        var sf = types.StructField{ .name = f.name, .ty = resolve_type(x, f.ty), .span = f.span };
        if (contains_by_value(sf.ty, t)) {
            report(x, "S015", f.span, $"'{nd.display}' contains itself by value through field '{f.name}'; use a pointer");
            sf.ty = x.error_t();
        }
        var udas: List(*hir.Expr) = .{};
        for (f.attrs) |a| {
            if (a.name == "deprecated") {
                sf.deprecated = deprecation(x, a);
            } else if (a.name == "bits") {
                report(x, "S025", a.span, $"'@bits' was removed: lay bits out with a 'packed struct(u8) {{ kind: u3, … }}'");
            } else if (a.name == "align") {
                sf.align = attr_align(x, a);
            } else if (a.name != "delegate") { // @delegate 在类型解析完时生成（derive.bsl）
                if (user_attr(x, a, "a field")) |v| udas.push(x.al(), v).!;
            }
        }
        sf.udas = udas.to_owned_slice(x.al()).!;
        st.fields.push(x.al(), sf).!;
        code_index.index_decl(x.c, x.c.at(f.span), f.name, .field, false);
    }
    if (!x.c.w.opts.decls_only) { // 默认值：类型都定了再查（默认值里可能用到别的结构体）
        for (decl.fields, 0..) |f, i| {
            const dv = f.value orelse continue;
            if (i >= st.fields.items.len) break;
            if (field_default(x, &st.fields.items[i], dv)) skip_range(x, dv.span);
        }
    }
    if (decl.packed) {
        var aligned = st.align != 0;
        for (st.fields.items) |f| aligned = aligned or f.align != 0;
        if (aligned) report(x, "S025", nd.span, $"a 'packed struct(…)' is laid out by bits; '@align' doesn't apply to it or its fields");
        packed_layout(x, t, st);
    }
    // 默认值是表达式那一步
}

// packed struct(u8)：字段从低位往高位排、一位不差，位数加起来等于底下整数的位数（syntax.md 第 5 节）
fn packed_layout(x: Ctx, t: *Type, st: *types.StructInfo) void {
    const tag = container(t).tag orelse return;
    const bt = resolve_type(x, tag);
    if (!bt.is_int()) {
        if (!is_error(bt)) report(x, "S002", tag.span, $"a packed struct's backing type is an integer: 'packed struct(u8)', found {x.name(bt)}");
        return;
    }
    var off: u32 = 0;
    var ok = true;
    for (st.fields.items) |f| {
        const n = packed_bits(f.ty);
        if (n == 0) {
            if (!is_error(f.ty)) report(x, "S002", f.span, $"a packed struct's field is an integer, bool, enum or another packed struct; '{f.name}' is {x.name(f.ty)}");
            ok = false;
            continue;
        }
        st.bit_offset.push(x.al(), off as u16).!;
        off += n;
    }
    const bits = bt.data.int.bits;
    if (ok and off != bits) {
        report(x, "S002", tag.span, $"the fields of '{t.named().?.display}' take {off} bits, but its backing {x.name(bt)} has {bits}");
        ok = false;
    }
    if (ok) st.backing = bt;
}

pub fn packed_bits(t: *const Type) u32 {
    return switch (t.data) {
        .int => |i| i.bits,
        .bool_ => 1,
        .enum_ => |e| if (e.tag) |tag| tag.data.int.bits else 0,
        .struct_ => |s| if (s.backing) |b| b.data.int.bits else 0,
        else => 0,
    };
}

// t 按值包含 target（数组、结构体的字段、联合的载荷）；外层正在排的那个在它自己那里查
fn contains_by_value(t: *Type, target: *Type) bool {
    if (t == target) return true;
    switch (t.data) {
        .array => |a| return contains_by_value(a.elem, target),
        .struct_ => |s| {
            if (s.named.state == .resolving) return false;
            for (s.fields.items) |f| {
                if (contains_by_value(f.ty, target)) return true;
            }
        },
        .union_ => |u| {
            if (u.named.state == .resolving) return false;
            for (u.variants.items) |v| {
                if (contains_by_value(v.payload, target)) return true;
            }
        },
        else => {},
    }
    return false;
}

// enum(u8) { red, green = 5, blue }：没写的是上一个加一（写了值的是表达式那一步，先当没写）；不写标签类型时按值的范围选最小的
fn resolve_members(x: Ctx, t: *Type, et: *types.EnumInfo) void {
    const nd = t.named().?;
    const decl = container(t);
    for (nd.attrs) |a| et.flags = et.flags or a.name == "flags"; // @flags：每个成员是一位（syntax.md 第 7.1 节）
    var tag: ?*Type = null;
    if (decl.tag) |tg| {
        const ty = resolve_type(x, tg);
        if (ty.is_int()) {
            tag = ty;
        } else if (!is_error(ty)) {
            report(x, "S002", tg.span, $"an enum's tag type must be an integer, found {x.name(ty)}");
        }
        if (tag != null and ty.data.int.bits > 128) { // 成员的值按 128 位存
            report(x, "S007", tg.span, $"an enum's tag is at most 128 bits, found {x.name(ty)}");
            tag = null;
        }
        if (tag != null and et.flags and ty.data.int.is_signed) {
            report(x, "S018", tg.span, $"a '@flags' enum's tag must be unsigned, found {x.name(ty)}");
            tag = null;
        }
    }
    var next: i128 = 0;
    for (decl.fields) |f| {
        check_name(x.c, f.name, x.c.at(f.span), "enum member", false);
        if (f.ty) |ft| report(x, "S002", ft.span, $"an enum member has no type (a union's variants carry values)");
        const ma = member_attrs(x, f.attrs, "an enum member");

        var v = next;
        if (et.flags) { // 第几个成员就是第几位，不能写值
            if (f.value) |fv| report(x, "S002", fv.span, $"a '@flags' member has no value: its position is its bit");
            v = (1 as i128) << (#min(et.members.items.len, 126) as u7);
        } else if (f.value) |dv| {
            if (!x.c.w.opts.decls_only) {
                const r = const_int_of(x, dv, null);
                if (r.todo) {
                    skip_range(x, dv.span); // 要编译期求值的：那一步
                } else if (r.v) |cv| {
                    v = cv as i128;
                } else if (!r.failed) {
                    report(x, "S019", dv.span, $"an enum member's value must be a compile-time integer");
                }
            }
        }
        if (et.member_index(f.name) != null) {
            report(x, "S003", f.span, $"'{f.name}' is declared twice in '{nd.display}'");
            continue;
        }
        for (et.members.items) |m| {
            if (m.value == v) {
                report(x, "S003", f.span, $"'{f.name}' has the same value ({v}) as '{m.name}'");
                break;
            }
        }
        et.members.push(x.al(), .{ .name = f.name, .value = v, .span = f.span, .deprecated = ma.dep, .udas = ma.udas }).!;
        code_index.index_decl(x.c, x.c.at(f.span), f.name, .enum_member, false);
        next = v + 1;
    }
    const n = et.members.items.len;
    if (et.flags) { // 成员最多是标签的位数；不写标签时按个数选
        if (tag) |tg| {
            const bits = tg.data.int.bits;
            if (n > bits) {
                report(x, "S007", decl.tag.?.span, $"'{nd.display}' has {n} flags, more than the {bits} bits of {x.name(tg)}");
                tag = null;
            }
        }
        if (tag == null) {
            if (n > 64) report(x, "S007", nd.span, $"'{nd.display}' has {n} flags, more than 64");
            tag = x.tt().int_t(if (n <= 8) 8 else if (n <= 16) 16 else if (n <= 32) 32 else 64, false, false);
        }
        et.tag = tag;
        for (et.members.items) |*m| m.value = wrap(m.value, tag.?);
        return;
    }
    if (tag == null) {
        var lo: i128 = 0;
        var hi: i128 = 0;
        for (et.members.items) |m| {
            lo = #min(lo, m.value);
            hi = #max(hi, m.value);
        }
        for ([_]u16{ 8, 16, 32, 64 }) |bits| {
            tag = x.tt().int_t(bits, lo < 0, false);
            if (fits(lo, tag.?) and fits(hi, tag.?)) break;
        }
    }
    et.tag = tag;
    for (et.members.items) |*m| {
        if (!fits(m.value, tag.?)) report(x, "S007", m.span, $"'{m.name}' = {m.value} doesn't fit in {x.name(tag.?)}");
        m.value = wrap(m.value, tag.?);
    }
}

// 整数类型的范围里有没有 v
fn fits(v: i128, t: *const Type) bool {
    const i = t.data.int;
    if (i.bits >= 127) return if (i.is_signed) true else v >= 0;
    if (i.is_signed) {
        const half = (1 as i128) << ((i.bits - 1) as u7);
        return v >= -half and v < half;
    }
    return v >= 0 and v < (1 as i128) << (i.bits as u7);
}

// 截到整数类型的位宽（有符号的按有符号）
fn wrap(v: i128, t: *const Type) i128 {
    const i = t.data.int;
    if (i.bits >= 127) return v;
    const full: i128 = (1 as i128) << (i.bits as u7);
    var r = v & (full - 1);
    if (i.is_signed and r >= full >> 1) r -= full;
    return r;
}

// @align(64)：2 的幂，不对时报错给 0
pub fn attr_align(x: Ctx, a: ast.Attr) u32 {
    if (a.args.len == 1 and a.args[0].data == .int_lit) {
        if (parse_int(a.args[0].data.int_lit)) |v| {
            if (v >= 1 and v <= 65536 and v & (v - 1) == 0) return v as u32;
        }
    }
    report(x, "S025", a.span, $"'@align' takes a power of two from 1 to 65536: '@align(64)'");
    return 0;
}

// 属性 @deprecated / @deprecated("改用 xxx") 的说明（没写的是空的）
fn deprecation(x: Ctx, a: ast.Attr) []const u8 {
    if (a.args.len == 0) return "";
    if (a.args.len == 1 and a.args[0].data == .string_lit) return a.args[0].data.string_lit;
    report(x, "S025", a.span, $"'@{a.name}' takes one string: '@{a.name}(\"…\")'");
    return "";
}

// 枚举成员的属性：@deprecated 和库定义的
const MemberAttrs = struct { dep: ?[]const u8 = null, udas: []*hir.Expr = &.{} };

fn member_attrs(x: Ctx, attrs: []ast.Attr, site: []const u8) MemberAttrs {
    var out = MemberAttrs{};
    var udas: List(*hir.Expr) = .{};
    for (attrs) |a| {
        if (a.name == "deprecated") {
            out.dep = deprecation(x, a);
        } else if (user_attr(x, a, site)) |v| {
            udas.push(x.al(), v).!;
        }
    }
    out.udas = udas.to_owned_slice(x.al()).!;
    return out;
}

//*
库定义的属性（syntax.md 第 6 节，第十六批 ①；用户 2026-12-12 定照 D 的 UDA）：不是内建的属性名时按类型找，是结构体类型就是库定义的属性——
`@ui.Range(.{ .min = 0, .max = 100 })` 的值是 `ui.Range{ .min = 0, .max = 100 }`（编译期常量），没写参数是 `.{}`（各字段用默认值）。
挂在类型、字段、枚举成员、联合变体、函数上，#attr(x, T) / #attrs(x, T) 读。别处写的（全局变量、参数）、不是结构体类型的报 S025；
内建的属性写错了地方照旧报“不用在这”（other_attr）。返回属性的值（不是库定义的、报了错的是 null）
*//
fn user_attr(x: Ctx, a: ast.Attr, site: []const u8) ?*hir.Expr {
    if (known_attr(a.name) or a.name == "allow") {
        other_attr(x.c, a, site);
        return null;
    }
    const t = attr_type(x, a) orelse {
        report(x, "S025", a.span, $"unknown attribute '@{a.name}' (a library-defined attribute is a struct type in scope)");
        return null;
    };
    if (is_error(t)) return null;
    if (t.data != .struct_) {
        report(x, "S025", a.span, $"'@{a.name}' is {x.name(t)}: a library-defined attribute is a struct type");
        return null;
    }
    if (a.args.len > 1) {
        report(x, "S025", a.span, $"'@{a.name}' takes one value: '@{a.name}(.{{ … }})'");
        return null;
    }
    if (x.c.w.opts.decls_only) return null;
    const arg = if (a.args.len == 1) a.args[0] else empty_init_node(x, a.span);
    const r = check_outside(x, arg, t);
    if (r.todo) return null;
    const e = ct_known(r.e);
    if (is_error(e.ty)) return null;
    if (!is_constant(e)) {
        report(x, "S019", arg.span, $"an attribute's value must be a compile-time constant");
        return null;
    }
    return e;
}

// 属性名指的类型：名字一段段照类型的写法找（ui.Range 是 ui 这个模块里的 Range）；第一段找不到是 null（不认识的属性）
fn attr_type(x: Ctx, a: ast.Attr) ?*Type {
    var parts = a.name.split(".");
    const first = parts.next() orelse return null;
    if (lookup(x.c, first, x.c.at(a.span)) == null and member_here(x, first) == null) return null;
    var n = node_at(x, a.span, .{ .ident = first });
    while (parts.next()) |p| n = node_at(x, a.span, .{ .field = .{ .base = n, .name = p, .name_span = a.span } });
    return resolve_type(x, n);
}

fn node_at(x: Ctx, span: ast.Span, data: ast.Data) *ast.Node {
    const n = mem.create(x.al(), ast.Node).!;
    n.* = .{ .span, .data };
    return n;
}

// 没写参数的属性：当成 .{}（各字段用默认值，缺了的照常报）
fn empty_init_node(x: Ctx, span: ast.Span) *ast.Node {
    return node_at(x, span, .{ .anon_init = &.{} });
}

// union(enum) { circle: f32, none }：变体的载荷类型（没有的是 void）；标签是编译器造的枚举，或者 union(E) 给的枚举（变体和成员一一对应）
fn resolve_variants(x: Ctx, t: *Type, ut: *types.UnionInfo) void {
    const nd = t.named().?;
    const decl = container(t);
    var tag: ?*Type = null;
    if (decl.tag) |tg| {
        const ty = resolve_type(x, tg);
        if (ty.data == .enum_) {
            tag = ty;
        } else if (!is_error(ty)) {
            report(x, "S002", tg.span, $"a union's tag must be an enum ('union(enum)' makes one), found {x.name(ty)}");
        }
    } else if (!decl.tag_enum) {
        x.c.unsupported(x.c.at(nd.span), "basalt's unions carry their tag: write 'union(enum) { … }' (or 'union(Tag)' with your own enum); C's untagged unions come in through C headers");
    }
    var vars: List(types.UnionVariant) = .{};
    for (decl.fields) |f| {
        check_name(x.c, f.name, x.c.at(f.span), "union variant", false);
        var dup = false;
        for (vars.items) |v| dup = dup or v.name == f.name;
        if (dup) {
            report(x, "S003", f.span, $"'{f.name}' is declared twice in '{nd.display}'");
            continue;
        }
        if (f.value) |fv| report(x, "S002", fv.span, $"a union variant has no value; write its payload type: '{f.name}: T'");
        var vudas: List(*hir.Expr) = .{};
        for (f.attrs) |a| {
            if (user_attr(x, a, "a union variant")) |uv| vudas.push(x.al(), uv).!;
        }
        var pt = x.tt().void_t;
        if (f.ty) |ft| {
            if (ft.data == .container_type) { // rect: struct { w: f32, h: f32 }：变体的载荷能就地写类型
                pt = new_named(x.c, ft, fmt.alloc_print(x.al(), $"{nd.display}.{f.name}").!, f.span);
                pt.named().?.env = x.env; // 自己定的：泛型实例里的载荷也能用实例的绑定（C++ 版没带）
                pt.named().?.outer = t;
                resolve_named(x.c, pt);
            } else {
                pt = resolve_type(x, ft);
            }
        }
        if (contains_by_value(pt, t)) {
            report(x, "S015", f.span, $"'{nd.display}' contains itself by value through variant '{f.name}'; use a pointer");
            pt = x.error_t();
        }
        vars.push(x.al(), .{ .name = f.name, .payload = pt, .span = f.span, .udas = vudas.to_owned_slice(x.al()).! }).!;
        code_index.index_decl(x.c, x.c.at(f.span), f.name, .enum_member, false);
    }
    if (tag) |tt| {
        // 按枚举成员的顺序排；对不上的报
        const et = tt.data.enum_;
        var ordered: List(types.UnionVariant) = .{};
        for (et.members.items) |m| {
            var found: ?types.UnionVariant = null;
            for (vars.items) |v| {
                if (v.name == m.name) found = v;
            }
            if (found) |v| {
                ordered.push(x.al(), v).!;
            } else {
                report(x, "S021", nd.span, $"union({et.named.display}) doesn't have a variant for '{m.name}'");
                ordered.push(x.al(), .{ .name = m.name, .payload = x.tt().void_t, .span = m.span }).!;
            }
        }
        for (vars.items) |v| {
            if (et.member_index(v.name) == null) report(x, "S012", v.span, $"'{et.named.display}' has no member '{v.name}'");
        }
        vars = ordered;
    } else {
        // 编译器造的标签枚举：成员就是变体，值从 0 起
        const e = x.tt().new_enum();
        const et = e.data.enum_;
        et.named.display = fmt.alloc_print(x.al(), $"{nd.display}.Tag").!;
        et.named.name = fmt.alloc_print(x.al(), $"{nd.name}.Tag").!;
        et.named.span = nd.span;
        et.named.unit = nd.unit;
        et.named.state = .resolved;
        const n = vars.items.len;
        et.tag = x.tt().int_t(if (n <= 0x100) 8 else if (n <= 0x10000) 16 else 32, false, false);
        for (vars.items, 0..) |v, i| et.members.push(x.al(), .{ .name = v.name, .value = i as i128, .span = v.span }).!;
        tag = e;
    }
    ut.tag = tag;
    ut.variants = vars;
}

// 类型里的声明：方法（泛型的先记下，调用时造）、运算符；const / var 在 register_member_vars 登记过了
fn resolve_type_decls(x: Ctx, t: *Type) void {
    const nd = t.named().?;
    const decl = container(t);
    for (decl.decls) |d| {
        switch (d.data) {
            .fn_decl => |f| {
                if (is_operator_name(f.name)) {
                    add_operator(x, t, f);
                    continue;
                }
                if (nd.methods.contains(f.name) or has_member(t, f.name) or nd.generic_fns.contains(f.name) or member_declared(t, f.name)) {
                    report(x, "S003", f.name_span, $"'{f.name}' is declared twice in '{nd.display}'");
                    continue;
                }
                // 泛型的方法：签名里的类型要等实参，调用时造
                var generic = false;
                for (f.params) |p| generic = generic or compile_time_param(p) or has_infer(p.ty);
                if (generic) {
                    nd.generic_fns.put(x.al(), f.name, f).!;
                    continue;
                }
                // 泛型类型实例的方法用到才定签名（同 C++ 类模板的成员函数）：签名里会造新的实例，一造实例就定全部签名会一直造下去
                const lazy = x.env != null;
                const func = new_function(x, f, t, !lazy);
                nd.methods.put(x.al(), f.name, func).!;
                if (lazy) func.sig_pending = true else resolve_signature(x.c.w, func);
            },
            .var_decl => {},
            .use_decl => report(x, "S027", d.span, $"'use' goes inside an interface (it brings in another interface's methods)"),
            .unsupported => |what| x.c.unsupported(x.c.at(d.span), what),
            else => {
                const kind = switch (decl.kind) {
                    .struct_ => "struct",
                    .enum_ => "enum",
                    .union_ => "union",
                };
                report(x, "S005", d.span, $"this can't be declared inside a {kind} (a type holds fields, 'const' / 'var' / 'fn' declarations and nested types)");
            },
        }
    }
    name_overloads(x, t);
}

pub fn compile_time_param(p: ast.Param) bool {
    return p.is_comptime or is_type_kw(p.ty);
}

// ---------------------------------------------------------------- 运算符（syntax.md 第 9 节）

pub fn is_operator_name(name: []const u8) bool {
    if (name.len <= 8 or !name.starts_with("operator")) return false;
    const ch = name[8];
    return !((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_');
}

const OpWord = struct { op: []const u8, word: []const u8 };

const op_words = [_]OpWord{
    .{ .op = "+", .word = "add" }, .{ .op = "-", .word = "sub" }, .{ .op = "*", .word = "mul" }, .{ .op = "/", .word = "div" },
    .{ .op = "%", .word = "rem" }, .{ .op = "==", .word = "eq" }, .{ .op = "!=", .word = "ne" }, .{ .op = "<", .word = "lt" },
    .{ .op = "<=", .word = "le" }, .{ .op = ">", .word = "gt" }, .{ .op = ">=", .word = "ge" }, .{ .op = "&", .word = "band" },
    .{ .op = "|", .word = "bor" }, .{ .op = "^", .word = "bxor" }, .{ .op = "~", .word = "bnot" }, .{ .op = "<<", .word = "shl" },
    .{ .op = ">>", .word = "shr" }, .{ .op = "[]", .word = "index" }, .{ .op = "[..]", .word = "slice" }, .{ .op = "+=", .word = "add_assign" },
    .{ .op = "-=", .word = "sub_assign" }, .{ .op = "*=", .word = "mul_assign" }, .{ .op = "/=", .word = "div_assign" },
    .{ .op = "%=", .word = "rem_assign" }, .{ .op = "&=", .word = "band_assign" }, .{ .op = "|=", .word = "bor_assign" },
    .{ .op = "^=", .word = "bxor_assign" }, .{ .op = "<<=", .word = "shl_assign" }, .{ .op = ">>=", .word = "shr_assign" },
};

// operator 后面的写法 → 它是哪种运算（复合赋值的以 _assign 结尾）；不能重载的给 null
fn op_word(op: []const u8, nparams: usize) ?[]const u8 {
    if (op == "-" and nparams == 1) return "neg";
    for (op_words) |e| {
        if (e.op == op) return e.word;
    }
    return null;
}

// 类型里的 operator 函数：查写法和参数个数、登记进 ops（同一个运算符按参数的类型能写几份，一样的参数写两次报 S003）
fn add_operator(x: Ctx, t: *Type, f: *ast.FnDecl) void {
    const nd = t.named().?;
    const op = f.name[8..];
    const np = f.params.len;
    const word = op_word(op, np) orelse {
        report(x, "S005", f.name_span, $"'{f.name}' can't be overloaded (only arithmetic, bitwise, comparison, '[]', '[..]' and compound assignment operators); write a method");
        return;
    };
    const want: usize = if (op == "~") 1 else if (op == "[..]") 3 else 2;
    const count_ok = if (op == "-") np == 1 or np == 2 else if (op == "[]") np >= 2 else np == want;
    if (!count_ok) {
        const what: []const u8 = if (op == "[]") "self and at least one index" else if (op == "-") "one or two parameters" else if (want == 1) "1 parameter" else fmt.alloc_print(x.al(), $"{want} parameters").!;
        report(x, "S010", f.name_span, $"'{f.name}' takes {what}");
        return;
    }
    const func = new_function(x, f, t, true);
    func.symbol = fmt.alloc_print(x.al(), $"{nd.name}.{f.name}").!; // 写的名字（Vec3.operator+）：和同名的方法分开
    resolve_signature(x.c.w, func);
    const sig = func.ty.?.data.function;
    if (word.ends_with("_assign")) {
        const ok = sig.params.len > 0 and sig.params[0].data == .pointer and sig.params[0].data.pointer.elem == t and !sig.params[0].data.pointer.is_const and sig.ret.data == .void_;
        if (!ok) {
            report(x, "S002", f.name_span, $"'{f.name}' changes the value in place: it takes '*{nd.display}' first and returns void");
            return;
        }
    }
    if (nd.ops.get_ptr(f.name) == null) nd.ops.put(x.al(), f.name, .{}).!;
    const list = nd.ops.get_ptr(f.name).?;
    for (list.items) |g| {
        if (same_types(g.ty.?.data.function.params, sig.params)) {
            report(x, "S003", f.name_span, $"'{f.name}' with these parameter types is declared twice in '{nd.display}'");
            x.c.note(x.c.at(g.decl.name_span), "the other one is here");
            return;
        }
    }
    list.push(x.al(), func).!;
}

fn same_types(l: []*Type, r: []*Type) bool {
    if (l.len != r.len) return false;
    for (l, r) |a, b| {
        if (a != b) return false;
    }
    return true;
}

// 同一个运算符写了几份时符号名带参数的类型：Vec3.mul(Vec3,f32)（只有一份的不带）
fn name_overloads(x: Ctx, t: *Type) void {
    var it = t.named().?.ops.iter();
    while (it.next()) |e| {
        if (e.value.items.len < 2) continue;
        for (e.value.items) |func| {
            var k: List(u8) = .{};
            defer k.deinit(x.al());
            for (func.ty.?.data.function.params, 0..) |p, i| {
                if (i != 0) k.push(x.al(), ',').!;
                k.append_slice(x.al(), types.type_key(x.al(), p)).!;
            }
            func.symbol = fmt.alloc_print(x.al(), $"{func.symbol}({k.items})").!;
        }
    }
}

// ---------------------------------------------------------------- 接口（syntax.md 第 12 节）

// interface { … }：方法表（use 带进来的在前）、关联类型；默认实现留着语法树、用到时按具体的类型展开
fn new_interface(x: Ctx, node: *ast.Node, ie: ast.Interface, name: []const u8) *Type {
    const t = x.tt().new_interface();
    const it = t.data.interface_;
    it.display = name;
    it.name = prefixed(x.c, name);
    it.span = node.span;
    for (ie.uses) |u| {
        const ut = resolve_type(x, u);
        if (ut.data != .interface_) {
            if (!is_error(ut)) report(x, "S027", u.span, $"'use' takes an interface, found {x.name(ut)}");
            continue;
        }
        for (ut.data.interface_.methods.items) |m| add_iface_method(x, it, m, u.span);
        for (ut.data.interface_.assoc.items) |a| it.assoc.push(x.al(), a).!;
    }
    for (ie.methods) |mn| {
        const f = mn.data.fn_decl;
        add_iface_method(x, it, .{ .name = f.name, .decl = f, .owner_unit = x.c.unit }, f.name_span);
    }
    for (ie.assoc) |a| it.assoc.push(x.al(), a.name).!;
    return t;
}

fn add_iface_method(x: Ctx, it: *types.InterfaceInfo, m: types.InterfaceMethod, at: ast.Span) void {
    if (it.method_index(m.name) != null) {
        report(x, "S003", at, $"'{m.name}' is declared twice in '{it.display}'");
        return;
    }
    it.methods.push(x.al(), m).!;
}

// ---------------------------------------------------------------- 错误集

// error { a, b }：查重、查命名约定（整个程序每个名字只查一次）
fn error_set(x: Ctx, names: []ast.NameSpan, display: []const u8) *Type {
    var seen: List([]const u8) = .{};
    defer seen.deinit(x.al());
    for (names) |e| {
        if (e.name.len == 0) continue;
        if (seen.items.contains(e.name)) {
            report(x, "S003", e.span, $"'{e.name}' is listed twice in the error set");
            continue;
        }
        seen.push(x.al(), e.name).!;
        x.c.w.note_error(e.name);
        code_index.index_decl(x.c, x.c.at(e.span), e.name, .enum_member, false);
        if (!x.c.w.error_decls.contains(e.name)) x.c.w.error_decls.put(x.c.w.a, e.name, x.c.at(e.span)).!;
        if (!x.c.w.named_errors.put(x.al(), e.name).!) check_name(x.c, e.name, x.c.at(e.span), "error", false);
    }
    return x.tt().new_error_set(seen.items, display);
}

// ---------------------------------------------------------------- 函数和全局变量

fn symbol_name(c: *Checker, name: []const u8, owner: ?*Type) []const u8 {
    if (owner) |t| return fmt.alloc_print(c.al(), $"{t.named().?.name}.{name}").!;
    return prefixed(c, name);
}

fn has_attr(attrs: []ast.Attr, name: []const u8) bool {
    for (attrs) |a| {
        if (a.name == name) return true;
    }
    return false;
}

pub fn new_function(x: Ctx, f: *ast.FnDecl, owner: ?*Type, listed: bool) *hir.Function {
    const c = x.c;
    const func = mem.create(c.al(), hir.Function).!;
    func.* = .{
        .decl = f,
        .owner,
        .display = if (owner) |t| fmt.alloc_print(c.al(), $"{t.named().?.display}.{f.name}").! else f.name,
        .symbol = if (f.is_extern or f.is_export) f.name else symbol_name(c, f.name, owner),
        .unit = c.unit,
        .env = x.env,
        .is_extern = f.is_extern,
        .is_export = f.is_export,
        .variadic = f.is_variadic,
        .releases = has_attr(f.attrs, "releases"),
        .site = if (owner) |o| (if (o.named()) |nd| nd.site else .{}) else .{}, // 泛型类型实例的方法：指到类型造出来的地方
    };
    if (!f.is_extern and !f.is_export and !is_operator_name(f.name)) { // 类型函数（返回 type）和类型一样用 PascalCase
        const type_fn = is_type_kw(f.ret);
        check_name(c, f.name, c.at(f.name_span), if (type_fn) "type function" else if (owner != null) "method" else "function", type_fn);
    }
    if (listed) c.w.functions.push(c.w.a, func).!;
    return func;
}

// 函数的签名：参数（编译期的参数在实例的绑定里、不传）、返回类型；在函数所在的模块里、带着它的绑定
pub fn resolve_signature(w: *World, func: *hir.Function) void {
    const f = func.decl;
    const x = Ctx{ .c = &w.mods[func.unit], .owner = func.owner, .env = func.env, .self_t = func.self_t };
    var params: List(*Type) = .{};
    defer params.deinit(x.al());
    var locals: List(*hir.Local) = .{};
    const defaults = mem.alloc(x.al(), ?*hir.Expr, f.params.len).!;
    for (defaults) |*d| d.* = null;
    var seen_default = false;
    for (f.params, 0..) |p, ci| {
        for (p.attrs) |a| report(x, "S025", a.span, $"attributes don't go on parameters");
        if (compile_time_param(p)) continue;
        var t = x.error_t();
        if (p.ty != null and p.ty.?.data == .container_type) {
            report(x, "S005", p.ty.?.span, $"an anonymous struct type is only allowed as a function's return type; declare it: 'const Name = struct {{ … }};'");
        } else {
            t = resolve_type(x, p.ty);
        }
        if (p.value) |dv| {
            seen_default = true;
            if (!w.opts.decls_only) {
                const d = param_default(x, t, dv);
                if (d == null and !is_src_call(dv)) skip_range(x, dv.span); // 要编译期求值的：那一步（#src() 在调用处补）
                defaults[ci] = d;
            }
        } else if (seen_default) {
            report(x, "S024", p.span, $"parameters with default values must come last; '{p.name}' comes after one");
        }
        if (!f.is_extern and func.env == null) check_name(x.c, p.name, x.c.at(p.span), "parameter", false);
        if (is_interp(t)) { // 插值字符串在调用处展开：只有贴进去的 inline fn 收得了
            if (!f.is_inline) report(x, "S002", p.span, $"a parameter of type fmt.Interp needs an 'inline fn' (the string is expanded where it's called)");
            func.comptime_only = true;
        }
        if (t.data == .closure) { // 尾随块的参数每次贴时定的（Fn($X)）：只能贴进调用处
            for (t.data.closure.data.function.params) |pt| {
                if (pt == x.tt().per_paste()) func.comptime_only = true;
            }
        }
        const l = mem.create(x.al(), hir.Local).!;
        l.* = .{ .name = p.name, .ty = t, .span = x.c.at(p.span), .is_param = true, .param_index = params.items.len as u32 };
        locals.push(x.al(), l).!;
        params.push(x.al(), t).!;
    }
    func.params = locals.to_owned_slice(x.al()).!;
    func.defaults = compact_defaults(x, f, defaults);
    code_index.index_fn(x.c, f, func.owner != null);
    var ret = x.tt().void_t;
    if (f.ret) |r| {
        if (r.data == .container_type) { // fn bounds() struct { lo: f32, hi: f32 }：多个返回值（syntax.md 第 4 节）
            ret = new_named(x.c, r, fmt.alloc_print(x.al(), $"{func.display}.Result").!, .{});
            ret.named().?.env = x.env; // 自己定的：泛型实例里的也能用实例的绑定（C++ 版没带）
            ret.named().?.outer = func.owner;
            resolve_named(x.c, ret);
        } else {
            ret = resolve_type(x, r);
        }
    }
    func.ty = x.tt().function(params.items, ret);
    if (!w.opts.decls_only) fn_attrs(x, func, f);
    if (f.is_inline) func.inline_always = true; // 不带尾随块调就是内联的普通函数（带的在调用处贴）
    if (f.is_extern) {
        if (f.body) |b| {
            if (b.data != .unsupported) report(x, "S002", b.span, $"an extern function has no body");
        }
    } else if (f.body == null) {
        report(x, "P001", f.name_span, $"the function '{f.name}' needs a body");
    } else if (func.version_checks.len != 0) {
        make_versions(x, func);
    } else if (!w.opts.decls_only) {
        const root = f.is_export and x.c.src().requested; // 有人要的模块的 export fn：C 那边会调，当根（load.bsl 的 Unit.requested）
        if (x.c.src().lazy and !root and func.env == null and func.self_t == null) {
            func.body_pending = true; // 依赖包里声明的：用到了才查体（泛型的实例、接口默认实现的展开本来就是用到才造）
        } else {
            x.c.bodies.push(x.al(), func).!;
        }
    }
}

// @target(.{ "avx512f", "avx2" })：每组特性一个版本、再加一个默认的（这个模块的目标），各自查体——#lanes 按各自的宽度、
// LLVM 按各自的特性选指令；fn 本身成了分派（没有体）。同一段体查几遍报的一样的错只留一个（check_body）
fn make_versions(x: Ctx, func: *hir.Function) void {
    const f = func.decl;
    const c = x.c;
    if (f.is_inline or func.is_export or func.comptime_only or func.env != null or func.self_t != null) {
        report(x, "S025", f.name_span, $"'@target(.{{ … }})' makes versions of a plain function (not inline, exported, generic or a method of a generic type)");
        func.version_checks = &.{};
        if (!c.w.opts.decls_only) c.bodies.push(x.al(), func).!;
        return;
    }
    for (func.version_checks) |checks| {
        var features: List(u8) = .{};
        var tag: List(u8) = .{};
        for (checks, 0..) |ft, i| {
            features.append_slice(x.al(), if (i == 0) "+" else ",+").!;
            features.append_slice(x.al(), ft).!;
            if (i != 0) tag.append_slice(x.al(), "_").!;
            tag.append_slice(x.al(), ft).!;
        }
        if (func.target_features.len != 0) {
            features.append_slice(x.al(), ",").!;
            features.append_slice(x.al(), func.target_features).!;
        }
        add_version(x, func, features.to_owned_slice(x.al()).!, tag.to_owned_slice(x.al()).!);
    }
    add_version(x, func, func.target_features, "default");
}

fn add_version(x: Ctx, func: *hir.Function, features: []const u8, tag: []const u8) void {
    const c = x.c;
    const v = mem.create(x.al(), hir.Function).!;
    v.* = func.*;
    const ps = mem.alloc(x.al(), *hir.Local, func.params.len).!;
    for (func.params, 0..) |p, i| {
        const l = mem.create(x.al(), hir.Local).!;
        l.* = p.*;
        ps[i] = l;
    }
    v.params = ps;
    v.version_checks = &.{};
    v.versions = .{};
    v.users = .{};
    v.target_features = features;
    v.symbol = fmt.alloc_print(x.al(), $"{func.symbol}.{tag}").!;
    v.version_of = func;
    c.w.functions.push(c.w.a, v).!;
    if (!c.w.opts.decls_only) c.bodies.push(x.al(), v).!;
    func.versions.push(x.al(), v).!;
}

// 一个字符串参数：@section(".x")；不是的报 S025
fn attr_string(x: Ctx, a: ast.Attr) ?[]const u8 {
    if (a.args.len == 1 and a.args[0].data == .string_lit) return a.args[0].data.string_lit;
    report(x, "S025", a.span, $"'@{a.name}' takes one string: '@{a.name}(\"…\")'");
    return null;
}

// 函数声明上的属性（同 C++ 的 fn_attrs）
fn fn_attrs(x: Ctx, func: *hir.Function, f: *ast.FnDecl) void {
    var udas: List(*hir.Expr) = .{};
    for (f.attrs) |a| {
        const el: ?[]const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else null;
        const n = a.name;
        if (n == "inline") {
            if (el != null and el.? == "always") {
                func.inline_always = true;
            } else if (el != null and el.? == "never") {
                func.inline_never = true;
            } else {
                report(x, "S025", a.span, $"'@inline' takes .always or .never");
            }
        } else if (n == "releases") {
            if (a.args.len != 0) report(x, "S025", a.span, $"'@releases' takes no arguments");
            if (func.owner == null) report(x, "S025", a.span, $"'@releases' goes on a method (calling it releases the receiver)");
            func.releases = true;
        } else if (n == "cold" or n == "hot") {
            if (a.args.len != 0) report(x, "S025", a.span, $"'@{n}' takes no arguments");
            if (n == "cold") func.cold = true else func.hot = true;
        } else if (n == "link_name") { // extern fn 链接用的名字
            if (attr_string(x, a)) |s| {
                if (!func.is_extern) report(x, "S025", a.span, $"'@link_name' names a C function: it goes on an 'extern fn'");
                func.symbol = s;
            }
        } else if (n == "export") { // 给 C 调：外部名字就是它（同 export fn）
            if (attr_string(x, a)) |s| {
                func.is_export = true;
                func.symbol = s;
            }
        } else if (n == "section") {
            if (attr_string(x, a)) |s| func.section = s;
        } else if (n == "target" and a.args.len == 1 and a.args[0].data == .anon_init) { // @target(.{ "avx512f", "avx2,fma" })：多版本
            const items = a.args[0].data.anon_init;
            var versions: List([]const []const u8) = .{};
            if (x.c.w.opts.target.arch != .x86_64) { // 第一次调时按 #cpu_supports 挑版本：先只做了 x86（aarch64 的按 AT_HWCAP 挑，以后做）
                report(x, "S033", a.span, $"'@target(.{{ … }})' versions are picked with x86's CPU checks, and the target is {x.c.w.opts.target.name()}");
                continue;
            }
            for (items) |item| {
                if (item.name.len != 0) {
                    report(x, "S025", item.name_span, $"'@target(.{{ … }})' lists the versions' CPU features as strings: .{{ \"avx512f\", \"avx2,fma\" }}");
                    continue;
                }
                const v = item.value;
                var b = Body{ .x };
                const text = ct_string(&b, v, "a version's CPU features") orelse continue;
                var checks: List([]const u8) = .{};
                var it = text.split(",");
                while (it.next()) |part| {
                    const feat = part.trim();
                    if (feat.len == 0) continue;
                    if (!cpu_feature_known(feat)) {
                        report(x, "S002", v.span, $"'{feat}' isn't a CPU feature the version's check (#cpu_supports) knows (sse4.2, avx2, fma, bmi2, avx512f …)");
                    } else {
                        checks.push(x.al(), feat).!;
                    }
                }
                if (checks.items.len != 0) versions.push(x.al(), checks.to_owned_slice(x.al()).!).!;
            }
            if (items.len == 0) report(x, "S025", a.span, $"'@target(.{{ … }})' needs at least one version");
            func.version_checks = versions.to_owned_slice(x.al()).!;
        } else if (n == "target") { // @target("avx512f,bmi2") → "+avx512f,+bmi2"
            if (attr_string(x, a)) |s| {
                var out: List(u8) = .{};
                var it = s.split(",");
                while (it.next()) |part| {
                    const feat = part.trim();
                    if (feat.len == 0) continue;
                    out.append_slice(x.al(), if (out.items.len == 0) "+" else ",+").!;
                    out.append_slice(x.al(), feat).!;
                }
                func.target_features = out.to_owned_slice(x.al()).!;
            }
        } else if (n == "float_mode") {
            if (el != null and (el.? == "fast" or el.? == "strict")) {
                func.fast_math = el.? == "fast";
            } else if (el == null and a.args.len == 1 and a.args[0].data == .anon_init) {
                x.c.unsupported(x.c.at(a.span), "'@float_mode' takes .fast or .strict, not a set of flags");
            } else {
                report(x, "S025", a.span, $"'@float_mode' takes .fast or .strict");
            }
        } else if (n == "deprecated") {
            _ = deprecation(x, a); // 用到时警告 S105（lints.bsl）；这里查写法
        } else if (user_attr(x, a, "a function")) |v| {
            udas.push(x.al(), v).!;
        }
    }
    func.udas = udas.to_owned_slice(x.al()).!;
}

// 全局变量的属性（同 C++ 的 global_attrs）
fn global_attrs(x: Ctx, g: *hir.Global, v: *ast.VarDecl) void {
    for (v.attrs) |a| {
        if (a.name == "align") {
            g.align = attr_align(x, a);
        } else if (a.name == "section") {
            if (attr_string(x, a)) |s| g.section = s;
        } else if (a.name == "link_name") { // extern var 链接用的名字
            if (attr_string(x, a)) |s| {
                if (!v.is_extern) report(x, "S025", a.span, $"'@link_name' names a C variable: it goes on an 'extern var'");
                g.symbol = s;
            }
        } else if (a.name == "export") {
            if (attr_string(x, a)) |s| {
                g.is_export = true;
                g.symbol = s;
            }
        } else if (a.name == "deprecated") {
            _ = deprecation(x, a);
        } else {
            not_here(x, a, "a global variable");
        }
    }
}

// 库定义的属性只挂在类型、字段、枚举成员、联合变体、函数上（#attr 读得到的地方）；别处写的说清楚，内建的照旧
fn not_here(x: Ctx, a: ast.Attr, site: []const u8) void {
    if (!known_attr(a.name) and a.name != "allow") {
        if (attr_type(x, a)) |t| {
            if (t.data == .struct_) {
                report(x, "S025", a.span, $"a library-defined attribute like '@{a.name}' goes on a type, a field, an enum member, a union variant or a function, not on {site}");
                return;
            }
        }
    }
    other_attr(x.c, a, site);
}

// 默认值写的是 #src()：调用处补上调用处的位置
pub fn is_src_call(n: *ast.Node) bool {
    return n.data == .builtin_call and n.data.builtin_call.name == "src" and n.data.builtin_call.args.len == 0;
}

// 参数的默认值按运行时的参数排（编译期的参数在实例的绑定里、不传）
fn compact_defaults(x: Ctx, f: *ast.FnDecl, all: []?*hir.Expr) []?*hir.Expr {
    var out: List(?*hir.Expr) = .{};
    for (f.params, 0..) |p, i| {
        if (!compile_time_param(p)) out.push(x.al(), all[i]).!;
    }
    return out.to_owned_slice(x.al()).!;
}

// std.core.fmt.Interp：插值字符串的类型
pub fn is_interp(t: *Type) bool {
    const nd = t.named() orelse return false;
    return nd.name == "std.core.fmt.Interp";
}

// 全局变量；owner 不为空时是类型里的（符号名是 类型.名字）。只解析声明：初值不查，没写类型的不知道类型
fn resolve_global(x: Ctx, s: *Symbol, owner: ?*Type) void {
    const c = x.c;
    const v = s.decl.?.data.var_decl;
    const g = mem.create(c.al(), hir.Global).!;
    g.* = .{
        .name = v.name,
        .symbol = if (v.is_extern) v.name else symbol_name(c, v.name, owner),
        .span = v.name_span,
        .unit = c.unit,
        .is_mut = !v.is_const,
        .is_threadlocal = v.is_threadlocal,
        .is_extern = v.is_extern,
    };
    s.global = g;
    c.w.globals.push(c.w.a, g).!;
    code_index.index_decl(c, c.at(v.name_span), v.name, if (g.is_mut) .variable else .constant, g.is_mut);
    const t: ?*Type = if (v.ty) |tn| resolve_type(x, tn) else null;
    if (v.is_extern) { // extern var x: T;：C 里定义的，只声明
        if (t == null) report(x, "S006", v.name_span, $"an extern variable needs a type: 'extern var {v.name}: T;'");
        if (v.value) |val| report(x, "S002", val.span, $"an extern variable is defined in C; it has no value here");
        g.ty = t orelse x.error_t();
        global_attrs(x, g, v); // @link_name 这些
        return;
    }
    const val = v.value orelse {
        report(x, "S019", v.name_span, $"a global needs an initial value (write '= undefined' to leave it zeroed)");
        g.ty = t orelse x.error_t();
        return;
    };
    if (val.data == .undefined_lit) {
        if (t == null) report(x, "S006", val.span, $"'undefined' needs a type: write 'var x: T = undefined;'");
        g.ty = t orelse x.error_t();
        return;
    }
    if (x.c.w.opts.decls_only) {
        g.ty = t; // 只解析声明：初值不查，没写类型的不知道类型
        return;
    }
    global_attrs(x, g, v);
    if (global_init(x, g, v, val, t)) { // 要编译期求值的初值：那一步
        skip_range(x, s.decl.?.span);
        g.ty = t;
    }
}

// ---------------------------------------------------------------- 解析完声明的转储（同 C++ 的 dump_decls / C 接口 bs_decls）

const severity_names = [_][]const u8{ "error", "warning", "note", "hint" };

pub const DeclsDump = struct {
    text: []u8,
    todo: []bool, // 每个模块碰到了还没移植的写法没有：对照时跳过
};

// 装 path 的程序、每个模块收名字、解析声明，转储成 bs_decls 的写法；结果从 a 分配
pub fn decls_dump(a: mem.Allocator, path: []const u8) mem.Error!DeclsDump {
    var p = load.Program.init(a);
    defer p.deinit();
    if (!p.load(path)) return .{ .text = try mem.dupe(a, u8, "failed\n"), .todo = &.{} };
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tt = TypeTable.init(al);
    defer tt.deinit();
    var w = World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .decls_only = true } };
    w.setup();
    for (w.mods) |*m| collect_names(m);
    for (w.mods) |*m| resolve_decls(m);
    var out: List(u8) = .{};
    defer out.deinit(al);
    for (w.mods, 0..) |*m, i| {
        const prefix = p.units.items[i].prefix;
        try out.append_slice(al, try fmt.alloc_print(al, $"unit {i} {prefix}\n"));
        for (m.symbols.items) |*s| dump_symbol(al, &out, s);
    }
    for (w.diags.items) |d| { // 位置带模块的下标（u3）：对照时按模块跳过
        const sev = severity_names[d.severity as usize];
        try out.append_slice(al, try fmt.alloc_print(al, $"! {sev} {d.code} {where(al, d.span)} {d.message}\n"));
        for (d.notes.items) |n| try out.append_slice(al, try fmt.alloc_print(al, $"  note {where(al, n.span)} {n.message}\n"));
    }
    const skip = try mem.alloc(a, bool, w.mods.len);
    for (w.mods, 0..) |m, i| skip[i] = m.todo;
    return .{ .text = try mem.dupe(a, u8, out.items), .todo = skip };
}

fn where(a: mem.Allocator, s: Span) []const u8 {
    if (s.unit == no_unit) return fmt.alloc_print(a, $"u- {s.begin} {s.end}").!;
    return fmt.alloc_print(a, $"u{s.unit} {s.begin} {s.end}").!;
}

fn dump_symbol(a: mem.Allocator, out: *List(u8), s: *Symbol) void {
    switch (s.kind) {
        .type => {
            const shown: []const u8 = if (s.ty) |t| types.type_name(a, t) else "?";
            out.append_slice(a, fmt.alloc_print(a, $"  type {s.name} = {shown}\n").!).!;
            dump_named(a, out, s);
        },
        .fn_ => {
            if (s.generic) {
                out.append_slice(a, fmt.alloc_print(a, $"  fn {s.name} generic\n").!).!;
            } else {
                out.append_slice(a, fmt.alloc_print(a, $"  fn {s.name}: {sig_text(a, s.func)}\n").!).!;
            }
        },
        .global => {
            const kw = if (s.global != null and s.global.?.is_mut) "var" else "const";
            const ty: []const u8 = if (s.global != null and s.global.?.ty != null) types.type_name(a, s.global.?.ty.?) else "-";
            out.append_slice(a, fmt.alloc_print(a, $"  {kw} {s.name}: {ty}\n").!).!;
        },
        .alias => out.append_slice(a, fmt.alloc_print(a, $"  alias {s.name}{if (s.target != null) " ok" else " -"}\n").!).!,
        .ctor => out.append_slice(a, fmt.alloc_print(a, $"  ctor {s.name}\n").!).!,
        .module, .builtin_module => {}, // 收名字的转储里有
    }
}

fn sig_text(a: mem.Allocator, func: ?*hir.Function) []const u8 {
    const f = func orelse return "?";
    const t = f.ty orelse return "?";
    return types.type_name(a, t);
}

// 类型声明自己（不是别名、实例）：字段、标签和成员、变体、方法的签名（按名字排）
fn dump_named(a: mem.Allocator, out: *List(u8), s: *Symbol) void {
    const t = s.ty orelse return;
    const nd = t.named() orelse return;
    const d = s.decl orelse return;
    if (d.data != .var_decl or nd.decl != d.data.var_decl.value) return;
    switch (t.data) {
        .struct_ => |st| {
            for (st.fields.items) |f| out.append_slice(a, fmt.alloc_print(a, $"    field {f.name}: {types.type_name(a, f.ty)}\n").!).!;
        },
        .enum_ => |et| {
            const tag = if (et.tag) |tg| types.type_name(a, tg) else "?";
            out.append_slice(a, fmt.alloc_print(a, $"    tag {tag}{if (et.flags) " flags" else ""}\n").!).!;
            for (et.members.items) |m| out.append_slice(a, fmt.alloc_print(a, $"    member {m.name}\n").!).!;
        },
        .union_ => |ut| {
            for (ut.variants.items) |v| out.append_slice(a, fmt.alloc_print(a, $"    variant {v.name}: {types.type_name(a, v.payload)}\n").!).!;
        },
        else => {},
    }
    var ms: List([]const u8) = .{};
    defer ms.deinit(a);
    var it = nd.methods.iter();
    while (it.next()) |e| ms.push(a, fmt.alloc_print(a, $"    method {e.key}: {sig_text(a, e.value)}\n").!).!;
    ms.items.sort_by(less_text);
    for (ms.items) |m| out.append_slice(a, m).!;
}

fn less_text(l: *const []const u8, r: *const []const u8) bool {
    return mem.less(l.*, r.*);
}
