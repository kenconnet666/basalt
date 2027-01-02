//*
声明上的属性：函数的（@inline、@section、@target、显卡的 @kernel / @stage……）、全局变量的、类型的布局、成员的（@deprecated、
@also_called），库自己定义的当一个值求出来记着（#attr 读）。写错了、不该写在这里的在这里报。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.ascii;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .types;
import .whereabouts;
import ..load;
import basalt.platform.target as platform;
import basalt.platform.cpu_features.{cpu_feature_known};

/// 别名、distinct、接口上的属性：只有弃用、别处的叫法、@allow 有用；改一个类型自己样子的说该写在哪，别的照不该写在这的报
///（原来写什么都悄悄没人理，2027-01-01）
pub fn misplaced_attrs(x: Ctx, attrs: []const ast.Attr, what: []const u8) void {
    for a in attrs {
        switch (a.name) {
            "derive", "flags", "layout", "align" => report_in(
                x, "S025", a.span, $"'@{a.name}' goes on the struct, enum or union itself, not on {what}"
            ),
            "deprecated" => _ = deprecation(x, a),
            "also_called" => also_called(x, a),
            "instead" => written_instead(x, a),
            else => not_here(x, a, what)
        }
    }
}

// 类型声明上的属性（类型解析完、方法都登记了以后）：@layout、@align 的位置、@flags 的位置；@derive 和 GPU 的布局是那一步
//（@flags 在排成员时、结构体的 @align 在排字段时就用了）
pub fn apply_type_attrs(x: Ctx, t: *Type) void {
    const nd = t.named().!;
    var udas = List(*hir.Expr).init(x.al());
    for a in nd.attrs {
        if (a.name == "derive") {
            derive(x, t, a);
        } else if (a.name == "flags") {
            if (t.data != .enum_) report_in(x, "S025", nd.span, $"'@flags' applies to enums");
        } else if (a.name == "layout") {
            layout_attr(x, t, a);
        } else if (a.name == "deprecated") {
            // 用到时警告（S105）：那一步
        } else if (a.name == "also_called") {
            also_called(x, a);
        } else if (a.name == "instead") {
            written_instead(x, a);
        } else if (a.name == "align") {
            if (t.data != .struct_) report_in(x, "S025", a.span, $"'@align' on a type applies to structs");
        } else if (user_attr(x, a, "a type")) |v| {
            udas.push(v);
        }
    }
    nd.udas = udas.to_owned_slice();
}

// @layout(.std430 / .std140 / .scalar)：每个字段在我们这边内存里的样子要和 GPU 上的一样（不一样的报错、说改成什么），才能整块拷给 GPU
fn gpu_layout_attr(x: Ctx, t: *Type, rule: u8, at: ast.Span) void {
    const st = t.data.struct_;
    const name = if (rule == 1) "std430" else if (rule == 2) "std140" else "scalar";
    var aligned = st.align != 0;
    for f in st.fields.items { aligned = aligned or f.align != 0; }
    if (aligned) {
        report_in(
            x, "S025", at,
            $"'@layout(.{name})' places every field by the GPU's rules; '@align' doesn't apply to it or its fields"
        );
        return;
    }
    var ok = true;
    for f in st.fields.items {
        if (gpu_why(x, f.ty, rule, name)) |w| {
            report_in(x, "S002", f.span, $"'{f.name}' in a '@layout(.{name})' struct: {w}");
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
            if (v.rows == 0)
                return if (v.len <= 4 and v.elem.data != .bool_) null else "a GPU vector has 2 to 4 number lanes";
            const g = types.gpu_slot(t, rule);
            const here = types.type_size(&x.c.w.types.layout, t);
            if (g.size != here)
                return fmt.alloc_print(
                    x.al(),
                    $"the GPU pads each column of {x.name(t)} ({g.size} bytes there, {here} here): use 4 rows (#Matrix(4, …))"
                );
            return null;
        },
        .array => |a| {
            if (gpu_why(x, a.elem, rule, name)) |inner| return inner;
            const stride = types.gpu_slot(t, rule).size / #max(1, a.len);
            const here = types.type_size(&x.c.w.types.layout, a.elem);
            if (stride != here) {
                const hint = if (rule == 2) ": std140 pads array elements to 16 bytes, use an array of #Vector(4, …)"
                    else "";
                return fmt.alloc_print(
                    x.al(), $"the GPU puts the elements of {x.name(t)} every {stride} bytes ({here} here){hint}"
                );
            }
            return null;
        },
        .struct_ => |s| return if (s.gpu == rule) null
            else fmt.alloc_print(x.al(), $"a struct inside needs '@layout(.{name})' too"),
        else => return fmt.alloc_print(
            x.al(), $"{x.name(t)} can't go into a GPU buffer (numbers, vectors, matrices, arrays and structs of them)"
        ),
    }
}

