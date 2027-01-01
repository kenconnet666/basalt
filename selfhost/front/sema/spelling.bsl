//*
拼错了的名字：报“不认识这个名字 / 没有这个字段”时给出最像的那个（did you mean）和一键改法。
最像怎么算在 std.core.text.nearest（照 rustc、TypeScript 的界限；只差下划线和大小写的算同一个：startsWith 是 starts_with）。
拼写上没有像的，再看是不是别的语言里的叫法（append 之于 push，下面的 same_meaning；同 rustc 的 rustc_confusables）。
单独写的名字先看是不是别的语言的类型名和字面量（int、string、nil、this，下面的 elsewhere）：这些不靠拼写像不像。
候选的范围同查名字（resolve.lookup）、取成员（code_index.probe_type）的，但只看名字、不解析声明：
报错的路上不再惹出别的错。
*//

import std.core.fmt;
import std.core.collections.{HashMap, RawList};
import std.core.text.{Nearest, same_loosely, same_words, ascii};
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.syntax.zig;
import ..load;
import .types.{InterfaceInfo, Type};
import .checker;
import .hir;
import .checker.{Edit, Span, Checker, Symbol};
import .resolve;
import .lookup;
import .ifaces;
import .body.{Body};
import .from_zig;
import .reflect;
import .calls;
import .query_chain;
import .query_sql;
import .types;

/// 单独写的名字：局部变量（连 lambda 外层的）、泛型绑定、所在类型里的成员和函数、这个模块的声明和 import、
/// 同文件夹别的文件 pub 的、index.bsl 的 auto import、import x.* 带进来的、内建类型。
/// types_only：写类型的位置，只给能当类型的。没有像的给 ""
pub fn of_name(x: resolve.Ctx, scope: ?*const Body, name: []const u8, types_only: bool) []const u8 {
    if (name == "String" and grows_text(x.c.src().text)) return "text.String";
    for pair in elsewhere[0..if (types_only) elsewhere_types else elsewhere.len] {
        if (pair[0] == name) return pair[1];
    }
    var n = near(name);
    const c = x.c;
    if (!types_only) {
        for word in ([_][]const u8{ "null", "true", "false", "undefined" }) { n.offer(word); } // 拼错的字面量：nul、flase

        var body = scope;
        while (body) |b| {
            var i = b.names.items.len;
            while (i > 0) {
                i -= 1;
                if (!b.names.items[i].local.hidden) n.offer(b.names.items[i].name);
            }
            body = b.parent;
        }
    }
    if (x.env) |env| {
        for *e in env.items {
            if (!types_only or e.value == .ty) n.offer(e.key);
        }
    }
    var owner = x.owner;
    while (owner) |t| {
        const nd = t.named() ?? break;
        for *m in nd.members.items { offer_symbol(&n, m.name, m, types_only); }
        if (!types_only) {
            var it = nd.methods.iter();
            while (it.next()) |e| offer_plain(&n, e.key);
            var gi = nd.generic_fns.iter();
            while (gi.next()) |e| offer_plain(&n, e.key);
        }
        owner = nd.outer;
    }
    offer_table(&n, c, &c.syms, false, false, types_only);
    const u = c.src();
    for s in u.siblings.items {
        if (s != checker.no_unit) offer_table(&n, &c.w.mods[s], &c.w.mods[s].syms, true, true, types_only);
    }
    for idx in u.index_chain.items {
        offer_table(&n, &c.w.mods[idx], &c.w.mods[idx].auto_syms, false, false, types_only);
    }
    for g in c.globs.items { offer_exports(&n, c.w, g.unit, types_only); }
    for t in builtin_types { n.offer(t); }
    return n.pick();
}

// 这份源码里的 String 是能长的那种（Rust 的、C++ 的 std::string）：新建一个、按指针传进去往后接。只拿来读的（Java、Swift 的参数）是 []const u8
fn grows_text(src: []const u8) bool {
    for w in [_][]const u8{
        "*String", "String = .", "String.new(", "String.init(", "String.from(", "String.with_capacity(", "String{"
    } {
        if (src.contains(w)) return true;
    }
    return false;
}

// 只拿来读的 String（Java、Swift 的）是 []const u8：不往 std.core.text 的 String 上引
fn read_only_string(c: *Checker, name: []const u8) bool {
    return name == "String" and !grows_text(c.src().text);
}

// 别的语言的类型名、字面量在这里叫什么（名字正是左边的才算；前 elsewhere_types 项是类型）。
// 前 elsewhere_same 项（类型名，null / true / false 的别的叫法）换过去意思不变：改法是确定的，basalt fix 直接套；
// 后面的（this、print）要看上下文，只当猜测
const elsewhere_types = 38;
const elsewhere_same = 47;
const elsewhere = [_][2][]const u8{
    .{ "int", "i32" }, .{ "uint", "u32" }, .{ "long", "i64" }, .{ "ulong", "u64" }, .{ "short", "i16" },
    .{ "ushort", "u16" }, .{ "float", "f32" }, .{ "double", "f64" }, .{ "char", "u8" }, .{ "byte", "u8" },
    .{ "sbyte", "i8" }, .{ "boolean", "bool" }, .{ "Bool", "bool" }, .{ "size_t", "usize" }, .{ "ssize_t", "isize" },
    .{ "int8_t", "i8" }, .{ "int16_t", "i16" }, .{ "int32_t", "i32" }, .{ "int64_t", "i64" }, .{ "uint8_t", "u8" },
    .{ "uint16_t", "u16" }, .{ "uint32_t", "u32" }, .{ "uint64_t", "u64" }, .{ "string", "[]const u8" },
    .{ "float64", "f64" }, .{ "float32", "f32" }, .{ "int8", "i8" }, .{ "int16", "i16" }, .{ "int32", "i32" },
    .{ "int64", "i64" }, .{ "uint8", "u8" }, .{ "uint16", "u16" }, .{ "uint32", "u32" }, .{ "uint64", "u64" },
    .{ "String", "[]const u8" }, .{ "str", "[]const u8" }, .{ "Void", "void" }, .{ "number", "f64" },
    .{ "nil", "null" }, .{ "None", "null" }, .{ "nullptr", "null" }, .{ "NULL", "null" }, .{ "Nil", "null" },
    .{ "True", "true" }, .{ "False", "false" }, .{ "TRUE", "true" }, .{ "FALSE", "false" }, .{ "this", "self" },
    .{ "print", "io.print" }, .{ "println", "io.println" }, .{ "printf", "io.println" }, .{ "puts", "io.println" },
};

// 别的语言里带实参的类型（Option<T> 的尖括号换成圆括号以后是 Option(T)）和“什么都能装”的类型在这里怎么写。
// to 里的 {0}、{1} 是第几个实参；to 不空、实参个数是 args 时带改法（整个类型换掉）
const TypeElsewhere = struct { names: []const []const u8, how: []const u8, to: []const u8 = "", args: usize = 0 };
const types_elsewhere = [_]TypeElsewhere{
    .{
        .names = &.{ "comptime_int", "comptime_float" },
        .how = "a number worked out while compiling has an ordinary type: 'usize' for a count or an index, 'i64', 'f64' (a literal or a 'const n = 4' that has none fits where it's used)"
    },
    .{
        .names = &.{"anytype"}, // Zig 的；any、auto 这些下面另有说法
        .how = "a parameter of any type names its type where it's first used, with a '$': 'x: $T' (later just 'T')",
        .to = "",
        .args = 0
    },
    .{
        .names = &.{ "Decimal", "decimal", "BigDecimal", "Decimal128", "Numeric", "Money" },
        .how = "decimal numbers are types of the language: 'd64' (16 digits), 'd128' (36 digits), 'const price: d64 = 12.34;'; + - * / and $\"{x:.2}\" work on them as they are",
        .to = "d128",
        .args = 0
    },
    .{
        .names = &.{ "Option", "Optional", "Maybe", "Nullable" },
        .how = "an optional is written '?T'",
        .to = "?{0}",
        .args = 1
    },
    .{
        .names = &.{ "Vec", "ArrayList", "vector", "Array", "list" },
        .how = "a list that grows is 'List(T)' (std.core.collections); a view of values is a slice, '[]T'",
        .to = "List({0})",
        .args = 1
    },
    .{
        .names = &.{ "Map", "Dictionary", "Dict", "dict", "unordered_map" },
        .how = "a map is 'HashMap(K, V)' (std.core.collections)",
        .to = "HashMap({0}, {1})",
        .args = 2
    },
    .{
        .names = &.{ "BTreeMap", "TreeMap", "OrderedMap", "SortedDictionary", "SortedList", "BTree", "SkipList" },
        .how = "a map kept in the order of its keys is 'SortedMap(K, V)' (std.core.collections)",
        .to = "SortedMap({0}, {1})",
        .args = 2
    },
    .{
        .names = &.{ "BTreeSet", "TreeSet" },
        .how = "a set kept in order is 'SortedSet(K)' (std.core.collections)",
        .to = "SortedSet({0})",
        .args = 1
    },
    .{
        .names = &.{ "StringMap", "StringHashMap", "StringArrayHashMap", "StringDictionary" },
        .how = "a map keyed by text is 'HashMap([]const u8, V)' (std.core.collections); the texts stay where they are, so they have to outlive it",
        .to = "HashMap([]const u8, {0})",
        .args = 1
    },
    .{
        .names = &.{ "HashSet", "unordered_set" },
        .how = "a set is 'Set(T)' (std.core.collections)",
        .to = "Set({0})",
        .args = 1
    },
    .{
        .names = &.{ "Slice", "Span", "span" },
        .how = "a view of values is a slice, '[]T' ('[]const T' to only read)",
        .to = "[]{0}",
        .args = 1
    },
    .{
        .names = &.{ "Rc", "Arc", "shared_ptr", "SharedPtr" },
        .how = "a value several places hold on to, freed by the last one, is 'mem.Shared(T)' (import std.core.mem): 'mem.Shared(T).init(a, x)', one more with 'p.share()', each ends with 'p.deinit()'",
        .to = "mem.Shared({0})",
        .args = 1
    },
    .{
        .names = &.{ "Box", "unique_ptr" },
        .how = "a pointer is written '*T'; what it points to is allocated and freed by hand ('mem.create(a, T)', 'mem.destroy(a, p)')"
    },
    .{
        .names = &.{ "Order", "Ordering", "strong_ordering", "Comparator" },
        .how = "nothing gives back which of three it is: a comparison is 'fn less(a: *const T, b: *const T) bool', true when 'a' goes first"
    },
    .{
        .names = &.{ "Thread", "JoinHandle", "pthread_t", "jthread" },
        .how = "a thread is started with 'thread.spawn(a, .{}, f, .{ args })' (import std.thread); what comes back is a 'thread.Thread(R)', R being what f returns"
    },
    .{
        .names = &.{
            "CondVar", "Condvar", "Cond", "ConditionVariable", "condition_variable", "ResetEvent", "pthread_cond_t"
        },
        .how = "it's 'Condition' (import std.thread.sync.{Condition}): 'c.wait(&held)' with the guard of the lock, 'c.signal()' wakes one, 'c.broadcast()' all",
        .to = "Condition",
        .args = 0
    },
    .{
        .names = &.{
            "AtomicInteger", "AtomicLong", "AtomicBoolean", "AtomicI32", "AtomicU32", "AtomicI64", "AtomicU64",
            "AtomicUsize", "AtomicBool"
        },
        .how = "it's 'Atomic(T)' (import std.core.atomic.{Atomic}): 'Atomic(u32).init(0)', 'n.fetch_add(1, .relaxed)'"
    },
    .{
        .names = &.{ "chan", "mpsc", "Sender", "Receiver", "SyncSender", "BlockingQueue", "ArrayBlockingQueue" },
        .how = "threads hand values to each other through a 'thread.Channel(T)' (import std.thread): 'send', 'recv' (null when it's closed and empty), 'close'"
    },
    .{
        .names = &.{ "Result", "Expected" },
        .how = "a result that may be an error is written '!T' (the function returns the error: 'return error.name;')"
    },
    .{
        .names = &.{ "char", "Char", "Character", "rune", "wchar_t" },
        .how = "a character is a number here: a code point is a 'u32' ('text.chars(s)' walks them, import std.core.text), a byte is a 'u8'"
    },
    .{
        .names = &.{ "StringBuilder", "StringBuffer", "StringWriter", "StringIO" },
        .how = "text that grows is a 'List(u8)' (import std.core.collections.{List}): 'out.print($\"…\")', 'out.append_slice(s)', then 'out.items'"
    },
    .{
        .names = &.{ "auto", "var", "let" },
        .how = "leave the type out and it's taken from the value: 'const x = 1;'"
    },
    .{
        .names = &.{ "typeof", "decltype", "ReturnType", "ReturnTypeOf" },
        .how = "the type of a value is written '#TypeOf(x)': '#TypeOf(f(1))' is what f gives (it isn't called), 'const x = f(1);' needs no type at all"
    },
    .{
        .names = &.{ "any", "Any", "Object", "object", "dynamic" },
        .how = "there's no type that holds anything: take a type parameter ('x: $T'), or name the cases in a union"
    },
};

/// 从标准库里拿一个名字，这个名字是别的语言的（HashSet、Vec、Dictionary）：这里怎么写，和对应的名字（没有的是空的）
pub fn type_from_std(name: []const u8) ?struct { how: []const u8, own: []const u8 } {
    for e in types_elsewhere {
        for w in e.names {
            if (w != name) continue;
            // Set({0}) 的 Set、Condition；?{0} 这种不是名字
            const own = e.to[0 .. e.to.index_of("(") ?? e.to.len];
            return .{ .how = e.how, .own = if (own.len != 0 and ascii.is_alpha(own[0])) own else "" };
        }
    }
    return null;
}

/// 没有这个类型、名字是别的语言的：说这里怎么写（at：名字；whole：连实参的整个类型）。说了是 true
pub fn type_elsewhere(c: *Checker, at: Span, whole: Span, name: []const u8, args: []const *ast.Node) bool {
    // 这个包自己有叫这个的（自己写的 Box、Map）：是忘了 import，不是照别的语言写的
    const units = c.w.prog.units.items;
    for *m, i in c.w.mods, [0..) {
        if (i >= units.len or units[i].is_c or units[i].package != units[c.unit].package) continue;
        if (lookup.exports(m, name) != null) return false;
    }
    for e in types_elsewhere {
        var found = false;
        for w in e.names { found = found or w == name; }
        if (!found) continue;
        c.err("S001", at, fmt.alloc_print(c.al(), $"unknown type '{name}': {e.how}"));
        if (name == "anytype") { // 每处一个新的类型参数：这个文件里没用过的字母
            const text = c.src().text;
            const ahead = text[0 .. at.begin as usize];
            var before = ahead[ahead.last_index_of("fn ") ?? 0 ..].count("anytype"); // 同一个函数里前面还有几个：各用各的字母
            for w in [_][]const u8{ "T", "U", "W", "V", "S", "A", "B" } {
                if (lexer.find_word(text, w, 0) != null) continue;
                if (before > 0) { before -= 1; continue; }
                c.fix(fmt.alloc_print(c.al(), $"write '${w}'"), whole, fmt.alloc_print(c.al(), $"${w}"));
                break;
            }
        }
        if (e.to.len == 0 or args.len != e.args) return true;
        var text: []const u8 = "";
        var i: usize = 0;
        while (i < e.to.len) {
            if (e.to[i] == '{' and i + 2 < e.to.len and e.to[i + 2] == '}') {
                const arg = args[(e.to[i + 1] - '0') as usize];
                text = fmt.alloc_print(c.al(), $"{text}{c.span_text(c.at(arg.span))}");
                i += 3;
            } else {
                text = fmt.alloc_print(c.al(), $"{text}{e.to[i .. i + 1]}");
                i += 1;
            }
        }
        c.fix(fmt.alloc_print(c.al(), $"write '{text}'"), whole, text);
        return true;
    }
    return false;
}

// 任意位宽的整数（u7、i128）不列：常用的这些够认出 ussize、boool、flaot
const builtin_types = [_][]const u8{
    "void", "bool", "u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "usize", "isize", "f32", "f64", "type",
    "anyerror", "anyopaque", "noreturn",
};

/// x.name（on_type 为假：值的字段、变体、方法）、T.name / .name（on_type：枚举的成员、变体、类型里的函数和常量）
pub fn of_member(c: *Checker, t0: *Type, name: []const u8, on_type: bool) []const u8 {
    var n = near(name);
    var t = t0;
    if (on_type) {
        if (t.data == .optional) t = t.data.optional;
        if (t.data == .error_union) t = t.data.error_union.payload;
    }
    if (t.data == .pointer and !t.data.pointer.many and !on_type) t = t.data.pointer.elem;
    if (!on_type) if (field_known_as(t, name)) |own| return own;
    offer_fields(&n, t, on_type);
    if (!on_type) if (offer_builtin_methods(&n, c, t)) |own| return own;
    const nd = t.named() ?? return n.pick();
    if (known_as(nd, name, on_type)) |d| return d.name;
    var it = nd.methods.iter();
    while (it.next()) |e| {
        if (!e.value.decl.is_pub and nd.unit != c.unit) continue; // 这里调不到的（S017）不拿来说
        if (on_type or ast.receives(e.value.decl, nd.display)) offer_plain(&n, e.key);
    }
    var gi = nd.generic_fns.iter();
    while (gi.next()) |e| {
        if (!e.value.is_pub and nd.unit != c.unit) continue;
        if (on_type or ast.receives(e.value, nd.display)) offer_plain(&n, e.key);
    }
    if (on_type) {
        for *m in nd.members.items { offer_plain(&n, m.name); }
    }
    return n.pick();
}

/// @also_called("include", "populate") 里登记的别处的叫法；没写是空的
pub fn other_names(attrs: []const ast.Attr) []const *ast.Node {
    for a in attrs { if (a.name == "also_called") return a.args; }
    return &.{};
}

// 登记过也叫 name 的几个里挑一个：一字不差的（不算大小写、下划线）先，再是意思对得上的——read_byte 是 byte，不是也叫 read_bytes 的 take
const Known = struct {
    name: []const u8,
    unordered: bool = false, // 一个个来的先后说不准（名字表里的）：一样合适的给名字靠前的，不给先来的
    best: ?[]const u8 = null,
    exact: bool = false,

    // 换成了它是 true
    @discardable
    fn offer(self: *Known, own: []const u8, also: []const *ast.Node) bool {
        const exact = also.any(|x| => x.data == .string_lit and same_loosely(x.data.string_lit, self.name));
        if (!exact and !among(also, self.name)) return false;
        if (self.best) |held| {
            if (self.exact and !exact) return false;
            if (self.exact == exact and !(self.unordered and own.compare(held) < 0)) return false;
        }
        self.best = own;
        self.exact = exact;
        return true;
    }
};

// 结构体 t 有个字段（枚举有个成员、联合有个变体）登记过也叫 name（on_activate 上的 @also_called("on_row_click")）：它的名字
fn field_known_as(t: *Type, name: []const u8) ?[]const u8 {
    var known = Known{ .name };
    switch (t.data) {
        .struct_ => |x| { for *f in x.fields.items { known.offer(f.name, f.also); } },
        .enum_ => |x| { for *m in x.members.items { known.offer(m.name, m.also); } },
        .union_ => |x| { for *v in x.variants.items { known.offer(v.name, v.also); } },
        else => {},
    }
    return known.best;
}

// 模块 m 里有个 pub 声明登记过也叫 name（@also_called）：它的名字
pub fn registered_name(m: *Checker, name: []const u8) ?[]const u8 {
    var known = Known{ .name };
    for d in m.src().module.decls {
        switch (d.data) {
            .fn_decl => |f| if (f.is_pub) known.offer(f.name, other_names(f.attrs)),
            .var_decl => |v| if (v.is_pub) known.offer(v.name, other_names(v.attrs)),
            else => {},
        }
    }
    return known.best;
}

/// 查询里写了翻不成 SQL 的调用：库里有同一件事的函数（标着 SqlFn / SqlCall 的那些模块里同名的、登记过也这么叫的）时，
/// 接在报错后面的一句（o.made.format("yyyy-MM") 是 dates.format(…)）；没有是 null
pub fn sql_function(c: *Checker, name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    for *m in c.w.mods {
        const decls = m.src().module.decls;
        if (!decls.any(|d| => d.data == .fn_decl and translated(d.data.fn_decl.attrs))) continue;
        for d in decls {
            if (d.data != .fn_decl) continue;
            const f = d.data.fn_decl;
            if (!f.is_pub or !(f.name == name or called(f.attrs, name))) continue;
            if (m.unit == c.unit) return fmt.alloc_print(c.al(), $"; in a query it's '{f.name}(…)'");
            const prefix = m.src().prefix;
            const last = if (prefix.last_index_of(".")) |k| prefix[k + 1 ..] else prefix;
            return fmt.alloc_print(
                c.al(), $"; in a query it's '{last}.{f.name}(…)' (import {shown_as(c, m, last) ?? prefix})"
            );
        }
    }
    return null;
}

fn translated(attrs: []const ast.Attr) bool {
    return attrs.any(|x| => x.name in .{ "SqlFn", "SqlCall" });
}

// 模块 m 从它的包的 index.bsl 转出来叫什么：query.funcs.dates 对外是 query.dates
fn shown_as(c: *Checker, m: *const Checker, last: []const u8) ?[]const u8 {
    const units = c.w.prog.units.items;
    const me = m.src().prefix;
    for *x, i in c.w.mods, [0..) {
        if (i >= units.len or !units[i].is_index or !me.starts_with(units[i].prefix) or units[i].prefix == me) continue;
        for *e in x.symbols.items {
            if (e.is_pub and e.kind == .module and e.name == last)
                return fmt.alloc_print(c.al(), $"{units[i].prefix}.{last}");
        }
    }
    return null;
}

/// 类型上登记过也叫 name 的 pub 方法（@also_called）：它在这里的名字
pub fn method_called(nd: *const types.Named, name: []const u8) ?[]const u8 {
    const d = known_as(nd, name, true) ?? return null;
    return if (d.is_pub) d.name else null;
}

fn called(attrs: []const ast.Attr, name: []const u8) bool {
    return among(other_names(attrs), name);
}

pub fn among(also: []const *ast.Node, name: []const u8) bool {
    return also.any(|x| => x.data == .string_lit
        and (same_loosely(x.data.string_lit, name) or same_words(x.data.string_lit, name)));
}

// 标准库的类型上同 @instead 的（写在这里：标准库要让上一版编译器也编得过）
const std_instead = [_]struct { module: []const u8, of: []const u8, names: []const []const u8, how: []const u8 }{
    .{
        .module = "std.http", .of = "Request", .names = &.{ "params", "param", "path_params", "vars" },
        .how = "if (req.matches(.get, \"/todos/:id\")) |p| … p[\"id\"]"
    },
    .{
        .module = "std.http", .of = "Response", .names = &.{ "send", "write", "end", "set_status", "send_status" },
        .how = "req.respond_text(200, s)"
    },
    .{
        .module = "std.io.process", .of = "Args",
        .names = &.{
            "flag", "option", "opt", "int", "string", "value", "rest", "positional", "parse", "has", "get", "next",
            "nth",
            "skip"
        },
        .how = "const args = cli.parse(struct { size: usize = 1024, demo: bool = false, files: []const []const u8 });' (import std.io.process.cli: a field is an option, a slice takes the rest, '--help' comes with it); the words themselves are in 'args.list"
    },
    .{ // 区自己不分配：要它的分配器
        .module = "std.core.mem", .of = "Arena", .names = &.{ "create", "new", "make", "push" },
        .how = "mem.new(arena.allocator(), value)' ('mem.create(arena.allocator(), T)' leaves it unset"
    },
    .{
        .module = "std.core.mem", .of = "Arena", .names = &.{ "alloc", "allocate", "alloc_slice", "push_array" },
        .how = "mem.alloc(arena.allocator(), T, n)"
    },
    .{
        .module = "std.core.mem", .of = "Arena", .names = &.{ "dupe", "dup", "copy", "strdup", "clone" },
        .how = "mem.dupe(arena.allocator(), T, xs)"
    },
    .{
        .module = "std.io.fs", .of = "File", .names = &.{ "append", "append_all", "write_end" },
        .how = "it's opened for that, 'io.open(path, .{ .append = true, .create = true })', and then every 'write_all' goes to the end"
    },
    .{
        .module = "std.io.process", .of = "Child",
        .names = &.{ "wait_timeout", "wait_with_timeout", "wait_for", "communicate", "wait_with_output" },
        .how = "process.run(io, a, cmd, .{ .timeout = .from_secs(5) })' (runs it to the end, 'timed_out' says it was cut short; 'child.try_wait()' looks without waiting"
    },
    .{
        .module = "std.core.mem", .of = "Arena", .names = &.{ "alloc_print", "print", "format", "sprintf" },
        .how = "fmt.alloc_print(arena.allocator(), $\"…\")"
    },
    .{ // 自己的 format(self, w, spec) 里把 spec 接着交给里面的数
        .module = "std.core.fmt",
        .of = "Spec",
        .names = &.{ "write", "format", "apply", "print", "write_float", "write_int" },
        .how = "fmt.write_float(w, x, spec)' ('fmt.write_int', 'fmt.write_str' for the others"
    },
    .{ // Express 的 res.json(v) 是回，fetch 的 res.json() 是读
        .module = "std.http", .of = "Response", .names = &.{"json"},
        .how = "req.respond_json(200, v)' (answering) or 'res.read_json(T, a, limit)' (reading what came back"
    },
};

// 类型（造它的类型函数）上的 @instead("where", "set", "db.from(T).where(…)")：没有 name、整个是另一种写法的，说怎么写
fn instead_of(units: []const load.Unit, nd: *const types.Named, name: []const u8) ?[]const u8 {
    if (nd.unit < units.len) for x in std_instead {
        if (x.of != nd.display or !units[nd.unit].prefix.starts_with(x.module)) continue;
        for w in x.names { if (same_loosely(w, name)) return x.how; }
    };
    const made = if (nd.maker) |f| f.attrs else &.{};
    for attrs in [_][]const ast.Attr{ nd.attrs, made } {
        for a in attrs {
            if (a.name != "instead" or a.args.len < 2) continue;
            const how = a.args[^1];
            for x in a.args[0..^1] {
                if (x.data == .string_lit and how.data == .string_lit and same_loosely(x.data.string_lit, name))
                    return how.data.string_lit;
            }
        }
    }
    return null;
}

/// 类型的函数里登记过“别处叫 name”的那个，它这里的名字
pub fn registered(t: *Type, name: []const u8) ?[]const u8 {
    return (known_as(t.named() ?? return null, name, true) ?? return null).name;
}

// 类型里登记了“别处叫 name”的那个方法
fn known_as(nd: *const types.Named, name: []const u8, on_type: bool) ?*const ast.FnDecl {
    var known = Known{ .name, .unordered = true };
    var best: ?*const ast.FnDecl = null;
    const offer = |d: *const ast.FnDecl| => {
        if (!on_type and !ast.receives(d, nd.display)) return;
        if (known.offer(d.name, other_names(d.attrs))) best = d;
    };
    var it = nd.methods.iter();
    while (it.next()) |e| { offer(e.value.decl); }
    var gi = nd.generic_fns.iter();
    while (gi.next()) |e| { offer(e.value); }
    return best;
}

