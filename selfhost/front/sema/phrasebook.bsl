//*
别的语言的说法 → 这里的说法：几张对照表，和按它们报错、给改法的。拼写上没有像的时候才查（spelling 找最像的那个）。
- types_elsewhere：类型名（Option、HashSet、Decimal）；functions_elsewhere：函数（len、sizeof、printf、assert_eq）
- written_otherwise、on_std、seq_elsewhere：方法（.length、.append、.collect）；builtins_elsewhere：内建（#sizeof、@intCast 那些在 from_zig）
- module_ways：标准库的模块里没有、整个是另一种写法的（json.stringify、os.path.join）；same_meaning：意思一样的词
加一条：找到对应的表加一项，how 把整句写法说出来，写得出改法的填 to / rewrite；再加一条 sema 的用例。
*//

import std.core.collections.{RawList};
import std.core.mem;
import std.core.fmt;
import std.core.text.{same_loosely, ascii};
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.syntax.zig;
import ..load;
import .types.{Type};
import .checker.{Span, Checker};
import .lookup;
import .foreign_library;
import .body.{Body};
import .types;

// 这份源码里的 String 是能长的那种（Rust 的、C++ 的 std::string）：新建一个、按指针传进去往后接。只拿来读的（Java、Swift 的参数）是 []const u8
pub fn grows_text(src: []const u8) bool {
    for w in [_][]const u8{
        "*String", "String = .", "String.new(", "String.init(", "String.from(", "String.with_capacity(", "String{"
    } {
        if (src.contains(w)) return true;
    }
    return false;
}