// @layout(.packed)：按字节紧排（字段只收标量、数组和别的紧排的结构体；字段不能取地址，地址可能没对齐）；
// @layout(.std430 / .std140 / .scalar)：按 GPU 缓冲的规则排，那一步
fn layout_attr(x: Ctx, t: *Type, a: ast.Attr) void {
    const nd = t.named().!;
    const el: ?[]const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else null;
    const kind = el ?? "";
    if (kind != "packed" and kind != "std430" and kind != "std140" and kind != "scalar") {
        const as_c = kind in .{ "c", "C", "extern", "extern_", "sequential", "Sequential" }; // repr(C)、StructLayout
        const how = if (as_c) "a struct is laid out like C's already: drop '@layout'"
            else "'@layout' takes .packed (bytes without padding), .std430, .std140 or .scalar (laid out like a GPU buffer)";
        report_in(x, "S025", a.span, $"{how}");
        return;
    }
    if (t.data != .struct_ or container(t).packed) {
        const msg = if (t.data == .struct_) "a 'packed struct(…)' is laid out by bits already; '@layout' doesn't apply to it"
            else "'@layout' applies to structs";
        report_in(x, "S025", nd.span, $"{msg}");
        return;
    }
    if (kind != "packed") {
        gpu_layout_attr(x, t, if (kind == "std430") 1 else if (kind == "std140") 2 else 3, nd.span);
        return;
    }
    const st = t.data.struct_;
    var ok = true;
    var aligned = st.align != 0;
    for f in st.fields.items { aligned = aligned or f.align != 0; }
    if (aligned) {
        report_in(
            x, "S025", nd.span,
            $"'@layout(.packed)' packs bytes without padding; '@align' doesn't apply to it or its fields"
        );
        ok = false;
    }
    for f in st.fields.items {
        if (!byte_packable(f.ty)) {
            report_in(
                x, "S002", f.span,
                $"a '@layout(.packed)' struct's field is a number, bool, enum, pointer, array or another packed struct; '{f.name}' is {x.name(f.ty)}"
            );
            ok = false;
        }
    }
    st.byte_packed = ok;
}

// @align(64)：2 的幂，不对时报错给 0
pub fn attr_align(x: Ctx, a: ast.Attr) u32 {
    if (a.args.len == 1) { // 字面量，或者编译期算得出的（泛型里按实参：@align(#size_of(T))，原子按大小对齐）
        if (known_int(x, a.args[0], 0)) |v| {
            if (v >= 1 and v <= 65536 and v & (v - 1) == 0) return v as u32;
        }
    }
    report_in(
        x, "S025", a.span,
        $"'@align' takes a power of two from 1 to 65536 known at compile time: '@align(64)', '@align(#size_of(T))'"
    );
    return 0;
}

// 属性 @also_called("include", "populate")：只查写法，用在写错名字的提示和补全里（spelling.bsl 的 called）
pub fn also_called(x: Ctx, a: ast.Attr) void {
    var ok = a.args.len != 0;
    for arg in a.args { ok = ok and arg.data == .string_lit and arg.data.string_lit.len != 0; }
    if (!ok)
        report_in(
            x, "S025", a.span,
            $"'@also_called' takes the names other libraries give this: '@also_called(\"append\", \"add\")'"
        );
}

// 属性 @instead("where", "set", "db.from(T).where(…)")：最后一段是怎么写，前面的是这个类型上没有、别人会写的名字
fn written_instead(x: Ctx, a: ast.Attr) void {
    var ok = a.args.len >= 2;
    for arg in a.args { ok = ok and arg.data == .string_lit and arg.data.string_lit.len != 0; }
    if (!ok)
        report_in(
            x, "S025", a.span,
            $"'@instead' takes the names people look for here, then what to write: '@instead(\"where\", \"db.from(T).where(…)\")'"
        );
}

// 属性 @deprecated / @deprecated("改用 xxx") 的说明（没写的是空的）
pub fn deprecation(x: Ctx, a: ast.Attr) []const u8 {
    if (a.args.len == 0) return "";
    if (a.args.len == 1 and a.args[0].data == .string_lit) return a.args[0].data.string_lit;
    report_in(x, "S025", a.span, $"'@{a.name}' takes one string: '@{a.name}(\"…\")'");
    return "";
}

// 枚举成员的属性：@deprecated 和库定义的
const MemberAttrs = struct { dep: ?[]const u8 = null, udas: []*hir.Expr = &.{}, also: []const *ast.Node = &.{} };

pub fn member_attrs(x: Ctx, attrs: []ast.Attr, site: []const u8) MemberAttrs {
    var out = MemberAttrs{};
    var udas = List(*hir.Expr).init(x.al());
    for a in attrs {
        if (a.name == "deprecated") {
            out.dep = deprecation(x, a);
        } else if (a.name == "also_called") {
            also_called(x, a);
            out.also = a.args;
        } else if (user_attr(x, a, site)) |v| {
            udas.push(v);
        }
    }
    out.udas = udas.to_owned_slice();
    return out;
}