/// 刚猜了“change to 'contains'”（has → contains）：这两个叫法登记着是一个意思、实参的个数也对得上（少一个分配器的下一轮会补），
/// 那就是它，不算猜的
pub fn sure_when_fits(b: *Body, t0: *Type, name: []const u8, args: usize) void {
    const t = if (t0.data == .pointer and !t0.data.pointer.many) t0.data.pointer.elem else t0;
    const w = b.x.c.w;
    const diag = &w.diags.items[w.last ?? return];
    if (diag.fixes.items.len == 0) return;
    const f = &diag.fixes.items[^1];
    if (f.edits.len != 1) return;
    const like = f.edits[0].text;
    const d = method_decl(b, t, like) ?? return;
    if (!called(d.attrs, name) and !mean_the_same(name, like) or d.params.len == 0) return;
    const ps = d.params[1..];
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    if ((args >= needed and args <= ps.len) or (needed > 0 and args + 1 == needed and ps[0].name == "a"))
        f.guess = false;
}

fn method_decl(b: *Body, t: *Type, name: []const u8) ?*const ast.FnDecl {
    if (t.named()) |nd| {
        if (nd.methods.get(name)) |m| return m.decl;
        return nd.generic_fns.get(name);
    }
    const decl = (calls.builtin_method(b, t, name) ?? return null).decl ?? return null;
    return if (decl.data == .fn_decl) decl.data.fn_decl else null;
}

fn mean_the_same(x: []const u8, y: []const u8) bool {
    for group in same_meaning {
        var hits: usize = 0;
        for w in group { if (same_loosely(w, x) or w == y) hits += 1; }
        if (hits >= 2) return true;
    }
    return false;
}

/// 类型 t0 上没有 name：报 message。按 @also_called 认出来的另挂一条备注：那个方法在哪、它的说明的头一句——
/// 名字不一样的多半写法也不一样（别处的 include，这里在 select 里取关系）
pub fn no_member(
    b: *Body, code: []const u8, span: ast.Span, message: fmt.Interp, t0: *Type, name: []const u8, on_type: bool
) void {
    lacks(b, code, span, fmt.alloc_print(b.al(), message), t0, name, on_type);
}

// 同一个文件夹里别的类型有这个方法（response.json(v)：是 Request.respond_json）：名字一样、登记过别的语言里叫这个的，
// 或者名字是它的一段（respond_json 的 json）。至多说两个
fn on_neighbor(b: *Body, of: *const types.Named, name: []const u8) []const u8 {
    const units = b.x.c.w.prog.units.items;
    if (of.unit >= units.len or name.len < 3) return "";
    var out: []const u8 = "";
    var many: usize = 0;
    const whole = [1]u32{of.unit};
    for group in [_][]const u32{ &whole, units[of.unit].siblings.items } {
        for u in group {
            for decl in units[u].module.decls {
                if (decl.data is .fn_decl d) { // server.run()：是模块的函数 serve(…)
                    if (many == 2 or !d.is_pub or !(d.name == name or called(d.attrs, name))) continue;
                    many += 1;
                    out = fmt.alloc_print(b.al(), $"{out}{if (many == 1) "'" else ", '"}{d.name}(…)'");
                    continue;
                }
                if (decl.data != .var_decl) continue;
                const v = decl.data.var_decl;
                const value = v.value ?? continue;
                if (!v.is_pub or v.name == of.display or value.data != .container_type) continue;
                for n in value.data.container_type.decls {
                    if (n.data != .fn_decl or many == 2) continue;
                    const d = n.data.fn_decl;
                    if (!d.is_pub or !ast.receives(d, v.name)) continue;
                    if (d.name != name
                            and !called(d.attrs, name)
                            and !d.name.ends_with(fmt.alloc_print(b.al(), $"_{name}")))
                        continue;
                    many += 1;
                    out = fmt.alloc_print(b.al(), $"{out}{if (many == 1) "'" else ", '"}{v.name}.{d.name}'");
                }
            }
        }
    }
    return if (many == 0) "" else fmt.alloc_print(b.al(), $"; what's next to it in the same folder: {out}");
}

// 名字在里面一层的结构体里（response.status 是 response.head.status）：给装着它的那个字段；没有、不止一个的是空的
fn field_inside(t: *const Type, name: []const u8) []const u8 {
    return only_inside(t, |of| => of.data == .struct_ and of.data.struct_.field_index(name) != null);
}

// 方法也是（锁的 guard.append 是 guard.value.append）
fn method_inside(b: *Body, t: *const Type, name: []const u8) []const u8 {
    return only_inside(t, |of| => method_of_any(b, of, name));
}

fn only_inside(t: *const Type, has: Fn(*Type) bool) []const u8 {
    if (t.data != .struct_) return "";
    var in: []const u8 = "";
    for f in t.data.struct_.fields.items {
        const of = if (f.ty.data == .pointer and !f.ty.data.pointer.many) f.ty.data.pointer.elem else f.ty;
        if (!has(of)) continue;
        if (in.len != 0) return "";
        in = f.name;
    }
    return in;
}

// 一个结构体的字段：'left', 'right'；没有、多于八个的是空的
fn field_names(b: *Body, t: *const Type) []const u8 {
    if (t.data != .struct_) return "";
    const fields = t.data.struct_.fields.items;
    if (fields.len > 20) return ""; // 再多就是一堵墙
    var out: []const u8 = "";
    for f in fields {
        out = if (out.len == 0) fmt.alloc_print(b.al(), $"'{f.name}'")
            else fmt.alloc_print(b.al(), $"{out}, '{f.name}'");
    }
    return out;
}

// 名字是两个以上字段的前半截（border → border_width、border_color……）：先短的，至多说四个；不是的是空的
fn split_into(b: *Body, t: *const Type, name: []const u8) []const u8 {
    if (t.data != .struct_ or name.len < 3) return "";
    @allow(.deinit) // 在区里
    var own: RawList([]const u8) = .{};
    for f in t.data.struct_.fields.items {
        const rest = f.name.strip_prefix(name) ?? continue;
        if (rest.starts_with("_")) own.push(b.al(), f.name);
    }
    if (own.items.len < 2) return "";
    own.items.sort_by(|x, y| => x.*.len < y.*.len or x.*.len == y.*.len and x.*.compare(y.*) < 0);
    var out: []const u8 = "";
    for x, i in own.items[0..#min(own.items.len, 4)], [0..) {
        out = fmt.alloc_print(b.al(), $"{out}{if (i == 0) "" else ", "}'{x}'");
    }
    return if (own.items.len > 4) fmt.alloc_print(b.al(), $"{out}…") else out;
}

fn lacks(
    b: *Body, code: []const u8, span: ast.Span, message: []const u8, t0: *Type, name: []const u8, on_type: bool
) void {
    const t = if (t0.data == .pointer and !t0.data.pointer.many) t0.data.pointer.elem else t0;
    const nd = t.named();
    if (nd) |x| if (instead_of(b.x.c.w.prog.units.items, x, name)) |how|
        return b.x.c.err(
            code, b.at(span),
            fmt.alloc_print(b.al(), $"{message}: here it's written '{how}{if (how.contains("' (")) ")" else "'"}")
        );
    const d = if (nd) |x| known_as(x, name, on_type) else null;
    if (d == null and !on_type and query_sql.is_sql_source(b, t)) { // 查询的子句是编译器认的，类型里没有声明
        if (query_chain.clause_for(name)) |x| {
            b.x.c.err(code, b.at(span), fmt.alloc_print(b.al(), $"{message}; here it's {x.how}"));
            if (x.fix.len != 0)
                b.x.c.guess(fmt.alloc_print(b.al(), $"change to '{x.fix}'"), b.at(span), x.fix);
            return;
        }
    }
    const like = if (d) |x| x.name else of_member(b.x.c, t0, name, on_type); // 登记过叫这个的，比只是拼写像的准
    // 没有名字像的：字段少的（自己写的小结构体）把有的列出来；方法在旁边那个类型上的，说在谁那里
    var more: []const u8 = "";
    if (like.len == 0 and d == null and !on_type) {
        if (message.contains(" has no field ")) {
            const own = field_names(b, t);
            const inner = field_inside(t, name);
            if (inner.len != 0) more = fmt.alloc_print(b.al(), $": it's in '{inner}', '.{inner}.{name}'")
            else if (own.len != 0) more = fmt.alloc_print(b.al(), $": it has {own}");
        } else if (nd) |x| {
            // 收尾的不说：里面那个多半是借来的（Group 的 pool）
            const inner = if (name in .{ "deinit", "close", "free", "release" }) "" else method_inside(b, t, name);
            more = if (inner.len != 0) fmt.alloc_print(b.al(), $": it's in '{inner}', '.{inner}.{name}(…)'")
                else on_neighbor(b, x, name);
            // const config = try json.parse(Config, a, text); defer config.deinit();（Zig 的 Parsed）
            if (more.len == 0 and name == "deinit" and t.data == .struct_)
                more = ": it doesn't say how to release it; what json.parse and the like put in it goes with the allocator they were given, all at once with an arena's";
        }
    }
    report(
        b.x.c, code, b.at(span), if (more.len == 0) message else fmt.alloc_print(b.al(), $"{message}{more}"), name, like
    );
    if (d) |x| declared_note(b, x, nd.!.unit);
}

/// 刚报的那条（要 t、给了别的）挂一条备注：t（? 里面的、指着的）在哪、它的说明的头一句——别处声明的、写了说明的才挂
pub fn type_note(b: *Body, t0: *Type) void {
    var t = t0;
    if (t.data == .optional) t = t.data.optional;
    if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
    const nd = t.named() ?? return;
    if (nd.unit == b.x.c.unit or nd.unit == checker.no_unit) return;
    const says = (reflect.doc_comment(b, nd.unit, nd.name_span.begin) ?? return).headline();
    if (says.len == 0) return;
    b.x.c.note(
        b.x.c.at_unit(nd.unit, nd.name_span),
        fmt.alloc_print(b.al(), $"{types.brief(b.al(), types.type_name(b.al(), t))}: {says}")
    );
}

/// 刚报的那条挂一条备注：函数 d（在模块 unit 里）在哪、它的说明的头一句；没写说明的不挂
pub fn declared_note(b: *Body, d: *const ast.FnDecl, unit: u32) void {
    const says = (reflect.doc_comment(b, unit, d.name_span.begin) ?? return).headline();
    if (says.len != 0) b.x.c.note(b.x.c.at_unit(unit, d.name_span), fmt.alloc_print(b.al(), $"'{d.name}': {says}"));
}