// 只拿来读的 String（Java、Swift 的）是 []const u8：不往 std.core.text 的 String 上引
pub fn read_only_string(c: *Checker, name: []const u8) bool {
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
/// 单独写的名字 name（别的语言的类型名、字面量）在这里叫什么；types_only：写类型的位置。不在表里是 null
pub fn single(c: *Checker, name: []const u8, types_only: bool) ?[]const u8 {
    if (name == "String" and grows_text(c.src().text)) return "text.String";
    for pair in elsewhere[0..if (types_only) elsewhere_types else elsewhere.len] {
        if (pair[0] == name) return pair[1];
    }
    return null;
}

/// name 换成 like 意思一定不变：改法是确定的
pub fn certain(name: []const u8, like: []const u8) bool {
    if (like == "push" and name in .{ "append", "push_back", "pushBack", "emplace_back" }) return true; // 往列表后面加一个：各处的叫法不一样，意思只有一个
    return elsewhere[0..elsewhere_same].any(|pair| => pair[0] == name and pair[1] == like);
}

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
pub fn instead_of(units: []const load.Unit, nd: *const types.Named, name: []const u8) ?[]const u8 {
    if (nd.unit < units.len) for x in std_instead {
        if (x.of != nd.display or !units[nd.unit].prefix.starts_with(x.module)) continue;
        for w in x.names { if (same_loosely(w, name)) return x.how; }
    };
    const made = if (nd.maker) |f| f.attrs else &.{};
    return said_instead(nd.attrs, name) ?? said_instead(made, name);
}

/// 声明上写着的 @instead("别处的叫法", …, "写法")：name 是其中一个叫法的给写法
pub fn said_instead(attrs: []const ast.Attr, name: []const u8) ?[]const u8 {
    for a in attrs {
        if (a.name != "instead" or a.args.len < 2) continue;
        const how = a.args[^1];
        for x in a.args[0..^1] {
            if (x.data == .string_lit and how.data == .string_lit and same_loosely(x.data.string_lit, name))
                return how.data.string_lit;
        }
    }
    return null;
}

/// 和 name 一个意思的那一组叫法（开头的是这里 std 用的）；没登记过是 null
pub fn synonyms(name: []const u8) ?[]const []const u8 {
    for group in same_meaning { if (group.any(|x| => same_loosely(x, name))) return group; }
    return null;
}

pub fn mean_the_same(x: []const u8, y: []const u8) bool {
    for group in same_meaning {
        var hits: usize = 0;
        for w in group { if (same_loosely(w, x) or w == y) hits += 1; }
        if (hits >= 2) return true;
    }
    return false;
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
const from_hex = "'const n = try hex.decode(&buf, text)' (import std.core.hex): how many bytes went into buf ('hex.decode_alloc(a, text)' gives the bytes); the other way, 'hex.encode(&buf, bytes)' or $\"{bytes:x}\"";
const module_ways = [_]ModuleWay{
    .{
        .module = "num", .names = &.{ "parse", "parse_int", "parse_uint", "from_string", "from_str", "atoi", "to_int" },
        .how = "a number is read from text with 'fmt.parse_int(u16, s)', 'fmt.parse_float(f64, s)' (import std.core.fmt)"
    },
    .{
        .module = "io", .names = &.{ "EOF", "end_of_file", "end_of_stream" },
        .how = "the end isn't an error: 'read' gives 0 bytes there, 'take_line' null"
    },
    .{
        .module = "http",
        .names = &.{ "StatusOK", "StatusNotFound", "StatusBadRequest", "Status", "StatusCode", "status_ok" },
        .how = "a status is its number: 'r.respond_text(200, s)', 'r.respond_json(404, x)'"
    },
    .{
        .module = "time", .names = &.{ "strftime", "strptime", "localtime", "gmtime", "ctime", "mktime" },
        .how = "dates are 'DateTime': 'DateTime.now_local()', written out '$\"{d:yyyy-MM-dd HH:mm}\"', read with 'DateTime.parse(text)' (import std.core.time.{DateTime})"
    },
    .{
        .module = "html", .names = &.{ "escape", "escape_html", "html_escape", "encode" },
        .how = "text goes into HTML with 'html.escape(a, s)' of std.core.text.html (import std.core.text.html)"
    },
    .{
        .module = "fmt",
        .names = &.{
            "BufWriter", "FixedWriter", "BufferWriter", "FixedBufferStream", "fixed_buffer_stream", "Buffer",
            "StringBuilder", "StringWriter"
        },
        .how = "writing into memory that's there is 'var w = FixedWriter{ .buf = &buf };' (import std.core.io.{FixedWriter}), handed on as '&w as io.Writer'; text that grows is a 'List(u8)' with 'out.print($\"…\")'"
    },
    .{
        .module = "json", .names = &.{ "tag", "tagged", "tag_name", "discriminator", "internally_tagged" }, // serde 的 #[serde(tag = "type")]
        .how = "which kind it is goes inside the object when the union says so: 'pub fn json_tag() []const u8 { return \"type\"; }' in it; kinds you don't know go to the variant marked '@json.Other'"
    },
    .{
        .module = "io", .names = &.{ "read_all", "read_to_end" }, // Go 的 io.ReadAll(r)
        .how = "a reader or a connection reads itself to the end: 'r.read_all(a)' (conn.reader().read_all(a)); a file by its path is 'io.read_file(io.blocking(), a, path)'"
    },
    .{
        .module = "gpu",
        .names = &.{
            "atomic_add", "atomic_sub", "atomic_max", "atomic_min", "atomic_or", "atomic_and", "atomic_xor",
            "atomic_exchange", "InterlockedAdd", "fetch_add"
        },
        .how = "it's a builtin, on the address of an element: '#atomic_rmw(&b[i], .add, 1, .relaxed)' (.sub, .max, .min, .or_, .and_, .xor, .xchg)"
    },
    .{
        .module = "text",
        .names = &.{
            "len_of", "rune_len", "char_len", "codepoint_len", "len_utf8", "utf8_len", "sequence_length", "byte_len"
        },
        .how = "walking text with the place of each character: 'const d = text.decode(s[i..]);' gives 'd.cp' and 'd.len', the bytes it takes"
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
        .how = "values (a struct, several in a tuple) hash with '#hash(.{ x, y })'; bytes piece by piece with 'var h = hash.Xxh64.init(0); h.update(bytes); h.final()', at once with 'hash.rapidhash(bytes, 0)' ('#hash' is seeded anew in every run: what goes into a file or over the wire takes one of the other two)",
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
        .module = "io",
        .names = &.{
            "stdin_lines", "lines_of_stdin", "iter_stdin", "stdin_reader", "input", "read_line", "readln", "gets",
            "scanf", "scan"
        },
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
        .module = "json",
        .names = &.{
            "Writer", "Encoder", "NewEncoder", "Builder", "ObjectBuilder", "JsonWriter", "Utf8JsonWriter", "Stringify",
            "WriteStream", "JSONEncoder"
        },
        .how = "JSON isn't written a field at a time: give the whole value, a struct made on the spot will do, 'try json.to_text(a, .{ .path = p, .tags = tags })' ('json.write(writer, value)' writes it out)",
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
        .how = "a field with a default is an option ('--port 80'), one without is given by its place; '@cli.Place' says so for one that may be left out: '@cli.Place file: ?[]const u8 = null'; '@cli.Named' is an option that has to be given"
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
        .names = &.{ "alloc_zeroed", "zeroed", "zalloc", "new_zeroed", "alloc_clear", "calloc" },
        .how = "new memory has anything in it: 'const xs = mem.alloc(a, T, n);', then 'xs.fill(0)'"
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

/// 搜一个名字时：别的语言里的类型、函数、方法、内建、模块里的名字，这里怎么写（BTreeMap、alloc_zeroed、valid_utf8、RwMutex）。
/// 一个名字在几处都登记过的都给（最多四样），从 a 分配
pub fn known_as(a: mem.Allocator, name: []const u8) []const []const u8 {
    var out: RawList([]const u8) = .{};
    const say = |how: []const u8| => {
        // 同一件事在几张表里各写了一遍的（模块上的、方法上的）：头一句一样就只留一样
        const head = how[0..#min(how.len, 40)];
        if (out.items.len < 4 and !out.items.any(|x| => x.starts_with(head))) out.push(a, how);
    };
    for t in types_elsewhere { for x in t.names { if (x == name) say(t.how); } }
    for *f in &functions_elsewhere { for x in f.names { if (same_loosely(x, name)) say(f.how); } }
    for *w in &module_ways { for x in w.names { if (same_loosely(x, name)) say(w.how); } }
    for *w in &written_otherwise { for x in w.names { if (same_loosely(x, name)) say(w.how); } }
    for *w in &on_std { for x in w.names { if (same_loosely(x, name)) say(w.how); } }
    for *w in &builtins_elsewhere { for x in w.names { if (same_loosely(x, name)) say(w.how); } }
    if (foreign_library.library_known(a, name)) |how| say(how);
    if (name_elsewhere(name)) |how| say(how);
    return out.to_owned_slice(a);
}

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
    // 照各种语言的自由函数整表试出来的（tools/check/names.py，2027-01-01）
    .{
        .names = &.{"enumerate"},
        .how = "the place comes along in the loop: 'for x, i in xs, [0..) { … }'"
    },
    .{
        .names = &.{"zip"},
        .how = "they are walked together: 'for x, y in xs, ys { … }'; as a chain 'seq.items(xs).zip(ys)' (import std.core.seq)"
    },
    .{
        .names = &.{ "open", "fopen" },
        .how = "a file is opened with 'const f = try io.blocking().open(path, .{});', closed with 'defer f.close(io.blocking());'; all of it at once is 'try io.read_file(io.blocking(), a, path)' (import std.io)"
    },
    .{
        .names = &.{ "fclose", "fread", "fwrite", "fseek", "ftell", "fgetc", "fputs" },
        .how = "a file has them as methods, with the io it waits on first: 'try f.read(fs, &buf)', 'try f.write_all(fs, s)', at a place 'f.read_at(fs, &buf, offset)', 'f.close(fs)'; fs is 'io.blocking()' (import std.io)"
    },
    .{
        .names = &.{ "isinstance", "instanceof" },
        .how = "the type of a thing is known while compiling: '#TypeOf(x) == T'; which one a union holds is asked with 'x is .circle', 'if (x is .circle c) …'"
    },
    .{
        .names = &.{ "map", "filter", "flatMap", "flat_map" },
        .how = "it's a step of a chain: 'seq.items(xs).map(|x| => …)', '.filter(|x| => …)', at the end '.to_slice(a)' (import std.core.seq)"
    },
    .{
        .names = &.{ "reduce", "fold" },
        .how = "it's the end of a chain: 'seq.items(xs).fold(0 as u32, |sum, x| => sum + x)' (import std.core.seq)"
    },
    .{
        .names = &.{"all"},
        .how = "it's a method of slices: 'xs.all(|x| => x > 0)'"
    },
    .{
        .names = &.{"ord"},
        .how = "a byte of text is a number as it is, 's[0]' ('a' is one too); the character that starts there is 'text.decode(s).cp' (import std.core.text)"
    },
    .{
        .names = &.{"chr"},
        .how = "a number goes into a string as a character with 'c': '$\"{x:c}\"'"
    },
    .{
        .names = &.{ "hex", "bin", "oct" },
        .how = "it goes in a string: '$\"{x:x}\"', '$\"{x:b}\"', '$\"{x:o}\"', with zeros in front '$\"{x:08b}\"'"
    },
    .{
        .names = &.{"divmod"},
        .how = "both are written out: 'x / y' and 'x % y' ('x.div_floor(y)' and 'x.wrap(y)' round down)"
    },
    .{
        .names = &.{ "id", "addressof" },
        .how = "where something is in memory is '&x', as a number '#int_from_ptr(&x)'"
    },
    .{
        .names = &.{"hash"},
        .how = "it's a builtin, written with '#'", .rewrite = .builtin
    },
    .{
        .names = &.{"iter"},
        .how = "a loop goes over it as it is, 'for x in xs { … }'; a chain starts with 'seq.items(xs)' (import std.core.seq)"
    },
    .{
        .names = &.{"next"},
        .how = "an iterator gives the next one with 'it.next()', null at the end"
    },
    .{
        .names = &.{ "set", "frozenset", "setOf", "mutableSetOf" },
        .how = "a set is 'Set(T)' of std.core.collections: 'var s: Set(u32) = .{}; s.put(a, x); s.contains(x)'"
    },
    .{
        .names = &.{"tuple"},
        .how = "a tuple is '.{ 1, \"a\" }', its type '.{ i32, []const u8 }'"
    },
    .{
        .names = &.{ "bytearray", "memoryview", "buildString" },
        .how = "text is its bytes, a '[]const u8'; one that grows is a 'List(u8)': 'var out = List(u8).init(a); out.print($\"{x}\");' (std.core.collections)"
    },
    .{
        .names = &.{"quit"},
        .how = "leave the program with 'process.exit(code)' (import std.io.process)"
    },
    .{
        .names = &.{ "eval", "exec" },
        .how = "there's nothing in the program to run text with; what can be worked out while compiling is 'comptime f()', another program runs with 'process.run' (import std.io.process)"
    },
    .{
        .names = &.{ "getattr", "setattr" },
        .how = "a field by its name is '#field(x, \"name\")', the name known while compiling; all of them 'for f in #fields(T) { … }'"
    },
    .{
        .names = &.{"hasattr"},
        .how = "whether a type has it is known while compiling: '#has_field(T, \"name\")', '#has_method(T, \"name\")', '#has_decl(T, \"name\")'"
    },
    .{
        .names = &.{ "globals", "locals", "dir", "vars" },
        .how = "the fields of a type are '#fields(T)', what it or a module declares '#decls(T)'"
    },
    .{
        .names = &.{"super"},
        .how = "a struct doesn't inherit: it keeps the other one in a field and calls it, 'self.base.draw()'"
    },
    .{
        .names = &.{"slice"},
        .how = "a part is 'xs[i..j]', to the end 'xs[i..]', without the last 'xs[..^1]'"
    },
    .{
        .names = &.{"breakpoint"},
        .how = "it's a builtin, written with '#'", .rewrite = .builtin
    },
    .{
        .names = &.{"timedelta"},
        .how = "a length of time is 'Duration.from_days(1)', '.from_hours(2)', '.from_secs(30)' (import std.core.time.{Duration})"
    },
    .{
        .names = &.{ "format", "sprintf", "snprintf", "vsnprintf", "asprintf" },
        .how = "text with values in it is 'fmt.alloc_print(a, $\"…{x}…\")', into memory that's there 'try fmt.buf_print(&buf, $\"{x}\")' (import std.core.fmt)"
    },
    .{
        .names = &.{"writeln"},
        .how = "it's 'w.print($\"…\\n\")' on a writer 'w: io.Writer' ('io.stdout()' is one)"
    },
    .{
        .names = &.{
            "setTimeout", "setInterval", "setImmediate", "queueMicrotask", "nextTick", "clearTimeout", "clearInterval"
        },
        .how = "to have it happen beside the rest, a task: 'try group.spawn(|| => { … my_io.sleep(.from_ms(100)) … });' with 'var group = io.Group.init(my_io, a);' (import std.io); just waiting is 'thread.sleep(.from_ms(100))' (std.thread)"
    },
    .{
        .names = &.{"Number"},
        .how = "text is read as a number with 'fmt.parse_float(f64, s)', 'fmt.parse_int(i32, s, 10)' (import std.core.fmt); another type of number is 'x as f64'"
    },
    .{
        .names = &.{ "Boolean", "bool" },
        .how = "ask what makes it true: 'x != 0', 's.len != 0', 'p != null'"
    },
    .{
        .names = &.{ "BigInt", "BigInteger" },
        .how = "whole numbers of any size are 'IntBig' of std.core.math (import std.core.math.{IntBig})"
    },
    .{
        .names = &.{ "fetch", "HttpClient", "curl" },
        .how = "requests go through a client, 'const c = http.Client{ .io = io.blocking(), .a = a };': 'try c.get(url, 1 << 20)' gives the body (import std.http, std.io)"
    },
    .{
        .names = &.{"alert"},
        .how = "printing is 'io.println(…)' (import std.io); values go in an interpolated string, '$\"{x}\"'"
    },
    .{
        .names = &.{ "structuredClone", "clone" },
        .how = "a struct is copied by assigning it; what it holds in memory of its own is copied by its 'clone(a)', a slice by 'xs.dupe(a)'"
    },
    .{
        .names = &.{"require"},
        .how = "another module comes in at the top of the file: 'import std.io;', 'import .other_file.{f};'; a condition that must hold is 'if (!cond) #panic(\"…\")'"
    },
    .{
        .names = &.{"drop"},
        .how = "nothing is released by itself: 'defer x.deinit();' right after it's made"
    },
    .{
        .names = &.{ "vec", "listOf", "mutableListOf", "arrayOf", "arrayListOf" },
        .how = "a list that grows is 'var xs = List(u32).init(a);' (std.core.collections), some values in a row '&.{ 1, 2, 3 }'"
    },
    .{
        .names = &.{ "mapOf", "mutableMapOf", "hashMapOf" },
        .how = "a map is 'HashMap(K, V)' of std.core.collections: 'var m: HashMap([]const u8, u32) = .{}; m.put(a, k, v);'"
    },
    .{
        .names = &.{"emptyList"},
        .how = "an empty slice is '&.{}'"
    },
    .{
        .names = &.{ "debug_assert", "check" },
        .how = "'if (!cond) #panic(\"…\")'; only in debug builds 'if (builtin.mode == .debug and !cond) …' (import builtin)"
    },
    .{
        .names = &.{ "todo", "unimplemented", "TODO" },
        .how = "what isn't written yet is '#panic(\"todo\")'"
    },
    .{
        .names = &.{"dbg"},
        .how = "to look at a value: 'io.println($\"{x:?}\")' (import std.io)"
    },
    .{
        .names = &.{"matches"},
        .how = "it's 'x is .circle' for a union or an enum, 'x in .{ 1, 2, 3 }' for some values, 'x in [1..9]' for a range"
    },
    .{
        .names = &.{ "include_str", "include_bytes", "embedFile" },
        .how = "it's '#embed_file(\"name.txt\")', a '[]const u8' ready when the program is built"
    },
    .{
        .names = &.{ "env", "getenv" },
        .how = "a variable of the environment is 'try process.env_var(a, \"HOME\")', null when it isn't set (import std.io.process)"
    },
    .{
        .names = &.{ "concat", "strcat" },
        .how = "texts go together in a string, 'fmt.alloc_print(a, $\"{x}{y}\")' (import std.core.fmt), or 'parts.join(a, \"\")'"
    },
    .{
        .names = &.{ "stringify", "nameof" },
        .how = "the name of a type is '#type_name(T)', of a field 'f.name' in 'for f in #fields(T)'; an enum member prints as its name"
    },
    .{
        .names = &.{ "transmute", "bit_cast", "bitCast" },
        .how = "the same bits as another type are '#bit_cast(T, x)'"
    },
    .{
        .names = &.{"static_cast"},
        .how = "a number of another type is 'x as T'"
    },
    .{
        .names = &.{ "reinterpret_cast", "const_cast" },
        .how = "a pointer to another type is 'p as *T', the bits of a value '#bit_cast(T, x)'"
    },
    .{
        .names = &.{"dynamic_cast"},
        .how = "which one a union holds is asked with 'if (x is .circle c) …'"
    },
    .{
        .names = &.{ "static_assert", "_Static_assert" },
        .how = "'comptime { if (!cond) #compile_error(\"…\"); }'"
    },
    .{
        .names = &.{"swap"},
        .how = "'.{ x, y } = .{ y, x };'; two places of a slice are 'xs.swap(i, j)'"
    },
    .{
        .names = &.{ "spawn", "pthread_create", "go", "launch" },
        .how = "a thread is 'var t = try thread.spawn(a, .{}, f, .{ 1 as u32 });', then 't.join()' (import std.thread); many small things at once are tasks of an 'io.Group' (std.io)"
    },
    .{
        .names = &.{"channel"},
        .how = "between threads 'var ch = thread.Channel(T).init(a, 16);' (import std.thread), between tasks 'io.Queue(T)' (std.io)"
    },
    .{
        .names = &.{"cap"},
        .how = "how much fits is the field 'cap' of a List: 'xs.cap'"
    },
    .{
        .names = &.{ "copy", "memcpy", "memmove" },
        .how = "'mem.copy(dst, src)' copies what's in one slice into the other (import std.core.mem); a new one is 'xs.dupe(a)'"
    },
    .{
        .names = &.{ "recover", "setjmp", "longjmp" },
        .how = "a panic ends the program, nothing catches it: what may go wrong is an error, 'f() catch |e| …'"
    },
    .{
        .names = &.{"close"},
        .how = "a file is closed with 'f.close(fs)', a channel with 'ch.close()', most often in a 'defer'"
    },
    .{
        .names = &.{ "memset", "bzero" },
        .how = "it's a method of slices: 'xs.fill(0)'"
    },
    .{
        .names = &.{ "strcpy", "strncpy", "strdup" },
        .how = "text is copied with 'mem.copy(buf[0..s.len], s)' (import std.core.mem), a new one is 's.dupe(a)'"
    },
    .{
        .names = &.{ "strchr", "strrchr", "strstr" },
        .how = "it's a method of text: 's.index_of(x)', 's.index_of_byte(c)', 's.last_index_of(x)', null when it isn't there"
    },
    .{
        .names = &.{"strtok"},
        .how = "'for part in s.split(\",\") { … }', 's.split_whitespace()', 's.split_any(\" ,;\")'"
    },
    .{
        .names = &.{ "putchar", "putc" },
        .how = "one byte is printed with 'io.print($\"{x:c}\")' (import std.io)"
    },
    .{
        .names = &.{ "getchar", "fgets", "scanf", "getline", "readln", "Scanner" },
        .how = "lines come from 'var lines = io.BufferedReader.init(io.stdin(), &buf); while (try lines.take_line()) |line| { … }' (import std.io); one question 'try terminal.ask(a, \"name: \")' (std.io.terminal)"
    },
    .{
        .names = &.{"sscanf"},
        .how = "'if (fmt.scan(\"{i32}x{i32}\", s)) |got| … got.0 …' (import std.core.fmt)"
    },
    .{
        .names = &.{ "labs", "fabs" },
        .how = "it's the builtin '#abs(x)'", .rewrite = .builtin, .to = "abs"
    },
    .{
        .names = &.{"log"},
        .how = "the natural logarithm is the builtin '#log(x)'", .rewrite = .builtin, .to = "log"
    },
    .{
        .names = &.{"fmod"},
        .how = "the remainder of a float is 'x.wrap(y)', in [0, y)"
    },
    .{
        .names = &.{"maxOf"},
        .how = "it's the builtin '#max(x, y)'", .rewrite = .builtin, .to = "max"
    },
    .{
        .names = &.{"minOf"},
        .how = "it's the builtin '#min(x, y)'", .rewrite = .builtin, .to = "min"
    },
    .{
        .names = &.{"coerceIn"},
        .how = "it's 'x.clamp(lo, hi)'", .rewrite = .method, .to = "clamp"
    },
    .{
        .names = &.{ "clock", "time", "now" },
        .how = "the time something takes is 'const t = time.Instant.now(); … t.elapsed()', the date 'DateTime.now_local()' (import std.core.time.{DateTime, Instant})"
    },
    .{
        .names = &.{"abort"},
        .how = "a program stops at once with '#panic(\"…\")'"
    },
    .{
        .names = &.{"atexit"},
        .how = "what has to happen at the end goes in a 'defer' at the top of main"
    },
    .{
        .names = &.{ "system", "popen" },
        .how = "'try process.run(io.blocking(), a, process.shell(\"ls\"))' runs a line of the shell and takes what it prints (import std.io, std.io.process)"
    },
    .{
        .names = &.{ "remove", "unlink" },
        .how = "a file is removed with 'try io.blocking().delete(path)' (import std.io); an item of a List with 'xs.remove(i)'"
    },
    .{
        .names = &.{"rename"},
        .how = "'try io.blocking().rename(from, to)' (import std.io)"
    },
    .{
        .names = &.{"qsort"},
        .how = "it's a method of slices: 'xs.sort()', 'xs.sort_by(|x, y| => x.size < y.size)'"
    },
    .{
        .names = &.{"bsearch"},
        .how = "it's a method of slices: 'xs.binary_search(x)', 'xs.lower_bound(x)'"
    },
    .{
        .names = &.{ "isalpha", "isdigit", "isspace", "isalnum", "isupper", "islower", "isxdigit", "ispunct" },
        .how = "it's 'ascii.is_alpha(c)', 'ascii.is_digit(c)', 'ascii.is_space(c)' … (import std.core.text.{ascii})"
    },
    .{
        .names = &.{ "toupper", "tolower" },
        .how = "it's 'ascii.to_upper(c)', 'ascii.to_lower(c)' (import std.core.text.{ascii})"
    },
    .{
        .names = &.{ "perror", "strerror" },
        .how = "an error prints as its name, '$\"{e}\"', what was said along with it is 'diag.why(e)' (import std.diag)"
    },
    .{
        .names = &.{ "va_start", "va_arg" },
        .how = "any number of arguments come as one tuple: 'fn f(args: $T) …' with 'for x in args { … }', called 'f(.{ 1, \"a\" })'"
    },
    .{
        .names = &.{ "signal", "sigaction" },
        .how = "Ctrl+C is noticed with 'process.catch_stop()', an Event to wait for (import std.io.process)"
    },
    .{
        .names = &.{"repeat"},
        .how = "'for _ in [0..n) { … }'; text over and over is 's.repeat(a, n)'"
    },
    .{
        .names = &.{"lazy"},
        .how = "worked out the first time it's needed: 'var ready: sync.Once = .{}; ready.call(f);' (import std.thread.sync)"
    },
    .{
        .names = &.{"error"},
        .how = "an error is returned by its name, 'return error.not_found;'; stopping at once is '#panic(\"…\")'"
    },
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
        .names = &.{"reversed"},
        .how = "it's a method: 'for x in xs.reversed()'; to count down, 'seq.range_down(0, n)' (import std.core.seq)",
        .rewrite = .method, .to = "reversed"
    },
    .{
        .names = &.{"sort"},
        .how = "it's a method of slices: 'xs.sort()' (it sorts in place)",
        .rewrite = .method,
        .to = "sort"
    },
    .{
        .names = &.{"sorted"},
        .how = "sorting is done in place, 'xs.sort()': to keep the original, copy it first, 'const ys = xs.dupe(a); ys.sort();'"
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

const printers = [_][]const u8{ "console", "Console", "cout", "stdout", "stderr" };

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
        "ini", "sqlite", "postgres", "mysql" => no_such_std(name),
        "errors" => "an error is just its name, made where it's returned: 'return error.not_found;'",
        "JSON" => "JSON is read with 'json.parse(T, a, text)' and written with 'json.to_text(a, x)' (import std.core.json)",
        "sort" => "a slice sorts itself: 'xs.sort()', 'xs.sort_by(|x, y| => x.age < y.age)'",
        "os", "sys" => "arguments, the environment and leaving the program are in std.io.process (process.args(a), process.env_var(a, \"HOME\"), process.exit(1)), files in std.io",
        "System", "Environment", "Runtime" => "printing is 'io.println(…)' (import std.io), the environment, arguments and leaving the program are in std.io.process, the clock is 'time.Instant.now()' (std.core.time)",
        "datetime", "LocalDate", "LocalDateTime", "ZonedDateTime", "Calendar" =>
            "dates are 'Date' and 'DateTime' of std.core.time: 'DateTime.now_local()', 'Date.of(2027, 1, 2)', read with 'DateTime.parse(text)'",
        "TimeSpan", "Stopwatch", "SystemTime" =>
            "a length of time is a 'Duration', 'Duration.from_secs(5)', a moment to measure from 'Instant.now()' (import std.core.time.{Duration, Instant})",
        "String", "StringBuffer" =>
            "text that stays as it is is a '[]const u8' (\"abc\" is one), text that grows a 'List(u8)': 'out.print($\"{x}\")' (std.core.collections)",
        "File", "Files", "Directory", "fs" =>
            "files go through an io: 'try io.read_file(io.blocking(), a, path)', 'io.write_file', 'io.exists', 'try io.blocking().open(path, .{})' (import std.io)",
        "Path", "Paths", "PathBuf", "pathlib", "filepath" =>
            "a path is text, '[]const u8': 'io.path.join(a, dir, name)', 'io.path.parent(p)', 'io.path.extension(p)' (import std.io)",
        "Arrays", "Collections", "slices" => "slices have these as methods: 'xs.sort()', 'xs.reverse()', 'xs.contains(x)', 'xs.max()', 'xs.dupe(a)'",
        "Convert" => "a number of another type is 'x as i32', text is read with 'fmt.parse_int(i32, s, 10)' (import std.core.fmt), a value turns into text inside '$\"{x}\"'",
        "Task", "Promise", "Executors", "CompletableFuture", "asyncio", "tokio" =>
            "a function that waits is written like any other; several at once are tasks of an 'io.Group': 'try group.spawn(|| => { … });', 'try group.join();' (import std.io)",
        "re", "regexp", "Regex", "RegExp", "Pattern" =>
            "patterns are in std.core.regex: 'var re = try regex.compile(a, \"[0-9]+\"); defer re.deinit(); if (re.find(s)) |m| … m[0] …'",
        "subprocess", "Process", "Command", "child_process" =>
            "another program runs with 'try process.run(io.blocking(), a, .{ .argv = &.{ \"git\", \"status\" } })' (import std.io, std.io.process)",
        "threading", "Thread", "ThreadPool" => "a thread is 'var t = try thread.spawn(a, .{}, f, .{ 1 as u32 });', then 't.join()' (import std.thread); many small things at once are tasks of an 'io.Group' (std.io)",
        "itertools", "functools", "Enumerable", "Collectors", "IntStream", "Stream" =>
            "chains are in std.core.seq: 'seq.items(xs).filter(|x| => …).map(|x| => …).to_slice(a)'",
        "requests", "urllib", "axios", "HttpClient", "WebClient" =>
            "requests go through a client, 'const c = http.Client{ .io = io.blocking(), .a = a };': 'try c.get(url, 1 << 20)' gives the body (import std.http, std.io)",
        "errno" => "a call that fails gives an error by its name: 'f() catch |e| …' ('$\"{e}\"' prints it)",
        "EOF" => "the end isn't a value: 'read' gives 0 bytes there, 'take_line' null",
        "EXIT_FAILURE", "EXIT_SUCCESS" => "main may return it, 'pub fn main() u8 { … return 1; }', or 'process.exit(1)' (import std.io.process)",
        "BUFSIZ" => "pick a size yourself: 'var buf: [4096]u8 = undefined;'",
        "iota" => "an enum counts up by itself: 'const Color = enum(u8) { red, green };'",
        "__dirname", "__filename", "__file__" => "where the program is, is 'try process.exe_path(a)' (import std.io.process); a file next to the source goes in with '#embed_file(\"name.txt\")'",
        "globalThis", "window", "document" => "there's no page around the program: what the whole program sees is declared at the top of a file, 'var count: u32 = 0;'",
        "module", "exports" => "what other files may use is marked 'pub'",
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
const Receiver = enum { any, seq, items, text, number, byte, code_point }; // items：元素不是字节的（文字上另有说法）
const written_otherwise = [_]Otherwise{
    // 照各种语言的方法名整表试出来缺的（tools/check/names.py，2027-01-01）
    .{
        .on = .seq, .names = &.{ "cast", "convert_all" },
        .how = "each as another type: 'seq.items(xs).map(|x| => x as u64).to_slice(a)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "adjacent_find", "has_duplicates" },
        .how = "compare each with the one before: 'for i in [1..xs.len) { if (xs[i] == xs[i - 1]) … }'"
    },
    .{
        .on = .seq, .names = &.{ "find_last", "last_where" },
        .how = "from the end: 'seq.items(xs).reversed(a).find(|x| => …)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "chunk_by", "chunk_while" },
        .how = "neighbours that belong together are found by walking: 'var j = i + 1; while (j < xs.len and xs[j] == xs[i]) j += 1;', then 'xs[i..j]'"
    },
    .{
        .on = .items, .names = &.{ "repeat", "times" },
        .how = "over and over is 'seq.cycle(xs).take(n * xs.len).to_slice(a)' (import std.core.seq)"
    },
    .{
        .on = .items, .names = &.{ "split", "partition_at" },
        .how = "the two sides of i are 'xs[0..i]' and 'xs[i..]'; where a value is, is 'xs.index_of(x)'"
    },
    .{
        .on = .items, .names = &.{ "clip", "shrink" },
        .how = "a slice has no spare room behind it: nothing to cut off"
    },
    .{
        .on = .seq, .names = &.{"merge"},
        .how = "two into one: 'const both = [_][]const u32{ xs, ys }; const all = both[0..].concat(a); all.sort();'"
    },
    .{
        .on = .seq, .names = &.{ "next_permutation", "permutations", "combinations" },
        .how = "no function for it: swap two in place with 'xs.swap(i, j)', and go on from there"
    },
    .{
        .on = .seq, .names = &.{ "variance", "var" },
        .how = "it's the square of 'xs.stddev()'"
    },
    .{
        .on = .number, .names = &.{ "is_infinite", "is_inf", "isinf" },
        .how = "it's 'x.abs() == math.inf' (import std.core.math); 'x.is_finite()' is false for these and for nan"
    },
    .{
        .on = .number, .names = &.{ "ilog10", "digit_count", "num_digits" },
        .how = "it's '#log10(x as f64) as u32'; how many digits it has is that and one more"
    },
    .{
        .on = .number, .names = &.{"factorial"},
        .how = "multiply them: 'seq.range(1 as u64, n + 1).product()' (import std.core.seq)"
    },
    .{
        .on = .number, .names = &.{"is_prime"},
        .how = "for a small one 'seq.range(2, n).all(|d| => n % d != 0)' (import std.core.seq)"
    },
    .{
        .on = .text,
        .names = &.{ "capitalize", "title", "to_title", "to_title_case", "ucfirst", "upper_first", "swapcase" },
        .how = "all of it in capitals is 'text.to_upper(a, s)' (import std.core.text); only the first letter: 'const t = s.dupe(a); t[0] = ascii.to_upper(t[0]);' (std.core.text.ascii)"
    },
    .{
        .on = .text, .names = &.{ "casefold", "case_fold", "fold_case" },
        .how = "two texts are compared without the case by 'text.eql_fold(x, y)'; the folded text itself is 'text.fold(a, s)' (import std.core.text)"
    },
    .{
        .on = .text, .names = &.{ "center", "centre" },
        .how = "the width goes in the string: '$\"{s:^20}\"' is in the middle of 20 columns, '<' and '>' at the sides"
    },
    .{
        .on = .text, .names = &.{ "expandtabs", "expand_tabs" },
        .how = "it's 's.replace(a, \"\\t\", \"    \")'"
    },
    .{
        .on = .text, .names = &.{ "format_map", "format" },
        .how = "values go into an interpolated string: '$\"{name} is {n:>5}\"'"
    },
    .{
        .on = .text,
        .names = &.{
            "isalnum", "isalpha", "isdecimal", "isdigit", "isnumeric", "islower", "isupper", "isspace", "isprintable",
            "isidentifier", "istitle", "is_digit", "is_numeric", "is_alphabetic", "is_alphanumeric", "is_whitespace",
            "is_uppercase", "is_lowercase"
        },
        .how = "a whole text is asked byte by byte: 's.all(|c| => ascii.is_digit(c))', or is_alpha, is_alnum, is_upper, is_lower, is_space, is_ident (import std.core.text.{ascii}); letters beyond ASCII are asked with 'text.is_letter(cp)'"
    },
    .{
        .on = .text, .names = &.{ "maketrans", "translate", "tr" },
        .how = "change a copy byte by byte: 'const t = s.dupe(a); for *c in t { … }'"
    },
    .{
        .on = .text, .names = &.{ "removeprefix", "trim_prefix", "remove_prefix" },
        .how = "without it, or as it is: 's.strip_prefix(p) ?? s' ('strip_prefix' is null when s doesn't start with p)"
    },
    .{
        .on = .text, .names = &.{ "removesuffix", "trim_suffix", "remove_suffix" },
        .how = "without it, or as it is: 's.strip_suffix(p) ?? s' ('strip_suffix' is null when s doesn't end with p)"
    },
    .{
        .on = .text, .names = &.{ "code_point_at", "codepoint_at", "char_code_at", "rune_at" },
        .how = "the character that starts at byte i is 'text.decode(s[i..]).cp', all of them 'for cp in text.chars(s)' (import std.core.text)"
    },
    .{
        .on = .text, .names = &.{ "match_all", "find_all", "findall", "find_iter", "finditer", "rmatch" },
        .how = "go from one match to the next: 'var at: usize = 0; while (re.find_at(s, at)) |m| { … m[0] …; at = m.end; }'"
    },
    .{
        .on = .text, .names = &.{ "as_str", "as_string", "into_bytes", "to_utf8", "get_bytes" },
        .how = "text is its bytes already, a []const u8: use it as it is"
    },
    .{
        .on = .text, .names = &.{ "c_str", "cstr", "to_cstring" },
        .how = "C wants a 0 after the text: 'c.dupe_z(a, s)' (import std.core.c)"
    },
    .{
        .on = .text, .names = &.{"data"},
        .how = "where it is in memory is 's.ptr', how long 's.len'"
    },
    .{
        .on = .text, .names = &.{ "escape_debug", "escape", "escape_default", "quote", "repr" },
        .how = "with quotes and escapes it's '$\"{s:?}\"'; for JSON 'json.to_text(a, s)' (import std.core.json)"
    },
    .{
        .on = .text, .names = &.{ "unescape", "unquote" },
        .how = "text written with quotes and escapes is read with 'json.parse([]const u8, a, s)' (import std.core.json)"
    },
    .{
        .on = .text,
        .names = &.{ "clip", "is_char_boundary", "truncate", "ellipsis", "shorten", "limit", "abbreviate" },
        .how = "at most n bytes, never half a character, is 'text.clip(s, n)'; by columns 'text.clip_width(s, n)' (import std.core.text)"
    },
    .{
        .on = .text,
        .names = &.{ "make_ascii_lowercase", "make_ascii_uppercase", "ascii_lowercase", "ascii_uppercase" },
        .how = "a new one is 's.to_lower_ascii(a)' / 's.to_upper_ascii(a)'; in place 'for *c in s { c.* = ascii.to_lower(c.*); }'"
    },
    .{
        .on = .text, .names = &.{ "contains_any", "contains_any_char" },
        .how = "it's 's.index_of_any(\"abc\") != null'"
    },
    .{
        .on = .text, .names = &.{ "contains_rune", "contains_char", "has_char" },
        .how = "one byte is asked with 's.contains_byte(',')', any other character as text: 's.contains(\"é\")'"
    },
    .{
        .on = .text, .names = &.{ "fields_func", "split_func", "split_where", "split_after" },
        .how = "pieces come from 's.split(sep)', 's.split_any(\" ,;\")' or 's.split_whitespace()'; for a rule of your own walk over it with 's.index_where(|c| => …)'"
    },
    .{
        .on = .text, .names = &.{ "trim_func", "trim_where" },
        .how = "the characters to take off are given as text: 's.trim(\" \\t,\")'"
    },
    .{
        .on = .text, .names = &.{ "is_null_or_empty", "is_empty_or_null" },
        .how = "empty is 's.len == 0'; null is for a '?[]const u8', asked with 's == null'"
    },
    .{
        .on = .text, .names = &.{ "is_null_or_white_space", "is_blank", "blank" },
        .how = "only blanks is 's.trim().len == 0'"
    },
    .{
        .on = .text, .names = &.{ "to_char_array", "char_value", "to_chars", "char_array" },
        .how = "the bytes are there to index, 's[i]'; the characters come one by one from 'text.chars(s)' (import std.core.text)"
    },
    .{
        .on = .text, .names = &.{ "strip_indent", "trim_indent", "strip_margin", "dedent" },
        .how = "text over several lines is written with '\\\\' in front of each, and what's before the '\\\\' isn't part of it; text that comes from outside is walked line by line, 'for line in s.lines()'"
    },
    .{
        .on = .text, .names = &.{"indent"},
        .how = "put it together line by line: 'for line in s.lines() { out.print($\"    {line}\\n\"); }'"
    },
    .{
        .on = .text, .names = &.{ "wrap", "word_wrap", "fill_text" },
        .how = "where a line may break comes from 'text.line_breaks(s)' (import std.core.text)"
    },
    .{
        .on = .text, .names = &.{"hash_code"},
        .how = "a number for it is '#hash(s)'"
    },
    .{
        .on = .text, .names = &.{"intern"},
        .how = "one copy of each is kept with a 'Set([]const u8)': 'set.get(s)' is the one that's stored"
    },
    .{
        .on = .text, .names = &.{ "drop", "drop_first", "skip" },
        .how = "what's after the first n bytes is 's[n..]', the first n 's[0..n]'"
    },
    .{
        .on = .text, .names = &.{ "push_str", "append_str", "concat_str" },
        .how = "text in a []const u8 doesn't grow; one that does is a 'List(u8)': 'out.append_slice(s)', 'out.print($\"{x}\")'"
    },
    .{
        .on = .text, .names = &.{ "zfill", "zero_pad" },
        .how = "zeros in front of a number go in the string, '$\"{n:05}\"'; in front of text it's 's.pad_start(a, 5, '0')'"
    },
    .{
        .on = .text, .names = &.{"search"},
        .how = "where some text is, is 's.index_of(x)'; a pattern is found with 's.find(&re)'"
    },
    .{
        .on = .text, .names = &.{ "word_count", "count_words" },
        .how = "it's 'text.count_words(s)' (import std.core.text)"
    },
    .{
        .on = .text, .names = &.{"find_first_not_of"},
        .how = "it's 's.index_where(|c| => c != ' ')'"
    },
    .{
        .on = .text, .names = &.{ "levenshtein", "similarity", "edit_distance", "distance" },
        .how = "how many letters apart two words are is 'text.edit_distance(x, y)', the closest of many 'text.Nearest' (import std.core.text)"
    },
    .{
        .on = .text, .names = &.{"slugify"},
        .how = "no function for it: 'text.to_lower(a, s)', then every run of other characters into one '-'"
    },
    .{
        .on = .seq,
        .names = &.{
            "clear", "shift", "unshift", "splice", "to_spliced", "drain", "delete", "grow", "push_front", "pop_front",
            "resize", "reserve"
        },
        .how = "a slice has a fixed length; one that grows and shrinks is a 'List(T)' (std.core.collections): push, insert, remove, pop, remove_range, clear; to take from both ends a 'Deque(T)'"
    },
    .{
        .on = .seq, .names = &.{ "find_last_index", "last_index_where", "rposition" },
        .how = "from the end: 'seq.range_down(0, xs.len).find(|i| => …xs[i]…)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "keys", "entries", "values" },
        .how = "the places come along in a loop: 'for x, i in xs, [0..) { … }'"
    },
    .{
        .on = .seq, .names = &.{ "reduce_right", "fold_right", "foldr" },
        .how = "from the end: 'seq.items(xs).reversed(a).fold(start, |sum, x| => …)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "to_sorted", "sorted", "sorted_by" },
        .how = "a sorted copy is 'const ys = xs.dupe(a); ys.sort();' ('ys.sort_by(…)', 'ys.sort_by_key(…)')"
    },
    .{
        .on = .seq, .names = &.{ "chunks_exact", "chunk", "rchunks", "batched", "in_groups_of", "chunked" },
        .how = "n at a time is 'seq.items(xs).batches(a, n)' (import std.core.seq)"
    },
    .{
        .on = .items, .names = &.{ "starts_with", "ends_with" },
        .how = "compare the piece: 'xs.len >= ys.len and xs[0..ys.len].eql(ys)'"
    },
    .{
        .on = .seq, .names = &.{ "rotate", "rotate_left", "rotate_right" },
        .how = "around by k to the left: 'xs[0..k].reverse(); xs[k..].reverse(); xs.reverse();'"
    },
    .{
        .on = .seq, .names = &.{ "select_nth_unstable", "nth_element", "partial_sort", "nsmallest", "nlargest" },
        .how = "sort them and take the front, 'xs.sort(); xs[0..k]'; when they come one by one a 'PriorityQueue' keeps the k best (std.core.collections)"
    },
    .{
        .on = .seq, .names = &.{"cycle"},
        .how = "round and round is 'seq.cycle(xs)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "cloned", "copied", "to_owned" },
        .how = "a copy of all of them is 'xs.dupe(a)'"
    },
    .{
        .on = .seq, .names = &.{ "compact", "dedup", "unique_consecutive" },
        .how = "without the same one twice in a row is 'seq.items(xs).dedup()' (import std.core.seq)"
    },
    .{
        .on = .items, .names = &.{ "replace", "replace_if" },
        .how = "change them in place: 'for *x in xs { if (x.* == old) x.* = new; }'"
    },
    .{
        .on = .seq,
        .names = &.{
            "first_or_default", "single_or_default", "default_if_empty", "last_or_default", "single",
            "element_at_or_default"
        },
        .how = "'xs.first()' is null when there's none: 'xs.first() ?? other'"
    },
    .{
        .on = .seq, .names = &.{"mismatch"},
        .how = "where two differ: 'for x, y, i in xs, ys, [0..) { if (x != y) … }'"
    },
    .{
        .on = .seq, .names = &.{ "to_hash_set", "to_set", "into_set" },
        .how = "it's 'seq.items(xs).to_set(a)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{"union"},
        .how = "both without repeats: 'seq.items(xs).union_distinct(a, ys)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{"copy_if"},
        .how = "the ones that fit: 'seq.items(xs).filter(|x| => …).to_slice(a)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "generate", "iota", "fill_with" },
        .how = "fill them by their place: 'for *x, i in xs, [0 as u32 ..) { x.* = i; }'"
    },
    .{
        .on = .seq, .names = &.{ "minmax", "minmax_element" },
        .how = "the smallest and the largest at once: 'seq.items(xs).min_max()' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "random_shuffle", "shuffle" },
        .how = "it's 'rng.shuffle(xs)', rng a random.Random (import std.core.random)"
    },
    .{
        .on = .seq, .names = &.{ "choice", "sample", "pick_random", "random_element" },
        .how = "one of them is 'rng.pick(xs)', n of them 'rng.sample(a, xs, n)', rng a random.Random (import std.core.random)"
    },
    .{
        .on = .seq, .names = &.{"transform"},
        .how = "change each in place: 'for *x in xs { x.* = …; }'; into new ones 'seq.items(xs).map(|x| => …).to_slice(a)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "begin", "cbegin" },
        .how = "a loop goes over them: 'for x in xs', 'for *x in xs' to change them"
    },
    .{
        .on = .seq, .names = &.{"data"},
        .how = "where they are in memory is 'xs.ptr', how many 'xs.len'"
    },
    .{
        .on = .seq, .names = &.{ "most_common", "mode", "histogram", "frequencies" },
        .how = "how many there are of each is 'seq.items(xs).count_by(a, |x| => x)', a map (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "argsort", "sort_indices" },
        .how = "sort the places by what's there: 'places.sort_by_key(|i| => xs[i.*])'"
    },
    .{
        .on = .seq, .names = &.{ "cumsum", "running_total", "prefix_sum", "partial_sum", "scanl" },
        .how = "it's 'seq.items(xs).scan(0 as u32, |sum, x| => sum + x)' (import std.core.seq)"
    },
    .{
        .on = .seq, .names = &.{ "diff", "differences" },
        .how = "one from the next: 'for i in [1..xs.len) { … xs[i] - xs[i - 1] … }'"
    },
    .{
        .on = .seq, .names = &.{"with"},
        .how = "change a copy: 'const ys = xs.dupe(a); ys[i] = v;'"
    },
    .{
        .on = .seq, .names = &.{"is_permutation"},
        .how = "sort a copy of each and compare them: 'x.sort(); y.sort(); x.eql(y)'"
    },
    .{
        .on = .seq, .names = &.{"unzip"},
        .how = "two lists filled in one loop: 'for p in pairs { left.push(p.0); right.push(p.1); }'"
    },
    .{
        .on = .number, .names = &.{ "is_positive", "is_negative", "is_sign_negative", "is_sign_positive" },
        .how = "it's 'x > 0' / 'x < 0'"
    },
    .{
        .on = .number, .names = &.{"count_zeros"},
        .how = "it's '#bits(T) - x.count_ones()'"
    },
    .{
        .on = .number, .names = &.{ "to_be", "to_le", "from_be", "from_le", "to_big_endian", "to_little_endian" },
        .how = "a number in a given byte order is its bytes: 'mem.bytes_of(u32, x, .big)', read back with 'mem.read(u32, s[0..4], .big)' (import std.core.mem)"
    },
    .{
        .on = .number, .names = &.{ "div_euclid", "floor_div" },
        .how = "rounding down is 'x.div_floor(d)'; the remainder in [0, d) is 'x.wrap(d)'"
    },
    .{
        .on = .number, .names = &.{ "gcd", "lcm" },
        .how = "it's a function of std.core.math: 'math.gcd(a, b)', 'math.lcm(a, b)'"
    },
    .{
        .on = .number, .names = &.{"is_even"},
        .how = "it's 'x % 2 == 0'"
    },
    .{
        .on = .number, .names = &.{"is_odd"},
        .how = "it's 'x % 2 != 0'"
    },
    .{
        .on = .number, .names = &.{ "to_hex", "hex", "to_hex_string" },
        .how = "it goes in a string: '$\"{x:x}\"', with zeros in front '$\"{x:08x}\"'"
    },
    .{
        .on = .number, .names = &.{ "to_binary", "bin", "to_binary_string", "to_octal" },
        .how = "it goes in a string: '$\"{x:b}\"', '$\"{x:o}\"'"
    },
    .{
        .on = .number, .names = &.{"digits"},
        .how = "written out they are '$\"{x}\"'; how many is that text's length"
    },
    .{
        .on = .number, .names = &.{"to_exponential"},
        .how = "it goes in a string: '$\"{x:e}\"', '$\"{x:.3e}\"'"
    },
    .{
        .on = .number, .names = &.{"value_of"},
        .how = "it's the value already"
    },
    .{
        .on = .number, .names = &.{"cbrt"},
        .how = "it's '#pow(x, 1.0 / 3.0)' for what isn't negative"
    },
    .{
        .on = .number, .names = &.{ "fract", "trunc_fract", "modf" },
        .how = "the part after the point is 'x - #floor(x)', the whole part '#trunc(x)'"
    },
    .{
        .on = .number, .names = &.{"equals"},
        .how = "it's 'a == b'"
    },
    .{
        .on = .number, .names = &.{ "between", "in_range", "is_between", "within" },
        .how = "it's 'x in [lo..hi]' ('[lo..hi)' without the end)"
    },
    .{
        .on = .number, .names = &.{ "sqr", "squared", "square", "cube", "cubed" },
        .how = "it's written out: 'x * x'"
    },
    .{
        .on = .number, .names = &.{ "is_normal", "is_subnormal" },
        .how = "whether it's an ordinary number is 'x.is_finite()' and 'x != 0'"
    },
    .{
        .on = .number,
        .names = &.{
            "exp_m1", "expm1", "ln_1p", "log1p", "sinh", "cosh", "tanh", "asinh", "acosh", "atanh", "approx_eq",
            "almost_equal", "is_close", "smoothstep", "hypot"
        },
        .how = "it's a function of std.core.math: 'math.expm1(x)', 'math.log1p(x)', 'math.sinh(x)', 'math.approx_eq(a, b, 1e-9)', 'math.smoothstep(a, b, x)'"
    },
    .{
        .on = .number, .names = &.{ "sin_cos", "sincos" },
        .how = "write both: '#sin(x)' and '#cos(x)'"
    },
    .{
        .on = .number, .names = &.{ "round_ties_even", "rint", "nearbyint", "lround" },
        .how = "halves to the even one are '#round_even(x)', away from zero '#round(x)'"
    },
    .{
        .on = .number, .names = &.{ "to_bits", "from_bits" },
        .how = "the bits are '#bit_cast(u64, x)', and back '#bit_cast(f64, n)'"
    },
    .{
        .on = .number, .names = &.{ "is_integer", "is_whole" },
        .how = "it's 'x == #floor(x)'"
    },
    .{
        .on = .number, .names = &.{ "frexp", "ldexp", "as_integer_ratio" },
        .how = "take the bits apart with '#bit_cast(u64, x)'; times a power of two is 'x * #exp2(n)'"
    },
    .{
        .on = .seq, .names = &.{ "max_of", "min_of", "max_value_of", "min_value_of" },
        .how = "the largest of something of each is 'seq.items(xs).map(|x| => x.size).max()' (and min), null when there are none (import std.core.seq)"
    },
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
            "find_ptr", "find_mut", "find_where_ptr", "iter_mut", "get_ptr", "get_mut"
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
        .on = .seq, .names = &.{ "last_ptr", "last_mut", "back_mut", "get_last_ptr", "first_mut", "first_ptr" },
        .how = "to change it in place take its address, '&xs[^1]' the last one, '&xs[0]' the first (there has to be one: 'if (xs.len != 0)')"
    },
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
        .on = .text,
        .names = &.{
            "count_chars", "char_count", "count_runes", "rune_count", "codepoint_count", "count_codepoints", "char_len",
            "utf8_len", "num_chars", "length_in_chars", "mb_strlen"
        },
        .how = "how many characters it has is 'text.count(s)' (import std.core.text): code points, 's.len' is bytes"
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
        .on = .text, .names = &.{ "extension", "ext", "extname", "suffix" },
        .how = "a path is text: 'io.path.extension(p)', with the dot (\".txt\") (import std.io)"
    },
    .{
        .on = .text, .names = &.{ "basename", "file_name", "filename", "base_name" },
        .how = "a path is text: 'io.path.file_name(p)' (import std.io)"
    },
    .{
        .on = .text, .names = &.{ "stem", "file_stem", "without_extension" },
        .how = "a path is text: 'io.path.stem(p)' (import std.io)"
    },
    .{
        .on = .text, .names = &.{ "dirname", "dir_name", "parent", "parent_path", "directory" },
        .how = "a path is text: 'io.path.parent(p)' (import std.io)"
    },
    .{
        .on = .text, .names = &.{ "is_absolute", "is_abs" },
        .how = "a path is text: 'io.path.is_absolute(p)' (import std.io)"
    },
    .{
        .on = .text, .names = &.{ "normalize", "canonicalize", "resolve", "absolute" },
        .how = "a path is text: 'try io.path.normalize(a, p)' takes out '.' and '..', 'try io.path.absolute(a, p)' starts from the current folder (Unicode's forms are 'text.normalize') (import std.io)"
    },
    .{
        .on = .text, .names = &.{ "exists", "is_dir", "is_file", "is_directory" },
        .how = "a path is text: what is there is asked of the files, 'io.blocking().stat(p)' (error.not_found when nothing is) (import std.io)"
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
        .how = "both, one after the other, in a new one is '.{ xs, ys }.concat(a)' (two arrays as long as their types say: 'xs ++ ys')"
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
        .names = &.{ "popcnt", "ctpop", "count_ones", "bit_count", "bitcount", "count_set_bits", "hamming_weight" },
        .how = "how many bits are set is '#pop_count(x)'"
    },
    .{
        .on = .any,
        .names = &.{
            "tzcnt", "bsf", "cttz", "trailing_zeros", "count_trailing_zeros", "ffs", "find_first_set",
            "bit_scan_forward"
        },
        .how = "the place of the lowest set bit (how many zeros are below it) is '#ctz(x)', all the bits when x is 0"
    },
    .{
        .on = .any,
        .names = &.{
            "lzcnt", "bsr", "ctlz", "leading_zeros", "count_leading_zeros", "nlz", "fls", "find_last_set",
            "bit_scan_reverse"
        },
        .how = "how many zeros are above the highest set bit is '#clz(x)'; the place of that bit is '#bits(T) - 1 - #clz(x)'"
    },
    .{
        .on = .any, .names = &.{ "pext", "parallel_extract", "gather_bits", "compress_bits", "bit_extract" },
        .how = "the bits of x where the mask has one, packed together at the low end, are '#extract_bits(x, mask)' (one instruction, pext, where the CPU has it)"
    },
    .{
        .on = .any, .names = &.{ "pdep", "parallel_deposit", "scatter_bits", "expand_bits", "bit_deposit" },
        .how = "the low bits of x spread out to where the mask has one are '#deposit_bits(x, mask)' (one instruction, pdep, where the CPU has it)"
    },
    .{
        .on = .any, .names = &.{ "blsr", "clear_lowest_bit", "andn", "and_not" },
        .how = "it's written out, and comes out as the one instruction: 'x & (x - 1)' drops the lowest set bit, '~a & b' is andn"
    },
    .{
        .on = .any, .names = &.{ "bswap", "swap_bytes", "reverse_bytes", "htonl", "htons", "ntohl", "ntohs" },
        .how = "the bytes the other way round are '#byte_swap(x)'; a number in a given byte order is 'mem.bytes_of(u32, x, .big)' and 'mem.read(u32, s[0..4], .big)' (import std.core.mem)"
    },
    .{
        .on = .any, .names = &.{ "rbit", "reverse_bits", "brev" },
        .how = "the bits the other way round are '#bit_reverse(x)'"
    },
    .{
        .on = .any,
        .names = &.{ "rotate_left", "rotate_right", "rotateleft", "rotateright", "circular_shift", "bit_rotate" },
        .how = "the bits go round with '#rotl(x, n)' and '#rotr(x, n)'"
    },
    .{
        .on = .any, .names = &.{ "crc32", "crc32c" },
        .how = "it's a function of std.core.hash: 'hash.crc32(bytes)'"
    },
    .{
        .on = .any,
        .names = &.{ "mulhi", "mul_hi", "umulh", "smulh", "mul_high", "widening_mul", "mul_wide", "umul128" },
        .how = "multiply in the wider type, it's one multiplication: '#trunc(u64, (a as u128) * b >> 64)' is the high half"
    },
    .{
        .on = .any, .names = &.{ "rdtsc", "rdtscp", "cycles", "read_cycle_counter", "cycle_count", "cpu_cycles" },
        .how = "time is measured with 'const t = time.Instant.now(); … t.elapsed()' (import std.core.time)"
    },
    .{
        .on = .any,
        .names = &.{ "pause", "cpu_pause", "cpu_relax", "yield_cpu", "spin_loop", "spin_loop_hint", "mm_pause" },
        .how = "inside a loop that waits for another thread it's '#spin_hint()'"
    },
    .{
        .on = .any, .names = &.{ "memcmp", "mem_eql", "bytes_equal" },
        .how = "bytes are the same when 'a.eql(b)' (text: 'a == b'); which comes first is 'a.precedes(b)'"
    },
    .{
        .on = .any, .names = &.{ "alloca", "stackalloc", "stack_alloc" },
        .how = "memory on the stack is an array in a local: 'var buf: [256]u8 = undefined;'"
    },
    .{
        .on = .any, .names = &.{ "countof", "array_size", "array_len", "array_length", "lengthof", "len_of", "len" },
        .how = "the length is a field: 'xs.len'"
    },
    .{
        .on = .any, .names = &.{ "container_of", "field_parent_ptr", "containing_record" },
        .how = "from a field to the struct it's in: '#ptr_from_int(*T, #int_from_ptr(p) - #offset_of(T, \"field\"))'"
    },
    .{
        .on = .any, .names = &.{ "reinterpret", "reinterpret_cast", "transmute", "as_type" },
        .how = "the same bits as another type are '#bit_cast(T, x)'; a pointer to something else is 'p as *T'"
    },
    .{
        .on = .any,
        .names = &.{ "sat_add", "saturating_add", "add_sat", "sat_sub", "saturating_sub", "sub_sat", "adds", "subs" },
        .how = "it stops at the end of the type with 'a +| b' and 'a -| b'"
    },
    .{
        .on = .any, .names = &.{ "fmod", "remainder", "mod", "rem", "modulo" },
        .how = "the remainder is 'a % b' (the sign of a); 'a.wrap(b)' is in [0, b)"
    },
    .{
        .on = .any, .names = &.{ "lerp", "mix" },
        .how = "somewhere between two numbers is a method: 'a.lerp(b, t)'"
    },
    .{
        .on = .any, .names = &.{ "sign", "signum", "sgn" },
        .how = "it's a method: 'x.sign()' is -1, 0 or 1"
    },
    .{
        .on = .any, .names = &.{ "fract", "frac" },
        .how = "the part after the point is 'x - #floor(x)'"
    },
    .{
        .on = .any, .names = &.{ "step", "smoothstep" },
        .how = "a hard edge is 'if (x < edge) 0.0 else 1.0', a soft one 'math.smoothstep(a, b, x)' (import std.core.math)"
    },
    .{
        .on = .any,
        .names = &.{
            "child", "payload", "pointee", "elem_type", "element_type", "optional_child", "payload_type", "inner",
            "value_type"
        },
        .how = "what's inside a type is '#elem(T)': of a pointer, a slice, an array, a vector, '?T' and '!T' alike"
    },
    .{
        .on = .any, .names = &.{ "reduce", "horizontal_add", "hsum", "reduce_sum" }, // Zig 的 @reduce(.Add, v)
        .how = "the lanes of a vector come together with a builtin for each way: '#reduce_add(v)', '#reduce_max(v)', '#reduce_min(v)', '#reduce_mul(v)', '#reduce_and(v)', '#reduce_or(v)', '#reduce_xor(v)'"
    },
    .{
        .on = .any, .names = &.{ "abs_diff", "absdiff", "abs_sub", "sad" },
        .how = "how far apart two numbers are is 'a.abs_diff(b)': it can't wrap around"
    },
    .{
        .on = .any, .names = &.{ "mul_add", "muladd", "fmadd", "mad", "fused_multiply_add" },
        .how = "a * b + c rounded once is '#fma(a, b, c)', numbers and vectors alike"
    },
    .{
        .on = .any,
        .names = &.{
            "bit_size_of", "bit_size", "bit_width", "bits_of", "size_in_bits", "num_bits", "int_bits", "bit_length"
        },
        .how = "how many bits a number type has is '#bits(T)'; how many a value needs is 'x.bit_length()'"
    },
    .{
        .on = .any,
        .names = &.{
            "lanes_of", "lane_count", "num_lanes", "vec_len", "vector_len", "array_len", "array_length", "len_of",
            "len", "extent", "count_of"
        },
        .how = "how many an array or a vector type has is 'T.len', on a value 'xs.len'; '#lanes(T)' is how many fit this CPU's vectors"
    },
    .{
        .on = .any, .names = &.{ "str", "to_string", "to_str", "string", "itoa" },
        .how = "a value turns into text inside a $\"…\" string: 'io.println($\"{x}\")', kept with 'fmt.alloc_print(a, $\"{x}\")' or 'fmt.buf_print(&buf, $\"{x}\")'"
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
            "static_cast"
        },
        .how = "a conversion is written 'x as T' (a value that doesn't fit stops a debug build; '#trunc(T, x)' cuts the high bits, '#bit_cast(T, x)' keeps the bits)"
    },
    .{
        .on = .any,
        .names = &.{ "ptr_cast", "reinterpret_cast", "align_cast", "ptr_align_cast", "const_cast" },
        .how = "a pointer is converted with 'p as *T' ('p as [*]T' to index from it, '#ptr_from_int(*T, n)' from an address); the bits of a value read as another type are '#bit_cast(T, x)'"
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
        .on = .any, .names = &.{ "args", "args_of", "ArgsTuple", "args_tuple", "arg_types", "Parameters" },
        .how = "what a function takes, as the type of a tuple, is 'types.ArgsOf(F)' (import std.core.types); '#call(f, args)' calls it with one, '#params(F)' goes through them one by one"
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
        .how = "'a / b' of integers drops the fraction, toward zero; 'a.div_floor(b)' rounds down, 'a.div_ceil(b)' up"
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
        else if (same_loosely("epsilon", name)) "num.epsilon"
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
    if (where != .type) return null;
    return if (same_loosely("max", name) or same_loosely("min", name) or same_loosely("epsilon", name)) limits_how
        else null;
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
        .of = list, .names = &.{"with_capacity"},
        .how = "a List that starts with room is made that way: 'List(T).init_capacity(a, n)'"
    },
    .{
        .of = list, .names = &.{ "slice", "subarray", "sub_list", "get_range" },
        .how = "a part of it is 'xs.items[i..j]', without a copy"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "sub", "minus", "diff", "signed_duration_since", "difference" },
        .how = "the time between is 'later - earlier', a Duration; when either may be the later one 'x.seconds_until(y)', which may be negative"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "utc", "to_utc", "to_universal_time" },
        .how = "the same moment in UTC is 'd.in_offset(0)'"
    },
    .{
        .of = list, .names = &.{ "shrink_to_fit", "trim_excess" },
        .how = "a List keeps its room for what comes next; 'xs.to_owned_slice()' hands over just what's in it"
    },
    .{
        .of = list, .names = &.{"capacity"},
        .how = "how much fits before it grows is the field 'xs.cap'; make room with 'xs.ensure_capacity(n)'"
    },
    .{
        .of = list, .names = &.{"ensure_unused_capacity"},
        .how = "the room is counted from the start: 'xs.ensure_capacity(xs.items.len + n)'"
    },
    .{
        .of = list, .names = &.{"assign"},
        .how = "it's 'xs.clear(); xs.append_slice(ys);'"
    },
    .{
        .of = list, .names = &.{"split_off"},
        .how = "it's 'const tail = xs.items[n..].dupe(a); xs.truncate(n);'"
    },
    .{
        .of = list, .names = &.{"pop_if"},
        .how = "look first: 'if (xs.last()) |x| if (…) { _ = xs.pop(); }'"
    },
    .{
        .of = list, .names = &.{"clear_retaining_capacity"},
        .how = "'xs.clear()' keeps the memory"
    },
    .{
        .of = list, .names = &.{"clear_and_free"},
        .how = "it's 'xs.deinit();' and a new one; 'xs.clear()' keeps the memory"
    },
    .{
        .of = list, .names = &.{"add_one"},
        .how = "push it and take its place: 'xs.push(x); const p = &xs.items[xs.items.len - 1];'"
    },
    .{
        .of = list, .names = &.{ "set", "replace", "put" },
        .how = "an element is in 'items': 'xs.items[i] = x'"
    },
    .{
        .of = map, .names = &.{ "popitem", "pop_item", "pop_first" },
        .how = "take one while going over it: 'for e in m { … }', then 'm.remove(k)'; the smallest key first is a 'SortedMap', 'm.pop_first(a)'"
    },
    .{
        .of = map, .names = &.{ "fromkeys", "from_keys" },
        .how = "put them in a loop: 'for k in keys { m.put(a, k, v); }'"
    },
    .{
        .of = map, .names = &.{ "and_modify", "compute", "compute_if_present", "update_with", "alter" },
        .how = "change it where it is: 'if (m.get_ptr(k)) |v| v.* += 1;', made when it's missing 'm.get_or_put(a, k, 0).* += 1;'"
    },
    .{
        .of = map,
        .names = &.{
            "try_insert", "try_add", "put_if_absent", "put_no_clobber", "emplace", "try_emplace", "add_if_absent"
        },
        .how = "only when it isn't there: 'if (!m.contains(k)) m.put(a, k, v);', or 'm.get_or_put(a, k, v)', which gives the place"
    },
    .{
        .of = map, .names = &.{ "with_capacity", "reserve", "ensure_capacity", "ensure_total_capacity" },
        .how = "a map grows by itself as it's filled: 'var m: HashMap(K, V) = .{};'"
    },
    .{
        .of = map, .names = &.{ "contains_value", "has_value" },
        .how = "go over them: 'for _, v in m { if (v == x) … }'"
    },
    .{
        .of = map, .names = &.{ "entry_set", "key_set", "entries" },
        .how = "it's a loop: 'for k, v in m { … }'; the keys alone are 'm.keys(a)'"
    },
    .{
        .of = map, .names = &.{ "replace_all", "map_values", "transform_values" },
        .how = "change them where they are: 'for _, *v in m { v.* = …; }'"
    },
    .{
        .of = map, .names = &.{"at"},
        .how = "it's 'm.get(k)', null when it isn't there ('m.get(k).!' stops)"
    },
    .{
        .of = map, .names = &.{ "begin", "end", "find_entry" },
        .how = "it's a loop: 'for k, v in m { … }'; one of them is 'm.get(k)'"
    },
    .{
        .of = map, .names = &.{"fetch_put"},
        .how = "take the old one first: 'const old = m.get(k); m.put(a, k, v);'"
    },
    .{
        .of = map, .names = &.{"remove_by_ptr"},
        .how = "remove it by its key: 'm.remove(k)'"
    },
    .{
        .of = map, .names = &.{ "group", "group_by" },
        .how = "many under one key is 'seq.items(xs).group_by(a, |x| => x.kind)' (import std.core.seq)"
    },
    .{
        .of = set, .names = &.{ "is_subset", "is_subset_of", "issubset" },
        .how = "ask the other one: 'other.contains_all(&s)'"
    },
    .{
        .of = set, .names = &.{ "is_disjoint", "is_disjoint_from", "isdisjoint" },
        .how = "nothing in common is '!s.contains_any(&other)'"
    },
    .{
        .of = set, .names = &.{"difference"},
        .how = "the ones that aren't in the other: 'var d = s.clone(a); d.remove_all(&other);'"
    },
    .{
        .of = set, .names = &.{"intersection"},
        .how = "the ones in both: 'var d = s.clone(a); d.keep_all(&other);'"
    },
    .{
        .of = set, .names = &.{ "symmetric_difference", "symmetric_difference_update", "symmetric_except_with" },
        .how = "the ones in only one of them: 'for x in other { if (!s.remove(x)) s.put(a, x); }'"
    },
    .{
        .of = &.{"Duration"}, .names = &.{ "as_nanos", "nanoseconds", "to_nanos", "in_nanos" },
        .how = "the nanoseconds are the field 'd.ns'"
    },
    .{
        .of = &.{"Duration"}, .names = &.{ "as_secs_f32", "in_seconds", "get_seconds", "to_secs" },
        .how = "it's 'd.secs()', an f64"
    },
    .{
        .of = &.{"Duration"}, .names = &.{ "subsec_millis", "subsec_nanos", "subsec_micros" },
        .how = "it's 'd.ms() % 1000' ('d.ns % 1_000_000_000' for the nanoseconds)"
    },
    .{
        .of = &.{"Duration"}, .names = &.{ "count", "in_millis", "to_millis", "as_milliseconds" },
        .how = "it's 'd.ms()', whole milliseconds"
    },
    .{
        .of = &.{"Duration"}, .names = &.{ "saturating_sub", "checked_sub", "sub", "abs_diff" },
        .how = "a Duration isn't negative; the bigger minus the smaller is 'x - y'"
    },
    .{
        .of = &.{"Duration"}, .names = &.{ "mul_f64", "mul_f32", "mul", "times" },
        .how = "it's 'd * 2'; by a fraction 'Duration.from_secs_f64(d.secs() * 1.5)'"
    },
    .{
        .of = &.{"Duration"}, .names = &.{ "div_duration", "div", "div_f64" },
        .how = "a part of it is 'd / 2'; how many times one goes into another 'x.ns / y.ns'"
    },
    .{
        .of = &.{"Duration"}, .names = &.{"is_zero"},
        .how = "it's 'd.ns == 0'"
    },
    .{
        .of = &.{"Duration"}, .names = &.{ "round", "truncate" },
        .how = "keep whole milliseconds with 'Duration.from_ms(d.ms())'"
    },
    .{
        .of = &.{"Duration"}, .names = &.{"string"},
        .how = "it goes in a string: '$\"{d}\"' is 1.5s, 3m20s"
    },
    .{
        .of = &.{"Instant"}, .names = &.{ "checked_sub", "sub", "minus" },
        .how = "how long between two is 'later.since(earlier)', since one until now 't.elapsed()'"
    },
    .{
        .of = &.{"Instant"}, .names = &.{ "stop", "elapsed_milliseconds", "elapsed_ms", "elapsed_seconds" },
        .how = "how long it took is 't.elapsed()', a Duration: '.ms()', '.secs()'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "strptime", "parse_exact" },
        .how = "reading one is 'DateTime.parse(text)' (ISO 8601), 'Date.parse(text)'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "replace", "with_time", "set_hours", "set_minutes" },
        .how = "the same day at another time is 'd.at(12, 30)'; another day 'DateTime.of(2027, 1, 2, 3, 4, 5)'"
    },
    .{
        .of = &.{ "Date", "DateTime" },
        .names = &.{ "set_date", "set_month", "set_full_year", "with_day", "with_month" },
        .how = "make a new one from the parts: 'DateTime.of(d.year, d.month, 1)'; 'd.add_days(n)', 'd.add_months(n)' move it"
    },
    .{
        .of = &.{ "Date", "DateTime" },
        .names = &.{ "timetuple", "get_full_year", "get_month", "get_date", "get_hours", "get_minutes", "get_seconds" },
        .how = "the parts are fields: 'd.year', 'd.month' (1 is January), 'd.day', 'd.hour', 'd.minute', 'd.second'"
    },
    .{
        .of = &.{ "Date", "DateTime" },
        .names = &.{
            "ctime", "to_iso_string", "to_rfc3339", "to_json", "to_locale_date_string", "to_string", "isoformat",
            "strftime", "format" },
        .how = "it goes in a string: '$\"{d}\"' is 2027-01-02T03:04:05Z, '$\"{d:yyyy-MM-dd HH:mm}\"' what you ask for"
    },
    .{
        .of = &.{ "Date", "DateTime" },
        .names = &.{
            "to_rfc2822", "to_rfc1123", "to_utc_string", "to_http_date", "to_http", "to_gmt", "to_gmt_string",
            "http_date"
        },
        .how = "the form mail and HTTP use is made by std.mail and std.http themselves; written out (a feed, a log) it's '$\"{d.in_offset(0):EEE, dd MMM yyyy HH:mm:ss} GMT\"'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "toordinal", "to_ordinal", "to_days_since" },
        .how = "days from 1970 are 'd.date().to_days()'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "get_timezone_offset", "utc_offset", "utcoffset", "tz_offset" },
        .how = "the offset is the field 'd.offset', in seconds"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "add", "add_date", "add_duration" },
        .how = "it's 'd + Duration.from_hours(2)', 'd.add_days(n)', 'd.add_months(n)'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "minus_days", "minus_months", "sub_days", "subtract_days" },
        .how = "go back with a negative number: 'd.add_days(-3)'"
    },
    .{
        .of = &.{ "Date", "DateTime" },
        .names = &.{ "before", "after", "equal", "is_before", "is_after", "is_same", "is_equal" },
        .how = "they compare as they are: 'x < y', 'x == y'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "unix_nano", "timestamp_nanos" },
        .how = "seconds are 'd.to_unix()', milliseconds 'd.to_unix_ms()', microseconds 'd.to_unix_us()'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{"round"},
        .how = "down to a unit is 'd.start_of(.hour)'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "iso_week", "isocalendar", "week_of_year", "week", "week_number" },
        .how = "no method for the number of the week: the week starts at 'd.start_of(.week)'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "in", "with_zone" },
        .how = "the same moment somewhere else is 'd.in_offset(8 * 3600)', or 'd.in_zone(&zone)' with 'const zone = try io.time_zone(a, \"Asia/Tokyo\");'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "is_leap_year", "leap_year" },
        .how = "it's 'Date.of(y, 2, 1).days_in_month() == 29'"
    },
    .{
        .of = &.{ "Date", "DateTime" }, .names = &.{ "end_of_month", "last_day_of_month" },
        .how = "the days of a month are 'd.days_in_month()' (a Date)"
    },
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
        .how = "chains go over its entries: 'seq.of(&m).order_by_desc(a, |e| => e.value).take(10)' (import std.core.seq)"
    },
    .{
        .of = map, .names = &.{ "keys", "values", "entries", "items", "iterator", "iter", "for_each", "each" },
        .how = "a map is looped over with 'for k, v in m { … }' ('for e in m' gives e.key and e.value); to sort them or keep them, 'm.to_slice(a)' copies them all into a slice"
    },
    .{
        .of = map, .names = &.{ "map", "filter", "reduce", "fold", "min_by", "max_by", "any", "all", "sum", "find" },
        .how = "chains go over its entries: 'seq.of(&m).filter(|e| => e.value > 1)' (import std.core.seq)"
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
        if (o.on == .items and (elem == null or bytes)) continue;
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
        "to_radians", "to_rad", "radians" => fmt.alloc_print(a, $"math.{if (ty == "f64") "F64." else ""}radians({v})"),
        "to_degrees", "to_deg", "degrees" => fmt.alloc_print(a, $"math.{if (ty == "f64") "F64." else ""}degrees({v})"),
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
            "abs_diff", "absdiff" => "num.abs_diff",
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

/// t 是迭代器（有 next()）、能走一遍的容器（有 iter()），name 是接在一串值后面的那些（collect、map、filter……）：说怎么接
pub fn on_iterator(t: *Type, name: []const u8) ?[]const u8 {
    const nd = t.named() ?? return null;
    if (nd.display.starts_with("Seq(")) return null; // Seq 自己有这些，别处的叫法登记在它的方法上
    if (!nd.methods.contains("next")) {
        if (!nd.methods.contains("iter") or seq_method(name) == null) return null;
        if (written_on_std(nd.display, name)) |how| return how; // 这一种自己登记过的说得更细（映射的一项是 e.key、e.value）
        return "chains go over what a 'for' goes over: 'seq.of(&x).filter(…).collect(a)' (import std.core.seq)";
    }
    if (seq_method(name) == null
            and !(name in .{ "to_slice", "to_owned_slice", "each", "join", "len", "last", "sort_by" }))
        return null;
    return if (same_loosely("len", name) or same_loosely("count", name))
        "an iterator doesn't know how many there are before it has gone through them: 'seq.of(it).count()' (import std.core.seq)"
        else "an iterator is looped over ('while (it.next()) |x| { … }'); a chain starts from 'seq.of(it)': 'seq.of(it).filter(…).collect(a)', 'seq.of(it).find(…)' (import std.core.seq)";
}

// ---------------------------------------------------------------- 测试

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