//*
库定义的属性（syntax.md 第 6 节，第十六批 ①；用户 2026-12-12 定照 D 的 UDA）：不是内建的属性名时按类型找，是结构体类型就是库定义的属性——
`@ui.Range(.{ .min = 0, .max = 100 })` 的值是 `ui.Range{ .min = 0, .max = 100 }`（编译期常量），没写参数是 `.{}`（各字段用默认值）。
挂在类型、字段、枚举成员、联合变体、函数上，#attr(x, T) / #attrs(x, T) 读。别处写的（全局变量、参数）、不是结构体类型的报 S025；
内建的属性写错了地方照旧报“不用在这”（other_attr）。返回属性的值（不是库定义的、报了错的是 null）
*//

pub fn user_attr(x: Ctx, a: ast.Attr, site: []const u8) ?*hir.Expr {
    if (known_attr(a.name) or a.name == "allow") {
        other_attr(x.c, a, site);
        return null;
    }
    if (renames_key(x, a)) return null;
    const t = attr_type(x, a);
    if (t == null) {
        const name = ast.Span{ .begin = a.span.begin + 1, .end = a.span.begin + 1 + a.name.len as u32 };
        if (!a.name.contains(".") and whereabouts.missing_import(x.c, x.c.at(name), a.name, "attribute")) return null;
        if (!said_as_doc(x.c, a))
            report_in(
                x, "S025", a.span,
                $"unknown attribute '@{a.name}' (a library-defined attribute is a struct type in scope)"
            );
        return null;
    }
    if (is_error(t)) return null;
    if (t.data != .struct_) {
        report_in(x, "S025", a.span, $"'@{a.name}' is {x.name(t)}: a library-defined attribute is a struct type");
        return null;
    }
    if (a.args.len > 1) {
        report_in(x, "S025", a.span, $"'@{a.name}' takes one value: '@{a.name}(.{{ … }})'");
        return null;
    }
    const arg = if (a.args.len == 1) only_field(x, t, a.args[0]) else empty_init_node(x, a.span);
    const e = ct_known(check_outside(x, arg, t));
    if (is_error(e.ty)) return null;
    if (!is_constant(e)) {
        report_in(x, "S019", arg.span, $"an attribute's value must be a compile-time constant");
        return null;
    }
    return e;
}