/// 给别的文件里的结构体填字段，值的类型对不上（said 是查这个值以前有几条）：指到那个字段的声明，带上它的说明
/// ——同一行后面的注释，没有就是上面的。自己文件里的一眼看得见，不指
pub fn field_note(b: *Body, said: usize, f: *const types.StructField, unit: u32) void {
    const w = b.x.c.w;
    if (w.diags.items.len != said + 1) return;
    const d = &w.diags.items[said];
    if (d.code != "S002" or !d.message.starts_with("expected ")) return;
    const text = w.prog.units.items[unit].text[#min(f.span.end as usize, w.prog.units.items[unit].text.len)..];
    const beside = if (text.before("\n").split_once("//")) |x| x.tail.trim() else "";
    const above = if (beside.len != 0) "" else if (reflect.doc_comment(b, unit, f.span.begin)) |x| x.headline() else "";
    b.x.c.note(
        b.x.c.at_unit(unit, f.span),
        fmt.alloc_print(
            b.al(), $"'{f.name}' is declared here{if (beside.len + above.len == 0) "" else ": "}{beside}{above}"
        )
    );
}

/// 接口的值、接口名后面的 .name：它要的方法
pub fn of_interface(it: *const InterfaceInfo, name: []const u8) []const u8 {
    var n = near(name);
    for m in it.methods.items {
        if (called(m.decl.attrs, name)) return m.name;
        n.offer(m.name);
    }
    return n.pick();
}

/// 结构体字面量、解构里的 .name：只有字段（联合是变体，枚举是成员）
pub fn of_field(t: *Type, name: []const u8) []const u8 {
    if (field_known_as(t, name)) |own| return own;
    var n = near(name);
    offer_fields(&n, t, false);
    if (t.data == .enum_) {
        for m in t.data.enum_.members.items { n.offer(m.name); }
    }
    return n.pick();
}

/// 类型 t 没有这个字段（字面量、解构里写的）：有像的给 did you mean，没有的把有的列出来
pub fn no_field(b: *Body, span: ast.Span, message: fmt.Interp, t: *Type, name: []const u8) void {
    missing_field(b, span, fmt.alloc_print(b.al(), message), t, name);
}

fn missing_field(b: *Body, span: ast.Span, said: []const u8, t: *Type, name: []const u8) void {
    const split = split_into(b, t, name);
    if (split.len != 0) return rep(b, "S012", span, $"{said}: it's written in parts, {split}");
    const like = of_field(t, name);
    if (like.len == 0 and t.named() != null) if (written_on_std(types.made_name(t), name)) |how| {
        rep(b, "S012", span, $"{said}: {how}");
        return;
    };
    const own = if (like.len == 0) field_names(b, t) else "";
    const whole = if (own.len == 0) said else fmt.alloc_print(b.al(), $"{said}: it has {own}");
    report(b.x.c, "S012", b.at(span), whole, name, like);
}

/// 枚举没有这个成员、联合没有这个变体：有像的给 did you mean，没有的、一共不多就全列出来；多的只列开头一个词一样的
/// （写了 ._text_subtle：有 ._text、._text_muted……），多半是记错了叫什么
pub fn no_variant(b: *Body, span: ast.Span, t: *Type, name: []const u8) void {
    if (name == "monotonic" and t.data == .enum_ and t.data.enum_.member_index("relaxed") != null) { // Zig、LLVM 的内存次序
        rep(
            b, "S012", span,
            $"{types.brief(b.al(), t.named().!.display)} has no member 'monotonic': it's '.relaxed' here"
        );
        const at = b.at(span);
        return b.x.c.fix(
            "write 'relaxed'",
            .{ .unit = at.unit, .begin = at.end - name.len as u32, .end = at.end },
            "relaxed"
        );
    }
    var names: RawList([]const u8) = .{};
    defer names.deinit(b.al());
    if (t.data == .enum_) { for m in t.data.enum_.members.items { names.push(b.al(), m.name); } }
    else { for v in t.data.union_.variants.items { names.push(b.al(), v.name); } }
    const like = of_field(t, name);
    const many = names.items.len;
    if (like.len == 0 and many > 8 and t.data == .union_) {
        // 太多列不下：下划线开头的（主题里的颜色）列各家打头的那个（_text、_border……），别的先列带值的那几个（.px、.pct……），
        // 多半是漏写了里面的值
        const themed = name.starts_with("_");
        names.clear();
        for v in t.data.union_.variants.items {
            if (if (themed) v.name.starts_with("_") and first_word(v.name) == v.name else v.payload.data != .void_)
                names.push(b.al(), v.name);
        }
    }
    const all = like.len == 0 and (names.items.len <= 12 or names.items.len < many);
    const word = first_word(name);
    var listed: []const u8 = "";
    var n: usize = 0;
    for x in names.items {
        if (!all and first_word(x) != word) continue;
        n += 1;
        if (n <= 12) listed = if (n == 1) x else fmt.alloc_print(b.al(), $"{listed}, {x}");
    }
    if (n > 12 or (all and names.items.len < many)) listed = fmt.alloc_print(b.al(), $"{listed}, …");
    // 有像的时候，同一个词开头的不止它一个才列
    listed = if (n > 1 or n == 1 and like.len == 0) fmt.alloc_print(b.al(), $" (it has {listed})") else "";
    if (like.len == 0 and t.data == .union_ and t.named().!.methods.contains("get")) // 动态的 JSON：v.name
        listed = fmt.alloc_print(b.al(), $": a key is looked up with '.get(\"{name}\")'{listed}");
    const what = if (t.data == .enum_) "member" else "variant";
    rep_like(
        b, "S012", span, $"{types.brief(b.al(), t.named().!.display)} has no {what} \'{name}'{listed}", name, like
    );
}

// 开头那个词（连着前面的下划线）：_text_muted 的 _text
fn first_word(name: []const u8) []const u8 {
    var i: usize = 0;
    while (i < name.len and name[i] == '_') i += 1;
    while (i < name.len and name[i] != '_') i += 1;
    return name[0..i];
}

/// 模块.name：它 pub 的声明（pub import 转出的也在里面）
pub fn of_export(m: *Checker, name: []const u8, types_only: bool) []const u8 {
    var n = near(name);
    if (exported_as(m, name)) |own| return own;
    offer_exports(&n, m.w, m.unit, types_only);
    return n.pick();
}

// 模块导出的里面登记了“别处叫 name”的那一个（@also_called）
pub fn exported_as(m: *Checker, name: []const u8) ?[]const u8 {
    var from: RawList(u32) = .{};
    defer from.deinit(m.w.a);
    lookup.exporting(m.w, m.unit, &from);
    var known = Known{ .name };
    for i in from.items {
        for *s in m.w.mods[i].symbols.items { // 照声明的先后，不走名字表：几个都合适时每次给同一个
            if (s.is_pub) known.offer(s.name, other_names(declared_attrs(declared(m.w, s).decl)));
        }
    }
    return known.best;
}

/// 当内建写的名字（#as_bytes、#free）在 std.core.mem 里是个函数：它的名字
pub fn in_mem(w: *World, name: []const u8) ?[]const u8 {
    for *m in w.mods {
        if (m.src().prefix != "std.core.mem") continue;
        if (exported_as(m, name)) |own| return own;
        for *s in m.symbols.items { if (s.is_pub and s.name == name) return s.name; }
    }
    return null;
}

/// 名字在别处：怎么说，整个路径换成什么（空的是写不出来），same 是名字没变
pub const Placed = struct { how: []const u8, write: []const u8 = "", same: bool = false };

/// 模块 m 没有 name，它导出的某个类型有这个方法（fs.mkdir 对 Io 的 make_dir，按登记的叫法认；time.parse 对 DateTime.parse）：
/// 说在谁身上、怎么调；没有是 null。只看声明的写法，不解析。sure：只要有把握的——登记过这个叫法的、那个类型的值现成拿得到的；
/// 碰巧同名的（math.sqrt 对 Complex.sqrt）让内建先说
pub fn method_of_export(m: *Checker, name: []const u8, sure: bool) ?Placed {
    if (name in .{ "init", "deinit", "format", "hash" } or exported_as(m, name) != null)
        return null; // 哪个类型都有的说不出是谁；有登记着这个叫法的函数：说那个
    var from: RawList(u32) = .{};
    defer from.deinit(m.w.a);
    lookup.exporting(m.w, m.unit, &from);
    const prefix = m.src().prefix;
    const mod = if (prefix.last_index_of(".")) |k| prefix[k + 1 ..] else prefix;
    // 随手拿得到的东西上的方法（io.blocking().stat(…)）最前，对着一个值调的其次，类型上的函数最后
    for pass in [0..3) {
        for i in from.items {
            for *s in m.w.mods[i].symbols.items { // 照声明的先后，不走名字表：几个都合适时每次给同一个
                if (!s.is_pub) continue;
                const decl = declared(m.w, s).decl ?? continue;
                const d = method_named(decl, name, pass == 2) ?? continue;
                const maker = if (pass == 2) null else made_by(m.w, from.items, s.name);
                if ((pass == 0) != (maker != null) or sure and maker == null and d.name == name) continue;
                if (pass == 2) return .{
                    .how = fmt.alloc_print(m.al(), $"it's a function of {s.name}: '{mod}.{s.name}.{d.name}(…)'")
                };
                // std.io.fs 的 blocking：写出来是 io.blocking()，那是大家用的名字
                const own = if (prefix == "std.io.fs") "io" else mod;
                var f = maker ?? return .{
                    .how = fmt.alloc_print(m.al(), $"it's a method of {s.name}, called on one: 'x.{d.name}(…)'")
                };
                // io.sleep(d)：多半写在协程里，io.blocking() 会把整个事件循环停住；io.current() 哪儿都对
                if (own == "io" and d.name in .{ "sleep", "sleep_until" }) f = "current";
                const write = fmt.alloc_print(m.al(), $"{own}.{f}().{d.name}");
                return .{
                    .how = fmt.alloc_print(m.al(), $"it's a method of {s.name}: '{write}({params_of(m.al(), d)})'"),
                    .write, .same = d.name == name
                };
            }
        }
    }
    return null;
}

// 一个方法除了 self 都要什么：a, path
fn params_of(a: mem.Allocator, d: *const ast.FnDecl) []const u8 {
    var out: []const u8 = "";
    for p, k in d.params, [0..) {
        if (k == 0 and p.name == "self") continue;
        out = fmt.alloc_print(a, $"{out}{if (out.len == 0) "" else ", "}{p.name}");
    }
    return out;
}

// 这几个模块里不带参数、直接给一个 ty 的函数（blocking() Io）；没有是 null
fn made_by(w: *checker.World, units: []const u32, ty: []const u8) ?[]const u8 {
    for i in units {
        for *s in w.mods[i].symbols.items {
            const decl = if (s.is_pub) declared(w, s).decl ?? continue else continue;
            if (decl.data != .fn_decl or decl.data.fn_decl.params.len != 0) continue;
            const ret = decl.data.fn_decl.ret ?? continue;
            if (ret.data == .ident and ret.data.ident == ty) return s.name;
        }
    }
    return null;
}

/// 类型 t 上能造一个它的那些函数（TempDir.create(a, prefix)），至多三个，写成 'A.f(x)', 'A.g()'；没有是空的。只看写法
pub fn makers(b: *Body, t: *Type) []const u8 {
    const of = t.named() ?? return "";
    const units = b.x.c.w.prog.units.items;
    if (of.unit >= units.len) return "";
    var out: []const u8 = "";
    var many: usize = 0;
    for decl in units[of.unit].module.decls {
        if (decl.data != .var_decl or decl.data.var_decl.name != of.display) continue;
        const value = decl.data.var_decl.value ?? continue;
        if (value.data != .container_type) continue;
        for n in value.data.container_type.decls {
            const d = if (n.data is .fn_decl x) x else continue;
            if (many == 3 or !d.is_pub or ast.receives(d, of.display) or !gives(d, of.display)) continue;
            many += 1;
            out = fmt.alloc_print(
                b.al(), $"{out}{if (many == 1) "" else ", "}'{of.display}.{d.name}({params_of(b.al(), d)})'"
            );
        }
    }
    return out;
}

// 返回类型写作 T、!T、?T、*T 或者 Self 的
fn gives(d: *const ast.FnDecl, name: []const u8) bool {
    var ret = d.ret ?? return false;
    while (true) {
        ret = switch (ret.data) {
            .error_union_type => |x| x,
            .optional_type => |x| x,
            .ptr_type => |x| x.elem,
            .self_type => return true,
            .ident => |x| return x == name,
            else => return false,
        };
    }
}

/// 从字符串读出一个数，别的语言里各叫什么
pub fn parses(name: []const u8) bool {
    return name in .{
        "parse", "from_str", "from_string", "parse_int", "parse_float", "parse_from_str", "try_parse", "TryParse",
        "Parse", "valueOf", "value_of", "parseInt", "parseFloat"
    };
}

/// 参数的类型写作 ty（unit 里的声明）是个成员不多的枚举：它的成员，写成 .a, .b, .c；不是的给 null。只看写法，不解析
pub fn members_of(w: *checker.World, unit: u32, ty: *const ast.Node) ?[]const u8 {
    if (ty.data != .ident) return null;
    const m = &w.mods[unit];
    const s = declared(w, &m.symbols.items[m.syms.get(ty.data.ident) ?? return null]);
    const decl = s.decl ?? return null;
    if (decl.data != .var_decl) return null;
    const value = decl.data.var_decl.value ?? return null;
    if (value.data != .container_type) return null;
    const t = value.data.container_type;
    if (t.kind != .enum_ or t.fields.len == 0 or t.fields.len > 8) return null;
    var out: []const u8 = "";
    for *f in t.fields {
        out = if (out.len == 0) fmt.alloc_print(w.a, $".{f.name}") else fmt.alloc_print(w.a, $"{out}, .{f.name}");
    }
    return out;
}

// 类型的声明 decl（const X = struct { … }、interface { … }）里叫 name、或者登记了别处叫 name 的方法；on_type：不收 self 的那些
fn method_named(decl: *const ast.Node, name: []const u8, on_type: bool) ?*const ast.FnDecl {
    if (decl.data != .var_decl) return null;
    const v = decl.data.var_decl;
    const value = v.value ?? return null;
    const inside = switch (value.data) {
        .interface_type => |x| x.methods,
        .container_type => |x| x.decls,
        else => return null
    };
    for n in inside {
        if (n.data != .fn_decl) continue;
        const d = n.data.fn_decl;
        if ((d.name == name or called(d.attrs, name)) and ast.receives(d, v.name) != on_type
            and (d.is_pub or value.data == .interface_type)) return d;
    }
    return null;
}

// pub import .serve.{serve} 转出来的：走到真正的声明。只看名字，不解析；转了好几道的也走到底，找不到的停在半路
fn declared(w: *checker.World, s0: *const Symbol) *const Symbol {
    var s = s0;
    for _ in [0..8) {
        if (s.kind != .alias or s.unit == checker.no_unit) break;
        const m = &w.mods[s.unit];
        s = &m.symbols.items[m.syms.get(if (s.member.len != 0) s.member else s.name) ?? break];
    }
    return s;
}

/// 函数、全局的声明上写着的属性
pub fn declared_attrs(decl: ?*const ast.Node) []const ast.Attr {
    const d = decl ?? return &.{};
    return switch (d.data) { .fn_decl => |f| f.attrs, .var_decl => |v| v.attrs, else => &.{} };
}

// 模块 unit 导出的名字：pub import x.* 转出的也在里面
fn offer_exports(n: *Nearest, w: *checker.World, unit: u32, types_only: bool) void {
    var from: RawList(u32) = .{};
    defer from.deinit(w.a);
    lookup.exporting(w, unit, &from);
    for i in from.items { offer_table(n, &w.mods[i], &w.mods[i].syms, true, false, types_only); }
}

// 一个意思在各个语言、各个库里的叫法，一行一组：写了其中一个、那个位置没有它、有同组的另一个，就提那另一个。
// 只收意思确实一样的（每组开头是这里 std 的叫法，候选里有好几个时给靠前的；别的语言的名字往后放）；一个名字只进一组
const same_meaning = [_][]const []const u8{
    &.{ "str", "items", "as_str", "view" }, // text.String 的内容
    &.{ "push", "append", "add", "push_back", "emplace_back" },
    &.{ "pop", "pop_back", "remove_last" },
    &.{ "len", "length", "size", "count" },
    &.{ "contains", "includes", "has", "contains_key", "has_key" },
    &.{ "index_of", "find" },
    &.{ "index_where", "position", "find_index", "first_index", "index_of_first", "find_if" },
    &.{ "signal", "notify_one", "notify", "wake_one", "pulse" }, // 条件变量
    &.{ "broadcast", "notify_all", "signal_all", "wake_all", "pulse_all" },
    &.{ "remove", "delete", "erase" },
    &.{ "match", "find", "exec", "search" }, // 正则：找到的那一处和它的几组
    &.{ "is_empty", "empty" },
    &.{ "starts_with", "has_prefix" },
    &.{ "ends_with", "has_suffix" },
    &.{ "to_lower", "to_lower_ascii", "lower", "lowercase", "to_lowercase" },
    &.{ "to_upper", "to_upper_ascii", "upper", "uppercase", "to_uppercase" },
    &.{ "trim", "strip", "trim_chars", "trim_matches", "strip_chars", "trim_any", "trim_set" },
    &.{ "parent", "dirname", "dir_name" },
    &.{ "file_name", "basename", "base_name" },
    &.{ "extension", "ext", "extname" },
    &.{ "println", "puts", "writeln", "print_line" },
    &.{ "deinit", "free", "destroy", "dispose", "drop", "unlock", "release", "close", "finalize", "done" }, // 锁的 Guard 也是 deinit
    &.{ "init", "new", "create" },
    &.{ "put", "set", "insert" },
    &.{
        "get_or_put", "get_or_insert", "get_or_insert_with", "get_or_add", "get_or_create", "setdefault", "or_insert",
        "entry",
        "compute_if_absent", "try_emplace"
    },
    &.{ "dupe", "clone", "duplicate", "copy", "to_owned", "copied" },
    &.{ "sleep", "delay" },
    &.{ "now_local", "now_utc", "now", "today" }, // DateTime：要说清是哪儿的时间
    &.{ "append_slice", "extend", "push_all", "add_all", "append_all", "push_slice", "extend_from_slice", "add_range" },
    &.{
        "replace_range", "remove_range", "delete_range", "erase_range"
    },
    &.{ "to_owned_slice", "to_array", "to_vec", "to_list", "to_slice", "dupe" },
    &.{ "ensure_capacity", "reserve" },
    &.{ "parse_int", "atoi", "stoi", "strtol", "to_int" },
    &.{ "parse_float", "atof", "stod", "strtod", "to_float" },
    &.{ "read_file", "read_to_string", "read_text", "read_all_text", "read_file_to_string" },
    &.{ "write_file", "write_text", "write_all_text", "write_string" },
    &.{ "exists", "file_exists", "path_exists" },
    &.{ "replace", "replace_all", "gsub" },
    &.{ "trim_start", "trim_left", "lstrip", "ltrim" },
    &.{ "trim_end", "trim_right", "rstrip", "rtrim" },
    &.{ "pad_start", "pad_left", "rjust" },
    &.{ "pad_end", "pad_right", "ljust" },
    &.{ "last_index_of", "rfind", "rindex", "find_last", "last_index" },
    &.{ "eql", "equals", "equal" },
    &.{ "split_once", "partition", "cut" },
    &.{ "alloc_print", "sprintf", "format" },
    &.{ "parse", "loads", "decode", "deserialize" },
    &.{ "spawn", "start", "launch" },
    &.{ "copy", "memcpy", "memmove" },
};

// 标准库的模块里没有、别的语言在那里有的：在这里是另一个模块的，或者另一种写法。模块照平常叫的名字（路径的最后一段）
// to 不空：只差名字，直接换成它
// path 不空：是另一个标准库模块里的这个名字（mem.Arena），连模块名一起换掉、没 import 的补上
pub const ModuleWay = struct {
    module: []const u8, names: []const []const u8, how: []const u8, to: []const u8 = "", path: []const u8 = "",
    called: bool = false, // to 只在它后面跟着括号时换（time.ms(5)；5 * time.ms 不是）
};
const from_hex = "'const n = try hex.decode(&buf, text)' (import std.core.hex): how many bytes went into buf; the other way, 'hex.encode(&buf, bytes)' or $\"{bytes:x}\"";
const module_ways = [_]ModuleWay{
    .{
        .module = "gpu",
        .names = &.{
            "atomic_add", "atomic_sub", "atomic_max", "atomic_min", "atomic_or", "atomic_and", "atomic_xor",
            "atomic_exchange", "InterlockedAdd", "fetch_add"
        },
        .how = "it's a builtin, on the address of an element: '#atomic_rmw(&b[i], .add, 1, .relaxed)' (.sub, .max, .min, .or_, .and_, .xor, .xchg)"
    },
    .{
        .module = "text", .names = &.{ "parse_int", "to_int", "atoi", "str_to_int" },
        .how = "text is read into a whole number by 'fmt.parse_int(T, s, 10)' (import std.core.fmt)",
        .path = "std.core.fmt.parse_int"
    },
    .{
        .module = "text", .names = &.{ "parse_float", "to_float", "atof", "str_to_float" },
        .how = "text is read into a float by 'fmt.parse_float(T, s)' (import std.core.fmt)",
        .path = "std.core.fmt.parse_float"
    },
    .{
        .module = "hash",
        .names = &.{ "Hasher", "Hash", "DefaultHasher", "Wyhash", "XxHash", "XxHash64", "XxHash3", "Fnv1a", "new" },
        .how = "values (a struct, several in a tuple) hash with '#hash(.{ x, y })'; bytes piece by piece with 'var h = hash.Xxh64.init(0); h.update(bytes); h.final()', at once with 'hash.rapidhash(bytes, 0)'",
        .to = "Xxh64"
    },
    .{
        .module = "json",
        .names = &.{
            "from_str", "from_text", "from_string", "from_slice", "from_json", "parse_str", "parse_text",
            "parse_from_slice",
            "unmarshal", "decode", "deserialize"
        },
        .how = "text is read into a type by 'json.parse(T, a, text)'", .to = "parse"
    },
    .{
        .module = "core", .names = &.{ "strings", "string", "strconv" },
        .how = "text has these as methods ('s.split(\",\")', 's.trim()', 's.replace(a, old, new)'); Unicode is in 'std.core.text', numbers are read with 'std.core.fmt'"
    },
    .{
        .module = "sync",
        .names = &.{ "Atomic", "AtomicU64", "AtomicU32", "AtomicBool", "AtomicUsize", "AtomicI64", "AtomicInt" },
        .how = "a number several threads change is an 'atomic.Atomic(u64)' of 'std.core.atomic' ('n.fetch_add(1, .relaxed)', 'n.load(.acquire)')",
        .path = "std.core.atomic.Atomic"
    },
    .{
        .module = "process", .names = &.{ "parse_args", "parse_cli", "argparse", "flags", "getopt", "args_parser" },
        .how = "the command line is read into a struct by 'std.io.process.cli': 'const args = cli.parse(Args);' (its fields are the options)",
        .path = "std.io.process.cli.parse"
    },
    .{
        .module = "process", .names = &.{ "Init", "argv", "arguments", "init" },
        .how = "'main' takes nothing here ('pub fn main() !void'): the command line is 'cli.parse(Args)' (import std.io.process.cli), memory comes from 'heap.gpa()', files and the network go through 'io.blocking()'"
    },
    .{
        .module = "testing",
        .names = &.{"Allocator"},
        .how = "the type is 'mem.Allocator'",
        .path = "std.core.mem.Allocator"
    },
    .{
        .module = "crypto", .names = &.{ "sha256", "sha_256", "sha256sum" },
        .how = "the digest in one call is 'crypto.Sha256.hash(data)' (piece by piece: 'var h = crypto.Sha256.init(); h.update(x); …')",
        .to = "Sha256.hash"
    },
    .{
        .module = "crypto",
        .names = &.{"sha512"},
        .how = "the digest in one call is 'crypto.Sha512.hash(data)'",
        .to = "Sha512.hash"
    },
    .{
        .module = "crypto",
        .names = &.{"sha1"},
        .how = "the digest in one call is 'crypto.Sha1.hash(data)'",
        .to = "Sha1.hash"
    },
    .{
        .module = "crypto",
        .names = &.{"md5"},
        .how = "the digest in one call is 'crypto.Md5.hash(data)'",
        .to = "Md5.hash"
    },
    .{
        .module = "heap", .names = &.{ "ArenaAllocator", "Arena", "arena", "FixedBufferAllocator", "ArenaAlloc" },
        .how = "an arena is in std.core.mem: 'var arena = mem.Arena.init(heap.gpa());', 'defer arena.deinit();', then 'arena.allocator()'",
        .path = "std.core.mem.Arena"
    },
    .{
        .module = "heap",
        .names = &.{
            "page_allocator", "c_allocator", "smp_allocator", "raw_c_allocator", "malloc", "GeneralPurposeAllocator",
            "DebugAllocator", "general_purpose_allocator", "default_allocator", "allocator", "global_allocator"
        },
        .how = "the general-purpose allocator is 'heap.gpa()' (a debug build reports what was never freed)", .to = "gpa"
    },
    .{
        .module = "random",
        .names = &.{
            "new", "create", "default", "default_prng", "rng", "thread_rng", "random", "rand", "int", "range", "float",
            "next", "seed"
        },
        .how = "random numbers come from a generator you hold: 'var rng = random.Random.init(42);' (the same numbers every run) or '.init(io.random_seed())' (new ones), then 'rng.range(i32, 1, 7)', 'rng.float()'"
    },
    .{
        .module = "random", .names = &.{ "fill", "bytes", "random_bytes", "secure", "urandom", "token" },
        .how = "bytes nobody can guess (keys, tokens) come from the system: 'io.random_bytes(&buf);' (import std.io)"
    },
    .{
        .module = "time", .names = &.{ "sleep", "delay", "usleep", "nanosleep" },
        .how = "sleeping belongs to threads: 'thread.sleep(time.Duration.from_ms(5))' (import std.thread)"
    },
    .{
        .module = "time", .names = &.{ "since", "elapsed", "diff", "duration_since", "time_since" },
        .how = "how long it has been is asked of the start: 'const start = time.Instant.now();' … 'start.elapsed()'"
    },
    .{
        .module = "time", .names = &.{
            "time", "now", "clock", "perf_counter", "monotonic", "timestamp", "unix", "unix_time", "unix_secs",
            "now_unix",
            "epoch", "unix_timestamp", "epoch_seconds"
        },
        .how = "'time.Instant.now()' measures how long something takes ('start.elapsed()'), 'time.DateTime.now_local()' is the date, 'time.unix()' the seconds since 1970"
    },
    .{
        .module = "time",
        .names = &.{
            "ms", "millis", "milliseconds", "millisecond", "from_ms", "from_millis"
        },
        .how = "a length of time is made with 'time.Duration.from_ms(10)' ('from_secs', 'from_ns' too)",
        .to = "Duration.from_ms", .called = true
    },
    .{
        .module = "time", .names = &.{ "secs", "seconds", "second", "from_secs", "from_seconds" },
        .how = "a length of time is made with 'time.Duration.from_secs(10)' ('from_ms', 'from_ns' too)",
        .to = "Duration.from_secs", .called = true
    },
    .{
        .module = "time",
        .names = &.{ "ns", "nanos", "nanoseconds", "us", "micros", "microseconds", "minutes", "minute", "hours" },
        .how = "a length of time is made with 'time.Duration.from_ms(10)' ('from_secs', 'from_ns' too)"
    },
    .{
        .module = "thread",
        .names = &.{ "spawn_many", "pool", "thread_pool", "scope", "scoped", "parallel", "parallel_for", "run_all" },
        .how = "several threads working together are a pool: 'const pool = try tasks.Pool.init(a, .{});' (import std.thread.tasks), then 'tasks.parallel_for(pool, n, .{}, |r| => { for i in [r.start..r.end) { … } })' for pieces of a loop, 'tasks.group(pool, |g| => …)' for different jobs"
    },
    .{
        .module = "io",
        .names = &.{
            "Loop", "EventLoop", "Runtime", "Threaded", "Reactor", "Poll", "Scheduler", "Dispatcher", "Selector"
        },
        .how = "'try io.run(|fs| => …)' starts an event loop and runs this in it; a server is 'try io.serve(.{ .port = 7000 }, |conn| => { … })'"
    },
    .{
        .module = "io", .names = &.{ "printf", "print_format", "fprintf" },
        .how = "printing is 'io.println(…)'; values go in an interpolated string, '$\"{x}\"'"
    },
    .{
        .module = "io",
        .names = &.{
            "lines", "read_lines", "line_reader", "line_iterator", "buffered_reader", "BufReader", "Scanner",
            "LineReader",
            "StreamReader"
        },
        .how = "lines are read through a buffer of your own: 'var buf: [65536]u8 = undefined; var in = f.reader(fs, &buf);' for a file, 'io.BufferedReader.init(r, &buf)' for any other reader, then 'while (try in.take_line()) |line| { … }'"
    },
    .{
        .module = "io", .names = &.{ "input", "read_line", "readln", "gets", "scanf", "scan" },
        .how = "one answer is 'try terminal.ask(a, \"name: \")' (import std.io.terminal); lines come from a reader: 'var buf: [4096]u8 = undefined; var lines = io.BufferedReader.init(io.stdin(), &buf);', then 'while (try lines.take_line()) |line| { … }'"
    },
    .{
        .module = "testing",
        .names = &.{
            "expect_equal", "expect_eq", "assert_equal", "assert_eq", "equal", "expect_equal_strings",
            "expect_equal_slices"
        },
        .how = "write the comparison itself, 'try #expect(a == b)' (it shows both sides when it fails; 'a.eql(b)' for slices)"
    },
    .{
        .module = "testing",
        .names = &.{
            "expect_near", "expect_approx_eq_abs", "expect_approx_eq_rel", "expect_close", "assert_almost_equal",
            "assert_approx_eq", "assert_close", "expect_float_eq", "approx_eq", "is_close", "near"
        },
        .how = "numbers that are only nearly equal: 'try #expect(math.approx_eq(a, b, 0.001))' (import std.core.math)"
    },
    .{
        .module = "mem", .names = &.{ "max", "min", "index_of_max", "index_of_min", "sum", "sort", "reverse" },
        .how = "it's a method of the slice: 'xs.max()', 'xs.index_of_max()', 'xs.sum()', 'xs.sort()', 'xs.reverse()' (null from the first two when there's nothing in it; of two values it's '#max(a, b)')"
    },
    .{
        .module = "mem", .names = &.{ "order", "compare", "cmp", "memcmp", "less_than", "strcmp", "order_z" },
        .how = "bytes and text are equal with 'a == b'; which one comes first is 'a.compare(b)': -1, 0 or 1"
    },
    .{
        .module = "compress",
        .names = &.{
            "zlib", "gzip", "flate", "deflate", "inflate", "GzipReader", "GzipWriter", "gzip_compress", "gunzip",
            "gzip_reader", "gzip_writer", "decompress_reader", "GzDecoder", "GzEncoder", "new_reader"
        },
        .how = "one function for all of them, the container says which: 'compress.decompress(a, data, .gzip)' (or .zlib, .raw), 'compress.compress(a, data, .{ .container = .gzip })'; a piece at a time, 'compress.Decompressor.init(a, reader, .gzip)' (its 'reader()' gives what's inside) and 'Compressor'"
    },
    .{
        .module = "fmt",
        .names = &.{ "from_hex", "parse_hex", "decode_hex", "hex_to_bytes", "unhex", "hex_decode" },
        .how = from_hex
    },
    .{
        .module = "bytes",
        .names = &.{ "from_hex", "parse_hex", "decode_hex", "hex_to_bytes", "unhex" },
        .how = from_hex
    },
    .{
        .module = "mem",
        .names = &.{ "from_hex", "parse_hex", "decode_hex", "hex_to_bytes", "unhex" },
        .how = from_hex
    },
    .{
        .module = "text",
        .names = &.{ "from_hex", "parse_hex", "decode_hex", "hex_to_bytes", "unhex" },
        .how = from_hex
    },
    .{
        .module = "tasks",
        .names = &.{ "default_pool", "global_pool", "get_pool", "pool", "init", "ThreadPool", "shared_pool" },
        .how = "a pool is made once and handed to what runs on it: 'const pool = try tasks.Pool.init(a, .{}); defer pool.deinit();'"
    },
    .{
        .module = "fmt", .names = &.{ "hex", "to_hex", "fmt_slice_hex_lower", "bytes_to_hex", "format_hex" },
        .how = "bytes are written in hex with ':x': $\"{bytes:x}\"; into a buffer and back, 'hex.encode(&buf, bytes)' and 'hex.decode(&buf, text)' (import std.core.hex)"
    },
    .{
        .module = "io",
        .names = &.{
            "buffered", "buffered_writer", "buf_writer", "new_writer", "bufio", "BufWriter", "buffered_reader",
            "buf_reader", "BufReader"
        },
        .how = "with a buffer of your own, 'var out = io.BufferedWriter.init(w, &buf)', then 'try out.flush()' at the end; reading, 'io.BufferedReader.init(r, &buf)'. io.stdout() is buffered already when it goes to a file or a pipe"
    },
    .{
        .module = "io",
        .names = &.{
            "known_folder", "home_dir", "user_home_dir", "config_dir", "user_config_dir", "data_dir", "cache_dir",
            "user_cache_dir", "app_dir",
            "app_data_dir", "special_folder"
        },
        .how = "'io.path.app_dir(a, .config, \"myapp\")' is where a program keeps its files (.config, .data, .cache, .runtime), 'io.path.home_dir(a)' the user's folder (import std.io.path)"
    },
    .{
        .module = "io", .names = &.{ "FileLock", "LockFile", "flock", "file_lock", "lockf", "lock_ex" },
        .how = "an open file locks itself: 'try f.lock(fs, .exclusive);' (other programs that lock it too wait; closing it lets go)"
    },
    .{
        .module = "terminal",
        .names = &.{
            "red", "green", "yellow", "blue", "magenta", "cyan", "white", "black", "gray", "bold", "dim", "italic",
            "underline", "bright"
        },
        .how = "colors go through paint, in a hole: '$\"{terminal.paint(x, .{ .fg = .red, .bold = true })}\"'"
    },
    .{
        .module = "io", .names = &.{ "map_file", "mmap", "map", "memory_map", "mapped_file" },
        .how = "'var f = try io.MappedFile.open(fs, path)' maps a whole file, 'f.bytes' is what's in it, 'defer f.deinit()'"
    },
    .{
        .module = "io",
        .names = &.{ "fixed_reader", "bytes_reader", "string_reader", "fixed_buffer_stream", "cursor", "byte_reader" },
        .how = "'var r = io.BytesReader.init(bytes)' reads from a piece of memory: 'r.int(u32, .big)', 'r.take(n)', 'r.byte()'; 'r.reader()' where a Reader is asked for"
    },
    .{
        .module = "mem", .names = &.{ "span", "from_cstr", "len_z", "slice_to" },
        .how = "a C string becomes a slice with 'c.span(p)' (import std.core.c)"
    },
    .{
        .module = "math",
        .names = &.{ "add", "sub", "mul", "checked_add", "checked_sub", "checked_mul", "add_overflow" },
        .how = "'#checked_add(a, b)' ('#checked_sub', '#checked_mul') is null when it doesn't fit: 'const n = #checked_add(a, b) ?? return error.overflow;'; plain '+' panics then"
    },
    .{
        .module = "math", .names = &.{ "fmod", "mod", "rem", "remainder", "modulo", "modf" },
        .how = "the remainder is written 'a % b' for integers (the sign of a); 'a.wrap(b)' is in [0, b), for floats too"
    },
    .{
        .module = "math", .names = &.{ "order", "compare", "cmp" },
        .how = "two values are compared with '<' and '=='; what sorts or keeps an order takes a function 'less(a, b)', true when 'a' goes first"
    },
    .{
        .module = "json", .names = &.{ "stringify", "dumps", "encode", "serialize", "marshal", "to_string" },
        .how = "a value turns into text with 'try json.to_text(a, value)' ('json.pretty' indents it, 'json.write(writer, value)' writes it out)",
        .to = "to_text"
    },
    .{
        .module = "websocket",
        .names = &.{ "accept", "upgrade", "handle", "serve", "connect", "dial", "client", "server", "open" },
        .how = "a request becomes one, 'var ws = try req.websocket();' in http.serve; from the other side it's 'try client.websocket(\"ws://…\", .{})'"
    },
    .{
        .module = "http", .names = &.{ "get", "post", "put", "request", "fetch", "download" },
        .how = "requests go through a client, 'const c = http.Client{ .io = io.blocking(), .a = a };': 'try c.get(url, 1 << 20)' gives the body, 'try c.fetch(url, .{ .method = .post, .body = text })' the status, the headers and a reader"
    },
    .{
        .module = "process", .names = &.{ "env", "getenv", "get_env", "environment", "env_get", "getenv_owned" },
        .how = "an environment variable is 'process.env_var(a, \"PATH\")' (null when it isn't set)"
    },
    .{
        .module = "hex",
        .names = &.{ "encode_alloc", "encode_to_string", "to_string", "hexlify", "bytes_to_hex", "to_hex" },
        .how = "bytes are written in hex with ':x': 'fmt.alloc_print(a, $\"{bytes:x}\")' (import std.core.fmt), or 'hex.encode(&buf, bytes)' into a buffer"
    },
    .{
        .module = "testing", .names = &.{ "tmp_dir", "temp_dir", "tmpdir", "TempDir", "tmp_path" },
        .how = "'var tmp = try io.TempDir.create(a, \"name\")' (std.io) makes a folder of its own, 'tmp.file(a, \"x.txt\")' is a path in it, 'defer tmp.deinit()' removes it"
    },
    .{
        .module = "io", .names = &.{ "temp_dir", "tmp_dir", "tempfile", "temp_file", "mkdtemp", "mkstemp" },
        .how = "'io.TempDir.create(a, \"name\")' makes a folder of its own and removes it on 'deinit'"
    },
    .{
        .module = "io", .names = &.{ "create", "create_file", "open", "open_file", "fopen", "open_read", "open_write" },
        .how = "a file is opened by an Io: 'io.blocking().open(path, .{})' to read, 'io.blocking().create(path)' to write a new one; whole files are 'io.read_file' and 'io.write_file'"
    },
    .{
        .module = "fs", .names = &.{ "create", "create_file", "open", "open_file", "fopen", "open_read", "open_write" },
        .how = "a file is opened by an Io: 'io.blocking().open(path, .{})' to read, 'io.blocking().create(path)' to write a new one; whole files are 'io.read_file' and 'io.write_file'"
    },
    .{
        .module = "fs",
        .names = &.{ "Dir", "cwd", "open_dir_absolute", "Directory", "DirHandle" },
        .how = "a folder is just its path, there's no handle to open: 'io.read_file(io.blocking(), a, \"dir/name\")', and what's in it is 'io.blocking().read_dir(a, \"dir\")'"
    },
    .{
        .module = "fs", .names = &.{ "append", "append_file", "append_to_file", "open_append" },
        .how = "writing at the end is a way of opening: 'const f = try io.blocking().open(path, .{ .append = true, .create = true });', then 'try f.print(io.blocking(), $\"…\\n\")'"
    },
    .{
        .module = "fs",
        .names = &.{ "list_dir", "read_dir", "listdir", "readdir", "scandir", "list_files", "entries", "glob" },
        .how = "what's in one folder is 'io.blocking().read_dir(a, path)' (given back with 'fs.free_dir(a, entries)'); every file below one is 'fs.walk(io.blocking(), a, path, null)' (with 'fs.free_walk')"
    },
    .{
        .module = "sync", .names = &.{ "Channel", "channel", "Chan", "BlockingQueue", "Queue", "mpsc", "BoundedQueue" },
        .how = "a bounded queue that can be closed is 'io.Queue(T)': 'var q = io.Queue(T).init(a, 16);', 'try q.put(io.blocking(), x)', 'while (q.get(io.blocking())) |x| { … }', 'q.close(io.blocking())'"
    },
    .{
        .module = "random", .names = &.{ "init", "new", "rand", "random", "seed", "Rng", "default_prng", "thread_rng" },
        .how = "'random.Random.init(seed)' makes one (a different seed every run is 'io.random_seed()', import std.io); then 'rng.int(u32)', 'rng.range(i32, 0, 10)', 'rng.float()', 'rng.shuffle(xs)'"
    },
    .{
        .module = "text", .names = &.{ "Builder", "StringBuilder", "StringBuffer", "Buffer", "String", "StringWriter" },
        .how = "text that grows is a 'List(u8)' (import std.core.collections): 'out.append_slice(s)', then 'out.items'; one piece with values in it is 'fmt.alloc_print(a, $\"…\")'"
    },
    .{
        .module = "text", .names = &.{ "unicode", "utf8", "grapheme", "unicode_width", "wcwidth" },
        .how = "Unicode is in this module itself: 'text.chars(s)', 'text.width(s)' (columns on a terminal), 'text.graphemes(s)', 'text.words(s)', 'text.category(cp)'"
    },
    .{
        .module = "cli",
        .names = &.{ "about", "help", "description", "doc", "help_text", "command", "Command", "Parser" },
        .how = "what '--help' says is the '///' comment in front of the field, and 'pub const about = \"…\";' in the struct itself; the struct is all there is: 'const args = cli.parse(Args);'"
    },
    .{
        .module = "cli", .names = &.{ "Table", "table", "print_table", "columns", "Columns", "tabwriter", "TabWriter" },
        .how = "columns that line up are a 'text.Table' (import std.core.text): 't.head(.{ \"name\", \"size\" })', 't.row(.{ x.name, x.size })', then 'io.print($\"{t}\")'"
    },
    .{
        .module = "cli",
        .names = &.{ "positional", "Positional", "arg", "Arg", "argument", "Argument", "option", "Option" },
        .how = "a field with a default is an option ('--port 80'), one without is given by its place; '@cli.Place' says so for one that may be left out: '@cli.Place file: ?[]const u8 = null'"
    },
    .{
        .module = "text",
        .names = &.{ "is_valid", "is_utf8", "is_valid_utf8", "validate", "validate_utf8", "valid", "check_utf8" },
        .how = "whether it's valid UTF-8 is 'text.first_invalid(s) == null' (it gives the place of the first bad byte)"
    },
    .{
        .module = "text",
        .names = &.{
            "append_utf8", "encode_utf8", "push_char", "append_char", "encode_rune", "append_rune", "from_char",
            "char_to_utf8"
        },
        .how = "one character goes into a List(u8) by 'out.print($\"{c:c}\")'; 'text.encode(cp, &buf)' writes it into a [4]u8"
    },
    .{
        .module = "text", .names = &.{ "join", "concat" },
        .how = "joining is a method of the list of texts: 'parts.join(a, \", \")'"
    },
    .{
        .module = "mem",
        .names = &.{
            "write_int", "read_int_le", "read_u16", "read_u32", "read_u64", "from_le_bytes", "from_be_bytes"
        },
        .how = "a number in bytes is read with 'mem.int_at(u16, bytes, offset, .little)' and written with 'mem.set_int_at(u16, bytes, offset, x, .little)'; one after another, 'io.BytesReader.init(bytes)' and 'io.BytesWriter'"
    },
    .{
        .module = "mem",
        .names = &.{
            "page_allocator", "default_allocator", "general_allocator", "general_purpose_allocator", "global_allocator",
            "heap_allocator", "system_allocator", "malloc_allocator", "gpa"
        },
        .how = "the general one is 'mem.c_allocator()'", .to = "c_allocator()"
    },
    .{
        .module = "mem", .names = &.{ "ArenaAllocator", "arena", "ArenaAlloc", "Bump", "BumpAllocator" },
        .how = "an arena is 'mem.Arena': 'var arena = mem.Arena.init(mem.c_allocator());', 'defer arena.deinit();', then 'arena.allocator()'",
        .to = "Arena"
    },
    .{
        .module = "mem",
        .names = &.{ "DebugAllocator", "GeneralPurposeAllocator", "GeneralPurpose", "LeakAllocator", "TestAllocator" },
        .how = "the general one is 'mem.c_allocator()'; leaks are found by tests: what 'testing.allocator()' gave and never got back is listed, with where it was allocated"
    },
    .{
        .module = "num",
        .names = &.{
            "to_bytes", "to_le_bytes", "to_be_bytes", "int_to_bytes", "write_int", "put_int", "from_bytes", "read_int"
        },
        .how = "a number's bytes are 'mem.bytes_of(u32, x, .little)' and back 'mem.read(u32, bytes, .little)' (import std.core.mem); many in a row go through 'io.BytesWriter' and 'io.BytesReader'"
    },
    .{
        .module = "mem",
        .names = &.{ "memset", "fill" },
        .how = "bytes are filled with 'mem.set(bytes, value)', any slice with 'xs.fill(value)'"
    },
    .{
        .module = "mem",
        .names = &.{ "dupe_z", "dupeZ", "to_cstring", "c_string", "strdup" },
        .how = "a copy with a 0 at the end, for C: 'c.dupe_z(a, s)' (import std.core.c), released with 'c.free_z(a, p)'"
    },
};

/// 模块 m 里没有、它下面的一个模块里有：在哪个里（thread.Mutex 在 std.thread.sync）；没有是 null。from 是在哪个模块里问的：
/// 别的包只看得见 m 转出的那几个（kit 的 shared/color.bsl 转出来叫 kit.color），照转出的名字说，没转出的不提
pub fn in_submodule(m: *Checker, name: []const u8, from: u32) ?Whereabouts {
    const units = m.w.prog.units.items;
    const top = m.src().prefix;
    for *x, i in m.w.mods, [0..) {
        if (i >= units.len or units[i].is_c) continue;
        const path = units[i].prefix;
        if (path.len <= top.len + 1 or !path.starts_with(top) or path[top.len] != '.') continue;
        const s = lookup.exports(x, name) ?? continue;
        if (!s.is_pub or s.kind == .alias or s.kind == .module or s.kind == .builtin_module) continue;
        var shown = path;
        for *e in m.symbols.items {
            if (e.is_pub and e.kind == .module and e.unit == i) shown = fmt.alloc_print(m.al(), $"{top}.{e.name}");
        }
        if (shown == path and units[i].package != units[from].package) { // 上面哪一级转出的（std.core 的 pub import .math.random;）
            var parts: RawList([]const u8) = .{};
            for part in path.split(".") { parts.push(m.al(), part); }
            shown = given_out_as(m, parts.items) ?? (return in_outer(m, name) ?? continue); // 模块没转出、名字转出了的（io.fs.Watcher 是 io.Watcher）
        }
        const last = shown[(shown.last_index_of(".").! + 1) ..];
        return .{
            .how = fmt.alloc_print(m.al(), $"it's in '{shown}': 'import {shown};', then '{last}.{name}'"),
            .path = fmt.alloc_print(m.al(), $"{shown}.{name}")
        };
    }
    return null;
}

/// 模块 m（一个文件夹的 index.bsl）底下的文件里有这个 pub 的名字、没转出来：是哪个文件；没有是 null
pub fn kept_inside(m: *Checker, name: []const u8) ?[]const u8 {
    const units = m.w.prog.units.items;
    const top = m.src().prefix;
    for *x, i in m.w.mods, [0..) {
        if (i >= units.len or units[i].is_c or units[i].package != m.src().package) continue;
        const path = units[i].prefix;
        if (path.len <= top.len + 1 or !path.starts_with(top) or path[top.len] != '.') continue;
        const s = lookup.exports(x, name) ?? continue;
        if (s.is_pub and s.kind not in .{ .alias, .module, .builtin_module }) return path;
    }
    return null;
}

/// 标准库里有名的那些（std_names）：mem.List 是 std.core.collections 的，没 import 过也认得；没有是 null
pub fn in_std(m: *Checker, name: []const u8) ?Whereabouts {
    for x in std_names {
        if (x[0] != name) continue;
        return .{
            .how = fmt.alloc_print(m.al(), $"it's in '{x[1]}': 'import {x[1]}.{{{name}}};'"),
            .path = fmt.alloc_print(m.al(), $"{x[1]}.{name}")
        };
    }
    return null;
}

/// 一个名字其实在哪：怎么说、全名（std.thread.sync.Mutex）
pub const Whereabouts = struct { how: []const u8, path: []const u8 };

/// 模块 m 里没有、同一个包别的文件夹有一字不差的：说是哪个；两三个都有的全说（path 是空的，换成哪个说不准）
pub fn in_package(m: *Checker, name: []const u8) ?Whereabouts {
    const units = m.w.prog.units.items;
    const a = m.al();
    var places: []const u8 = "";
    var one: []const u8 = "";
    var n: u32 = 0;
    for *x, i in m.w.mods, [0..) {
        if (i >= units.len or i == m.unit as usize or units[i].is_c or !units[i].is_index) continue;
        if (units[i].package != m.src().package) continue;
        const s = lookup.exports(x, name) ?? continue;
        if (s.kind == .module or s.kind == .builtin_module) continue;
        n += 1;
        if (n > 3) return null; // 到处都有的（init）说了也没用
        one = units[i].prefix;
        places = fmt.alloc_print(a, $"{places}{if (n > 1) " and " else ""}'{one}'");
    }
    if (n == 0) return null;
    return .{
        .how = if (n == 1) fmt.alloc_print(a, $"it's in {places}: 'import {one}.{{{name}}};'")
            else fmt.alloc_print(a, $"it's in {places}"),
        .path = if (n == 1) fmt.alloc_print(a, $"{one}.{name}") else ""
    };
}

/// 模块 m 里没有、它外面的一层对外有：io.fs.Watcher 是 io.Watcher
pub fn in_outer(m: *Checker, name: []const u8) ?Whereabouts {
    const units = m.w.prog.units.items;
    var top = m.src().prefix;
    while (top.last_index_of(".")) |k| {
        top = top[0..k];
        for *x, i in m.w.mods, [0..) {
            if (i >= units.len or !units[i].is_index or units[i].prefix != top) continue;
            const s = lookup.exports(x, name) ?? continue;
            const last = if (top.last_index_of(".")) |j| top[j + 1 ..] else top;
            if (s.kind == .module) return .{ // io.fs.path：path 是旁边的模块
                .how = fmt.alloc_print(
                    m.al(), $"it's the module '{top}.{name}', written '{last}.{name}' (import {top})"
                ),
                .path = fmt.alloc_print(m.al(), $"{top}.{name}")
            };
            if (s.kind == .builtin_module) continue;
            return .{
                .how = fmt.alloc_print(m.al(), $"it's '{last}.{name}' (import {top})"),
                .path = fmt.alloc_print(m.al(), $"{top}.{name}")
            };
        }
    }
    return null;
}

/// 模块 prefix（std.core.fmt.json）里没有 name：别的语言里它在这儿、这里怎么写；没有话说是 null
pub fn module_way(prefix: []const u8, name: []const u8) ?*const ModuleWay {
    if (!prefix.starts_with("std.")) return null;
    const last = if (prefix.last_index_of(".")) |i| prefix[i + 1 ..] else prefix;
    for *w in &module_ways {
        if (w.module != last) continue;
        for x in w.names { if (same_loosely(x, name)) return w; }
    }
    return null;
}

/// heap.Arena 换成 mem.Arena，那个模块没 import 的一起补上。at 的末尾是 name
pub fn move_fix(from: *Checker, at: Span, name: []const u8, path: []const u8) void {
    const c = &from.w.mods[at.unit]; // from 是 heap 那个模块，要改的是写它的文件
    const whole = with_module(c, at, name) ?? return;
    const module = path[0..path.last_index_of(".").!];
    const last = module[module.last_index_of(".").! + 1 ..];
    const write = fmt.alloc_print(c.al(), $"{last}.{path[module.len + 1 ..]}");
    const title = fmt.alloc_print(c.al(), $"change to '{write}'");
    const here = &c.w.prog.units.items[c.unit];
    for *s in c.symbols.items { if (s.kind == .module and s.name == last) return c.fix(title, whole, write); }
    const put = import_line(c.al(), here.text, fmt.alloc_print(c.al(), $"import {module};"));
    c.w.fix(title, &.{
        .{ .span = whole, .text = write },
        .{ .span = .{ .unit = c.unit, .begin = put.begin, .end = put.end }, .text = put.text }
    });
}

/// at 的末尾是 模块.name 的 name：连模块名一起的那一段（math.max 换成 #max 用）；前面不是单独一个名字的是 null
pub fn with_module(c: *Checker, at: Span, name: []const u8) ?Span {
    const text = c.w.prog.units.items[at.unit].text;
    const dot = at.end as usize - name.len;
    if (dot == 0 or text[dot - 1] != '.') return null;
    var i = dot - 1;
    while (i > 0 and (ascii.is_alnum(text[i - 1]) or text[i - 1] == '_')) i -= 1;
    if (i == dot - 1 or (i > 0 and text[i - 1] in .{ '.', ')', ']' })) return null;
    return .{ .unit = at.unit, .begin = i as u32, .end = at.end };
}

/// 同 with_module，前面几段都算上：io.fs.stat 的整个
pub fn with_path(c: *Checker, at: Span) ?Span {
    const text = c.w.prog.units.items[at.unit].text;
    var i = at.begin as usize;
    while (i > 0 and (ascii.is_alnum(text[i - 1]) or text[i - 1] in .{ '_', '.' })) i -= 1;
    if (i > 0 and text[i - 1] in .{ ')', ']', '"' }) return null;
    return .{ .unit = at.unit, .begin = i as u32, .end = at.end };
}

/// 标准库里平常叫 name 的模块的路径
pub fn std_module_path(name: []const u8) ?[]const u8 {
    for x in std_modules { if (x[0] == name) return x[1]; }
    for x in std_deeper { if (x[0] == name) return x[1]; }
    return null;
}

// 写在 import 里才认的：名字太平常（path、url），没认出来的 path.x 多半是局部变量写错了，不往这儿指
const std_deeper = [_][2][]const u8{
    .{ "html", "std.core.text.html" }, .{ "url", "std.core.text.url" }, .{ "glob", "std.core.text.glob" },
    .{ "diff", "std.core.text.diff" },
    .{ "path", "std.io.path" },
    .{ "log", "std.diag.log" },
    .{ "logging", "std.diag.log" },
    .{ "terminal", "std.io.terminal" }, .{ "websocket", "std.http.websocket" }, .{ "markdown", "std.markdown" },
    .{ "system", "std.io.system" },
    .{ "tls", "std.tls" }, .{ "jsonrpc", "std.jsonrpc" }, .{ "lsp", "std.lsp" }, .{ "mcp", "std.mcp" },
    .{ "jwt", "std.crypto.jwt" },
    .{ "jose", "std.crypto.jwt" },
    .{ "totp", "std.crypto.totp" },
    .{ "otp", "std.crypto.totp" },
    .{ "base32", "std.core.base32" },
    .{ "email", "std.mail" },
    .{ "excel", "std.xlsx" },
    .{ "smtp", "std.mail" },
    .{ "mime", "std.mail" },
    .{ "charset", "std.core.text.charset" },
    .{ "encoding", "std.core.text.charset" },
    .{ "iconv", "std.core.text.charset" },
    .{ "codecs", "std.core.text.charset" },
};

/// 标准库里没有、常有人找的模块：说用什么。不认识是空的
pub fn no_such_std(name: []const u8) []const u8 {
    if (name in .{ "yaml", "ini", "config" })
        return "the standard library reads JSON ('std.core.json'; with comments and trailing commas too: 'json.parse(T, a, text, .{ .jsonc = true })') TOML ('std.core.toml') and XML ('std.core.xml'), not this";
    if (name in .{ "sql", "orm", "database", "db", "sqlite", "postgres", "mysql" })
        return "databases are packages of their own: 'basalt add https://github.com/kenconnet666/basalt-query'";
    return "";
}

// 没 import 就用了的标准库模块：平常叫的名字 → 路径（io.println 报 unknown name 'io' 时说 import 哪个、带改法）。
// 只收名字不容易和局部变量撞的；路径都在不在由下面的测试核对
const std_modules = [_][2][]const u8{
    .{ "io", "std.io" }, .{ "fmt", "std.core.fmt" }, .{ "mem", "std.core.mem" }, .{ "math", "std.core.math" },
    .{ "time", "std.core.time" }, .{ "testing", "std.core.testing" }, .{ "thread", "std.thread" },
    .{ "process", "std.io.process" }, .{ "net", "std.io.net" }, .{ "fs", "std.io.fs" }, .{ "sync", "std.thread.sync" },
    .{ "text", "std.core.text" }, .{ "ascii", "std.core.text.ascii" }, .{ "str", "std.core.str" },
    .{ "regex", "std.core.regex" },
    .{ "base64", "std.core.base64" }, .{ "base32", "std.core.base32" },
    .{ "hex", "std.core.hex" },
    .{ "hash", "std.core.hash" },
    .{ "json", "std.core.json" }, .{ "toml", "std.core.toml" }, .{ "xml", "std.core.xml" },
    .{ "csv", "std.core.csv" },
    .{ "schema", "std.core.schema" },
    .{ "bytes", "std.core.bytes" },
    .{ "num", "std.core.num" },
    .{ "random", "std.core.random" },
    .{ "rand", "std.core.random" },
    .{ "rng", "std.core.random" },
    .{ "simd", "std.core.simd" },
    .{ "decimal", "std.core.decimal" }, .{ "fixed", "std.core.fixed" }, .{ "atomic", "std.core.atomic" },
    .{ "collections", "std.core.collections" }, .{ "sort", "std.core.sort" }, .{ "slice", "std.core.slice" },
    .{ "seq", "std.core.seq" },
    .{ "types", "std.core.types" },
    .{ "fsm", "std.core.fsm" },
    .{ "ecs", "std.core.ecs" },
    .{ "c", "std.core.c" },
    .{ "co", "std.core.co" }, .{ "context", "std.core.context" }, .{ "prof", "std.core.prof" }, .{ "heap", "std.heap" },
    .{ "builtin", "builtin" }, .{ "tasks", "std.thread.tasks" }, .{ "channel", "std.thread.channel" },
    .{ "cli", "std.io.process.cli" },
    .{ "zstd", "std.compress.zstd" },
    .{ "zip", "std.compress.zip" },
    .{ "tar", "std.compress.tar" },
    .{ "crypto", "std.crypto" }, .{ "http", "std.http" }, .{ "compress", "std.compress" }, .{ "gpu", "std.gpu" },
    .{ "html", "std.core.text.html" }, .{ "url", "std.core.text.url" }, .{ "glob", "std.core.text.glob" },
    .{ "diff", "std.core.text.diff" }, .{ "path", "std.io.path" }, .{ "terminal", "std.io.terminal" },
    .{ "markdown", "std.markdown" },
    .{ "websocket", "std.http.websocket" },
    .{ "tls", "std.tls" },
    .{ "mcp", "std.mcp" }, .{ "mail", "std.mail" }, .{ "xlsx", "std.xlsx" }, .{ "charset", "std.core.text.charset" },
    .{ "jwt", "std.crypto.jwt" }, .{ "totp", "std.crypto.totp" },
    .{ "lsp", "std.lsp" }, .{ "leb128", "std.core.mem.leb128" },
};

// 标准库里常用、要 import 才有的名字（容器）：名字 → 在哪个模块
const std_names = [_][2][]const u8{
    .{ "List", "std.core.collections" }, .{ "RawList", "std.core.collections" }, .{ "HashMap", "std.core.collections" },
    .{ "Set", "std.core.collections" }, .{ "Deque", "std.core.collections" },
    .{ "PriorityQueue", "std.core.collections" }, .{ "BitSet", "std.core.collections" },
    .{ "SmallList", "std.core.collections" }, .{ "ArrayHashMap", "std.core.collections" },
    .{ "Channel", "std.thread" }, .{ "Mutex", "std.thread.sync" }, .{ "RwLock", "std.thread.sync" },
    .{ "Atomic", "std.core.atomic" }, .{ "Writer", "std.io" }, .{ "Reader", "std.io" }, // fmt.Writer
    .{ "Condition", "std.thread.sync" }, .{ "Semaphore", "std.thread.sync" }, .{ "WaitGroup", "std.thread.sync" },
    .{ "c_int", "std.core.c" }, .{ "c_uint", "std.core.c" }, .{ "c_long", "std.core.c" }, .{ "c_ulong", "std.core.c" },
    .{ "c_char", "std.core.c" }, .{ "c_short", "std.core.c" }, .{ "c_ushort", "std.core.c" },
    .{ "c_longlong", "std.core.c" }, .{ "c_ulonglong", "std.core.c" },
};

// 别的语言里随手就调的函数，这里是另一种写法。rewrite：写法能直接换时怎么换（实参的个数对不上就只说、不带改法）
const Rewrite = enum {
    none,
    builtin, // 名字前面加 #（to 不空时名字也换成 to）
    check, // assert(x) → if (!(x)) #panic("assertion failed")
    len, // len(x) → x.len
    cast, // int(x) → x as to
    range, // range(n) → [0..n)、range(a, b) → [a..b)
    arg, // Ok(x)、Some(x) → x
    not, // not(x) → !(x)
    method, // sum(xs) → xs.sum()
};

const Elsewhere = struct { names: []const []const u8, how: []const u8, rewrite: Rewrite = .none, to: []const u8 = "" };

const parsing_int =
    "text is read as a number with 'fmt.parse_int(i32, s, 10)' (import std.core.fmt); it can fail, so 'try' it or give a 'catch'";
const parsing_float =
    "text is read as a number with 'fmt.parse_float(f64, s)' (import std.core.fmt); it can fail, so 'try' it or give a 'catch'";
const printing = "printing is 'io.println(…)' (import std.io); values go in an interpolated string, '$\"{x}\"'";
const allocating =
    "memory comes from an allocator: 'mem.alloc(a, T, n)' with 'mem.free(a, s)', or 'mem.create(a, T)' with 'mem.destroy(a, p)' (import std.core.mem)";
const functions_elsewhere = [_]Elsewhere{
    .{
        .names = &.{
            "min", "max", "abs", "sqrt", "floor", "ceil", "round", "trunc", "pow", "sin", "cos", "tan", "asin", "acos",
            "atan", "atan2", "exp", "log2", "log10", "panic", "size_of", "align_of", "offset_of", "type_name"
        },
        .how = "it's a builtin, written with '#'",
        .rewrite = .builtin
    },
    .{ .names = &.{"sizeof"}, .how = "the size of a type is '#size_of(T)'", .rewrite = .builtin, .to = "size_of" },
    .{
        .names = &.{"clamp"},
        .how = "numbers and vectors have it as a method: 'x.clamp(lo, hi)'",
        .rewrite = .method,
        .to = "clamp"
    },
    .{
        .names = &.{"alignof"},
        .how = "the alignment of a type is '#align_of(T)'",
        .rewrite = .builtin,
        .to = "align_of"
    },
    .{ .names = &.{"offsetof"}, .how = "a field's offset is '#offset_of(T, \"field\")'" },
    .{
        .names = &.{ "len", "length", "size", "count", "strlen" },
        .how = "the length is the field 'len': write 'x.len'",
        .rewrite = .len
    },
    .{
        .names = &.{"make"},
        .how = "a list that grows is 'List(T).init(a)' (import std.core.collections.{List}), a slice of a known length 'mem.alloc(a, T, n)', a map 'HashMap(K, V)'"
    },
    .{ .names = &.{"append"}, .how = "a List grows with 'xs.push(x)', by several with 'xs.append_slice(ys)'" },
    .{
        .names = &.{ "delete", "del" },
        .how = "'m.remove(key)' takes an entry out of a map, 'xs.remove(i)' an item out of a List; memory is given back with 'mem.destroy(a, p)'"
    },
    .{
        .names = &.{ "new", "alloc" },
        .how = "one value on the heap is 'mem.new(a, T{ … })' or 'mem.create(a, T)' (import std.core.mem)"
    },
    .{ .names = &.{"int"}, .how = "convert with 'as': 'x as i32'", .rewrite = .cast, .to = "i32" },
    .{ .names = &.{"long"}, .how = "convert with 'as': 'x as i64'", .rewrite = .cast, .to = "i64" },
    .{ .names = &.{ "float", "double" }, .how = "convert with 'as': 'x as f64'", .rewrite = .cast, .to = "f64" },
    .{
        .names = &.{ "str", "string", "String", "to_string", "toString", "repr" },
        .how = "a value turns into text inside an interpolated string: 'io.println($\"{x}\")' prints it, 'fmt.alloc_print(a, $\"{x}\")' builds the text"
    },
    .{
        .names = &.{"range"},
        .how = "a range is written with brackets: '[0..n)' leaves n out, '[lo..hi]' takes hi",
        .rewrite = .range
    },
    .{
        .names = &.{ "Ok", "Some", "Just" },
        .how = "there's nothing to wrap it in: a value goes where a '?T' or '!T' is wanted as itself ('return x;')",
        .rewrite = .arg
    },
    .{
        .names = &.{ "Err", "Error" },
        .how = "an error is returned by its name: 'return error.not_found;' (the return type is '!T')"
    },
    .{ .names = &.{"not"}, .how = "'not' is written '!' here ('!done')", .rewrite = .not },
    .{
        .names = &.{ "parseInt", "parse_int", "atoi", "atol", "stoi", "strtol", "to_int" },
        .how = parsing_int
    },
    .{ .names = &.{ "parseFloat", "parse_float", "atof", "stof", "stod", "strtod", "to_float" }, .how = parsing_float },
    .{ .names = &.{"sum"}, .how = "it's a method of slices: 'xs.sum()'", .rewrite = .method, .to = "sum" },
    .{
        .names = &.{"sort"},
        .how = "it's a method of slices: 'xs.sort()' (it sorts in place)",
        .rewrite = .method,
        .to = "sort"
    },
    .{
        .names = &.{"sorted"},
        .how = "sorting is done in place, 'xs.sort()': to keep the original, copy it first ('mem.dupe(a, T, xs)')"
    },
    .{
        .names = &.{ "typeof", "type_of", "typeOf", "decltype", "typeid", "get_type" },
        .how = "the type of a value is '#TypeOf(x)' (its name as text: '#type_name(#TypeOf(x))')"
    },
    .{ .names = &.{ "print", "println", "printf", "fprintf", "puts", "echo" }, .how = printing },
    .{
        .names = &.{ "input", "prompt", "readline", "readLine", "gets", "ask", "raw_input" },
        .how = "a question is asked with 'try terminal.ask(a, \"name: \")' (import std.io.terminal); all the lines of the input come from 'io.BufferedReader.init(io.stdin(), &buf)' and 'while (try in.take_line()) |line|'"
    },
    .{
        .names = &.{ "confirm", "yes_no" },
        .how = "a yes or no is asked with 'try terminal.confirm(\"delete them?\")' (import std.io.terminal)"
    },
    .{ .names = &.{ "malloc", "calloc", "realloc", "free" }, .how = allocating },
    .{ .names = &.{"exit"}, .how = "leave the program with 'process.exit(code)' (import std.io.process)" },
    .{
        .names = &.{ "sleep", "usleep", "Sleep", "delay" },
        .how = "a thread waits with 'thread.sleep(.from_ms(5))' (import std.thread; the argument is a time.Duration)"
    },
    .{
        .names = &.{ "rand", "random", "srand", "randint" },
        .how = "random numbers come from a generator you seed: 'var rng = random.Random.init(io.random_seed());' then 'rng.range(i32, 1, 7)', 'rng.float()' (import std.core.random, std.io)"
    },
    .{
        .names = &.{ "strcmp", "strncmp", "memcmp", "strcasecmp" },
        .how = "text and slices are compared with '==' (the same bytes); which sorts first is 'mem.less(a, b)' (import std.core.mem)"
    },
    .{
        .names = &.{ "expectError", "expect_error", "assert_error", "assertError" },
        .how = "a test checks which error comes out with 'try #expect_error(error.name, f())'", .rewrite = .builtin,
        .to = "expect_error"
    },
    .{
        .names = &.{"assert"},
        .how = "there's no assert: write 'if (!cond) #panic(\"…\")' (in a test, 'try #expect(cond)')", .rewrite = .check
    },
};

const printers = [_][]const u8{ "console", "System", "Console", "cout", "stdout", "stderr" };

/// 从 at 起写的是标准库的整条路径（std.core.collections.List(i32)、std.io.println）：该 import 什么、然后怎么写；不是就是 null
pub fn std_path(c: *Checker, at: Span) ?StdPath {
    if (at.unit >= c.w.prog.units.items.len) return null;
    const text = c.w.prog.units.items[at.unit].text[at.begin..];
    if (!text.starts_with("std.")) return whole_path(c, at, text);
    if (from_zig.general_allocator(c, at)) |whole| return whole;
    if (from_zig.name_at(c.al(), text)) |z| {
        const n = z[0].len;
        return .{
            .how = fmt.alloc_print(
                c.al(),
                $"in this standard library it's '{z[1].trim_end()}{if (z[1].ends_with(", ")) " V)" else ""}' ('import {z[2]};' or the name from it)"
            ),
            .at = .{ .unit = at.unit, .begin = at.begin, .end = at.begin + n as u32 }, .write = z[1]
        };
    }
    var end: usize = 0;
    var cut: usize = 0; // 最后一段从哪开始：第一个大写开头的（类型），没有就是最后一段
    while (end < text.len and (ascii.is_alnum(text[end]) or text[end] == '_' or text[end] == '.')) : (end += 1) {
        if (text[end] != '.') continue;
        if (cut > 0 and ascii.is_upper(text[cut])) break;
        cut = end + 1;
    }
    var module = text[0 .. #max(cut, 1) - 1];
    const last = text[cut..end];
    const whole = Span{ .unit = at.unit, .begin = at.begin, .end = at.begin + end as u32 };
    for kind in [_][]const u8{ "f16", "f32", "f64" } { // std.math.inf(f32)（Zig）
        const call = fmt.alloc_print(c.al(), $"({kind})");
        if (last not in .{ "inf", "nan" } or !text[end..].starts_with(call)) continue;
        return .{
            .how = fmt.alloc_print(
                c.al(), $"it's 'math.{last}' here, an f64: for an f32 write 'math.{last} as f32' (import std.core.math)"
            ),
            .at = .{ .unit = at.unit, .begin = at.begin, .end = whole.end + call.len as u32 },
            .write = if (kind == "f64") fmt.alloc_print(c.al(), $"math.{last}")
                else fmt.alloc_print(c.al(), $"(math.{last} as {kind})")
        };
    }
    if (limit_elsewhere(last, .module)) |how| return .{ .how, .at = whole, .write = limit_name(last) ?? "" }; // std.math.maxInt（Zig）：这里不在那个模块里
    const written = module;
    module = from_zig.std_module(c, module) ?? module;
    if (module != "std" and last.len != 0 and !c.w.prog.std_has(module)) { // 这里没有那个模块：别让人去 import 它
        var parts = RawList([]const u8){};
        for x in written.split(".") { parts.push(c.al(), x); }
        return .{
            .how = fmt.alloc_print(c.al(), $"no module '{written}': {c.w.prog.std_hint(parts.items)}"),
            .at = whole
        };
    }
    if (module == "std" or last.len == 0)
        return .{
            .how = "a module is used by the name it's imported under: after 'import std.io;' it's 'io.println(…)'",
            .at = whole
        };
    return shorter(c, whole, module, last);
}

// 别的包的整条路径（engine.render.save_png(…)）：最长的那个对得上的模块
fn whole_path(c: *Checker, at: Span, text: []const u8) ?StdPath {
    var module: []const u8 = "";
    for *u in c.w.prog.units.items {
        const p = u.prefix;
        if (p.len > module.len
                and p.contains(".")
                and text.len > p.len + 1
                and text[p.len] == '.'
                and text.starts_with(p))
            module = p;
    }
    if (module.len == 0) return null;
    const from = module.len + 1;
    var end = from;
    while (end < text.len and (ascii.is_alnum(text[end]) or text[end] == '_')) end += 1;
    if (end == from) return null;
    return shorter(c, .{ .unit = at.unit, .begin = at.begin, .end = at.begin + end as u32 }, module, text[from..end]);
}

// 整条路径 module.last 该怎么写：import 以后只写短的。该补的那条 import 是下一遍的事（“不认识的名字”带着它的改法）
fn shorter(c: *Checker, whole: Span, module: []const u8, last: []const u8) StdPath {
    if (ascii.is_upper(last[0]))
        return .{
            .how = fmt.alloc_print(
                c.al(),
                $"names aren't written with their whole path: 'import {module}.{{{last}}};' at the top, then '{last}'"
            ),
            .at = whole, .write = last
        };
    const short = module[module.last_index_of(".").! + 1 ..];
    return .{
        .how = fmt.alloc_print(
            c.al(), $"names aren't written with their whole path: 'import {module};' at the top, then '{short}.{last}'"
        ),
        .at = whole, .write = fmt.alloc_print(c.al(), $"{short}.{last}")
    };
}

/// 写成整条路径的：怎么说、那条路径在哪、换成什么（空的是没有改法）
pub const StdPath = struct {
    how: []const u8, at: Span, write: []const u8 = "",
    edits: []const Edit = &.{}, // 要一起改几处的

    /// 上一条报的带上改法
    pub fn offer(self: *const StdPath, c: *Checker) void {
        if (self.edits.len != 0) c.w.fix(self.write, self.edits)
        else if (self.write.len != 0) c.fix(fmt.alloc_print(c.al(), $"write '{self.write}'"), self.at, self.write);
    }
};

/// 不认识的名字是别的语言里现成的对象（console.log、System.out、Math.sqrt）：这里怎么写；不是就是 null
pub fn name_elsewhere(name: []const u8) ?[]const u8 {
    for word in printers {
        if (word == name) return printing;
    }
    if (name == "Math")
        return "math is the builtins ('#sqrt(x)', '#min(a, b)', '#abs(x)', …) and the module std.core.math";
    if (name in .{ "Integer", "Double", "Float", "Number", "strconv" }) return parsing_int;
    const how = switch (name) {
        "map", "dict" => "a map is a 'HashMap(K, V)' of std.core.collections: 'var m: HashMap([]const u8, u32) = .{}; m.put(a, k, v); if (m.get(k)) |v| …'",
        "strings" => "text has these as methods: 's.split(\",\")', 's.contains(x)', 's.trim()', 's.replace(a, old, new)'",
        "zlib", "gzip", "deflate", "flate" =>
            "it's 'compress.compress(a, data, .{ .container = .gzip })' and 'compress.decompress(a, data, .gzip)', '.zlib' and '.raw' too (import std.compress)",
        "sha256", "sha1", "sha512", "md5", "hashlib" =>
            "it's in std.crypto: 'const d = crypto.Sha256.hash(data);', printed as text with '$\"{d:x}\"' (import std.crypto)",
        "uuid", "uuidv4" => "it's 'crypto.uuid_v4()', 'crypto.uuid_v7(ms)' for ones that sort by time (import std.crypto)",
        "env", "getenv", "environ" => "a variable of the environment is 'try process.env_var(a, \"HOME\")', null when it isn't set (import std.io.process)",
        "log", "logging", "logger" => "a line of the log is 'log.info($\"…\")', '.warn', '.err', '.debug' (import std.diag.log)",
        "yaml", "ini", "sqlite", "postgres", "mysql" => no_such_std(name),
        "errors" => "an error is just its name, made where it's returned: 'return error.not_found;'",
        "JSON" => "JSON is read with 'json.parse(T, a, text)' and written with 'json.to_text(a, x)' (import std.core.json)",
        "sort" => "a slice sorts itself: 'xs.sort()', 'xs.sort_by(|x, y| => x.age < y.age)'",
        "os", "sys" => "arguments, the environment and leaving the program are in std.io.process (process.args(a), process.env_var(a, \"HOME\"), process.exit(1)), files in std.io",
        "Object" => "the fields of a type are '#fields(T)'; a map is looped over with 'for e in m { … e.key … e.value … }'",
        else => ""
    };
    if (how.len != 0) return how;
    return limit_elsewhere(name, .name);
}

// 测试框架里的断言（assert_eq(a, b)、ASSERT_TRUE(x)、Jest 的 expect(a).toBe(b)）：测试里是 try #expect(…)，
// 别处是 if (…) #panic(…)。写成内建的（#expect_eq）也认。报了是 true
pub fn test_check(b: *Body, call: ast.Span, at: Span, args: []*ast.Node, name: []const u8) bool {
    const c = b.x.c;
    const Kind = enum { equal, differ, yes, no };
    const kind: Kind = switch (name) {
        "assert_eq", "assertEq", "assertEqual", "assertEquals", "assert_equal", "assert_equals", "ASSERT_EQ",
        "EXPECT_EQ", "expect_eq", "expectEqual", "debug_assert_eq" => .equal,
        "assert_ne", "assertNotEqual", "assertNotEquals", "assert_not_equal", "ASSERT_NE", "EXPECT_NE", "expect_ne" => .differ,
        "assertTrue", "assert_true", "ASSERT_TRUE", "EXPECT_TRUE", "expectTrue", "expect", "assertThat" => .yes,
        "assertFalse", "assert_false", "ASSERT_FALSE", "EXPECT_FALSE", "expectFalse" => .no,
        else => return false
    };
    const text = c.w.prog.units.items[at.unit].text;
    var whole = b.at(call);
    const part: Fn(usize) []const u8 = |i| => n_text(b, args[i].span);
    var good: []const u8 = "";
    var flipped: []const u8 = "";
    if (kind in .{ .equal, .differ }) {
        if (args.len >= 2) {
            const l = zig.side(c.al(), part(0));
            const r = zig.side(c.al(), part(1));
            good = fmt.alloc_print(c.al(), $"{l} {if (kind == .equal) "==" else "!="} {r}");
            flipped = fmt.alloc_print(c.al(), $"{l} {if (kind == .equal) "!=" else "=="} {r}");
        }
    } else if (args.len >= 1) {
        good = part(0);
        flipped = if (good.contains(" ")) fmt.alloc_print(c.al(), $"!({good})")
            else fmt.alloc_print(c.al(), $"!{good}");
        for m in [_][]const u8{
            ".toBe(", ".toEqual(", ".toStrictEqual(", ".to_be(", ".to_equal(", ".isEqualTo(", ".is_equal_to("
        } {
            if (!text[whole.end as usize ..].starts_with(m)) continue;
            const from = whole.end as usize + m.len;
            const end = closed_at(text, from) ?? return false;
            const l = zig.side(c.al(), part(0));
            const r = zig.side(c.al(), text[from..end]);
            good = fmt.alloc_print(c.al(), $"{l} == {r}");
            flipped = fmt.alloc_print(c.al(), $"{l} != {r}");
            whole.end = end as u32 + 1;
        }
        if (kind == .no) .{ good, flipped } = .{ flipped, good };;
    }
    const tests = lookup.in_test_code(c, at);
    const shown = if (good.len != 0) good else "a == b";
    const new = if (tests) fmt.alloc_print(c.al(), $"try #expect({shown})")
        else fmt.alloc_print(
            c.al(),
            $"if ({if (flipped.len != 0) flipped else "a != b"}) #panic(\"expected {if (shown.contains("\"")) "something else" else shown}\")"
        );
    const how = if (tests) "a test checks with" else "there's no assert; write";
    const sort = if (text[at.begin as usize] == '#') "builtin '#" else "function '";
    c.err(
        "S001", at,
        fmt.alloc_print(
            c.al(),
            $"unknown {sort}{name}': {how} '{new}'{if (tests) " (it shows both sides when it fails)" else ""}"
        )
    );
    if (good.len == 0) return true;
    const before = text[0 .. whole.begin as usize].trim_end();
    const tried = tests
        and (before == "try" or before.ends_with(" try") or before.ends_with("\ntry") or before.ends_with("\ttry"));
    c.fix(fmt.alloc_print(c.al(), $"write '{new}'"), whole, if (tried) new["try ".len..] else new);
    return true;
}

/// text[from] 前面是个左括号：配它的右括号在哪；字符串里的不算
pub fn closed_at(text: []const u8, from: usize) ?usize {
    var depth: usize = 1;
    var quoted = false;
    var i = from;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (quoted) { if (ch == '\\') i += 1 else if (ch == '"') quoted = false; continue; }
        if (ch == '"') quoted = true;
        if (ch in .{ '(', '[', '{' }) depth += 1;
        if (ch not in .{ ')', ']', '}' }) continue;
        depth -= 1;
        if (depth == 0) return i;
    }
    return null;
}

/// 没有的函数 name 是别的语言里随手就调的（len(xs)、sizeof(T)、int(x)、str(x)、range(n)、sqrt、printf、malloc……）：
/// 说这里怎么写，写法能直接换的带改法。报了是 true。call：整个调用；callee：函数的名字；args：实参
pub fn function_elsewhere(b: *Body, call: ast.Span, callee: ast.Span, args: []*ast.Node, name: []const u8) bool {
    const c = b.x.c;
    const at = b.at(callee);
    if (at.unit >= c.w.prog.units.items.len) return false;
    const text = c.w.prog.units.items[at.unit].text;
    if (test_check(b, call, at, args, name)) return true;
    for e in functions_elsewhere {
        var listed = false;
        for word in e.names { listed = listed or word == name; }
        if (!listed) continue;
        const from_text = e.rewrite == .cast and args.len == 1 and args[0].data == .string_lit; // int("12")：要的是解析
        const how = if (!from_text) e.how else if (e.to == "f64") parsing_float else parsing_int;
        c.err("S001", at, fmt.alloc_print(c.al(), $"unknown function '{name}': {how}"));
        if (from_text) return true;
        const whole = b.at(call);
        const first = if (args.len != 0) b.at(args[0].span) else at;
        var new: []const u8 = "";
        switch (e.rewrite) {
            .none => {},
            .builtin => {
                const to = if (e.to.len != 0) e.to else name;
                c.fix(fmt.alloc_print(c.al(), $"write '#{to}'"), at, fmt.alloc_print(c.al(), $"#{to}"));
            },
            .len => {
                if (args.len == 1)
                    new = fmt.alloc_print(c.al(), $"{zig.operand(c.al(), text[first.begin..first.end])}.len");
            },
            .cast => {
                if (args.len == 1)
                    new = fmt.alloc_print(c.al(), $"{zig.operand(c.al(), text[first.begin..first.end])} as {e.to}");
            },
            .arg => {
                if (args.len == 1) new = text[first.begin..first.end];
            },
            .check => {
                if (args.len != 0) new = fmt.alloc_print(
                    c.al(),
                    $"if (!{if (args[0].data in .{ .ident, .call, .field }) text[first.begin..first.end] else fmt.alloc_print(c.al(), $"({text[first.begin..first.end]})")}) #panic(\"assertion failed\")"
                );
            },
            .not => {
                if (args.len == 1) new = fmt.alloc_print(c.al(), $"!({text[first.begin..first.end]})");
            },
            .method => {
                if (args.len != 0 and args[0].data not in .{ .int_lit, .float_lit }) { // sum(&xs)：方法自己取地址
                    const amp = text[first.begin] == '&';
                    const recv = if (amp) text[first.begin + 1 .. first.end]
                        else zig.operand(c.al(), text[first.begin..first.end]);
                    const rest = if (args.len == 1) ""
                        else text[b.at(args[1].span).begin..b.at(args[args.len - 1].span).end];
                    new = fmt.alloc_print(c.al(), $"{recv}.{e.to}({rest})");
                }
            },
            .range => {
                const s = text[first.begin..first.end];
                if (args.len == 1) new = fmt.alloc_print(c.al(), $"[0..{s})");
                if (args.len == 2) {
                    const second = b.at(args[1].span);
                    new = fmt.alloc_print(c.al(), $"[{s}..{text[second.begin..second.end]})");
                }
            },
        }
        if (new.len != 0) c.fix(fmt.alloc_print(c.al(), $"write '{new}'"), whole, new);
        return true;
    }
    return false;
}