// 别的语言给键、列另起名字的属性（serde 的 rename、C# 的 JsonPropertyName、CsvHelper 的 Name）：这里字段叫什么，键就是什么。
// 说出那个字段该怎么写（不是一个单词的写在反引号里）；不是这种属性的是 false
fn renames_key(x: Ctx, a: ast.Attr) bool {
    const names = [_][]const u8{
        "Name", "name", "Rename", "rename", "Key", "key", "Field", "Column", "column", "Header", "Alias", "alias",
        "Property",
        "PropertyName", "JsonProperty", "SerializedName", "Tag", "As"
    };
    const at = a.name.index_of_byte('.') ?? return false;
    const what = a.name[at + 1 ..];
    if (!names[0..].contains(what)) return false;
    const s = lookup(x.c, a.name[0..at], x.c.at(a.span)) ?? return false;
    if (s.unit >= x.c.w.mods.len) return false;
    const m = &x.c.w.mods[s.unit];
    const of = [_][]const u8{
        "std.core.fmt.json", "std.core.fmt.csv", "std.core.fmt.toml", "std.core.fmt.yaml", "std.xlsx"
    };
    if (!of[0..].contains(m.src().prefix)) return false;
    if (what != "Column" and exports(m, what) != null) return false;
    const key = if (a.args.len == 1 and a.args[0].data is .string_lit t) t else "";
    const word = key.len != 0 and !ascii.is_digit(key[0]) and key.all(|c| => ascii.is_ident(c));
    const shown = if (key.len == 0) "content-type" else key;
    const wrote = if (word) shown else fmt.alloc_print(x.al(), $"`{shown}`");
    const part = if (m.src().prefix.ends_with("json")
        or m.src().prefix.ends_with("toml")
        or m.src().prefix.ends_with("yaml")) "key"
        else "column";
    report_in(
        x, "S025", a.span,
        $"there's no '@{a.name}': a field reads and writes the {part} of its own name, so name the field like the {part}, '{wrote}: …'{if (word) "" else " (a name that isn't a word goes in backticks)"}"
    );
    return true;
}

// @cli.Short('p')、@ui.Label("音量")：只有一个字段的属性，或者别的字段都有默认值的（@Pb(5)，2026-12-31），
// 字面量直接当那个字段的值（2026-12-28 自己定的），同写 .{ .key = 'p' }
fn only_field(x: Ctx, t: *Type, arg: *ast.Node) *ast.Node {
    switch (arg.data) {
        .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit, .enum_lit => {},
        else => return arg,
    }
    const fields = t.data.struct_.fields.items;
    const only = if (fields.len == 1) 0 else fields.index_where(|f| => f.default == null) ?? return arg;
    for f, i in fields, [0..) { if (i != only and f.default == null) return arg; }
    const items = mem.alloc(x.al(), ast.InitItem, 1);
    items[0] = .{ .name = fields[only].name, .value = arg };
    const n = mem.create(x.al(), ast.Node);
    n.* = .{ .span = arg.span, .data = .{ .anon_init = items } };
    return n;
}

// 属性名指的类型：名字一段段照类型的写法找（ui.Range 是 ui 这个模块里的 Range）；第一段找不到是 null（不认识的属性）
pub fn attr_type(x: Ctx, a: ast.Attr) ?*Type {
    var parts = a.name.split(".");
    const first = parts.next() ?? return null;
    if (lookup(x.c, first, x.c.at(a.span)) == null and member_here(x, first) == null) return null;
    // 每段是它自己的位置（@ 后面一个字起）：LSP 的引用按段记，@ui.Label 的 Label 跳到结构体、ui 跳到模块（以前都用整个 @ui.Label）
    var at = a.span.begin + 1;
    var n = node_at(x, .{ .begin = at, .end = at + first.len as u32 }, .{ .ident = first });
    at += first.len as u32;
    while (parts.next()) |p| {
        const ps = ast.Span{ .begin = at + 1, .end = at + 1 + p.len as u32 };
        n = node_at(x, .{ .begin = a.span.begin + 1, .end = ps.end }, .{ .field = .{
            .base = n,
            .name = p,
            .name_span = ps
        } });
        at = ps.end;
    }
    if (a.name == first) if (lookup(x.c, first, x.c.at(a.span)) is *Symbol s and s.kind == .module) { // @cli(…)
        report_in(x, "S018", a.span, $"'{first}' is a module: an attribute is a type in it, '@{first}.Name(…)'");
        return x.error_t();
    }
    return resolve_type(x, n);
}

pub fn has_attr(attrs: []ast.Attr, name: []const u8) bool {
    for a in attrs {
        if (a.name == name) return true;
    }
    return false;
}

// 一个字符串参数：@section(".x")；不是的报 S025
// 属性的一个字符串参数：字面的，或者编译期算得出的（@section(if (builtin.os == .macos) "__DATA,__mine" else ".mine")）
fn attr_string(x: Ctx, a: ast.Attr) ?[]const u8 {
    if (a.args.len != 1) {
        report_in(x, "S025", a.span, $"'@{a.name}' takes one string: '@{a.name}(\"…\")'");
        return null;
    }
    if (a.args[0].data == .string_lit) return a.args[0].data.string_lit;
    var b = Body{ .x };
    return ct_string(&b, a.args[0], fmt.alloc_print(x.al(), $"the argument of '@{a.name}'"));
}

// @section 的名字：Mach-O 的要写成“段,节”（LLVM 遇到别的写法直接 fatal error，整个编译器就没了：先在这里报）
fn attr_section(x: Ctx, a: ast.Attr) ?[]const u8 {
    const s = attr_string(x, a) ?? return null;
    if (x.c.w.opts.target.os == .macos and s.index_of(",") == null) {
        report_in(
            x, "S025", a.span,
            $"a Mach-O section is written 'segment,section' ('__DATA,__mine', '__TEXT,__mine'), not '{s}': pick it by target with '@section(if (builtin.os == .macos) \"__DATA,__mine\" else \".mine\")'"
        );
        return null;
    }
    return s;
}

// 函数声明上的属性
// @arena 标的是 mem.Allocator（字段、参数、函数返回的）
pub fn arena_goes_on(x: Ctx, at: ast.Span, t: *Type) bool {
    if (is_error(t) or t == mem_allocator(x.c.w)) return true;
    report_in(
        x, "S025", at,
        $"'@arena' goes on a mem.Allocator whose memory is all released together (or on a 'deinit' that only frees memory), found {x.name(t)}"
    );
    return false;
}

pub fn fn_attrs(x: Ctx, func: *hir.Function, f: *ast.FnDecl) void {
    var udas = List(*hir.Expr).init(x.al());
    for a in f.attrs {
        const el: ?[]const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else null;
        const n = a.name;
        if (func.is_extern and n in .{
            "inline", "unchecked", "target", "float_mode", "section", "naked", "export", "interrupt"
        }) {
            report_in(
                x, "S025", a.span, $"'@{n}' is about a function's body, and '{f.name}' has none here: it's 'extern'"
            );
            continue;
        }
        if (n == "inline") {
            if (el != null and el == "always") {
                func.inline_always = true;
            } else if (el != null and el == "never") {
                func.inline_never = true;
            } else {
                report_in(x, "S025", a.span, $"'@inline' takes .always or .never");
            }
        } else if (n == "arena") { // 返回区的分配器；deinit 上的：只放内存（regions.bsl）
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@arena' takes no arguments");
            if (f.name != "deinit") _ = arena_goes_on(x, a.span, func.ty.!.data.function.ret);
        } else if (n == "releases") {
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@releases' takes no arguments");
            func.releases = true;
        } else if (n == "finishes") { // 写过以后、离开以前要调的（unfinished.bsl）
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@finishes' takes no arguments");
        } else if (n == "runs_later") {
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@runs_later' takes no arguments");
            func.runs_later = true;
        } else if (n == "keeps") {
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@keeps' takes no arguments");
            func.keeps = true;
        } else if (n == "until_next_call") {
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@until_next_call' takes no arguments");
            func.until_next_call = true;
        } else if (n == "discardable") {
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@discardable' takes no arguments");
            if (func.ty.!.data.function.ret.data == .void_)
                report_in(
                    x, "S025", a.span,
                    $"'@discardable' says the result may be left unused, but '{f.name}' returns nothing"
                );
        } else if (n == "cold" or n == "hot") {
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@{n}' takes no arguments");
            if (n == "cold") func.cold = true else func.hot = true;
        } else if (n == "unchecked") {
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@unchecked' takes no arguments");
            func.unchecked = true;
        } else if (n == "link_name") { // extern fn 链接用的名字
            if (attr_string(x, a)) |s| {
                if (!func.is_extern)
                    report_in(x, "S025", a.span, $"'@link_name' names a C function: it goes on an 'extern fn'");
                func.symbol = s;
            }
        } else if (n == "wasm_import") { // wasm 的导入：从哪个模块、叫什么（LLVM 的 wasm-import-module / wasm-import-name）
            const ok = a.args.len == 2 and a.args[0].data == .string_lit and a.args[1].data == .string_lit;
            if (!ok) {
                report_in(
                    x, "S025", a.span,
                    $"'@wasm_import' takes the module and the name: '@wasm_import(\"wasi_snapshot_preview1\", \"fd_write\")'"
                );
            } else if (!func.is_extern) {
                report_in(
                    x, "S025", a.span,
                    $"'@wasm_import' names a function the WebAssembly host gives: it goes on an 'extern fn'"
                );
            } else {
                func.wasm_module = a.args[0].data.string_lit;
                func.wasm_name = a.args[1].data.string_lit;
            }
        } else if (n == "export") { // 给 C 调：外部名字就是它（同 export fn）
            if (attr_string(x, a)) |s| {
                func.is_export = true;
                func.symbol = s;
            }
        } else if (n == "section") {
            if (attr_section(x, a)) |s| func.section = s;
        } else if (n == "naked") { // @naked（syntax.md 第 19.3 节）：没有序言、尾声；体只能是 #asm（check_body 查），参数、返回值由汇编按约定自己处理
            if (a.args.len != 0) report_in(x, "S025", a.span, $"'@naked' takes no arguments");
            func.naked = true;
            func.inline_never = true; // 贴进别处就没有“裸”了（同 clang：naked 带 noinline）
        } else if (n == "interrupt") { // @interrupt(.SysTick)（syntax.md 第 19.3 节）：导出成异常的名字，链接脚本里它代替默认的处理
            const name: []const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit
                else "";
            if (!platform.cortex_m_exceptions[0..].contains(name)
                    and (name.len == 0 or !x.c.w.prog.interrupts.items.contains(name))) {
                report_in(
                    x, "S025", a.span,
                    $"'@interrupt' takes the exception's name (.SysTick, .PendSV, .SVCall, .HardFault, .NonMaskableInt, .MemoryManagement, .BusFault, .UsageFault, .SecureFault, .DebugMonitor) or one of the chip's interrupts listed in package.jsonc's \"interrupts\""
                );
            } else if (f.params.len != 0) {
                report_in(x, "S025", a.span, $"an '@interrupt' handler takes no parameters (the hardware calls it)");
            } else {
                func.is_export = true;
                func.symbol = name;
            }
        } else if (n == "target" and a.args.len == 1 and a.args[0].data == .anon_init) { // @target(.{ "avx512f", "avx2,fma" })：多版本
            const items = a.args[0].data.anon_init;
            var versions: RawList([]const []const u8) = .{};
            for item in items {
                if (item.name.len != 0) {
                    report_in(
                        x, "S025", item.name_span,
                        $"'@target(.{{ … }})' lists the versions' CPU features as strings: .{{ \"avx512f\", \"avx2,fma\" }}"
                    );
                    continue;
                }
                const v = item.value;
                var b = Body{ .x };
                const text = ct_string(&b, v, "a version's CPU features") ?? continue;
                var checks = List([]const u8).init(x.al());
                var it = text.split(",");
                while (it.next()) |part| {
                    const feat = part.trim();
                    if (feat.len == 0) continue;
                    if (!cpu_feature_known(x.c.w.opts.target.arch, feat)) {
                        report_in(
                            x, "S002", v.span,
                            $"'{feat}' isn't a CPU feature the version's check (#cpu_supports) knows on {x.c.w.opts.target.name()} (x86: avx2, fma, bmi2, avx512f …; aarch64: dotprod, sve2, i8mm …)"
                        );
                    } else {
                        checks.push(feat);
                    }
                }
                if (checks.items.len != 0) versions.push(x.al(), checks.to_owned_slice());
            }
            if (items.len == 0) report_in(x, "S025", a.span, $"'@target(.{{ … }})' needs at least one version");
            func.version_checks = versions.to_owned_slice(x.al());
        } else if (n == "target") { // @target("avx512f,bmi2") → "+avx512f,+bmi2"
            if (attr_string(x, a)) |s| {
                var out = List(u8).init(x.al());
                var it = s.split(",");
                while (it.next()) |part| {
                    const feat = part.trim();
                    if (feat.len == 0) continue;
                    out.append_slice(if (out.items.len == 0) "+" else ",+");
                    out.append_slice(feat);
                }
                func.target_features = out.to_owned_slice();
            }
        } else if (n == "float_mode") {
            if (el != null and (el == "fast" or el == "strict")) {
                func.fast_math = el == "fast";
            } else if (el == null and a.args.len == 1 and a.args[0].data == .anon_init) {
                x.c.unsupported(x.c.at(a.span), "'@float_mode' takes .fast or .strict, not a set of flags");
            } else {
                report_in(x, "S025", a.span, $"'@float_mode' takes .fast or .strict");
            }
        } else if (n == "deprecated") {
            _ = deprecation(x, a); // 用到时警告 S105（lints.bsl）；这里查写法
        } else if (n == "also_called") {
            also_called(x, a);
        } else if (n == "instead") {
            if (is_type_kw(f.ret)) written_instead(x, a)
            else report_in(x, "S025", a.span, $"'@instead' applies to types, and to functions that make one");
        } else if (n == "kernel") {
            kernel_attr(x, func, f, a);
        } else if (n == "vertex" or n == "fragment") {
            stage_attr(x, func, f, a, if (n == "vertex") 1 else 2);
        } else if (user_attr(x, a, "a function")) |v| {
            udas.push(v);
        }
    }
    func.udas = udas.to_owned_slice();
}

// 函数上能写的内建属性（fn_attributes 里一个个处理的）
const on_functions = [_][]const u8{
    "allow", "arena", "inline", "cold", "hot", "export", "section", "deprecated", "unchecked", "releases", "finishes",
    "runs_later",
    "keeps", "until_next_call", "discardable", "also_called", "instead", "target", "float_mode", "kernel", "vertex",
    "fragment", "interrupt", "naked", "wasm_import", "link_name"
};

/// 泛型的函数、泛型类型的方法：属性要等造实例才一个个处理，没人用过的就一直没人看。名字对不对、能不能写在函数上先在模板上查
///（参数对不对照旧等实例）。own：函数自己是泛型的（不是它那个类型）
pub fn template_attrs(x: Ctx, f: *ast.FnDecl, own: bool) void {
    if (f.attrs.len == 0 or !x.c.w.attrs_seen.put(x.c.w.a, f)) return;
    for a in f.attrs {
        if (own and a.name in .{ "export", "interrupt", "kernel", "vertex", "fragment", "wasm_import", "link_name" }) {
            report_in(
                x, "S025", a.span,
                $"'@{a.name}' names one function, and '{f.name}' is generic (one for every set of types): put it on a plain 'fn' that calls this one"
            );
        } else if (a.name in .{ "derive", "flags", "layout", "align" } and is_type_kw(f.ret)) {
            report_in( // @derive(.eq) pub fn Matrix(…) type { return struct { … }; }
                x, "S025", a.span,
                $"'@{a.name}' goes on a type, and this is a function: a generic type of its own is declared '@{a.name}(…) const {f.name}(…) = struct {{ … }};'"
            );
        } else if (known_attr(a.name) and !on_functions[0..].contains(a.name)) {
            not_here(x, a, "a function");
        } else if (!known_attr(a.name) and !on_functions[0..].contains(a.name) and attr_type(x, a) == null) {
            other_attr(x.c, a, "a function");
        }
    }
}

// 宿主 import 了计算核、着色器自己那个包里的文件（两边共用的结构体、算式写在那里）：入口、@shared、资源变量只登记，体不当宿主的代码查
pub fn in_gpu_package(x: Ctx) bool {
    const own = load.package_target(x.al(), x.c.src().key) ?? return false;
    return own.is_gpu();
}

// @kernel(x)、@kernel(x, y)、@kernel(x, y, z)：GPU 的入口和工作组的大小（syntax.md 第 19.2 节）——只在 GPU 的目标、pub；
// 参数是缓冲（描述符集 0 的绑定，按缓冲的先后）或者 push constant：32 / 64 位的数、它们的向量、@layout(.std430) 的结构体，
// 按先后各按自己的对齐排，一共不过 128 字节
fn kernel_attr(x: Ctx, func: *hir.Function, f: *ast.FnDecl, a: ast.Attr) void {
    if (!x.c.w.opts.target.is_gpu()) {
        if (in_gpu_package(x)) {
            func.on_gpu = true;
            return;
        }
        report_in(
            x, "S025", a.span,
            $"'@kernel' is an entry point of a GPU module: a folder of its own whose package.jsonc says \"target\": \"spirv-vulkan\"; the program loads it with '#gpu_module(\"kernels/x.bsl\")' (built on its own: --target=spirv-vulkan)"
        );
        return;
    }
    if (a.args.len == 0 or a.args.len > 3) {
        report_in(
            x, "S025", a.span,
            $"'@kernel' takes the workgroup size, one to three numbers: '@kernel(64)', '@kernel(8, 8)'"
        );
        return;
    }
    var sizes = [3]u32{ 1, 1, 1 };
    for d, i in a.args, [0..) {
        const r = const_int_of(x, d, x.tt().int_t(32, false, false));
        const v = r.v;
        if (v == null) {
            if (!r.failed) report_in(x, "S019", d.span, $"the workgroup size must be a compile-time constant");
            return;
        }
        if (v < 1 or v > 1024) {
            report_in(x, "S007", d.span, $"a workgroup dimension is from 1 to 1024");
            return;
        }
        sizes[i] = v as u32;
    }
    if (!f.is_pub) report_in(x, "S025", f.name_span, $"a kernel is pub (the host loads it by name)");
    const sig = func.ty.!.data.function;
    var push: u64 = 0;
    for p, i in sig.params, [0..) {
        const at = if (i < f.params.len) f.params[i].span else f.name_span;
        if (p.data == .gpu_buffer) {
            if (p.data.gpu_buffer.uniform) {
                const of = x.name(p.data.gpu_buffer.elem);
                report_in(
                    x, "S025", at,
                    $"a kernel takes a block of settings as a plain parameter, '{f.params[i].name}: {of}' (a push constant): gpu.Uniform is for @vertex / @fragment, in a module variable"
                );
            }
            continue;
        }
        const .{ size, align } = push_room(x, p) ?? {
            const loose = p.data is .struct_ s and s.gpu == 0;
            report_in(
                x, "S025", at,
                if (loose) $"a struct goes to a kernel byte for byte: write '@layout(.std430)' in front of {x.name(p)}"
                else $"a kernel parameter is a gpu.Buffer / gpu.RwBuffer, or a push constant: a 32- or 64-bit number, a vector of them, a '@layout(.std430)' struct, not {x.name(p)}"
            );
            continue;
        };
        push = push.next_multiple_of(align) + size;
    }
    if (push > 128)
        report_in(
            x, "S025", f.name_span,
            $"a kernel's push constants take at most 128 bytes (Vulkan's guaranteed minimum), these take {push}: put the big ones in a gpu.Buffer"
        );
    if (sig.ret.data != .void_)
        report_in(x, "S025", f.name_span, $"a kernel returns void (results go into a gpu.RwBuffer)");
    func.kernel = sizes;
}

// @vertex / @fragment：图形着色器的入口（syntax.md 第 19.2 节）。参数是这个阶段的输入（顶点输入、插值来的输入），位置按先后（0、1……）；
// 返回值是输出（一个标量 / 向量，或者字段都是标量 / 向量的结构体），位置也按先后；@vertex 的位置用 #gpu_set_position(v)（gpu.position）写
fn stage_attr(x: Ctx, func: *hir.Function, f: *ast.FnDecl, a: ast.Attr, stage: u8) void {
    if (!x.c.w.opts.target.is_gpu()) {
        if (in_gpu_package(x)) {
            func.on_gpu = true;
            return;
        }
        report_in(
            x, "S025", a.span,
            $"'@{a.name}' is an entry point of a GPU module: a folder of its own whose package.jsonc says \"target\": \"spirv-vulkan\"; the program loads it with '#gpu_module(\"shaders/x.bsl\")' (built on its own: --target=spirv-vulkan)"
        );
        return;
    }
    if (a.args.len != 0) {
        report_in(x, "S025", a.span, $"'@{a.name}' takes no arguments");
        return;
    }
    if (!f.is_pub) report_in(x, "S025", f.name_span, $"a shader entry is pub (the host loads it by name)");
    const sig = func.ty.!.data.function;
    for p, i in sig.params, [0..) {
        const at = if (i < f.params.len) f.params[i].span else f.name_span;
        if (!shader_io_ok(p))
            report_in(x, "S025", at, $"a shader input is a number or a vector of numbers (32-bit), not {x.name(p)}");
    }
    const ret = sig.ret;
    if (ret.data == .struct_) {
        for fd in ret.data.struct_.fields.items {
            if (!shader_io_ok(fd.ty))
                report_in(
                    x, "S025", f.name_span,
                    $"a shader output struct has numbers and vectors of numbers (32-bit) as fields, not {x.name(fd.ty)}"
                );
        }
    } else if (ret.data != .void_ and !shader_io_ok(ret)) {
        report_in(
            x, "S025", f.name_span,
            $"a shader returns void, a number or vector of numbers, or a struct of those, not {x.name(ret)}"
        );
    }
    func.stage = stage;
}

/// 整个模块查完以后：片元函数的参数照先后接顶点函数的输出，名字不看。名字一个个都对得上、先后没有一个顶点函数对得上的，是在
/// 中间添了一样、这边没跟着改：编得过，读到的是别的东西（2027-01-02：加了个 corner，深度那趟把它当 uv 读，眼睛全黑）
pub fn check_stages(w: *World) void {
    if (!w.opts.target.is_gpu()) return;
    for f in w.functions.items {
        if (f.stage != 2 or f.decl.params.len == 0) continue;
        var wrong: ?.{ usize, *hir.Function } = null; // 第几个接错了，照哪个顶点函数看
        var fits = false;
        for v in w.functions.items {
            if (v.stage != 1 or fits) continue;
            const out = v.ty.!.data.function.ret;
            if (out.data != .struct_) continue;
            const fields = out.data.struct_.fields.items;
            var at: ?usize = null;
            var known = true;
            for p, i in f.decl.params, [0..) {
                const name = plain_name(p.name);
                if (!fields.any(|x| => plain_name(x.name) == name)) { known = false; break; }
                if (at == null and (i >= fields.len or plain_name(fields[i].name) != name)) at = i;
            }
            if (!known) continue;
            if (at) |i| wrong = .{ i, v } else fits = true;
        }
        if (fits) continue;
        const .{ i, v } = wrong ?? continue;
        const fields = v.ty.!.data.function.ret.data.struct_.fields.items;
        const name = plain_name(f.decl.params[i].name);
        const own = fields.index_where(|x| => plain_name(x.name) == name) ?? continue;
        const got = if (i < fields.len) fmt.alloc_print(w.a, $"'{fields[i].name}' of '{v.decl.name}'") else "nothing";
        const c = &w.mods[f.unit];
        c.err("S025", c.at(f.decl.params[i].span), fmt.alloc_print(
            w.a,
            $"'{f.decl.params[i].name}' gets {got}: a fragment shader takes what the vertex shader gives in order, not by name ('{name}' is number {own + 1} there, and number {i + 1} here)"
        ));
        c.note(w.mods[v.unit].at(v.decl.name_span), fmt.alloc_print(w.a, $"what '{v.decl.name}' gives"));
        if (w.last) |k| w.diags.items[k].whole = true;
    }
}

fn plain_name(name: []const u8) []const u8 { return name.strip_prefix("_") ?? name; }

fn shader_io_ok(t: *Type) bool {
    if (t.data == .vector) return t.data.vector.rows == 0 and shader_io_ok(t.data.vector.elem);
    const size = push_size(t) ?? return false;
    return size == 4;
}

// 计算核的 push constant 占几个字节、按几对齐：同宿主那边的 #size_of、#align_of；不能当 push constant 的给 null
fn push_room(x: Ctx, t: *Type) ?.{ u64, u64 } {
    const ok = switch (t.data) {
        .vector => |v| v.rows == 0 and push_size(v.elem) != null,
        .struct_ => |s| s.gpu != 0,
        else => push_size(t) != null,
    };
    if (!ok) return null;
    const lay = &x.c.w.types.layout;
    return .{ types.type_size(lay, t), types.type_align(lay, t) };
}

// 计算核的数参数（push constant）一个占几个字节：32 / 64 位的整数和浮点；别的不行
pub fn push_size(t: *Type) ?u64 {
    const bits: u32 = if (t.is_int()) t.data.int.bits else if (t.is_float()) t.data.float.bits() else return null;
    return if (bits == 32 or bits == 64) (bits / 8) as u64 else null;
}

// 全局变量的属性
pub fn global_attrs(x: Ctx, g: *hir.Global, v: *ast.VarDecl) void {
    for a in v.attrs {
        if (a.name == "shared") { // @shared var tile: [64]f32;：GPU 的工作组共享内存
            if (!x.c.w.opts.target.is_gpu()) {
                if (!in_gpu_package(x)) report_in(
                    x, "S025", a.span,
                    $"'@shared' is workgroup memory of a GPU module: a folder of its own whose package.jsonc says \"target\": \"spirv-vulkan\" (built on its own: --target=spirv-vulkan)"
                );
            } else if (v.is_const or v.is_extern) {
                report_in(x, "S025", a.span, $"'@shared' goes on a module 'var' (each workgroup has its own)");
            } else {
                g.shared = true;
            }
        } else if (a.name == "group" or a.name == "binding") { // @group(0) @binding(1) var camera: gpu.Uniform(Camera);：着色器的资源
            if (!x.c.w.opts.target.is_gpu()) {
                if (!in_gpu_package(x)) report_in(
                    x, "S025", a.span,
                    $"'@{a.name}' places a shader resource (a GPU module: build it with --target=spirv-vulkan or wgsl-webgpu)"
                );
            } else if (a.args.len != 1 or known_int(x, a.args[0], 0) == null) {
                report_in(x, "S025", a.span, $"'@{a.name}' takes a number: '@{a.name}(0)'");
            } else {
                const n = known_int(x, a.args[0], 0).! as u32;
                var at = g.binding ?? .{ 0, 0 };
                if (a.name == "group") at[0] = n else at[1] = n;
                g.binding = at;
                if (a.name == "group") g.has_group = true else g.has_binding = true;
            }
        } else if (a.name == "align") {
            g.align = attr_align(x, a);
        } else if (a.name == "section") {
            if (attr_section(x, a)) |s| g.section = s;
        } else if (a.name == "link_name") { // extern var 链接用的名字
            if (attr_string(x, a)) |s| {
                if (!v.is_extern)
                    report_in(x, "S025", a.span, $"'@link_name' names a C variable: it goes on an 'extern var'");
                g.symbol = s;
            }
        } else if (a.name == "export") {
            if (attr_string(x, a)) |s| {
                g.is_export = true;
                g.symbol = s;
            }
        } else if (a.name == "deprecated") {
            _ = deprecation(x, a);
        } else if (a.name == "also_called") { // 图标改过名字：lucide.circle_alert 现在叫别的
            also_called(x, a);
        } else {
            not_here(x, a, "a global variable");
        }
    }
}