// 同文件夹的别的文件里整个 import 了一个叫 name 的模块：照它的写法（自己包里的 types，不是标准库里碰巧同名的那个）
fn beside_import(c: *Checker, name: []const u8) ?[]const u8 {
    const units = c.w.prog.units.items;
    for s in c.src().siblings.items {
        if (s == checker.no_unit or s == c.unit) continue;
        for e in units[s].imports.items {
            const imp = e.decl;
            if (imp.items.len != 0 or imp.glob or imp.path.len == 0 or e.target.unit == checker.no_unit) continue;
            if ((if (imp.alias.len != 0) imp.alias else imp.path[^1]) != name) continue;
            const from = units[s].text[imp.path_span.begin..imp.path_span.end];
            return fmt.alloc_print(
                c.al(), $"import {from}{if (imp.alias.len != 0) fmt.alloc_print(c.al(), $" as {name}") else ""};"
            );
        }
    }
    return null;
}

// 这个文件点名 import 的别的模块里，还有哪个也导出一个 name（不是转出同一个）；写法照它那条 import
fn another_export(c: *Checker, first: *const ast.Import, name: []const u8, at: Span) ?[]const u8 {
    var one: ?*Symbol = null;
    const text = c.w.prog.units.items[c.unit].text;
    for e in c.src().imports.items {
        const imp = e.decl;
        if (imp.items.len == 0 or e.target.member.len != 0 or e.target.unit == checker.no_unit) continue;
        const s = lookup.export_symbol(&c.w.mods[e.target.unit], name, at, true, "") ?? continue;
        if (imp == first) { one = s; continue; }
        if (one == null or one == s) continue;
        const whole = text[imp.path_span.begin..imp.path_span.end];
        return whole[0 .. whole.index_of(".{") ?? whole.len];
    }
    return null;
}

/// 不认识的名字 name（at 处）是标准库里要 import 才有的——模块（io.println(…) 的 io，后面跟着点才算）、容器（List），
/// 或者这个文件已经点名 import 的某个模块也导出它（import ui.dom.{Cx, Node}; 里漏了 button）：
/// 说 import 哪个，带补上那条 import（并进花括号）的改法。报了是 true。what：name / function / type（报错里的叫法）
pub fn missing_import(c: *Checker, at: Span, name: []const u8, what: []const u8) bool {
    if (read_only_string(c, name)) return false;
    if (at.unit >= c.w.prog.units.items.len) return false;
    const text = c.w.prog.units.items[at.unit].text;
    if (at.unit == c.unit) {
        for e in c.src().imports.items {
            const imp = e.decl;
            if (imp.items.len == 0 or e.target.member.len != 0 or e.target.unit == checker.no_unit) continue;
            const m = &c.w.mods[e.target.unit];
            if (lookup.exports(m, name) == null) continue;
            for item in imp.items { // import 里那一项拼错了（cssx）：在那里报过了，照它的意思就是这个名字
                if (lookup.exports(m, item.name) != null) continue;
                var meant = Nearest.to(item.name);
                meant.offer(name);
                if (meant.found() != null) return true;
            }
            const whole = text[imp.path_span.begin..imp.path_span.end]; // 路径连着后面的花括号
            const from = whole[0 .. whole.index_of(".{") ?? whole.len];
            var as_name: []const u8 = ""; // 已经 import 了，只是起了别的名字
            for item in imp.items { if (item.name == name) as_name = item.bound(); }
            if (as_name.len != 0) {
                c.err(
                    "S001", at,
                    fmt.alloc_print(
                        c.al(),
                        $"unknown {what} '{name}': it's imported here under the name '{as_name}' ('import {from}.{{{name} as {as_name}}};')"
                    )
                );
                if (c.span_text(at) == name) c.guess(fmt.alloc_print(c.al(), $"change to '{as_name}'"), at, as_name);
                return true;
            }
            if (another_export(c, imp, name, at)) |other| { // 两个都有（ui.paint 和 ui.style 各有一个 Filter）：不替人挑
                c.err(
                    "S001", at,
                    fmt.alloc_print(
                        c.al(),
                        $"unknown {what} '{name}': '{from}' and '{other}' each export one; add it to the names imported from the one you mean ('import {from}.{{…, {name}}};')"
                    )
                );
                return true;
            }
            c.err(
                "S001", at,
                fmt.alloc_print(
                    c.al(),
                    $"unknown {what} '{name}': the module '{from}' exports it, add it to the names imported from there ('import {from}.{{…, {name}}};')"
                )
            );
            if (list_end(text, imp.items[^1].span.end)) |end| {
                c.fix(
                    fmt.alloc_print(c.al(), $"import '{name}' from '{from}'"),
                    .{ .unit = at.unit, .begin = end, .end = end },
                    fmt.alloc_print(c.al(), $", {name}")
                );
            }
            return true;
        }
    }
    var line: []const u8 = "";
    const dotted = at.end as usize < text.len and text[at.end as usize] == '.';
    if (dotted) if (beside_import(c, name)) |own| {
        line = own;
        c.err(
            "S001", at, fmt.alloc_print(c.al(), $"unknown {what} '{name}': the files next to this one write '{line}'")
        );
    };
    if (dotted and line.len == 0) for d in c.w.prog.packages.items[c.src().package].deps.items { // 依赖里写了这个包，这个文件没 import
        if (d.name.after_last(".") != name) continue;
        line = fmt.alloc_print(c.al(), $"import {d.name};");
        c.err(
            "S001", at,
            fmt.alloc_print(
                c.al(), $"unknown {what} '{name}': the package '{d.name}' isn't imported here, add '{line}'"
            )
        );
        break;
    };
    for m in std_modules {
        if (line.len != 0 or m[0] != name or !dotted) continue;
        if (name.len == 1 and !in_c_module(text[at.end as usize + 1 ..])) continue; // c.a：多半是少了变量 c，不是要这个模块
        const home = if (name == "html" and reads_pages(text[at.end as usize + 1 ..])) "std.html" else m[1];
        line = fmt.alloc_print(c.al(), $"import {home};");
        c.err(
            "S001", at,
            fmt.alloc_print(c.al(), $"unknown {what} '{name}': the module '{home}' isn't imported here, add '{line}'")
        );
    }
    var module: []const u8 = ""; // 名字是从哪个模块里点名 import 的
    for m in std_names {
        if (m[0] != name) continue;
        module = m[1];
        line = fmt.alloc_print(c.al(), $"import {m[1]}.{{{name}}};");
        c.err(
            "S001", at, fmt.alloc_print(c.al(), $"unknown {what} '{name}': it's in the module '{m[1]}', add '{line}'")
        );
    }
    if (line.len == 0) return false;
    const title = fmt.alloc_print(c.al(), $"add '{line}'");
    // 这个模块已经有一条点名的 import（import std.core.collections.{List};）：名字并进它的花括号里，不另起一行
    if (module.len != 0) {
        const head = fmt.alloc_print(c.al(), $"import {module}.{{");
        if (text.index_of(head)) |h| {
            if (list_end(text, (h + head.len) as u32)) |end| {
                c.fix(title, .{ .unit = at.unit, .begin = end, .end = end }, fmt.alloc_print(c.al(), $", {name}"));
                return true;
            }
        }
    }
    const put = import_line(c.al(), text, line);
    c.fix(title, .{ .unit = at.unit, .begin = put.begin, .end = put.end }, put.text);
    return true;
}

// html.parse、html.Node 是读网页的 std.html；html.text、html.escape 是放进网页的字 std.core.text.html
fn reads_pages(rest: []const u8) bool {
    const word = rest[0 .. rest.index_where(|c| => !ascii.is_alnum(c)) ?? rest.len];
    return word in .{
        "parse", "fragment", "Node", "Selector", "Tag", "Tokenizer", "problem", "write", "find", "all", "select"
    };
}

/// 上一条报的带上改法：name 的声明（名字写在 at）前面加 pub。改的是别的文件，算猜的
pub fn pub_fix(c: *Checker, name: []const u8, at: Span) void {
    if (at.unit >= c.w.prog.units.items.len or at.begin == 0) return;
    const text = c.w.prog.units.items[at.unit].text;
    if (at.begin >= text.len) return;
    const line = if (text[0..at.begin].last_index_of("\n")) |i| i + 1 else 0;
    const before = text[line..at.begin]; // “    @inline fn ”
    for word in [_][]const u8{ "extern ", "fn ", "const ", "var " } {
        const k = before.index_of(word) ?? continue;
        if (k != 0 and before[k - 1] != ' ') continue;
        const put = (line + k) as u32;
        return c.guess(
            fmt.alloc_print(c.al(), $"mark '{name}' pub"),
            .{ .unit = at.unit, .begin = put, .end = put },
            "pub "
        );
    }
}

// 同一个文件夹（同一个包）的另一个文件里有，只是没写 pub
fn hidden_nearby(c: *Checker, at: Span, name: []const u8, what: []const u8) bool {
    for i in c.src().siblings.items {
        if (i == checker.no_unit) continue;
        const m = &c.w.mods[i];
        const s = &m.symbols.items[m.syms.get(name) ?? continue];
        if (s.is_pub or s.is_import or s.decl == null) continue;
        c.err("S001", at, fmt.alloc_print(
            c.al(),
            $"unknown {what} '{name}': '{io.path.file_name(m.src().path)}' has one, for itself only; mark it 'pub' there to use it here"
        ));
        pub_fix(c, name, s.span);
        return true;
    }
    return false;
}

// 名字就是同一个包、同一个文件夹里的一个文件（from_zig.general_allocator(…)，from_zig.bsl 就在旁边）：少一条 import
fn module_nearby(c: *Checker, at: Span, name: []const u8, what: []const u8) bool {
    const u = c.src();
    if (what == "type" or u.is_c or c.w.prog.packages.items[u.package].implicit) return false; // 散文件的由 loose_file 说
    const here = c.w.prog.list_dir(io.path.parent(u.path));
    const file = fmt.alloc_print(c.al(), $"{name}.bsl");
    if (!here.files.items.contains(file) or io.path.file_name(u.path) == file) return false;
    const line = fmt.alloc_print(c.al(), $"import .{name};");
    c.err(
        "S001", at,
        fmt.alloc_print(c.al(), $"unknown {what} '{name}': '{file}' is the file next to this one, add '{line}'")
    );
    const put = import_line(c.al(), u.text, line);
    c.fix(fmt.alloc_print(c.al(), $"add '{line}'"), .{ .unit = at.unit, .begin = put.begin, .end = put.end }, put.text);
    return true;
}

/// 不认识的名字 name 就在手边的另一个文件里：整个 import 了的模块导出它（import .geo; … alpha()，要写 geo.alpha()），
/// 或者没有 package.jsonc 的几个文件里旁边那个有。专门登记过的说法（missing_import、function_elsewhere）都没有了再问它
pub fn another_file(c: *Checker, at: Span, name: []const u8, what: []const u8) bool {
    if (at.unit != c.unit) return false;
    if (hidden_nearby(c, at, name, what) or module_nearby(c, at, name, what)) return true;
    const beside = loose_file(c, at.unit, name);
    for e in c.src().imports.items {
        const imp = e.decl;
        if (imp.items.len != 0 or imp.glob or imp.path.len == 0 or e.target.member.len != 0
            or e.target.unit == checker.no_unit) continue;
        const m = &c.w.mods[e.target.unit];
        const there = lookup.exports(m, name) ?? continue;
        if (m.src().is_c or there.kind == .module) continue;
        if (beside != null and m.src().package != c.src().package) continue; // 旁边的文件里也有：说的多半是它，不是 std 里碰巧同名的
        const whole = fmt.alloc_print(c.al(), $"{if (imp.alias.len != 0) imp.alias else imp.path[^1]}.{name}");
        c.err(
            "S001", at,
            fmt.alloc_print(c.al(), $"unknown {what} '{name}': it's in a module imported here, write '{whole}'")
        );
        if (c.span_text(at) == name) c.fix(fmt.alloc_print(c.al(), $"change to '{whole}'"), at, whole);
        return true;
    }
    const file = beside ?? return false;
    const line = fmt.alloc_print(c.al(), $"import .{file};");
    const then = if (file == name) "" else fmt.alloc_print(c.al(), $" and write '{file}.{name}'");
    c.err(
        "S001", at,
        fmt.alloc_print(c.al(), $"unknown {what} '{name}': it's in the file next to this one, add '{line}'{then}")
    );
    const put = import_line(c.al(), c.src().text, line);
    c.fix(fmt.alloc_print(c.al(), $"add '{line}'"), .{ .unit = at.unit, .begin = put.begin, .end = put.end }, put.text);
    return true;
}

// 没有 package.jsonc 的几个文件（basalt run main.bsl）各看各的：旁边哪个文件叫 name、或者 pub 了 name，给出它的名字。
// 只在报错时看一眼磁盘；一堆不相干的脚本放在一起的文件夹（文件多）不看
fn loose_file(c: *Checker, unit: u32, name: []const u8) ?[]const u8 {
    const prog = c.w.prog;
    const u = &prog.units.items[unit];
    if (!prog.packages.items[u.package].implicit or u.is_c) return null;
    const dir = io.path.parent(u.path);
    const files = prog.list_dir(dir).bsl.items;
    if (files.len > 32) return null;
    const own = io.path.file_name(u.path);
    for f in files { if (f != own and f[0 .. f.len - ".bsl".len] == name) return name; }
    for f in files {
        if (f == own) continue;
        const text = io.read_file(io.blocking(), c.al(), io.path.join(c.al(), dir, f)) catch continue;
        for word in [_][]const u8{ "fn", "const", "var" } {
            const from = fmt.alloc_print(c.al(), $"\npub {word} {name}");
            const at = if (text.starts_with(from[1..])) from.len - 1
                else (text.index_of(from) ?? continue) + from.len;
            if (at < text.len and (ascii.is_alnum(text[at]) or text[at] == '_')) continue;
            return f[0 .. f.len - ".bsl".len];
        }
    }
    return null;
}

// 点后面的是不是 std.core.c 里的名字
fn in_c_module(rest: []const u8) bool {
    if (rest.starts_with("c_")) return true;
    for x in [_][]const u8{ "Timespec", "span", "dupe_z", "free_z" } { if (rest.starts_with(x)) return true; }
    return false;
}

/// 一处改动：[begin, end) 换成 text
pub const Put = struct { begin: u32, end: u32, text: []const u8 };

/// 文件里加一条 import（line 是整条，带分号）怎么改
pub fn import_line(a: mem.Allocator, text: []const u8, line: []const u8) Put {
    const place = import_place(text);
    const spot = among_imports(text, place, line) ?? place;
    if (spot != place or import_words(text[place..]) != 0 or place as usize >= text.len or text[place] == '\n')
        return .{ .begin = spot, .end = spot, .text = fmt.alloc_print(a, $"{line}\n") };
    // 这个文件的第一条 import：和后面的声明隔一行。写成一处替换（后面那个字换成 这一行 + 空行 + 它），不写成同一位置的
    // 一个插入加一个替换（各个编辑器套用的先后不一样）。一次查出好几条要补的，它们互相重叠：basalt fix 这一遍只套头一条，
    // 下一遍别的插在它前面
    return .{
        .begin = place, .end = place + 1,
        .text = fmt.alloc_print(a, $"{line}\n\n{text[place .. place + 1]}")
    };
}

/// 从文件夹 dir 里的文件 import 自己包的 file 怎么写：同一个文件夹、它下面的写 .x，上一层的写 ..x，别处的写全名。
/// 文件夹的 index.bsl 就是那个文件夹；包最外层的 index.bsl 没有名字能写，是 null
pub fn module_path(
    a: mem.Allocator, pk: *const load.Package, dir: []const u8, file: []const u8, is_index: bool
) ?[]const u8 {
    const tag = load.variant_tag(io.path.file_name(file)); // sock.windows.bsl：平台的变体，import 写 .sock
    const tail = ".bsl".len + (if (tag) |t| t.len + 1 else 0);
    const whole = if (is_index) io.path.parent(file) else file[0 .. file.len - tail];
    if (whole.len <= pk.dir.len) return null;
    const up = io.path.parent(dir);
    const top = if (io.path.inside(whole, dir)) dir
        else if (dir.len > pk.dir.len and io.path.inside(whole, up)) up
        else pk.dir;
    if (whole.len <= top.len) return null; // 上一层文件夹自己
    const head = if (top.len == dir.len) "."
        else if (top.len == up.len and dir.len > pk.dir.len) ".."
        else if (pk.implicit) return null // 没有包描述的文件夹：没有全名
        else fmt.alloc_print(a, $"{pk.name}.");
    const out = fmt.alloc_print(a, $"{head}{whole[top.len + 1 ..]}");
    for *ch in out { if (ch.* == '/' or ch.* == '\\') ch.* = '.'; }
    return out;
}

// import x.{a, b} 的花括号里再加一个名字插在哪：from（花括号里面）之后那个 } 前面最后一个名字的后面
// （} 自己占一行、末尾带逗号的也接在名字后面，不落到下一行去）；没有 } 是 null
pub fn list_end(text: []const u8, from: u32) ?u32 {
    var at = from as usize + (text[from as usize ..].index_of_byte('}') ?? return null);
    while (at > from as usize and text[at - 1] <= ' ') at -= 1; // 空白、换行
    if (at > from as usize and text[at - 1] == ',') at -= 1;
    return at as u32;
}

// 开头是 import、pub import、auto import 时这几个字多长；不是是 0
fn import_words(line: []const u8) usize {
    for w in [_][]const u8{ "import ", "pub import ", "auto import " } { if (line.starts_with(w)) return w.len; }
    return 0;
}

// 从 first 起的那一段 import 里 line 该插在哪：标准库的在前、别的包的在中间、自己的（. 开头）在后，同一类照字母排；
// 插在最后一条该在它前面的后面（原来没排过序的也不乱动）。都该在它后面的是 null
fn among_imports(text: []const u8, first: u32, line: []const u8) ?u32 {
    const order: Fn([]const u8) u8 = |path| => if (path.starts_with("std.")) 0 else if (path.starts_with(".")) 2 else 1;
    const mine = line[import_words(line)..];
    var spot: ?u32 = null;
    var at = first as usize;
    while (at < text.len) {
        const rest = text[at..];
        const words = import_words(rest);
        if (words == 0) { // 隔着的空行跳过；别的就是到头了
            if (rest[0] != '\n' and rest[0] != '\r') break;
            at += 1;
            continue;
        }
        const end = at + (rest.index_of_byte(';') ?? break); // 花括号里的名字可能占几行
        const next = end + (text[end..].index_of_byte('\n') ?? break) + 1;
        const path = text[at + words .. end + 1];
        const by = order(path) as i32 - order(mine) as i32;
        if (by < 0 or (by == 0 and path.compare(mine) < 0)) spot = next as u32;
        at = next;
    }
    return spot;
}

/// 补一条 import 插在哪：第一条 import 前面；一条也没有就在开头的注释和空行后面
pub fn import_place(text: []const u8) u32 {
    var at: usize = 0;
    var first: ?usize = null; // 开头的注释、空行过去以后的第一行
    var in_block = false; // //* … *// 里
    while (at < text.len) {
        const end = at + (text[at..].index_of_byte('\n') ?? text.len - at);
        const line = text[at..end].trim();
        if (!in_block and (line.starts_with("import ") or line.starts_with("pub import "))) return at as u32;
        if (first == null) {
            if (in_block) {
                if (line.ends_with("*//")) in_block = false;
            } else if (line.starts_with("//*") and !line.ends_with("*//")) {
                in_block = true;
            } else if (line.len != 0 and !line.starts_with("//")) {
                first = at;
            }
        }
        at = end + 1;
    }
    return (first ?? 0) as u32;
}

/// 把小数写成几位的（x.toFixed(2)、fmt.format_float(x, 2)）：这里写在字符串里
pub const number_text = [_][]const u8{
    "to_fixed", "fixed", "format_float", "float_to_string", "format_fixed", "format_decimal", "format_number",
    "round_to", "round_digits",
    "to_precision", "to_decimal_string", "to_locale_string", "ftoa", "dtoa", "decimals", "float_to_str"
};
pub const number_text_how = "digits after the point are part of the text: $\"{x:.2}\", $\"{x:,.2}\" with commas";

pub fn is_number_text(name: []const u8) bool { return number_text.any(|x| => same_loosely(x, name)); }

/// 内建的类型（数、切片、数组、字符串）上：别的语言里是个方法、这里是另一种写法的。on：哪些接收者上才说
const Otherwise = struct { on: Receiver, names: []const []const u8, how: []const u8 };
const Receiver = enum { any, seq, text, number, byte, code_point };
const written_otherwise = [_]Otherwise{
    .{
        .on = .seq, .names = &.{ "sum_by", "sum_of", "total", "sum_over" },
        .how = "add up one field of each with 'seq.items(xs).map(|x| => x.size).sum()' (import std.core.seq)"
    },
    .{
        .on = .seq,
        .names = &.{ "remove_if", "erase_if", "delete_if", "remove_all", "remove_where", "drain_filter" },
        .how = "it's 'retain(|x| => …)' on a List, which keeps the ones it's true for"
    },
    .{
        .on = .any, .names = &.{ "to_string", "to_str", "str", "to_text", "stringify" },
        .how = "a value turns into text inside a $\"…\" string: $\"{x}\""
    },
    .{ .on = .seq, .names = &.{ "len", "length", "size" }, .how = "the length is the field 'len', without '()'" },
    .{
        .on = .number,
        .names = &.{
            "to_i32", "to_i64", "to_u32", "to_u64", "to_u8", "to_f32", "to_f64", "to_int", "to_float", "to_double",
            "to_long", "int_value", "double_value", "as_i32", "as_i64", "as_f32", "as_f64", "as_int", "as_float"
        },
        .how = "a number converts with 'as': 'x as i32'"
    },
    .{ .on = .number, .names = &number_text, .how = number_text_how },
    .{
        .on = .number,
        .names = &.{
            "floor", "ceil", "round", "trunc", "sqrt", "abs", "pow", "sin", "cos", "tan", "exp", "log2", "log10"
        },
        .how = "math on a number is a builtin, written with '#': '#floor(x)', '#abs(x)', '#pow(x, 2)'"
    },
    .{
        .on = .number,
        .names = &.{ "encode_utf8", "utf8_encode", "to_utf8", "encode_utf_8", "to_char", "as_char", "len_utf8" },
        .how = "a code point becomes bytes with 'const n = text.encode(c, &buf);', 'buf' being a [4]u8 and 'buf[0..n]' the text (import std.core.text)"
    },
    .{
        .on = .number, .names = &.{ "mod", "fmod", "rem", "modulo", "remainder", "rem_euclid" },
        .how = "the remainder is written 'a % b' for integers (the sign of a); 'a.wrap(b)' is in [0, b), for floats too"
    },
    .{
        .on = .number, .names = &.{ "compare", "cmp", "compare_to", "order", "partial_cmp", "total_cmp", "less_than" },
        .how = "numbers are compared with '<' and '=='; a sort by two things is written 'if (x.a != y.a) x.a < y.a else x.b < y.b'"
    },
    .{
        .on = .seq,
        .names = &.{ "copy_from", "copy_from_slice", "clone_from_slice", "copy_within", "copy_to", "blit" },
        .how = "a copy into memory that's there is 'mem.copy(dst, src)' (import std.core.mem); one that's as long as its type says is 'dst[0..8].* = src[0..8].*'"
    },
    .{
        .on = .seq, .names = &.{"copy"},
        .how = "a new one with the same items is 'xs.dupe(a)'; into memory that's there it's 'mem.copy(dst, src)' (import std.core.mem)"
    },
    .{ .on = .seq, .names = &.{ "is_empty", "empty" }, .how = "write 'xs.len == 0'" },
    .{
        .on = .seq,
        .names = &.{
            "find_ptr", "find_mut", "first_ptr", "find_where_ptr", "iter_mut", "get_ptr", "get_mut", "last_mut"
        },
        .how = "'find' gives a copy; for a pointer to the item, 'const i = xs.index_where(|x| => …) ?? return null;' and '&xs[i]', or 'for *x in xs { if (…) return x; }'"
    },
    .{
        .on = .seq, .names = &.{ "next", "has_next" },
        .how = "it's a slice, all of it is already there: loop over it with 'for x in xs { … }'"
    },
    .{
        .on = .seq, .names = &.{ "deinit", "free", "destroy", "release" },
        .how = "a slice is given back to the allocator it came from: 'mem.free(a, xs)' (import std.core.mem)"
    },
    .{
        .on = .text, .names = &.{ "equals", "equal", "is_equal", "compare_to" },
        .how = "text is compared with '==' ('a == b')"
    },
    .{
        .on = .text, .names = &.{ "first_line", "head_line", "until_newline" },
        .how = "it's 's.before(\"\\n\")': everything up to the first one, or all of it"
    },
    .{ .on = .seq, .names = &.{ "none", "none_of" }, .how = "it's '!xs.any(|x| => …)' here" },
    .{
        .on = .seq, .names = &.{ "max_by", "min_by", "max_by_key", "min_by_key", "max_element", "min_element" },
        .how = "it's in std.core.seq: 'seq.items(xs).max_by(|x| => key)' (and min_by), null when there are none"
    },
    .{
        .on = .seq,
        .names = &.{
            "map", "filter", "select", "where", "reduce", "fold", "flat_map", "sum",
            "take",
            "skip", "zip", "group_by", "enumerate", "collect"
        },
        .how = "chains start from 'seq.items(xs)': 'seq.items(xs).filter(…).map(…)' (import std.core.seq)"
    },
    .{
        .on = .seq,
        .names = &.{ "sort_by_cached_key", "order_by", "sorted_by" },
        .how = "say which of two comes first, 'xs.sort_by(|x, y| => x.date < y.date)'; by a key that's costly to work out, 'sort.sort_by_key(a, xs, |x| => key)' (import std.core.sort)"
    },
    .{
        .on = .seq, .names = &.{ "chunks", "chunked", "windows", "sliding" },
        .how = "it's a function of std.core.seq: 'seq.chunks(xs, 3)' (pieces of three), 'seq.windows(xs, 2)' (each one with the next)"
    },
    .{
        .on = .seq,
        .names = &.{ "first", "front", "head" },
        .how = "the first one is 'xs[0]' ('xs.first()': null when there's none)"
    },
    .{
        .on = .seq, .names = &.{ "split_at", "split_at_mut" },
        .how = "slicing does it: 'xs[0..n]' and 'xs[n..]' (neither copies)"
    },
    .{
        .on = .seq,
        .names = &.{ "last", "back" },
        .how = "the last one is 'xs[^1]' ('xs.last()': null when there's none)"
    },
    .{
        .on = .seq, .names = &.{ "at", "get", "nth", "char_at", "char_code_at", "element_at" },
        .how = "the i-th one is 'xs[i]'"
    },
    .{ .on = .seq, .names = &.{ "tail", "rest", "all_but_first" }, .how = "everything after the first is 'xs[1..]'" },
    .{ .on = .seq, .names = &.{ "drop_last", "but_last", "all_but_last" }, .how = "all but the last is 'xs[0..^1]'" },
    .{
        .on = .seq, .names = &.{ "shuffle", "shuffled" },
        .how = "it's the random numbers' job: 'var rng = random.Random.init(seed); rng.shuffle(xs)' (import std.core.random)"
    },
    .{
        .on = .seq, .names = &.{ "slice", "substring", "substr", "sub_slice", "subarray", "sublist" },
        .how = "a part of it is written 'xs[from..to]' ('xs[from..]' runs to the end, 'xs[0..to]' starts at the front)"
    },
    .{
        .on = .seq,
        .names = &.{
            "push", "append", "add", "push_back", "insert", "pop", "remove", "prepend", "push_front", "retain", "dedup"
        },
        .how = "a slice has a fixed length: to add or remove items keep them in a List (std.core.collections)"
    },
    .{
        .on = .seq, .names = &.{ "iter", "into_iter", "iter_mut", "stream", "entries", "iterator" },
        .how = "loop over it as it is: 'for x in xs { … }' ('for *x in xs' to change the items); chains start from 'seq.items(xs)'"
    },
    .{ .on = .seq, .names = &.{ "for_each", "each" }, .how = "loop over it with 'for x in xs { … }'" },
    .{
        .on = .seq, .names = &.{ "to_list", "to_array", "to_slice", "as_slice", "as_list" },
        .how = "it's a slice already, side by side in memory: use it as it is ('xs.dupe(a)' makes a copy)"
    },
    .{
        .on = .text,
        .names = &.{ "chars", "runes", "code_points", "codepoints", "graphemes", "char_indices", "characters" },
        .how = "text is UTF-8 bytes: 'for c in text.chars(s)' goes by code points, 'for g in text.graphemes(s)' by what reads as one character (import std.core.text)"
    },
    .{
        .on = .text, .names = &.{ "is_utf8", "is_valid_utf8", "valid_utf8", "is_valid" },
        .how = "whether it's valid UTF-8 is 'text.first_invalid(s) == null' (import std.core.text)"
    },
    .{
        .on = .text, .names = &.{ "bytes", "as_bytes", "get_bytes", "to_bytes", "encode", "utf8" },
        .how = "text is its bytes already: use it as it is ('for b in s { … }', 's[i]', 's.len')"
    },
    .{
        .on = .text, .names = &.{ "scan", "sscanf", "scanf", "unformat", "parse_format" },
        .how = "it's 'fmt.scan(\"{i32}, {i32}\", s)' (import std.core.fmt): null when it doesn't fit, else a tuple; with names, '{x: i32}', a struct"
    },
    .{
        .on = .text, .names = &.{"concat"},
        .how = "text is put together inside a $\"…\" string: $\"{a}{b}\""
    },
    .{
        .on = .seq, .names = &.{ "to_hex", "hex", "hexdigest", "hex_digest", "to_hex_string", "encode_hex" },
        .how = "bytes are written in hex with ':x': $\"{digest:x}\"; as a text of its own, 'fmt.alloc_print(a, $\"{digest:x}\")'"
    },
    .{
        .on = .seq, .names = &.{ "concat", "extend", "plus", "concatenate" },
        .how = "both, one after the other, in a new one is '.{ xs, ys }.concat(a)'"
    },
    .{
        .on = .text, .names = &.{ "to_int", "parse_int", "to_integer", "to_i32", "to_i64" },
        .how = "write 'fmt.parse_int(i32, s, 10)' (import std.core.fmt)"
    },
    .{
        .on = .text, .names = &.{ "parse", "parse_as", "to_enum" },
        .how = "what it becomes says which: 'fmt.parse_int(u32, s)', 'fmt.parse_float(f64, s)', 'fmt.parse_enum(Kind, s)' (import std.core.fmt); a date is 'time.Date.parse(s)'"
    },
    .{
        .on = .text, .names = &.{ "to_float", "parse_float", "to_double", "to_f64", "to_f32" },
        .how = "write 'fmt.parse_float(f64, s)' (import std.core.fmt)"
    },
    .{
        .on = .byte,
        .names = &.{
            "is_digit", "is_ascii_digit", "is_numeric", "is_alpha", "is_ascii_alphabetic", "is_letter", "is_alnum",
            "is_alphanumeric", "is_alphabetic", "is_ascii_alphanumeric",
            "is_space", "is_whitespace", "is_ascii_whitespace", "is_upper", "is_uppercase", "is_lower", "is_lowercase",
            "is_hex",
            "is_hex_digit", "to_upper", "to_uppercase", "to_ascii_uppercase", "to_lower", "to_lowercase",
            "to_ascii_lowercase"
        },
        .how = "one byte of text is looked at with the functions of std.core.text.ascii: 'ascii.is_digit(c)', 'ascii.is_alpha(c)', 'ascii.is_space(c)', 'ascii.to_upper(c)'"
    },
    .{
        .on = .code_point,
        .names = &.{
            "is_digit", "is_numeric", "is_number", "is_alpha", "is_letter", "is_alnum", "is_alphanumeric",
            "is_alphabetic",
            "is_space", "is_whitespace", "is_punct", "is_punctuation", "is_upper", "is_uppercase", "is_lower",
            "is_lowercase"
        },
        .how = "a code point is looked at with functions of std.core.text: 'text.is_letter(c)', 'text.is_number(c)', 'text.is_whitespace(c)', 'text.is_punctuation(c)'"
    },
};

/// 别的语言里是内建（Zig 的 @intCast、C 的 sizeof 这类）、这里是另一种写法的：#名字 不认识时说这里怎么写。
/// 名字只差大小写、下划线的算同一个（intFromEnum、int_from_enum）
const builtins_elsewhere = [_]Otherwise{
    .{
        .on = .any,
        .names = &.{ "bit_size_of", "bit_width", "bits_of", "size_in_bits", "num_bits", "int_bits", "bit_length" },
        .how = "how many bits a number type has is '#bits(T)'; how many a value needs is 'x.bit_length()'"
    },
    .{
        .on = .any, .names = &.{ "comptime_print", "const_format", "concat", "stringify", "comptime_fmt" },
        .how = "text put together while compiling is an interpolated string: '#compile_error($\"{n} bits is too many\")', 's = $\"{s}, {name}\"' in compile-time code"
    },
    .{
        .on = .any, .names = &.{ "Tuple", "TupleOf", "tuple_type", "make_tuple", "Type" },
        .how = "a tuple type made from a list of types is 'types.TupleOf(&.{ A, B })' (import std.core.types); a struct, union or enum made while compiling is '#Struct(&fields)', '#Union(…)', '#Enum(…)' in a function that returns 'type'"
    },
    .{
        .on = .any, .names = &.{ "volatile_load", "volatile_store", "read_volatile", "write_volatile" },
        .how = "volatile belongs to the pointer: 'const p: *volatile T = &x;', then every 'p.*' is a volatile access"
    },
    .{
        .on = .any, .names = &.{ "try_as", "try_cast", "checked_cast", "try_from", "try_into" },
        .how = "'num.checked_cast(x, T)' gives null when the number doesn't fit (import std.core.num)"
    },
    .{
        .on = .any,
        .names = &.{ "expect_approx_eq", "expect_approx_eq_abs", "expect_approx", "expect_near", "expect_close" },
        .how = "numbers that are only nearly equal: 'try #expect(math.approx_eq(a, b, 0.001))' (import std.core.math)"
    },
    .{
        .on = .any,
        .names = &.{ "enum_name", "enum_to_string", "name_of", "nameof", "to_string" },
        .how = "the name of an enum member is '#tag_name(x)', of an error '#error_name(e)'; inside a $\"…\" string the value itself prints its name"
    },
    .{
        .on = .any,
        .names = &.{
            "as", "cast", "int_cast", "float_cast", "int_from_enum", "enum_to_int", "float_from_int", "int_from_float",
            "int_to_float", "float_to_int", "int_from_bool", "bool_to_int", "as_int", "to_int", "as_float",
            "ptr_cast",
            "static_cast", "reinterpret_cast"
        },
        .how = "a conversion is written 'x as T' (a value that doesn't fit stops a debug build; '#trunc(T, x)' cuts the high bits, '#bit_cast(T, x)' keeps the bits)"
    },
    .{
        .on = .any,
        .names = &.{
            "enum_from_name", "string_to_enum", "str_to_enum", "enum_from_string", "enum_from_str", "parse_enum",
            "tag_from_name",
            "enum_parse"
        },
        .how = "the member with this name is 'fmt.parse_enum(E, s)', null when there's none (import std.core.fmt)"
    },
    .{
        .on = .any,
        .names = &.{ "field_names", "fieldnames", "enum_names", "tag_names", "member_names", "enum_fields" },
        .how = "go through '#fields(T)' when compiling, each has a '.name': 'for f in #fields(T) { … f.name … }'"
    },
    .{
        .on = .any,
        .names = &.{ "enum_from_int", "int_to_enum", "to_enum", "enum_cast", "checked_enum_cast", "as_enum" },
        .how = "'n as Kind' when it's known to be one of them (a debug build stops if it isn't); 'num.checked_cast(n, Kind)' gives null when no member has that value (import std.core.num)"
    },
    .{
        .on = .any, .names = &.{ "all", "any", "every", "some" },
        .how = "whether a mask (a vector of bools, 'v < w') is true in every place is '#reduce_and(m)', in any of them '#reduce_or(m)'"
    },
    .{
        .on = .any, .names = &.{ "field_type", "FieldType", "type_of_field" },
        .how = "it's 'types.FieldType(T, \"name\")' (import std.core.types)"
    },
    .{
        .on = .any, .names = &.{ "tag_type", "enum_tag_type", "backing_int", "underlying_type" },
        .how = "an enum converts straight to a number: 'x as i64' (#bits(E) is how wide the enum is)"
    },
    .{ .on = .any, .names = &.{"truncate"}, .how = "cutting the high bits off is '#trunc(T, x)'" },
    .{
        .on = .any,
        .names = &.{ "int_to_ptr", "ptr_to_int" },
        .how = "write '#ptr_from_int(*T, n)' / '#int_from_ptr(p)'"
    },
    .{
        .on = .any, .names = &.{ "type_info", "typeof_info", "reflect" },
        .how = "a type is looked into with '#fields(T)', '#decls(T)', '#params(F)', '#type_kind(T)' (syntax.md section 11)"
    },
    .{ .on = .any, .names = &.{"this"}, .how = "the type being declared is 'Self'" },
    .{
        .on = .any, .names = &.{ "dbg", "debug", "inspect", "dump" },
        .how = "to look at a value print it, 'io.println($\"{x:?}\")' (import std.io): ':?' shows any type; in a test '#expect(…)' shows both sides when it fails"
    },
    .{
        .on = .any, .names = &.{ "values", "enum_values", "members", "enum_fields", "variants", "tags" },
        .how = "every member of an enum, in order, is 'enum_values(E)' (import std.core.collections.{enum_values}): 'for k in enum_values(E) { … }'"
    },
    .{
        .on = .any, .names = &.{ "memcpy", "memmove", "memset" },
        .how = "write 'mem.copy(dst, src)' ('mem.move' when they may overlap) / 'xs.fill(v)' (import std.core.mem)"
    },
    .{
        .on = .any, .names = &.{
            "add_with_overflow", "sub_with_overflow", "mul_with_overflow", "add_overflow", "sub_overflow",
            "mul_overflow",
            "overflowing_add", "overflowing_sub", "overflowing_mul", "carrying_add"
        },
        .how = "write '#checked_add(a, b)' / '#checked_sub' / '#checked_mul': null when it overflows ('a +% b' wraps; for the sum and the carry write both)"
    },
    .{
        .on = .any, .names = &.{ "div_trunc", "div_exact", "div_floor", "div_ceil", "idiv" },
        .how = "'a / b' of integers drops the fraction, toward zero; 'num.div_floor(a, b)' rounds down (import std.core.num)"
    },
    .{
        .on = .any, .names = &.{ "pi", "tau", "two_pi", "euler" },
        .how = "it's a constant of std.core.math: 'math.pi', 'math.tau' (import std.core.math), and it lands on the type it's used with; e is '#exp(1.0)'"
    },
    .{
        .on = .any,
        .names = &.{ "is_power_of_two", "is_pow2", "is_power_of_2", "next_power_of_two", "ceil_power_of_two" },
        .how = "it's a function of std.core.num: 'num.is_power_of_two(n)', 'num.next_power_of_two(n)'"
    },
    .{
        .on = .any, .names = &.{ "mod", "rem" },
        .how = "the remainder is written 'a % b' for integers (the sign of a); 'a.wrap(b)' is in [0, b), for floats too"
    },
    .{
        .on = .any, .names = &.{ "sinh", "cosh", "tanh", "asinh", "acosh", "atanh", "expm1", "log1p", "hypot" },
        .how = "it's a function of std.core.math: 'math.tanh(x)', 'math.expm1(x)', 'math.hypot(x, y)'"
    },
    .{
        .on = .any, .names = &.{ "print", "println", "printf", "log_", "compile_log" },
        .how = "printing is 'io.println($\"{x}\")' (import std.io)"
    },
    .{
        .on = .any, .names = &.{ "assert", "static_assert", "debug_assert" },
        .how = "write 'if (!cond) #panic(\"…\")' ('#expect(cond)' in a test; at compile time 'comptime { if (!cond) #compile_error(\"…\"); }')"
    },
    .{
        .on = .any, .names = &.{ "clamp", "constrain", "limit" },
        .how = "numbers have it as a method: 'x.clamp(lo, hi)' (a bare literal needs a type first: '(5 as i32).clamp(1, 3)')"
    },
    .{
        .on = .any,
        .names = &.{ "swap", "exchange" },
        .how = "two variables trade places with '.{ a, b } = .{ b, a };'"
    },
    .{ .on = .any, .names = &.{"unreachable"}, .how = "'unreachable' is a keyword: write it without '#'" },
    .{
        .on = .any, .names = &.{ "import", "c_import", "include", "require", "use" },
        .how = "other modules are brought in with an 'import' declaration at the top of the file ('import std.io;')"
    },
    .{
        .on = .any, .names = &.{ "line", "file", "function", "func", "caller", "source_location" },
        .how = "where this is in the source is '#src()' ('.file', '.line', '.func')"
    },
    .{ .on = .any, .names = &.{ "len", "length", "count" }, .how = "the length is the field '.len'" },
    .{
        .on = .any, .names = &.{ "is_nan", "is_inf", "is_infinite", "is_finite", "fpclassify" },
        .how = "it's a method of the number: 'x.is_nan()', 'x.is_finite()' (neither infinite nor NaN)"
    },
    .{ .on = .any, .names = &limit_names, .how = limits_how },
    .{ .on = .any, .names = &not_finite_names, .how = not_finite_how },
    .{
        .on = .any, .names = &.{ "define", "ifdef", "ifndef", "endif", "pragma", "undef" },
        .how = "there's no preprocessor: a constant is 'const N = …;', code for one target goes in 'name.windows.bsl' / 'name.posix.bsl' or under 'if (builtin.os == .windows)'"
    },
};

/// 不认识的内建 #name：别的语言里的叫法说这里怎么写；不然给拼写上最像的那个内建（names 是所有内建的名字）
pub fn builtin_elsewhere(name: []const u8) ?[]const u8 {
    for o in builtins_elsewhere {
        for word in o.names {
            if (same_loosely(word, name)) return o.how;
        }
    }
    return null;
}

const limits_how = "the largest / smallest value of a number's type is 'num.max_of(T)' / 'num.min_of(T)' (import std.core.num); infinity is 'math.inf' (import std.core.math), the gap after 1.0 'num.epsilon(T)'";
/// 别的语言里“这个整数类型的最大 / 最小值”的叫法（max_int、maxValue）：这里是哪个函数；不是就是 null
pub fn limit_name(name: []const u8) ?[]const u8 {
    for w in [_][]const u8{ "max_value", "max_int", "int_max", "max_of" } {
        if (same_loosely(w, name)) return "num.max_of";
    }
    for w in [_][]const u8{ "min_value", "min_int", "int_min", "min_of" } {
        if (same_loosely(w, name)) return "num.min_of";
    }
    return null;
}

/// u32.MAX、i64.min_value 写成 num.max_of(u32)、num.min_of(i64)；不是最大最小的是 null
pub fn type_limit(a: mem.Allocator, name: []const u8, ty: []const u8) ?[]const u8 {
    const own = limit_name(name) ?? if (same_loosely("max", name)) "num.max_of"
        else if (same_loosely("min", name)) "num.min_of"
        else return null;
    return fmt.alloc_print(a, $"{own}({ty})");
}

const not_finite_how = "write 'math.inf' / 'math.nan' (import std.core.math)";
const limit_names = [_][]const u8{
    "max_value", "min_value", "max_int", "min_int", "int_max", "int_min", "max_of", "min_of", "limits"
};
const not_finite_names = [_][]const u8{ "inf", "nan", "infinity", "huge_val" };

pub const LimitAt = enum { name, type, module };

/// 别的语言里“这个类型装得下的最大 / 最小的数”“无穷大”的叫法在这里怎么写；不是就是 null。
/// 单独的名字（where = .name）：C 的 INT_MAX、SIZE_MAX、FLT_MAX、INFINITY，JS 的 Infinity、NaN；
/// 数的类型上（.type）：i32.max、i32.MAX、u64.max_value、f64.infinity；模块上（.module）：math.maxInt（max / min 在模块上是两个数取大小，不算）
pub fn limit_elsewhere(name: []const u8, where: LimitAt) ?[]const u8 {
    for word in not_finite_names {
        if (same_loosely(word, name)) return not_finite_how;
    }
    if (where == .name) return if (name.ends_with("_MAX") or name.ends_with("_MIN")) limits_how else null;
    for word in limit_names {
        if (same_loosely(word, name)) return limits_how;
    }
    return if (where == .type and (same_loosely("max", name) or same_loosely("min", name))) limits_how else null;
}

/// math.MaxInt64、math.MinInt32、math.MaxFloat64（Go）是这里的 num.max_of(i64)……；不是这种名字的是 null
pub fn go_limit(a: mem.Allocator, name: []const u8) ?[]const u8 {
    const rest = name.strip_prefix("Max") ?? name.strip_prefix("Min") ?? return null;
    const kind = if (rest.starts_with("Int")) "i"
        else if (rest.starts_with("Uint")) "u"
        else if (rest.starts_with("Float")) "f"
        else return null;
    const bits = rest[(if (kind == "i") "Int".len else if (kind == "u") "Uint".len else "Float".len)..];
    if (bits not in .{ "", "8", "16", "32", "64" }) return null;
    return fmt.alloc_print(
        a, $"num.{if (name.starts_with("Max")) "max" else "min"}_of({kind}{if (bits.len == 0) "64" else bits})"
    );
}

// 标准库的类型上没有这个方法、整个是另一种写法的。of 是类型名（带 ( 的是造它的函数开头的），names 是别处的叫法
const StdOtherwise = struct { of: []const []const u8, names: []const []const u8, how: []const u8 };
const map: []const []const u8 = &.{ "HashMap(", "ArrayHashMap(" };
const list: []const []const u8 = &.{ "List(", "RawList(" };
const set: []const []const u8 = &.{ "Set(", "ArraySet(" };
const on_std = [_]StdOtherwise{
    .{
        .of = &.{"Io"},
        .names = &.{ "make_temp_dir", "temp_dir", "tmp_dir", "mkdtemp", "create_temp_dir", "temp_file" },
        .how = "'var tmp = try io.TempDir.create(a, \"name\")' makes a folder of its own, 'tmp.file(a, \"x\")' is a path in it"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "days_since", "since", "duration_since", "subtract" },
        .how = "take one from the other: 'later - earlier' (days for a Date, a Duration for a DateTime)"
    },
    .{
        .of = map, .names = &.{ "remove_if", "erase_if", "delete_if", "drain_filter", "extract_if" },
        .how = "it's 'm.retain(|k, v| => …)' here, which keeps the ones it's true for"
    },
    .{
        .of = map, .names = &.{ "iterator", "entries_iterator" },
        .how = "it's 'm.iter()' here ('while (it.next()) |e| { … e.key … e.value … }'); a loop goes over the map itself, 'for e in m { … }'"
    },
    .{
        .of = map,
        .names = &.{
            "entry", "or_insert", "setdefault", "get_or_insert", "try_emplace", "count_up", "increment", "incr", "inc",
            "bump", "add_to"
        },
        .how = "'m.get_or_put(a, key, value)' gives a pointer to the value, after putting this one in when there was none: 'm.get_or_put(a, key, 0).* += 1'"
    },
    .{
        .of = map,
        .names = &.{
            "get_or_put_with", "or_insert_with", "get_or_insert_with", "compute_if_absent", "get_or_compute",
            "get_or_create"
        },
        .how = "it's in two steps: 'm.get_ptr(key) ?? m.get_or_put(a, mem.dupe(a, u8, key), first)' (a map keeps the key it's given, so one that's part of a buffer is copied when it's new)"
    },
    .{
        .of = map,
        .names = &.{ "most_common", "top", "top_n", "largest", "sorted_by_value", "order_by", "order_by_desc" },
        .how = "chains go over its entries: 'seq.of(m.iter()).order_by_desc(a, |e| => e.value).take(10)' (import std.core.seq)"
    },
    .{
        .of = map, .names = &.{ "keys", "values", "entries", "items", "iterator", "iter", "for_each", "each" },
        .how = "a map is looped over with 'for k, v in m { … }' ('for e in m' gives e.key and e.value); to sort them or keep them, 'm.to_slice(a)' copies them all into a slice"
    },
    .{
        .of = map, .names = &.{ "map", "filter", "reduce", "fold", "min_by", "max_by", "any", "all", "sum", "find" },
        .how = "chains go over its entries: 'seq.of(m.iter()).filter(|e| => e.value > 1)' (import std.core.seq)"
    },
    .{
        .of = map, .names = &.{ "to_list", "to_vec", "to_array", "collect", "sorted", "sort", "sort_by" },
        .how = "'m.to_slice(a)' copies the entries into a slice, to sort or hand over: 'xs.sort_by(|x, y| => x.value > y.value)'"
    },
    .{
        .of = map, .names = &.{ "get_or_default", "get_or", "get_or_else", "value_or", "get_value_or_default" },
        .how = "a default for a missing key is written 'm.get(key) ?? other'"
    },
    .{
        .of = list, .names = &.{ "remove_item", "remove_value", "remove_element", "delete", "erase", "discard" },
        .how = "by its place it's 'xs.remove(i)'; by what it is, 'xs.retain(|x| => x != gone)' keeps the others"
    },
    .{
        .of = list, .names = &.{ "pop_front", "shift", "remove_first", "dequeue", "poll" },
        .how = "from the front it's 'xs.remove(0)', which moves the rest along; what's taken from the front all the time goes in a Deque (std.core.collections)"
    },
    .{
        .of = list, .names = &.{ "push_front", "unshift", "prepend", "add_first" },
        .how = "at the front it's 'xs.insert(0, x)', which moves the rest along; a Deque (std.core.collections) does it in place"
    },
    .{
        .of = set, .names = &.{ "keys", "values", "items", "iterator", "entries", "for_each", "each" },
        .how = "a set is looped over itself, 'for x in s { … }'; as a slice it's 's.to_slice(a)'"
    },
    .{
        .of = set, .names = &.{ "remove_if", "erase_if", "delete_if", "drain_filter", "extract_if" },
        .how = "it's 's.retain(|x| => …)' here, which keeps the ones it's true for"
    },
    .{
        .of = &.{"RawList("}, .names = &.{ "writer", "as_writer", "get_writer" },
        .how = "it doesn't keep an allocator, and writing needs one: 'out.print(a, $\"…\")', or a 'List(u8).init(a)', whose 'writer()' it is"
    },
    .{
        .of = &.{"Command"}, .names = &.{ "timeout", "input", "time_limit", "stdin_text" },
        .how = "it goes after the command: 'process.run(io, a, cmd, .{ .timeout = .from_secs(5), .input = text })'"
    },
    .{
        .of = &.{"Allocator"}, .names = &.{ "list", "array_list", "vec", "new_list" },
        .how = "it's 'List(T).init(a)', which keeps the allocator; a mem.Arena has 'arena.list(T)' too"
    },
    .{
        .of = &.{"Allocator"}, .names = &.{ "map", "set", "hash_map", "new_map" },
        .how = "it starts empty, 'var m: HashMap(K, V) = .{};', and takes the allocator where it needs memory: 'm.put(a, k, v)'; a mem.Arena has 'arena.map(K, V)' too"
    },
    .{
        .of = &.{"Io"}, .names = &.{ "now", "time", "clock", "current_time", "timestamp" },
        .how = "'time.Instant.now()' measures how long something takes ('start.elapsed()'), 'time.DateTime.now_local()' is the date; a simulation's 'io.SimIo' moves both"
    },
    .{
        .of = &.{"Io"}, .names = &.{"spawn"},
        .how = "it's what a group is made of; start one with 'var g = io.Group.init(fs, a); defer g.deinit(); try g.spawn(f, .{ … }); g.wait();'"
    },
    .{
        .of = &.{"Writer"}, .names = &.{ "buffered", "buffer", "to_buffered", "buffered_writer" },
        .how = "give it a buffer of your own: 'var buf: [4096]u8 = undefined; var out = io.BufferedWriter.init(w, &buf);', and 'try out.flush()' at the end"
    },
    .{
        .of = &.{"Reader"},
        .names = &.{
            "read_line", "take_line", "next_line", "lines", "scan", "read_until", "take_until", "read_until_delimiter",
            "read_string", "read_byte", "buffered", "buffer", "to_buffered", "buffered_reader"
        },
        .how = "a line, or a byte at a time, is read through a buffer of your own: 'var buf: [4096]u8 = undefined; var in = io.BufferedReader.init(r, &buf);', then 'try in.take_line()', 'in.take_until(x)', 'in.read_byte()'"
    }
};

/// 标准库的类型（按名字认：映射、集合、Writer……）上没有方法 name：这里怎么写
pub fn written_on_std(type_name: []const u8, name: []const u8) ?[]const u8 {
    for x in on_std {
        if (!x.of.any(|of| => if (of[^1] == '(') type_name.starts_with(of) else type_name == of)) continue;
        for word in x.names { if (same_loosely(word, name)) return x.how; }
    }
    return null;
}

/// t 上没有方法 name：别的语言里常见、这里是另一种写法的，说这里怎么写（没有这样的说法是 null）
pub fn written_here(t: *const Type, name: []const u8) ?[]const u8 {
    const elem: ?*Type = switch (t.data) { .slice => |s| s.elem, .array => |x| x.elem, else => null };
    if (elem == null and t.data != .int and t.data != .float and t.data != .bool_) return null;
    const bytes = elem != null and elem.data == .int and elem.data.int.bits == 8 and !elem.data.int.is_signed;
    for o in written_otherwise {
        if ((o.on == .seq and elem == null) or (o.on == .text and !bytes)) continue;
        if (o.on == .number and t.data != .int and t.data != .float) continue;
        if (o.on == .byte and (t.data != .int or t.data.int.bits != 8)) continue;
        if (o.on == .code_point and (t.data != .int or t.data.int.bits != 32 or t.data.int.is_signed)) continue;
        for word in o.names {
            if (same_loosely(word, name)) return o.how;
        }
    }
    return null;
}

/// 数上的方法（Rust、Java 的叫法）这里是内建、运算符、std.core.math 里的函数：整句怎么写。v、args 是照写的原文，ty 是它的类型。
/// 不是这种的、实参个数对不上的是 null
pub fn on_number(
    a: mem.Allocator, t: *const Type, ty: []const u8, name: []const u8, v: []const u8, args: []const []const u8
) ?[]const u8 {
    const real = t.data == .float;
    if (args.len == 0) return switch (name) {
        "ln", "log_e", "loge" => fmt.alloc_print(a, $"#log({v})"),
        "exp2", "log2", "log10", "atan", "asin", "acos" => fmt.alloc_print(a, $"#{name}({v})"),
        "fract", "frac" => if (real) fmt.alloc_print(a, $"{v} - #trunc({v})") else null,
        "recip", "reciprocal" => fmt.alloc_print(a, $"1 / {v}"),
        "to_radians", "to_rad", "radians" => fmt.alloc_print(a, $"math.radians({v})"),
        "to_degrees", "to_deg", "degrees" => fmt.alloc_print(a, $"math.degrees({v})"),
        "to_bits", "bit_pattern" => if (real) fmt.alloc_print(a, $"#bit_cast(u{t.data.float.size() * 8}, {v})")
            else null,
        "isqrt" => if (real) null else fmt.alloc_print(a, $"#sqrt({v} as f64) as {ty}"),
        "to_le_bytes", "to_ne_bytes", "to_bytes" => if (real) null
            else fmt.alloc_print(a, $"mem.bytes_of({ty}, {v}, .little)"),
        "to_be_bytes" => if (real) null else fmt.alloc_print(a, $"mem.bytes_of({ty}, {v}, .big)"),
        else => null
    };
    if (args.len == 2)
        return if (name == "mul_add" or name == "fma") fmt.alloc_print(a, $"#fma({v}, {args[0]}, {args[1]})") else null;
    if (args.len != 1) return null;
    const n = args[0];
    return switch (name) {
        "powi", "powf" => fmt.alloc_print(a, $"#pow({v}, {n})"),
        "atan2" => fmt.alloc_print(a, $"#atan2({v}, {n})"),
        "copysign", "copy_sign" => fmt.alloc_print(a, $"#copy_sign({v}, {n})"),
        "hypot" => fmt.alloc_print(a, $"math.hypot({v}, {n})"),
        "abs_diff" => fmt.alloc_print(a, $"#max({v}, {n}) - #min({v}, {n})"),
        "align_up", "round_up", "align_to" => if (real) null
            else fmt.alloc_print(a, $"mem.align_forward({v}, {n})"),
        "next_multiple_of", "round_up_to" => fmt.alloc_print(a, $"num.next_multiple_of({v}, {n})"),
        "wrapping_add", "add_wrap" => fmt.alloc_print(a, $"{v} +% {n}"),
        "wrapping_sub", "sub_wrap" => fmt.alloc_print(a, $"{v} -% {n}"),
        "wrapping_mul", "mul_wrap" => fmt.alloc_print(a, $"{v} *% {n}"),
        "saturating_add", "add_sat" => fmt.alloc_print(a, $"{v} +| {n}"),
        "saturating_sub", "sub_sat" => fmt.alloc_print(a, $"{v} -| {n}"),
        "saturating_mul", "mul_sat" => fmt.alloc_print(a, $"{v} *| {n}"),
        "overflowing_add", "add_exact" => fmt.alloc_print(a, $"#checked_add({v}, {n})"),
        "overflowing_sub", "subtract_exact" => fmt.alloc_print(a, $"#checked_sub({v}, {n})"),
        "overflowing_mul", "multiply_exact" => fmt.alloc_print(a, $"#checked_mul({v}, {n})"),
        else => null
    };
}

/// 向量上的方法（v.length()、v.dot(w)）这里怎么写：v、args 是照写的原文。不是这种的、实参个数对不上的是 null
pub fn on_vector(a: mem.Allocator, name: []const u8, v: []const u8, args: []const []const u8) ?[]const u8 {
    const own = switch (args.len) {
        0 => switch (name) {
            "length", "len", "magnitude", "mag", "norm" => "math.length",
            "normalize", "normalized", "unit", "normalize_or_zero" => "math.normalize",
            "abs" => "#abs",
            else => return null
        },
        1 => switch (name) {
            "dot" => "math.dot",
            "cross" => "math.cross",
            "min" => "#min",
            "max" => "#max",
            "distance", "distance_to", "dist" => return fmt.alloc_print(a, $"math.length({v} - {args[0]})"),
            "eql", "equals", "eq" => return fmt.alloc_print(a, $"#reduce_and({v} == {args[0]})"),
            "scale", "mul_scalar", "scaled" => return fmt.alloc_print(a, $"{v} * #splat({args[0]})"),
            "add" => return fmt.alloc_print(a, $"{v} + {args[0]}"),
            "sub" => return fmt.alloc_print(a, $"{v} - {args[0]}"),
            else => return null
        },
        else => return if (args.len == 2 and name in .{ "lerp", "mix" })
            fmt.alloc_print(a, $"{v} + ({args[0]} - {v}) * #splat({args[1]})") else null
    };
    return fmt.alloc_print(a, $"{own}({v}{if (args.len == 1) ", " else ""}{if (args.len == 1) args[0] else ""})");
}

/// 向量、矩阵类型上的函数（Mat4.identity()、Mat3.from_cols(x, y, z)、Vec3.splat(1)）这里怎么写：t 是照写的类型名；
/// square 是方阵的边长（向量是 0）。不是这种的、实参个数对不上的是 null
pub fn on_vector_type(
    a: mem.Allocator, name0: []const u8, t: []const u8, square: usize, args: []const []const u8
) ?[]const u8 {
    const all = args.join(a, ", ");
    const name = name0.strip_suffix("_rh") ?? name0.strip_suffix("_RH") ?? name0;
    const one: Fn([]const u8, usize) bool = |own, n| => args.len == n and same_loosely(own, name);
    if (one("splat", 1) or one("all", 1) or one("filled", 1)) return fmt.alloc_print(a, $"#splat({t}, {all})");
    if (one("zero", 0) or one("zeros", 0) or one("zeroes", 0)) return fmt.alloc_print(a, $"#zero({t})");
    if (one("one", 0) or one("ones", 0)) return fmt.alloc_print(a, $"#splat({t}, 1)");
    if (square == 0)
        return if (args.len > 1 and name in .{ "new", "init", "of", "from" }) fmt.alloc_print(a, $"{t}{{ {all} }}")
            else null;
    if (one("identity", 0) or one("eye", 0) or one("ident", 0)) return fmt.alloc_print(a, $"#identity({t})");
    if (square in .{ 3, 4 } and args.len == square) for own in [_][]const u8{
        "from_cols", "from_columns", "columns", "cols", "from_axes", "from_basis"
    } { if (same_loosely(own, name)) return fmt.alloc_print(a, $"math.mat{square}_from_cols({all})"); }
    if (square != 4) return null;
    for m in [_].{ []const u8, []const u8, usize }{
        .{ "from_translation", "translation", 1 },
        .{ "translate", "translation", 1 },
        .{ "translation", "translation", 1 },
        .{ "from_scale", "scaling", 1 }, .{ "scale", "scaling", 1 }, .{ "scaling", "scaling", 1 },
        .{ "from_axis_angle", "rotation", 2 }, .{ "rotation", "rotation", 2 }, .{ "from_quat", "quat_to_mat4", 1 },
        .{ "perspective", "perspective", 4 }, .{ "orthographic", "orthographic", 6 }, .{ "look_at", "look_at", 3 }
    } { if (one(m.0, m.2)) return fmt.alloc_print(a, $"math.{m.1}({all})"); }
    return null;
}

/// 一个字节上的方法（c.is_digit()、c.isAlpha()）是 std.core.text.ascii 里的哪个函数；不是是 null
pub fn ascii_name(name: []const u8) ?[]const u8 {
    for m in ([_][2][]const u8{
        .{ "is_digit", "is_digit" }, .{ "is_ascii_digit", "is_digit" }, .{ "is_numeric", "is_digit" },
        .{ "is_alpha", "is_alpha" }, .{ "is_ascii_alphabetic", "is_alpha" }, .{ "is_letter", "is_alpha" },
        .{ "is_alphabetic", "is_alpha" }, .{ "is_ascii_alphanumeric", "is_alnum" },
        .{ "is_alnum", "is_alnum" }, .{ "is_alphanumeric", "is_alnum" }, .{ "is_space", "is_space" },
        .{ "is_whitespace", "is_space" }, .{ "is_ascii_whitespace", "is_space" }, .{ "is_upper", "is_upper" },
        .{ "is_uppercase", "is_upper" }, .{ "is_lower", "is_lower" }, .{ "is_lowercase", "is_lower" },
        .{ "to_upper", "to_upper" }, .{ "to_uppercase", "to_upper" }, .{ "to_ascii_uppercase", "to_upper" },
        .{ "is_ident", "is_ident" }, .{ "is_hex", "is_hex" }, .{ "is_xdigit", "is_hex" }, .{ "is_hex_digit", "is_hex" },
        .{ "to_lower", "to_lower" }, .{ "to_lowercase", "to_lower" }, .{ "to_ascii_lowercase", "to_lower" }
    }) { if (same_loosely(m[0], name)) return m[1]; }
    return null;
}

// 别处的叫法 → std.core.seq 里的方法（同它们的 @also_called；切片上写了这些时那个模块多半没引进来，看不到它的属性）
const seq_elsewhere = [_][2][]const u8{
    .{ "where", "filter" }, .{ "select", "map" }, .{ "select_many", "flat_map" }, .{ "distinct", "unique" },
    .{ "uniq", "unique" }, .{ "distinct_by", "unique_by" }, .{ "uniq_by", "unique_by" }, .{ "aggregate", "fold" },
    .{ "accumulate", "fold" }, .{ "fold_left", "fold" }, .{ "inject", "fold" }, .{ "to_dictionary", "to_map" },
    .{ "to_dict", "to_map" }, .{ "to_hash_map", "to_map" }, .{ "associate_by", "to_map" }, .{ "key_by", "to_map" },
    .{ "index_by", "to_map" }, .{ "average", "avg" }, .{ "mean", "avg" }, .{ "limit", "take" }, .{ "drop", "skip" },
    .{ "offset", "skip" }, .{ "drop_while", "skip_while" }, .{ "with_index", "enumerate" }, .{ "indexed", "enumerate" },
    .{ "zip_with_index", "enumerate" }, .{ "tap", "inspect" }, .{ "on_each", "inspect" }, .{ "tally", "count_by" },
    .{ "frequencies", "count_by" },
    .{ "order_by_descending", "order_by_desc" },
    .{ "sorted_by_descending", "order_by_desc" },
    .{ "cartesian_product", "cross_join" }, .{ "intersection", "intersect" }, .{ "difference", "except" },
    .{ "multiply", "product" }
};

/// name 是 std.core.seq 的一串上的哪个方法（collect、to_vec 都是 to_list 的说法之一）；没有是 null
pub fn seq_method(name: []const u8) ?[]const u8 {
    for w in [_][]const u8{
        "filter", "map", "take", "skip", "take_while", "skip_while", "enumerate", "zip", "chain", "filter_map",
        "flat_map",
        "step_by", "inspect", "scan", "group_by", "unique", "order_by", "to_list", "to_set", "collect", "count", "fold",
        "reduce", "sum", "any", "all", "none", "find", "nth", "contains", "position", "min_by", "max_by", "partition",
        "order_by_desc", "unique_by", "to_map", "associate", "count_by", "fold_by", "avg", "product", "cross_join",
        "intersect", "except", "for_each", "peekable", "intersperse"
    } { if (same_loosely(w, name)) return w; }
    for m in seq_elsewhere { if (same_loosely(m[0], name)) return m[1]; }
    return if (name in .{ "to_vec", "to_array", "toArray" }) "collect" else null;
}

/// t 是迭代器（有 next()），name 是接在一串值后面的那些（collect、map、filter……）：说怎么接
pub fn on_iterator(t: *Type, name: []const u8) ?[]const u8 {
    const nd = t.named() ?? return null;
    if (!nd.methods.contains("next") or nd.display.starts_with("Seq(")) return null; // Seq 自己有这些，别处的叫法登记在它的方法上
    const words = [_][]const u8{
        "collect", "to_list", "to_array", "to_vec", "to_slice", "to_owned_slice", "map", "filter", "reduce", "fold",
        "count", "sum", "enumerate",
        "zip",
        "take", "skip", "any", "all", "for_each", "each", "join", "len", "last", "nth"
    };
    for w in words {
        if (same_loosely(w, name))
            return if (same_loosely("len", name) or same_loosely("count", name))
                "an iterator doesn't know how many there are before it has gone through them: 'seq.of(it).count()' (import std.core.seq)"
                else "an iterator is looped over ('while (it.next()) |x| { … }'); a chain starts from 'seq.of(it)': 'seq.of(it).filter(…).collect(a)' (import std.core.seq)";
    }
    return null;
}

fn near(name: []const u8) Nearest {
    var n = Nearest.to(name);
    for group in same_meaning {
        for word in group {
            if (same_loosely(word, name)) {
                n.alternates = group;
                return n;
            }
        }
    }
    return n;
}

/// 报错。like 不空时接一句 did you mean，at 里的名字挂上改成 like 的改法（at 的末尾得正是 name：.name 的点留着）。
/// 改法是猜的：编辑器里给人挑，basalt fix 要 --guesses 才套用
pub fn report(c: *Checker, code: []const u8, at: Span, message: []const u8, name: []const u8, like: []const u8) void {
    if (like.len == 0) {
        c.err(code, at, message);
        if (code == "S001") exported_by(c, at, name);
        return;
    }
    c.err(code, at, fmt.alloc_print(c.al(), $"{message}; did you mean '{like}'?"));
    if (code == "S001") exported_by(c, at, name);
    if (!c.span_text(at).ends_with(name)) return;
    const title = fmt.alloc_print(c.al(), $"change to '{like}'");
    const where = Span{ .unit = at.unit, .begin = at.end - (name.len as u32), .end = at.end };
    var same = false;
    for pair in elsewhere[0..elsewhere_same] { same = same or (pair[0] == name and pair[1] == like); }
    // 往列表后面加一个：各处的叫法不一样，意思只有一个
    same = same or (like == "push" and name in .{ "append", "push_back", "pushBack", "emplace_back" });
    // 只差写法的（fetchAdd → fetch_add，都是小写开头）：就是它
    same = same or (same_loosely(name, like) and name.len != 0 and ascii.is_lower(name[0]) and ascii.is_lower(like[0]));
    if (same) c.fix(title, where, like) else c.guess(title, where, like);
}

// 刚报了“不认识的名字 name”：装进来的别的模块里正好有导出这个名字的（多半是忘了 import），各挂一条备注指到那个声明。
// 同一个包里指声明它的那个文件；别的包的指它的 index.bsl（别的包只看得到 index.bsl 导出的）。到处都有的名字（init、Error）不说
fn exported_by(c: *Checker, at: Span, name: []const u8) void {
    if (read_only_string(c, name)) return;
    const units = c.w.prog.units.items;
    const here = &units[c.unit];
    var found: [3]*Symbol = undefined;
    var from: [3]u32 = undefined;
    var n: usize = 0;
    for *m, i in c.w.mods, [0..) {
        if (i >= units.len or i == c.unit as usize or here.siblings.items.contains(i as u32)) continue;
        const u = &units[i];
        if (u.is_c) continue;
        const s = lookup.exports(m, name) ?? continue;
        if (s.kind == .module or s.kind == .builtin_module) continue; // pub import 转出的模块：不是这个名字的声明
        if (if (u.package == here.package) s.kind == .alias else !u.is_index) continue;
        if (n == found.len) return;
        found[n] = s;
        from[n] = i as u32;
        n += 1;
    }
    for s, k in found[0..n], [0..) {
        c.note(
            s.span,
            fmt.alloc_print(c.al(), $"the module '{units[from[k]].prefix}' exports '{name}' (not imported here)")
        );
    }
    // 只有一处才改；自己包里的都算，别的包的只补类型（函数、常量照习惯带着模块名用，不点名）
    if (n != 1 or name.len == 0) return;
    if (units[from[0]].package != here.package and !ascii.is_upper(name[0])) return;
    import_it(c, .{ .unit = at.unit, .begin = at.end - (name.len as u32), .end = at.end }, name, from[0]);
}

// 名字 name（在 at）只有模块 to 导出：已经整个 import 了的带上模块名，点名 import 过别的并进那个花括号，都没有就加一条
fn import_it(c: *Checker, at: Span, name: []const u8, to: u32) void {
    const units = c.w.prog.units.items;
    const here = &units[c.unit];
    for e in here.imports.items {
        if (e.target.unit != to or e.target.member.len != 0 or e.decl.glob) continue;
        if (e.decl.items.len == 0) {
            const bound = if (e.decl.alias.len != 0) e.decl.alias else e.decl.path[^1];
            const write = fmt.alloc_print(c.al(), $"{bound}.{name}");
            c.fix(fmt.alloc_print(c.al(), $"change to '{write}'"), at, write);
            return;
        }
        const end = list_end(here.text, e.decl.items[^1].span.end) ?? continue;
        c.fix(
            fmt.alloc_print(c.al(), $"import '{name}' too"), .{ .unit = c.unit, .begin = end, .end = end },
            fmt.alloc_print(c.al(), $", {name}")
        );
        return;
    }
    const u = &units[to];
    const path = if (u.package != here.package) u.prefix
        else module_path(
            c.al(), &c.w.prog.packages.items[u.package], io.path.parent(here.key), u.key, u.is_index
        ) ?? return;
    const line = fmt.alloc_print(c.al(), $"import {path}.{{{name}}};");
    const put = import_line(c.al(), here.text, line);
    c.fix(
        fmt.alloc_print(c.al(), $"add '{line}'"), .{ .unit = c.unit, .begin = put.begin, .end = put.end }, put.text
    );
}

// 写的第一个参数是不是 t 这个名字的类型
fn takes_first(d: *const ast.FnDecl, t: *Type) bool {
    if (d.params.len == 0) return false;
    const p = d.params[0].ty ?? return false;
    const word = switch (p.data) { .ident => |n| n, .field => |x| x.name, else => return false };
    return word == (if (t.data is .interface_ i) i.display else if (t.named()) |nd| nd.display else return false);
}

/// t 上没有方法 name，但这个文件 import 的模块里（或者点名 import 的、这个文件自己的）有同名的函数、第一个参数正是这个类型：
/// 它是函数不是方法（io.read_file(io, …) 写成了 io.read_file 的接收者 .read_file(…)）——说怎么调。没有是 null
pub fn function_not_method(c: *Checker, at: Span, t: *Type, name: []const u8) ?NotMethod {
    if (known_beside(c, at, t, name)) |x| return x;
    // 先看不带模块名就能调的（点名 import 的、这个文件自己的），再看经模块名调的
    for modules in ([_]bool{ false, true }) {
        for *s in c.symbols.items {
            var shown = s.name;
            var f: ?*hir.Function = null;
            if (s.kind == .module) {
                if (!modules or s.unit == checker.no_unit) continue;
                f = lookup.exported_fn(&c.w.mods[s.unit], name, at);
                shown = fmt.alloc_print(c.al(), $"{s.name}.{name}");
            } else if (modules) {
                continue;
            } else if (s.kind == .alias and s.member == name and s.unit != checker.no_unit) {
                f = lookup.exported_fn(&c.w.mods[s.unit], name, at);
            } else if (s.kind == .fn_ and s.name == name and !s.generic) {
                resolve.resolve(c, s);
                f = s.func;
            } else continue;
            if (f == null and s.kind == .module) { // 泛型的（mem.create(a, T)）：照写的第一个参数的类型名认
                const g = lookup.exports(&c.w.mods[s.unit], name) ?? continue;
                if (g.kind != .fn_ or !g.generic or !g.is_pub or !takes_first(g.decl.!.data.fn_decl, t)) continue;
                return .{ .shown };
            }
            const sig = (f ?? continue).ty ?? continue;
            if (sig.data != .function or sig.data.function.params.len == 0) continue;
            const first = sig.data.function.params[0];
            if (first != t and !(first.data == .pointer and first.data.pointer.elem == t)) continue;
            return .{ .shown, .by_ref = first != t };
        }
    }
    // 声明这个类型的模块没 import：a.create(T) 是 std.core.mem 的
    const m = &c.w.mods[home_of(t) ?? return null];
    if (!m.src().prefix.starts_with("std.")) return null;
    const g = lookup.exports(m, name) ?? return null;
    if (g.kind != .fn_ or !g.is_pub) return null;
    if (!takes_first(g.decl.!.data.fn_decl, t)) { // io.free_walk(a, all)：是模块里的函数，不收它
        if (of_member(c, t, name, false).len != 0) return null; // 有个像的方法（seq 链上的 drop 是 skip）：说那个
        for *s in c.symbols.items {
            if (s.kind != .module or s.unit == checker.no_unit) continue;
            if (lookup.exports_fn(&c.w.mods[s.unit], name, at))
                return .{ .shown = fmt.alloc_print(c.al(), $"{s.name}.{name}"), .apart = true };
        }
        return null;
    }
    const prefix = m.src().prefix;
    return .{
        .shown = fmt.alloc_print(c.al(), $"{prefix[(prefix.last_index_of(".") ?? 0) + 1 ..]}.{name}"),
        .how = fmt.alloc_print(c.al(), $" (import {prefix})")
    };
}

// 声明 t 的模块
fn home_of(t: *Type) ?u32 {
    if (t.data is .interface_ i) return if (i.methods.items.len != 0) i.methods.items[0].owner_unit else null;
    return if (t.named()) |nd| nd.unit else null;
}

// 声明 t 的那个标准库模块里登记过也叫 name 的函数，头一个收它：r.pipe(w) 是 io.copy(r, w)。
// 比别的模块里碰巧同名的（fmt.write_int 是写成文字）准
fn known_beside(c: *Checker, at: Span, t: *Type, name: []const u8) ?NotMethod {
    const unit = home_of(t) ?? return null;
    const m = &c.w.mods[unit];
    const prefix = m.src().prefix;
    if (!prefix.starts_with("std.")) return null;
    const own = registered_name(m, name) ?? return null;
    const g = lookup.exports(m, own) ?? return null;
    if (g.kind != .fn_ or !takes_first(g.decl.!.data.fn_decl, t)) return null;
    for *s in c.symbols.items { // 已经 import 了它，或者转出它的那个（std.io）
        if (s.kind != .module or s.unit == checker.no_unit) continue;
        if (s.unit == unit or lookup.exports_fn(&c.w.mods[s.unit], own, at))
            return .{ .shown = fmt.alloc_print(c.al(), $"{s.name}.{own}") };
    }
    return .{
        .shown = fmt.alloc_print(c.al(), $"{prefix[(prefix.last_index_of(".") ?? 0) + 1 ..]}.{own}"),
        .how = fmt.alloc_print(c.al(), $" (import {prefix})")
    };
}

/// n 是那个调用（a.create(T)），f 是它的被调的：整个怎么写短的直接写出来，长的、跨行的只写头一个参数
pub fn not_method(c: *Checker, n: *const ast.Node, f: *const ast.FieldExpr, x: *const NotMethod) []const u8 {
    const whole = c.span_text(c.at(n.span));
    const from = (f.name_span.end - n.span.begin) as usize; // 名字后面的 (
    const base = c.span_text(c.at(f.base.span));
    const plain = from < whole.len and whole[from] == '(' and whole.len < 80 and whole.index_of("\n") == null;
    const rest = if (plain) whole[from + 1 ..] else "…)";
    if (names_module(x.shown, base, rest)) // fn f(io: Io) 里写 io.is_dir(io, p)：这个 io 是参数，不是模块
        return fmt.alloc_print(
            c.al(),
            $"'{base}' is a value here, not the module: '{x.shown}' can't be reached past it, give the value another name"
        );
    if (x.apart) return fmt.alloc_print(c.al(), $"it's a function of the module: '{x.shown}({rest}'{x.how}");
    const start = if (plain) fmt.alloc_print(c.al(), $"{if (x.by_ref) "&" else ""}{base}") else "x";
    return fmt.alloc_print(
        c.al(),
        $"'{x.shown}' is a function, not a method: write '{x.shown}({start}{if (rest == ")") "" else ", "}{rest}'{x.how}"
    );
}

// 收的头一个就是它自己（io.is_dir(io, p)），名字和模块的一样：想写的是模块
fn names_module(shown: []const u8, base: []const u8, rest: []const u8) bool {
    if (!shown.starts_with(base) or shown.len <= base.len or shown[base.len] != '.') return false;
    return rest.starts_with(base) and rest.len > base.len and rest[base.len] in .{ ',', ')' };
}

/// 写成了方法调用的函数：怎么说、在这个文件里叫什么（mem.create）、第一个参数收不收指针
/// apart：不收那个值，它只是和这个类型在同一个模块里
pub const NotMethod = struct { shown: []const u8, how: []const u8 = "", by_ref: bool = false, apart: bool = false };

/// 上一条报的那句带上改法：a.create(T) → mem.create(a, T)。n 是整个调用，f 是它的被调的 a.create
pub fn offer_function(c: *Checker, n: *const ast.Node, f: *const ast.FieldExpr, x: *const NotMethod, args: usize) void {
    const base = c.span_text(c.at(f.base.span));
    if (x.apart) return c.fix(
        fmt.alloc_print(c.al(), $"write '{x.shown}(…)'"),
        c.at(.{ .begin = n.span.begin, .end = f.name_span.end }), x.shown
    );
    if (names_module(x.shown, base, c.span_text(c.at(n.span))[(f.name_span.end - n.span.begin + 1) as usize ..]))
        return;
    const text = fmt.alloc_print(
        c.al(), $"{x.shown}({if (x.by_ref) "&" else ""}{base}{if (args == 0) "" else ", "}"
    );
    const whole = c.span_text(c.at(n.span));
    const from = f.name_span.end - n.span.begin; // 名字后面的 (
    if (from as usize >= whole.len or whole[from] != '(') return;
    c.fix(
        fmt.alloc_print(c.al(), $"write '{x.shown}({if (x.by_ref) "&" else ""}{base}, …)'"),
        c.at(.{ .begin = n.span.begin, .end = f.name_span.end + 1 }), text
    );
}

/// 泛型的类型怎么写：Thread(R)、HashMap(K, V)——照声明里参数的名字
pub fn with_params(c: *Checker, name: []const u8, decl: ?*const ast.Node) []const u8 {
    const params: []const ast.Param = if (decl) |d| (switch (d.data) {
        .var_decl => |v| v.params,
        .fn_decl => |f| f.params,
        else => &.{},
    }) else &.{};
    if (params.len == 0) return fmt.alloc_print(c.al(), $"{name}(…)");
    var out: []const u8 = "";
    for p in params {
        out = fmt.alloc_print(c.al(), $"{out}{if (out.len == 0) "" else ", "}{if (p.name.len == 0) "…" else p.name}");
    }
    return fmt.alloc_print(c.al(), $"{name}({out})");
}

/// 泛型的类型没写参数（List(thread.Thread)）：要写哪几个；别的文件里的带上它的说明（R 是线程函数的返回值）
pub fn needs_params(c: *Checker, at: Span, name: []const u8, s: *const Symbol) void {
    if (s.decl) |d| if (s.owner == c.unit and at.unit == c.unit and d.span.begin <= at.begin and at.end <= d.span.end) {
        c.err("S026", at, fmt.alloc_print(c.al(), $"'{name}' is generic; inside its own braces this type is 'Self'"));
        c.fix("write 'Self'", at, "Self");
        return;
    };
    c.err(
        "S026", at,
        fmt.alloc_print(c.al(), $"'{name}' is generic: give its parameters, '{with_params(c, name, s.decl)}'")
    );
    const d = s.decl ?? return;
    if (s.owner == checker.no_unit or s.owner == c.unit) return;
    const begin = switch (d.data) {
        .var_decl => |v| v.name_span,
        .fn_decl => |f| f.name_span,
        else => return,
    };
    const says = (reflect.doc_at(resolve.Ctx{ .c }, s.owner, begin.begin) ?? return).headline();
    if (says.len != 0) c.note(c.at_unit(s.owner, begin), fmt.alloc_print(c.al(), $"'{name}': {says}"));
}

/// 类型 t 上没有函数 name，声明它的那个模块里有（Regex.compile：regex.compile）：这个文件里怎么叫；没 import 的带上要 import 什么
pub fn beside_type(c: *Checker, at: Span, t: *Type, name: []const u8) ?[]const u8 {
    const nd = t.named() ?? return null;
    const m = &c.w.mods[nd.unit];
    if (nd.unit == c.unit) return if (hide_symbol(c, name)) |s| (if (s.kind == .fn_) name else null) else null;
    if (!lookup.exports_fn(m, name, at)) return null;
    for *s in c.symbols.items {
        if (s.kind == .module and s.unit == nd.unit) return fmt.alloc_print(c.al(), $"{s.name}.{name}");
    }
    const prefix = m.src().prefix;
    const last = if (prefix.last_index_of(".")) |dot| prefix[dot + 1 ..] else prefix;
    return fmt.alloc_print(c.al(), $"{last}.{name}");
}

/// http.Server.listen(…)：类型上没有，写它时经过的那个模块里登记着这个叫法（http.serve 登记了 listen）
pub fn beside_named(c: *Checker, base: *const ast.Node, name: []const u8) ?[]const u8 {
    if (base.data != .field or base.data.field.base.data != .ident) return null;
    const mod = base.data.field.base.data.ident;
    for *s in c.symbols.items {
        if (s.kind != .module or s.name != mod or s.unit == checker.no_unit) continue;
        const own = exported_as(&c.w.mods[s.unit], name) ?? return null;
        return fmt.alloc_print(c.al(), $"{mod}.{own}");
    }
    return null;
}

/// 接口的方法调错了个数（a.free(xs)：mem.Allocator 的 free 是底下的接口，收指针、大小、对齐）：声明这个接口的模块里
/// 另有同名的函数（带类型的那个，mem.free(a, xs)）时说它，given 是照那边的写法该给的（接口的值放第一个）；这个文件 import 了那个模块才说（说得出怎么写）
pub fn module_function(c: *Checker, at: Span, declared_in: u32, name: []const u8, given: []const u8) ?NotMethod {
    for *s in c.symbols.items {
        if (s.kind != .module or s.unit == checker.no_unit) continue;
        const m = &c.w.mods[s.unit];
        if (s.unit != declared_in) continue; // 同一个包里别的模块也有叫 free 的（json.free）：不是它
        if (!lookup.exports_fn(m, name, at)) continue;
        const shown = fmt.alloc_print(c.al(), $"{s.name}.{name}");
        return .{ .shown, .how = fmt.alloc_print(
            c.al(),
            $"; with types it's a function of that module: '{shown}({given})'"
        ) };
    }
    const m = &c.w.mods[declared_in]; // 没 import：照它的全名说
    if (!m.src().prefix.starts_with("std.") or !lookup.exports_fn(m, name, at)) return null;
    const last = m.src().prefix[(m.src().prefix.last_index_of(".") ?? 0) + 1 ..];
    const shown = fmt.alloc_print(c.al(), $"{last}.{name}");
    return .{ .shown, .how = fmt.alloc_print(
        c.al(), $"; with types it's a function of that module: '{shown}({given})' (import {m.src().prefix})"
    ) };
}

/// 函数体里报：同 body.rep
pub fn rep_like(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp, name: []const u8, like: []const u8) void {
    report(b.x.c, code, b.at(span), fmt.alloc_print(b.al(), s), name, like);
}

fn offer_fields(n: *Nearest, t: *Type, on_type: bool) void {
    switch (t.data) {
        .enum_ => |et| {
            if (on_type or et.flags) { for m in et.members.items { n.offer(m.name); } }
        },
        .union_ => |ut| { for v in ut.variants.items { n.offer(v.name); } },
        .struct_ => |st| {
            if (!on_type) { for f in st.fields.items { n.offer(f.name); } }
        },
        .interface_ => |it| { for m in it.methods.items { n.offer(m.name); } },
        .slice => if (!on_type) {
            n.offer("len");
            n.offer("ptr");
        },
        .array => if (!on_type) n.offer("len"),
        else => {},
    }
}

/// 数、切片、字符串自己的方法里登记过 name 这个叫法的（切片的 position 是 index_where）
pub fn builtin_known_as(c: *Checker, t: *Type, name: []const u8) ?[]const u8 {
    var n = near(name);
    return offer_builtin_methods(&n, c, t);
}

// 数、切片、字符串上的方法在 std 里（同 code_index.probe_builtin_methods 的来处）。登记过别处这么叫的（@also_called）直接给它
fn offer_builtin_methods(n: *Nearest, c: *Checker, t: *Type) ?[]const u8 {
    const num = t.data == .int or t.data == .float or t.data == .decimal;
    const elem = switch (t.data) { .slice => |s| s.elem, .array => |x| x.elem, else => if (num) t else return null };
    const bytes = !num and elem.data == .int and elem.data.int.bits == 8 and !elem.data.int.is_signed;
    const names = [_][]const u8{ "std.core.math.num", "std.core.text.str", "std.core.collections.slice" };
    for name, k in names, [0..) {
        if (num != (k == 0) or (k == 1 and !bytes)) continue;
        const m = ifaces.std_module(c.w, name) ?? continue;
        var it = m.syms.iter();
        while (it.next()) |e| {
            const s = &m.symbols.items[e.value];
            if (s.kind != .fn_ or !s.is_pub or s.is_import) continue;
            const d = (s.decl ?? continue).data.fn_decl;
            if (d.params.len == 0) continue;
            const p = d.params[0].ty ?? continue;
            if (num != (p.data != .slice_type)) continue;
            if (called(d.attrs, n.name)) return e.key;
            offer_plain(n, e.key);
        }
    }
    return null;
}

fn offer_table(
    n: *Nearest, m: *Checker, table: *const HashMap([]const u8, u32), only_pub: bool, no_imports: bool, types_only: bool
) void {
    var it = table.iter();
    while (it.next()) |e| {
        const s = &m.symbols.items[e.value];
        if (only_pub and !s.is_pub) continue;
        if (no_imports and s.is_import) continue;
        offer_symbol(n, e.key, s, types_only);
    }
}

fn offer_symbol(n: *Nearest, name: []const u8, s: *const Symbol, types_only: bool) void {
    // 类型的位置：函数、变量不是类型；别名（import 绑的）、常量可能是，留着
    if (types_only and (s.kind == .fn_ or (s.kind == .global and s.global != null and s.global.is_mut))) return;
    offer_plain(n, name);
}

// 运算符方法（写不出 x.operator+）、编译器造的（名字里有 . 或 $）不算
fn offer_plain(n: *Nearest, name: []const u8) void {
    if ((name.starts_with("operator") and name.len > 8) or name.index_of(".") != null or name.index_of("$") != null)
        return;
    n.offer(name);
}

// ---------------------------------------------------------------- 测试

import std.core.mem;
import std.core.testing;
import std.io;

test "补 import 的表：每个模块的路径在标准库里都在、每个名字都是那个模块导出的" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const std_dir = io.path.join(al, io.path.parent(#src().file), "../../../std");
    for all in [_][]const [2][]const u8{ &std_modules, &std_deeper } {
        for m in all {
            if (m[1] == "builtin") continue; // 编译器给的，不在标准库里
            try #expect(m[1].starts_with("std."));
            const rel = m[1]["std.".len..].replace(al, ".", "/");
            const dir = io.path.join(al, std_dir, rel);
            const file = fmt.alloc_print(al, $"{dir}.bsl");
            if (io.exists(io.blocking(), dir) or io.exists(io.blocking(), file)) continue;
            // 不是文件夹也不是文件：上一层的 index.bsl 再导出的（std.core.seq 是 std/core/index.bsl 里的 pub import .collections.seq;）
            const up = try io.read_file(io.blocking(), al, io.path.join(al, io.path.parent(dir), "index.bsl"));
            try #expect(up.contains(fmt.alloc_print(al, $".{io.path.file_name(dir)};"))
                and up.contains("pub import ."));
        }
    }
    // 反过来：核心包转出的模块表里都有（新加了模块忘了加进来，没 import 时就不会说该 import 哪个）
    const core = try io.read_file(io.blocking(), al, io.path.join(al, std_dir, "core/index.bsl"));
    var lines = core.lines();
    while (lines.next()) |line| {
        const path = line.strip_prefix("pub import .") ?? continue;
        const one = path[0 .. path.index_of(";") ?? continue];
        if (one.contains("{")) continue;
        const name = one[(if (one.last_index_of(".")) |k| k + 1 else 0)..];
        var known = false;
        for m in std_modules { known = known or m[0] == name; }
        if (!known) io.println($"std_modules lacks '{name}'");
        try #expect(known);
    }
    for m in std_names { // 文件夹看它的 index.bsl 转出的，文件看它自己声明的
        const at = io.path.join(al, std_dir, m[1]["std.".len..].replace(al, ".", "/"));
        const folder = io.exists(io.blocking(), at);
        const text = try io.read_file(
            io.blocking(), al, fmt.alloc_print(al, $"{at}{if (folder) "/index" else ""}.bsl")
        );
        try #expect(if (folder) text.contains(fmt.alloc_print(al, $"{m[0]},"))
            or text.contains(fmt.alloc_print(al, $"{m[0]}}}"))
            else text.contains(fmt.alloc_print(al, $"pub const {m[0]} =")) // 泛型的：pub const Atomic(T: type) =
            or text.contains(fmt.alloc_print(al, $"pub const {m[0]}(")));
    }
}

test "别的语言的名字的表：类型的那一段都是类型，确定的那一段到 this 前面为止" {
    try #expect(elsewhere[elsewhere_types - 1][0] == "number" and elsewhere[elsewhere_types][0] == "nil");
    try #expect(elsewhere[elsewhere_same - 1][0] == "FALSE" and elsewhere[elsewhere_same][0] == "this");
}

test "别的语言的类型的表：名字不重复、不是这里的内建类型，改法里的实参下标在个数以内" {
    for e, i in types_elsewhere, [0..) {
        for name in e.names {
            for t in builtin_types { try #expect(t != name); }
            for other in types_elsewhere[i + 1 ..] {
                for w in other.names { try #expect(w != name); }
            }
        }
        for ch, k in e.to, [0..) {
            if (ch == '{') try #expect(((e.to[k + 1] - '0') as usize) < e.args);
        }
    }
}

test "补 import 插在哪：第一条 import 前面；没有就在开头的注释和空行后面的第一行" {
    try #expect(import_place("") == 0 and import_place("const x = 1;\n") == 0);
    try #expect(import_place("// 说明\n\nconst x = 1;\n") == "// 说明\n\n".len);
    try #expect(import_place("//*\n说明\nimport 不算\n*//\n\npub fn main() void {}\n")
        == "//*\n说明\nimport 不算\n*//\n\n".len);
    try #expect(import_place("// 说明\nimport std.io;\nconst x = 1;\n") == "// 说明\n".len);
    try #expect(import_place("const x = 1;\npub import .a;\n") == "const x = 1;\n".len);
}

test "别的语言的函数的表：说换成内建的，内建里都有；名字不重复" {
    for e, i in functions_elsewhere, [0..) {
        for name in e.names {
            if (e.rewrite == .builtin) {
                const to = if (e.to.len != 0) e.to else name;
                var known = false;
                for bi in builtins { known = known or bi.name == to; }
                try #expect(known);
            }
            for other in functions_elsewhere[i + 1 ..] {
                for word in other.names { try #expect(word != name); }
            }
        }
    }
}
