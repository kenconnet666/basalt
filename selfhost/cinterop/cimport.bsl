//*
读 C 头文件（syntax.md 第 17.1、17.2 节）：libclang 读模块写的头文件，把声明翻成一段 basalt 源码，之后和别的模块一样检查、生成
（同 Zig 的 translate-c；不另造一套“C 声明”的内部表示）。翻法：
- 只翻模块写的头文件里的声明；常见的 typedef（size_t、int32_t……）认出来，用到的别处的结构体跟着翻（没有定义的是空结构体）
- 整数按 clang 算的大小和符号（long 在 Windows 是 32 位、Linux 是 64 位），char 当 u8；指针 → ?*T，const char * → ?[*:0]const u8，
  void * → ?*anyopaque，函数指针 → ?*fn (…) R；数组 → [N]T
- 结构体的布局和按顺序排的自然布局一样的照字段翻；不一样的（packed、aligned、位域）和联合翻成大小、对齐都对的一块，字段经 C 包装读写
- 枚举类型是整数类型的别名，枚举常量是同名的编译期常量
- 对象式的宏让 clang 求值（static const __auto_type __bs_m_X = (X);），整数、浮点、字符串的成了常量
- static inline 函数生成 C 包装（__bs_w_名字，weak）；按值传布局不自然的结构体的经按指针收的包装（__bs_v_）
- strip_prefix 去掉 basalt 这边名字的前缀，链接名照旧（@link_name）；撞关键字、基本类型名的后面加 _
- 翻不了的（va_list、long double、参数不是值的宏……）跳过，写在生成的源码末尾（名字 + 原因）
- 函数式的宏写成 static inline 函数再翻，参数的类型由 clang 推（cmacro.bsl）；体只是另一个函数的名字的对象式宏是它的别名
- 匿名的成员（struct { int kind; union { int a; float b; }; }）里的字段在外面取，同 C；有字段名、没有类型名的叫 外面_字段名
C 包装里的类型写成 __typeof__(clang 给的拼写)（自己定的）——libclang 没有“带着声明符打印类型”的接口，
typeof 里放类型名对函数指针、数组都成立；匿名的结构体 / 枚举用的 typedef 名字先扫一遍 typedef 记下（libclang 没有 getTypedefNameForAnonDecl）。
*//

import std.core.c;
import std.core.mem;
import std.core.num;
import std.core.text.ascii;
import std.core.fmt;
import std.core.hash;
import std.core.collections.{List, HashMap, RawList, Set};
import basalt.front.load;
import basalt.platform.llvm_registry;
import basalt.syntax.lexer;
import .clang;
import .clang.{children, Kids};
import .cmacro;
import .cpp.{ModuleFiles, slashes};

const Cursor = clang.Cursor;
const CType = clang.Type;
const K = clang.CursorKind;
const T = clang.TypeKind;

// 翻出来的（都从调用方的分配器来，用 arena）
pub const Import = struct {
    source: []const u8 = "", // basalt 源码
    wrappers: []const u8 = "", // C 包装（static inline 的、字段读写的），编进程序
    headers_read: [][]const u8 = &.{}, // 读到的头文件（按内容缓存的键）
    failure: ?[]const u8 = null, // clang 报的错（头文件读不了、写错了）
    macros: bool = false, // 自己读的（cdecl）：有函数式的宏跳过了，libclang 能翻
};

pub const Setup = struct {
    clang_exe: []const u8, // 工具链的 clang：libclang 照它找资源目录、mingw 的头文件（argv[0]）
    triple: []const u8,
    headers: []const []const u8, // 模块写的头文件（和 #include 里的写法一样）
    flags: []const []const u8 = &.{}, // -I / -D 这些
    strip_prefix: []const []const u8 = &.{},
    macros: bool = true, // 函数式的宏也翻（对照自己读的那份时关上）
};

// 建索引会登记全部的 LLVM 目标：和别的线程里的登记错开（llvm_registry.bsl）
fn new_index(api: *const clang.Api) ?*anyopaque {
    var g = llvm_registry.registering.lock();
    defer g.deinit();
    return api.create_index(0, 0);
}

pub fn import_module(a: mem.Allocator, api: *const clang.Api, s: Setup) Import {
    var includes = List(u8).init(a);
    defer includes.deinit();
    for h in s.headers { includes.append_slice(fmt.alloc_print(a, $"#include \"{h}\"\n")); }
    var args = List([*:0]const u8).init(a);
    defer args.deinit();
    args.push(z(a, s.clang_exe));
    for x in ([_][]const u8{ fmt.alloc_print(a, $"--target={s.triple}"), "-x", "c", "-std=gnu23", "-fms-extensions" }) {
        args.push(z(a, x));
    }
    for f in s.flags { args.push(z(a, f)); }
    var out = Import{};
    var tr = Tr{ .a, .api, .s };
    tr.emit(fmt.alloc_print(a, $"// 读 C 头文件生成的（selfhost/cinterop/cimport.bsl）：{s.headers.join(a, " ")}"));
    const idx = new_index(api);
    defer api.dispose_index(idx);
    // 第一趟：翻声明，记下模块头文件里的对象式宏（第二趟让 clang 求值）
    var tu = parse(
        a, api, idx, args.items, "basalt-c-import.c", includes.items, clang.tu_detailed_preprocessing_record,
        &out.failure, null
    );
    if (tu == null) return out; // 不跳过函数体：static inline 要看得到定义
    defer api.dispose_translation_unit(tu);
    if (out.failure != null) return out;
    var heads = Heads{ .a, .api };
    api.get_inclusions(tu, on_inclusion, &heads as ?*anyopaque);
    out.headers_read = heads.list.to_owned_slice(a);
    tr.own = ModuleFiles.init(a, out.headers_read, s.headers, s.flags);
    var top = children(a, api, api.get_translation_unit_cursor(tu));
    // 函数式的宏写成了 static inline 函数的：接在头文件后面重读一遍，之后都从这一份翻
    var made: []const Cursor = &.{};
    if (s.macros) {
        const fns = tr.macro_functions(idx, args.items, includes.items, top);
        if (fns.len != 0) {
            const text = fmt.alloc_print(a, $"{includes.items}{fns}");
            var bad: Set(u32) = .{};
            defer bad.deinit(a);
            var ignored: ?[]const u8 = null;
            const flags = clang.tu_detailed_preprocessing_record | clang.tu_keep_going;
            if (parse(a, api, idx, args.items, "basalt-c-import.c", text, flags, &ignored, &bad)) |again| {
                api.dispose_translation_unit(tu);
                tu = again;
                top = children(a, api, api.get_translation_unit_cursor(tu));
                made = tr.made_functions(top, &bad);
            }
        }
    }
    tr.scan_typedef_names(top);
    var macros: RawList([]const u8) = .{};
    defer macros.deinit(a);
    for d in top {
        if (d.kind == K.macro_definition) {
            if (api.cursor_is_macro_builtin(d) != 0) continue;
            if (!tr.in_module(d)) {
                tr.note_outside(d);
                continue;
            }
            const n = tr.spelling(d);
            if (n.starts_with("__")) continue;
            if (api.cursor_is_macro_function_like(d) != 0) {
                if (!tr.typed.contains(n))
                    tr.skip(
                        n,
                        tr.untyped.get(n)
                            ?? (if (s.macros) "a macro whose arguments aren't plain values: a type, an array, a string literal"
                                else "a function-like macro")
                    );
                continue;
            }
            macros.push(a, n);
            if (s.macros) {
                var at: usize = 0;
                const text = tr.text_of(d, &at);
                if (cmacro.alias(a, text, at, n)) |to| tr.aliases.put(a, n, to);
            }
        } else {
            tr.top(d);
        }
    }
    tr.canonical = true; // 包装里的类型写规范的：探出来的名字可能是 C++ 才认的
    for d in made { if (!tr.used.contains(tr.name_of(tr.spelling(d)))) tr.function(d); } // 和真的函数同名的（#define getc(f) …）用真的
    tr.canonical = false;
    tr.out.append_slice(a, tr.extern_fns.items); // 字段的 C 包装（不 pub，只给结构体的方法调）
    // 第二趟：每个宏一个 static const __auto_type __bs_m_X = (X);，算得出的（整数、浮点、字符串）成了常量；算不出的跳过
    if (macros.items.len != 0) {
        var probes = List(u8).init(a);
        probes.append_slice(includes.items);
        for m in macros.items {
            probes.append_slice(fmt.alloc_print(a, $"static const __auto_type __bs_m_{m} = ({m});\n"));
        }
        args.push("-w");
        args.push("-ferror-limit=0");
        var ignored: ?[]const u8 = null;
        const brief = clang.tu_keep_going | clang.tu_skip_function_bodies;
        if (parse(a, api, idx, args.items, "basalt-c-macros.c", probes.items, brief, &ignored, null)) |mtu| {
            tr.macros(children(a, api, api.get_translation_unit_cursor(mtu)));
            api.dispose_translation_unit(mtu);
        }
        // 整数转成的指针（((HANDLE)(LONG_PTR)-1)、MAKEINTRESOURCE(32512)、SIG_IGN）：求不出指针的值，转回整数再求一遍
        if (tr.pointers.items.len != 0) {
            probes.clear();
            probes.append_slice(includes.items);
            for x in tr.pointers.items {
                probes.append_slice(fmt.alloc_print(
                    a, $"static const __SIZE_TYPE__ __bs_p_{x.name} = (__SIZE_TYPE__)({x.name});\n"
                ));
            }
            if (parse(a, api, idx, args.items, "basalt-c-macros.c", probes.items, brief, &ignored, null)) |ptu| {
                tr.addresses(children(a, api, api.get_translation_unit_cursor(ptu)));
                api.dispose_translation_unit(ptu);
            }
        }
        probes.deinit();
    }
    if (tr.skipped.items.len != 0) {
        tr.emit(load.c_skipped_title);
        for x in tr.skipped.items { tr.emit(fmt.alloc_print(a, $"//   {x}")); }
    }
    for line in outside_lines(a, tr.outside.items, |n| => tr.used.contains(n)) { tr.emit(line); }
    out.source = tr.out.to_owned_slice(a);
    out.wrappers = tr.wrappers.to_owned_slice(a);
    return out;
}

// 在模块没写的头文件里声明的一个名字；header 是写进 "headers" 的写法
pub const Outside = struct { name: []const u8, header: []const u8 };

/// 生成的源码末尾的那张单子（load.c_missing 照它报错）：照名字排，翻过来了的（translated）不列
pub fn outside_lines(a: mem.Allocator, all: []Outside, translated: Fn([]const u8) bool) []const []const u8 {
    all.sort_by(|x, y| => x.name.compare(y.name) < 0);
    var out: RawList([]const u8) = .{};
    var last: []const u8 = "";
    for x in all {
        if (x.name == last or translated(x.name)) continue;
        if (out.items.len == 0) out.push(a, load.c_outside_title);
        last = x.name;
        out.push(a, fmt.alloc_print(a, $"//   {x.name}: \"{x.header}\""));
    }
    return out.to_owned_slice(a);
}

fn z(a: mem.Allocator, s: []const u8) [*:0]const u8 {
    return c.dupe_z(a, s).ptr;
}

// 一段内存里的源码交给 libclang；报了错（error / fatal）时 failure 是 clang 的诊断，bad 是这份源码里的哪几行（宏里的错算在用它的那一行）
fn parse(
    a: mem.Allocator, api: *const clang.Api, idx: ?*anyopaque, args: []const [*:0]const u8, name: []const u8,
    text: []const u8, flags: u32, failure: *?[]const u8, bad: ?*Set(u32)
) ?*clang.TranslationUnit {
    const fname = z(a, name);
    var unsaved = [_]clang.UnsavedFile{.{ .filename = fname, .contents = text.ptr, .length = text.len as c.c_ulong }};
    var tu: ?*clang.TranslationUnit = null;
    const rc = api.parse_translation_unit2_full_argv(idx, fname, args.ptr, args.len as i32, &unsaved, 1, flags, &tu);
    if (rc != 0 or tu == null) {
        failure.* = fmt.alloc_print(a, $"libclang couldn't parse the headers (error code {rc})");
        return null;
    }
    var errs = List(u8).init(a);
    for i in [0..api.get_num_diagnostics(tu)) {
        const d = api.get_diagnostic(tu, i as u32);
        if (api.get_diagnostic_severity(d) < 3) { api.dispose_diagnostic(d); continue; }; // 3 error、4 fatal
        if (bad) |lines| {
            var f: ?*anyopaque = null;
            var line: u32 = 0;
            api.get_expansion_location(api.get_diagnostic_location(d), &f, &line, null, null);
            if (f != null and api.take(a, api.get_file_name(f)) == name) lines.put(a, line);
        }
        if (errs.items.len != 0) errs.push('\n');
        errs.append_slice(api.take(a, api.format_diagnostic(d, 0x1 | 0x2))); // 带位置、列
        api.dispose_diagnostic(d);
    }
    if (errs.items.len != 0) failure.* = errs.to_owned_slice();
    return tu;
}

fn on_field(cur: Cursor, data: ?*anyopaque) i32 {
    const k = data.! as *Kids;
    k.list.push(k.a, cur);
    return clang.field_continue;
}

// 读到的头文件（clang_getInclusions 一个个给）
const Heads = struct {
    a: mem.Allocator,
    api: *const clang.Api,
    list: RawList([]const u8) = .{},
};

fn on_inclusion(file: ?*anyopaque, stack: ?*clang.SourceLocation, depth: u32, data: ?*anyopaque) void {
    _ = stack;
    _ = depth;
    const h = data.! as *Heads;
    const name = h.api.take(h.a, h.api.get_file_name(file));
    if (name.len != 0 and !name.starts_with("basalt-c-")) h.list.push(h.a, slashes(h.a, name));
}

// basalt 的关键字和基本类型的名字：C 的名字撞上时后面加 _
pub fn reserved(s: []const u8) bool {
    if (s.len == 0) return false;
    if (lexer.keyword_kind(s) != .identifier) return true;
    for w in ([_][]const u8{
        "void", "noreturn", "bool", "usize", "isize", "f32", "f64", "type", "anyerror", "anyopaque", "_"
    }) {
        if (s == w) return true;
    }
    if (s.len >= 2 and (s[0] == 'u' or s[0] == 'i')) {
        for ch in s[1..] {
            if (ch < '0' or ch > '9') return false;
        }
        return true;
    }
    return false;
}

// 常见的 typedef（别的头文件里定义的）→ basalt 的类型
pub fn known_typedef(n: []const u8) ?[]const u8 {
    const pairs = [_][2][]const u8{
        .{ "size_t", "usize" },
        .{ "ssize_t", "isize" },
        .{ "ptrdiff_t", "isize" },
        .{ "intptr_t", "isize" },
        .{ "uintptr_t", "usize" },
        .{ "int8_t", "i8" },
        .{ "int16_t", "i16" },
        .{ "int32_t", "i32" },
        .{ "int64_t", "i64" },
        .{ "uint8_t", "u8" },
        .{ "uint16_t", "u16" },
        .{ "uint32_t", "u32" },
        .{ "uint64_t", "u64" },
        .{ "intmax_t", "i64" },
        .{ "uintmax_t", "u64" },
    };
    for p in pairs {
        if (p[0] == n) return p[1];
    }
    return null;
}

// 字符串常量写成 basalt 的字面量；有不好写的字节时给空（不翻这个宏）
pub fn string_lit(a: mem.Allocator, s: []const u8) ?[]const u8 {
    var out = List(u8).init(a);
    out.push('"');
    for ch in s {
        if (ch == '"' or ch == '\\') {
            out.push('\\');
            out.push(ch);
        } else if (ch == '\n') {
            out.append_slice("\\n");
        } else if (ch == '\t') {
            out.append_slice("\\t");
        } else if (ch >= 0x20 and ch < 0x7f) {
            out.push(ch);
        } else {
            return null;
        }
    }
    out.push('"');
    return out.to_owned_slice();
}

// C 的字符串字面量的源码（"a\n" "b"：相邻的拼起来）→ 内容；带 L / u / U 前缀的（宽字符）和解不了的转义给空
pub fn c_string(a: mem.Allocator, src: []const u8) ?[]const u8 {
    var out = List(u8).init(a);
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
            i += 1;
            continue;
        }
        if (src[i..].starts_with("u8\"")) i += 2;
        if (src[i] != '"') return null;
        i += 1;
        while (i < src.len and src[i] != '"') {
            if (src[i] != '\\') {
                out.push(src[i]);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= src.len) return null;
            const e = src[i];
            i += 1;
            switch (e) {
                'n' => out.push('\n'),
                't' => out.push('\t'),
                'r' => out.push('\r'),
                '0', '1', '2', '3', '4', '5', '6', '7' => { // 八进制，最多三位
                    var v: u32 = e - '0';
                    var k: u32 = 1;
                    while (k < 3 and i < src.len and src[i] >= '0' and src[i] <= '7') : (k += 1) {
                        v = v * 8 + (src[i] - '0');
                        i += 1;
                    }
                    if (v > 255) return null;
                    out.push(v as u8);
                },
                'x' => {
                    var v: u32 = 0;
                    var n: u32 = 0;
                    while (i < src.len) : (n += 1) {
                        const h = src[i];
                        const d = (ascii.hex_value(h) ?? break) as u32;
                        v = v * 16 + d;
                        i += 1;
                    }
                    if (n == 0 or v > 255) return null;
                    out.push(v as u8);
                },
                '\\', '"', '\'', '?' => out.push(e),
                'a' => out.push(7),
                'b' => out.push(8),
                'f' => out.push(12),
                'v' => out.push(11),
                else => return null,
            }
        }
        if (i >= src.len) return null;
        i += 1; // 收尾的 "
    }
    return out.to_owned_slice();
}

// 结构体的一个字段：basalt 里的名字、类型（翻不了是空）
const RecField = struct { cur: Cursor, at: i64, name: []const u8, ty: []const u8, hidden: bool = false }; // hidden：C 里没名字的成员
const Member = struct { cur: Cursor, at: i64 }; // 在最外面那个结构体的第几位
const va_lists = [_][]const u8{ "va_list", "__builtin_va_list", "__gnuc_va_list" };
const wide_chars = [_][]const u8{ "wchar_t", "char16_t" };

// 函数的一个参数；by_ptr：经 C 包装按指针传（by_value_unsafe）
const Param = struct { name: []const u8, ty: []const u8, by_ptr: bool, cty: CType };

// 紧跟在字符串 s 后面的参数 n 是不是它的长度：整数，名字就叫长度（len、n、sz），或者是 s 的名字加上 len / size
fn says_length(s: []const u8, n: *const Param) bool {
    if (!(n.ty in .{ "usize", "isize", "u32", "i32", "u64", "i64" })) return false;
    for x in [_][]const u8{ "len", "length", "n", "l", "sz", "size", "nbyte", "nbytes", "slen" } {
        if (n.name.eql_ignore_case(x)) return true;
    }
    if (n.name.len <= s.len or !n.name[0..s.len].eql_ignore_case(s)) return false;
    const rest = n.name[s.len..].trim_start("_");
    return rest.eql_ignore_case("len") or rest.eql_ignore_case("length") or rest.eql_ignore_case("size");
}

// 一趟翻译：声明 → basalt 的源码（每条一行或几行，模块级的声明和顺序无关）
const Tr = struct {
    @arena a: mem.Allocator,
    api: *const clang.Api,
    s: Setup,
    own: ModuleFiles = .{ .headers = &.{}, .dirs = &.{} }, // 哪些文件里的声明要翻
    out: RawList(u8) = .{},
    wrappers: RawList(u8) = .{},
    extern_fns: RawList(u8) = .{}, // 字段读写、按指针转交的 C 包装的声明（不 pub）
    skipped: RawList([]const u8) = .{},
    pointers: RawList(struct { name: []const u8, ty: []const u8, bare: []const u8 }) = .{}, // 值是指针的宏：第三趟求地址；ty 是写的名字（HANDLE）、bare 是展开的
    outside: RawList(Outside) = .{}, // 在模块没写的头文件里的名字
    used: Set([]const u8) = .{},
    called: Set([]const u8) = .{}, // 模块里的函数在这边的名字：和标签（struct stat）撞上时函数用它，标签叫 struct_stat
    keys: HashMap(usize, u64) = .{}, // 声明的指针 → 它是谁（key）
    records: HashMap(u64, []const u8) = .{},
    typedefs: HashMap(u64, []const u8) = .{}, // 空的：翻的过程中又用到自己，或者翻不了
    enums: HashMap(u64, []const u8) = .{},
    anon_names: HashMap(u64, []const u8) = .{}, // 匿名的结构体 / 枚举 → 给它起名的 typedef
    seen: Set(u64) = .{}, // 翻过的函数、变量
    blobs: Set(u64) = .{}, // 翻成一块的结构体 / 联合
    typed: Set([]const u8) = .{}, // 写成了 static inline 函数的宏
    untyped: HashMap([]const u8, []const u8) = .{}, // 写不成的：为什么
    canonical: bool = false, // ctype 写规范的类型
    aliases: HashMap([]const u8, []const u8) = .{}, // 体只是一个名字的宏 → 那个名字
    functions: HashMap([]const u8, []const u8) = .{}, // 翻过来的 C 函数 → 这边叫什么
    texts: HashMap([]const u8, []const u8) = .{}, // 头文件的内容（取宏的体）
    anon: u32 = 0,
    places: HashMap(u64, Place) = .{}, // 没有名字的结构体、联合：写在哪个字段上

    // ctype：C 里怎么写它；stem：外面的名字_字段名
    const Place = struct { ctype: []const u8, stem: []const u8 };

    fn emit(self: *Tr, text: []const u8) void {
        self.out.append_slice(self.a, text);
        self.out.push(self.a, '\n');
    }

    fn skip(self: *Tr, name: []const u8, why: []const u8) void {
        self.skipped.push(self.a, fmt.alloc_print(self.a, $"{name}: {why}"));
    }

    // 名字只能用一次：用过了给 false
    fn claim(self: *Tr, n: []const u8) bool {
        return self.used.put(self.a, n);
    }

    fn spelling(self: *Tr, cur: Cursor) []const u8 {
        return self.api.take(self.a, self.api.get_cursor_spelling(cur));
    }

    fn type_spelling(self: *Tr, t: CType) []const u8 {
        return self.api.take(self.a, self.api.get_type_spelling(t));
    }

    // 声明的身份：规范的那个声明（同一个结构体的前置声明和定义是一个）
    // 宏的那份是把头文件接上写好的函数、常量另读的一遍（made_functions），同一个声明在两遍里指针不同：认 clang 给它的名字（USR）。
    // 以前认指针，HKEY_CURRENT_USER 的类型是 struct_HKEY__，和 HKEY 成了两种，开机键传不进 RegOpenKeyExW（2027-01-01）
    fn key(self: *Tr, cur: Cursor) u64 {
        const cc = self.api.get_canonical_cursor(cur);
        const at = #int_from_ptr(cc.data[0] ?? return 0);
        if (self.keys.get(at)) |k| return k;
        const usr = self.api.take(self.a, self.api.get_cursor_usr(cc));
        const k = if (usr.len == 0) at as u64 else hash.rapidhash(usr, 0);
        self.keys.put(self.a, at, k);
        return k;
    }

    // 没有名字的结构体 / 联合 / 枚举（嵌在别处、也没有 typedef 给它起名）：libclang 的拼写是空的或者 "(unnamed …)" 这样的；
    // typedef struct { … } X; 的拼写就是 X（clang_Cursor_isAnonymous 只认嵌在结构体里的匿名成员）
    fn unnamed(self: *Tr, cur: Cursor) bool {
        const sp = self.spelling(cur);
        return sp.len == 0 or sp.index_of("(") != null;
    }

    // 名字真是标签：typedef struct { … } X; 里的 X 不是，写 struct X 是另一个没有内容的结构体
    fn tagged(self: *Tr, cur: Cursor) bool {
        const usr = self.api.take(self.a, self.api.get_cursor_usr(cur));
        for w in [_][]const u8{ "@SA@", "@UA@", "@EA@" } { if (usr.contains(w)) return false; }
        return true;
    }

    fn is_null(self: *Tr, cur: Cursor) bool {
        return self.api.cursor_is_null(cur) != 0;
    }

    pub fn in_module(self: *Tr, cur: Cursor) bool {
        var f: ?*anyopaque = null;
        self.api.get_expansion_location(self.api.get_cursor_location(cur), &f, null, null, null);
        if (f == null) return false;
        const file = slashes(self.a, self.api.take(self.a, self.api.get_file_name(f)));
        return self.own.has(file);
    }

    // basalt 这边的名字：去掉 strip_prefix（剩下的不是合法的名字时不去），撞上关键字时加 _
    fn name_of(self: *Tr, cn: []const u8) []const u8 {
        var n = cn;
        for p in self.s.strip_prefix {
            if (cn.starts_with(p) and cn.len > p.len and !(cn[p.len] >= '0' and cn[p.len] <= '9')) {
                n = cn[p.len..];
                break;
            }
        }
        if (reserved(n)) return fmt.alloc_print(self.a, $"{n}_");
        return n;
    }

    // C 的名字 cn 在这边叫什么，占下来：去掉前缀的；去了以后撞上别的就用原来的全名（lua_error 是 error_、luaL_error 照旧叫 luaL_error）。
    // 两个都占了是 null
    fn own_name(self: *Tr, cn: []const u8) ?[]const u8 {
        const n = self.name_of(cn);
        if (self.claim(n)) return n;
        return if (n != cn and !reserved(cn) and self.claim(cn)) cn else null;
    }

    // typedef struct { … } Foo; 这类：匿名的结构体 / 枚举先记下给它起名的 typedef
    fn scan_typedef_names(self: *Tr, decls: []const Cursor) void {
        for d in decls {
            if (d.kind == K.linkage_spec) {
                self.scan_typedef_names(children(self.a, self.api, d));
                continue;
            }
            if (d.kind == K.function_decl and self.in_module(d))
                _ = self.called.put(self.a, self.name_of(self.spelling(d)));
            if (d.kind != K.typedef_decl) continue;
            const u = self.api.get_canonical_type(self.api.get_typedef_decl_underlying_type(d));
            if (u.kind != T.record and u.kind != T.enum_) continue;
            const decl = self.api.get_type_declaration(u);
            if (!self.unnamed(decl)) continue;
            const k = self.key(decl);
            if (!self.anon_names.contains(k)) self.anon_names.put(self.a, k, self.spelling(d));
        }
    }

    // C 的类型 → basalt 的写法；翻不了给空、why 说原因
    fn ty(self: *Tr, t: CType, why: *[]const u8) ?[]const u8 {
        const api = self.api;
        const a = self.a;
        switch (t.kind) {
            T.invalid => {
                why.* = "unknown type";
                return null;
            },
            T.typedef => {
                const td = api.get_type_declaration(t);
                const n = self.spelling(td);
                if (known_typedef(n)) |k| return k;
                if (n in va_lists) {
                    why.* = "va_list can't be passed from basalt";
                    return null;
                }
                if (self.in_module(td)) {
                    const r = self.typedef_decl(td);
                    if (r.len != 0) return r;
                }
                return self.ty(api.get_typedef_decl_underlying_type(td), why);
            },
            T.void_ => return "void",
            T.bool_ => return "bool",
            T.char_s, T.char_u, T.uchar => return "u8",
            T.schar => return "i8",
            T.float => return "f32",
            T.double => return "f64",
            // x86-64 的 16 字节是 x87 的 80 位、aarch64 的是 IEEE 四精度；8 字节（MSVC、Windows 的 arm64）和 double 一样
            T.long_double => return if (api.type_get_size_of(t) != 16) "f64"
                else if (self.s.triple.starts_with("x86_64")) "f80"
                else "f128",
            T.float128 => return "f128",
            T.float16 => return "f16",
            T.bfloat16 => return "bf16",
            T.ushort, T.uint, T.ulong, T.ulonglong, T.uint128, T.char16, T.char32 => return fmt.alloc_print(
                a, $"u{api.type_get_size_of(t) * 8}"
            ),
            T.short, T.int, T.long, T.longlong, T.int128 => return fmt.alloc_print(
                a, $"i{api.type_get_size_of(t) * 8}"
            ),
            T.wchar => return fmt.alloc_print(
                a, $"{if (self.s.triple.index_of("windows") != null) "u" else "i"}{api.type_get_size_of(t) * 8}"
            ),
            T.pointer => {
                const pe = api.get_pointee_type(t);
                const vq = api.is_volatile_qualified_type(pe) != 0; // volatile T * → *volatile T（syntax.md 第 19.3 节）
                const cq = if (api.is_const_qualified_type(pe) != 0) (if (vq) "const volatile " else "const ")
                    else if (vq) "volatile "
                    else "";
                const pc = api.get_canonical_type(pe);
                // FormatMessageW(…, va_list *Arguments)：多半给 null，不能因为它整个函数都用不了
                if (self.alias_of(pe, &va_lists)) return fmt.alloc_print(a, $"?*{cq}anyopaque");
                if (pc.kind == T.void_) return fmt.alloc_print(a, $"?*{cq}anyopaque");
                if (pc.kind == T.char_s or pc.kind == T.char_u or pc.kind == T.schar or pc.kind == T.uchar) {
                    // const char * 是 C 的字符串（以 0 结尾）；不带 const 的和 signed / unsigned char 的多半是缓冲区
                    const plain = pc.kind == T.char_s or pc.kind == T.char_u;
                    return fmt.alloc_print(a, $"{if (plain and cq.len != 0) "?[*:0]" else "?[*]"}{cq}u8");
                }
                if (pc.kind == T.function_proto) return self.fn_ptr(pe, why); // 照写的（不展开 typedef）：参数里的 size_t 是 usize
                if (pc.kind == T.function_no_proto) {
                    why.* = "a function pointer without a prototype";
                    return null;
                }
                const e = self.ty(pe, why) ?? return null;
                // 宽字符的同 char：const wchar_t * 是以 0 结尾的一串，不带 const 的多半是缓冲区
                if (self.wide(pe)) return fmt.alloc_print(a, $"{if (cq.len != 0) "?[*:0]" else "?[*]"}{cq}{e}");
                return fmt.alloc_print(a, $"?*{cq}{e}");
            },
            T.constant_array => {
                const e = self.ty(api.get_array_element_type(t), why) ?? return null;
                return fmt.alloc_print(a, $"[{api.get_array_size(t)}]{e}");
            },
            T.incomplete_array => {
                const e = self.ty(api.get_array_element_type(t), why) ?? return null;
                return fmt.alloc_print(a, $"?[*]{e}");
            },
            T.record => return self.record(api.get_type_declaration(t)),
            T.enum_ => {
                const ed = api.get_type_declaration(t);
                if (self.in_module(ed)) {
                    const n = self.enum_decl(ed, "");
                    if (n.len != 0) return n;
                }
                return self.ty(api.get_enum_decl_integer_type(ed), why);
            },
            T.elaborated => return self.ty(api.type_get_named_type(t), why),
            T.attributed, T.btf_tag_attributed => return self.ty(api.type_get_modified_type(t), why),
            else => {},
        }
        const cn = api.get_canonical_type(t); // 括号、typeof 这类外壳
        if (cn.kind != t.kind) return self.ty(cn, why);
        if (t.kind == T.unexposed and self.type_spelling(t) == "__bf16") return "bf16"; // libclang 23 不给 __bf16 它自己的种类（CXType_BFloat16）
        why.* = fmt.alloc_print(a, $"C type '{self.type_spelling(t)}' has no basalt type");
        return null;
    }

    // 是不是 wchar_t、char16_t：C 里它们是短整数的别名，只有名字说得清
    fn wide(self: *Tr, t: CType) bool {
        return t.kind == T.wchar or t.kind == T.char16 or self.alias_of(t, &wide_chars);
    }

    // 叫不叫这几个名字（隔着几层 typedef 也算）
    fn alias_of(self: *Tr, t0: CType, names: []const []const u8) bool {
        var t = t0;
        for _ in [0..8) {
            if (t.kind == T.elaborated) { t = self.api.type_get_named_type(t); continue; }
            if (t.kind != T.typedef) return false;
            const d = self.api.get_type_declaration(t);
            if (names.contains(self.spelling(d))) return true;
            t = self.api.get_typedef_decl_underlying_type(d);
        }
        return false;
    }

    // 参数的类型：写成数组的（float m[16]）在 C 里就是指针；libclang 给的是写的那个类型
    fn arg_ty(self: *Tr, t: CType, why: *[]const u8) ?[]const u8 {
        const own = self.api.get_canonical_type(t);
        if (own.kind != T.constant_array and own.kind != T.incomplete_array) return self.ty(t, why);
        const e = self.api.get_array_element_type(own);
        const is_const = self.api.is_const_qualified_type(e) != 0;
        return fmt.alloc_print(self.a, $"?[*]{if (is_const) "const " else ""}{self.ty(e, why) ?? return null}");
    }

    fn fn_ptr(self: *Tr, fp: CType, why: *[]const u8) ?[]const u8 {
        const api = self.api;
        var s = List(u8).init(self.a);
        s.append_slice("?*fn (");
        const n = api.get_num_arg_types(fp);
        for i in [0..non_neg(n)) {
            const p = self.arg_ty(api.get_arg_type(fp, i as u32), why) ?? return null;
            if (i != 0) s.append_slice(", ");
            s.append_slice(p);
        }
        if (api.is_function_type_variadic(fp) != 0) s.append_slice(if (n <= 0) "..." else ", ...");
        const r = self.ty(api.get_result_type(fp), why) ?? return null;
        s.append_slice(fmt.alloc_print(self.a, $") {r}"));
        return s.to_owned_slice();
    }

    // 结构体 / 联合：第一次用到时定义，给出它在 basalt 里的名字
    fn record(self: *Tr, rd0: Cursor) []const u8 {
        const api = self.api;
        const a = self.a;
        const k = self.key(rd0);
        if (self.records.get(k)) |n| return n;
        var rd = rd0;
        const def = api.get_cursor_definition(rd0);
        const has_def = !self.is_null(def);
        if (has_def) rd = def;
        const is_union = rd.kind == K.union_decl;
        const anonymous = self.unnamed(rd);
        const cname = if (anonymous) (self.anon_names.get(k) ?? "") else self.spelling(rd);
        const place = self.places.get(k); // 没有名字、写在哪个结构体的哪个字段上
        var name: []const u8 = undefined;
        if (cname.len != 0) {
            name = self.name_of(cname);
        } else if (place) |x| {
            name = self.name_of(x.stem);
        } else {
            self.anon += 1;
            name = fmt.alloc_print(a, $"anon_{self.anon}");
        }
        if (self.called.contains(name) or !self.claim(name)) { // C 里标签和普通的名字是两个名字空间（struct stat 和 stat()）
            name = fmt.alloc_print(a, $"{if (is_union) "union_" else "struct_"}{name}");
            while (!self.claim(name)) name = fmt.alloc_print(a, $"{name}_");
        }
        self.records.put(a, k, name); // 先登记：字段里的指针指回它自己
        if (!has_def) {
            self.emit(fmt.alloc_print(a, $"pub const {name} = struct {{}};")); // 只有前置声明：只当指针用
            return name;
        }
        const rt = api.get_cursor_type(rd);
        // C 包装里的类型照 clang 的拼写（struct geo_tight、typedef 起名的就是名字）；没有名字的经它外面的字段写（__typeof__(((thing *)0)->data)）
        const ts = self.type_spelling(rt);
        const ctype = if (ts.index_of("(") == null) ts else if (cname.len != 0) cname
            else if (place) |x| x.ctype else "";
        const stem = if (cname.len != 0) cname else if (place) |x| x.stem else name;
        const size = #max(0, api.type_get_size_of(rt)) as u64;
        const align = #max(1, api.type_get_align_of(rt)) as u64;
        var kids = Kids{ .a };
        _ = api.type_visit_fields(rt, on_field, &kids as ?*anyopaque);
        var fields: RawList(RecField) = .{};
        defer fields.deinit(a);
        var why: []const u8 = "";
        var natural = !is_union;
        var at: u64 = 0;
        var max_align: u64 = 1;
        var nameless: usize = 0;
        var members: RawList(Member) = .{};
        defer members.deinit(a);
        self.spread_members(kids.list.items, 0, &members);
        for m in members.items {
            const f = m.cur;
            var fname = self.spelling(f);
            const hidden = fname.len == 0 or fname.contains("("); // 匿名的成员：libclang 的拼写是空的，或者 "union (unnamed at …)"
            if (hidden) {
                fname = if (api.cursor_is_bit_field(f) != 0) "" else fmt.alloc_print(a, $"_u{nameless}"); // int : 3; 是占位的
                nameless += 1;
            }
            if (reserved(fname)) fname = fmt.alloc_print(a, $"{fname}_");
            self.note_place(f, hidden, ctype, stem);
            const ft = if (fname.len == 0) "" else (self.ty(api.get_cursor_type(f), &why) ?? "");
            fields.push(a, .{ .cur = f, .at = m.at, .name = fname, .ty = ft, .hidden });
            if (!natural) continue;
            if (api.cursor_is_bit_field(f) != 0 or ft.len == 0) {
                natural = false;
                continue;
            }
            const fty = api.get_cursor_type(f);
            const fa = #max(1, api.type_get_align_of(fty)) as u64;
            const fs = #max(0, api.type_get_size_of(fty)) as u64; // 末尾不写长度的数组（BYTE data[]）是负的：不占地方
            at = num.next_multiple_of(at, fa);
            if ((at * 8) as i64 != m.at) natural = false;
            at += fs;
            max_align = #max(max_align, fa);
        }
        at = num.next_multiple_of(at, max_align);
        if (natural and (at != size or max_align != align)) natural = false;
        if (natural) {
            var body = List(u8).init(a);
            defer body.deinit();
            var methods: Set([]const u8) = .{};
            defer methods.deinit(a);
            var more = List(u8).init(a);
            var out_of_reach = List(u8).init(a);
            for f, i in fields.items, [0..) {
                body.append_slice(fmt.alloc_print(a, $"{if (i == 0) " " else ", "}{f.name}: {f.ty}"));
                if (!f.hidden) { methods.put(a, f.name); continue; }
                body.append_slice(fmt.alloc_print(a, $" = #zero({f.ty})")); // 不写也行：.{ .kind = 1 }
            }
            for f in fields.items { // 匿名成员里的字段，C 里直接在外面取
                if (f.hidden)
                    self.inner_access(
                        f.cur, name, ctype, stem, f.at, &more, &methods, &out_of_reach
                    );
            }
            if (more.items.len != 0) body.push(',');
            body.append_slice(more.items);
            if (body.items.len != 0) body.push(if (more.items.len != 0) '\n' else ' ');
            self.emit(fmt.alloc_print(a, $"pub const {name} = struct {{{body.items}}};"));
            return name;
        }
        // 布局不自然的（packed、aligned、位域、联合）：大小、对齐都对的一块，字段经 C 包装读写（x() / set_x(v)）：偏移、位域由 clang 算，
        // 这边不重新推布局；按值进出 C 函数时也经 C 包装（by_value_unsafe）
        self.blobs.put(a, k);
        const unit = if (align >= 16) "u128"
            else if (align >= 8) "u64"
            else if (align >= 4) "u32"
            else if (align >= 2) "u16"
            else "u8";
        const ua: u64 = if (align >= 16) 16 else if (align >= 8) 8 else if (align >= 4) 4 else if (align >= 2) 2 else 1;
        var body = List(u8).init(a);
        defer body.deinit();
        body.append_slice(fmt.alloc_print(a, $" _opaque: [{size / ua}]{unit} = #zero([{size / ua}]{unit}),")); // 能写 .{}
        var not_reachable = List(u8).init(a);
        defer not_reachable.deinit();
        var methods: Set([]const u8) = .{};
        defer methods.deinit(a);
        for f in fields.items {
            if (f.hidden)
                self.inner_access(
                    f.cur, name, ctype, stem, f.at, &body, &methods, &not_reachable
                )
            else self.access(
                f.cur, f.name, f.ty, name, ctype, stem, f.at, &body, &methods,
                &not_reachable
            );
        }
        const what = if (is_union) "a union" else "its layout isn't the plain C one (packed, aligned or bit fields)";
        const rest = if (not_reachable.items.len == 0) ""
            else fmt.alloc_print(a, $"; not accessible: {not_reachable.items}");
        const close = if (body.items[^1] == ',') " };" else "\n};";
        self.emit(fmt.alloc_print(
            a,
            $"pub const {name} = struct {{{body.items}{close} // {what}: fields are read and written through C (x() / set_x(v)){rest}"
        ));
        return name;
    }

    // 匿名的结构体成员（struct { DWORD cbSize; RECT rcMonitor; };）里的字段就当外面的：C 里本来就直接在外面取。摊开以后对不上
    // 位置的（里面自己有补齐），natural 那里看得出来，照旧整个当一块。联合不摊
    fn spread_members(self: *Tr, fields: []const Cursor, base: i64, out: *RawList(Member)) void {
        const api = self.api;
        for f in fields {
            const at = base + api.cursor_get_offset_of_field(f);
            const name = self.spelling(f);
            const t = api.get_canonical_type(api.get_cursor_type(f));
            const nameless = (name.len == 0 or name.contains("(")) and api.cursor_is_bit_field(f) == 0;
            if (nameless and t.kind == T.record and api.get_type_declaration(t).kind == K.struct_decl) {
                var kids = Kids{ .a = self.a };
                _ = api.type_visit_fields(t, on_field, &kids as ?*anyopaque);
                self.spread_members(kids.list.items, at, out);
            } else out.push(self.a, .{ .cur = f, .at });
        }
    }

    // 字段 f 的类型是没有名字的结构体、联合（数组、指针的元素也算）：记下在 C 里怎么写它、这边叫什么
    fn note_place(self: *Tr, f: Cursor, hidden: bool, ctype: []const u8, stem: []const u8) void {
        const api = self.api;
        const a = self.a;
        if (ctype.len == 0 or hidden) return; // 匿名的成员写不出它的类型：它的字段都在外面取（inner_access）
        var t = api.get_canonical_type(api.get_cursor_type(f));
        const field = self.spelling(f);
        var at = fmt.alloc_print(a, $"(({ctype} *)0)->{field}");
        while (true) {
            if (t.kind == T.constant_array or t.kind == T.incomplete_array) {
                t = api.get_canonical_type(api.get_array_element_type(t));
                at = fmt.alloc_print(a, $"({at})[0]");
            } else if (t.kind == T.pointer) {
                t = api.get_canonical_type(api.get_pointee_type(t));
                at = fmt.alloc_print(a, $"*({at})");
            } else break;
        }
        if (t.kind != T.record) return;
        const d = api.get_type_declaration(t);
        const k = self.key(d);
        if (!self.unnamed(d) or self.anon_names.contains(k) or self.places.contains(k)) return;
        self.places.put(a, k, .{
            .ctype = fmt.alloc_print(a, $"__typeof__({at})"),
            .stem = fmt.alloc_print(a, $"{stem}_{field}")
        });
    }

    // 匿名的成员 m 里的字段：C 里直接在外面那个结构体上取（x->c）；里面还套着匿名的接着往里
    fn inner_access(
        self: *Tr, m: Cursor, name: []const u8, ctype: []const u8, stem: []const u8, base: i64, body: *List(u8),
        methods: *Set([]const u8), out_of_reach: *List(u8)
    ) void {
        const api = self.api;
        const a = self.a;
        var kids = Kids{ .a };
        _ = api.type_visit_fields(api.get_canonical_type(api.get_cursor_type(m)), on_field, &kids as ?*anyopaque);
        for f in kids.list.items {
            const at = base + api.cursor_get_offset_of_field(f);
            var fname = self.spelling(f);
            if (fname.len == 0 or fname.contains("(")) {
                if (api.cursor_is_bit_field(f) == 0)
                    self.inner_access(f, name, ctype, stem, at, body, methods, out_of_reach);
                continue;
            }
            if (reserved(fname)) fname = fmt.alloc_print(a, $"{fname}_");
            self.note_place(f, false, ctype, stem);
            var why: []const u8 = "";
            const ft = self.ty(api.get_cursor_type(f), &why) ?? "";
            self.access(f, fname, ft, name, ctype, stem, at, body, methods, out_of_reach);
        }
    }

    // 一个字段的读写写成外面那个类型上的方法：数经 C 包装 x() / set_x(v)（位域、对不齐的由 clang 算）；
    // 数组、结构体给指着它的指针（按值传过来的话，布局对不上的类型调用约定会不一样）
    fn access(
        self: *Tr, f: Cursor, fname: []const u8, ft: []const u8, name: []const u8, ctype: []const u8, stem: []const u8,
        bits: i64, body: *List(u8), methods: *Set([]const u8), out_of_reach: *List(u8)
    ) void {
        const api = self.api;
        const a = self.a;
        const fty = api.get_cursor_type(f);
        const kind = api.get_canonical_type(fty).kind;
        const whole = kind == T.record or kind == T.constant_array;
        const taken = !methods.put(a, fname) or !methods.put(a, fmt.alloc_print(a, $"set_{fname}"));
        const fts = self.type_spelling(fty); // 字段声明的类型（位域不能 typeof 成员本身）
        if (ft.len == 0 or taken or bits < 0 or kind == T.incomplete_array
                or (!whole and (ctype.len == 0 or fts.contains("(unnamed") or fts.contains("(anonymous")))) {
            if (out_of_reach.items.len != 0) out_of_reach.append_slice(", ");
            out_of_reach.append_slice(fname);
            return;
        }
        if (whole) {
            body.append_slice(fmt.alloc_print(
                a,
                $"\n    pub fn {fname}(self: *{name}) *{ft} {{ return (self as *anyopaque as [*]u8 + {bits / 8}) as *{ft}; }}"
            ));
            if (api.is_const_qualified_type(fty) == 0) body.append_slice(fmt.alloc_print(
                a, $"\n    pub fn set_{fname}(self: *{name}, v: {ft}) void {{ self.{fname}().* = v; }}"
            ));
            return;
        }
        const cfield = self.spelling(f);
        const get = fmt.alloc_print(a, $"__bs_get_{stem}_{cfield}");
        const set = fmt.alloc_print(a, $"__bs_set_{stem}_{cfield}");
        const ftc = fmt.alloc_print(a, $"__typeof__({fts})");
        self.wrappers.append_slice(
            a, fmt.alloc_print(a, $"__attribute__((weak)) {ftc} {get}(const {ctype} *p) {{ return p->{cfield}; }}\n")
        );
        body.append_slice(fmt.alloc_print(
            a, $"\n    pub fn {fname}(self: *const {name}) {ft} {{ return {get}(self); }}"
        ));
        self.extern_fns.append_slice(a, fmt.alloc_print(a, $"extern fn {get}(p: *const {name}) {ft};\n"));
        if (api.is_const_qualified_type(fty) != 0) return;
        self.wrappers.append_slice(
            a, fmt.alloc_print(a, $"__attribute__((weak)) void {set}({ctype} *p, {ftc} v) {{ p->{cfield} = v; }}\n")
        );
        body.append_slice(fmt.alloc_print(
            a, $"\n    pub fn set_{fname}(self: *{name}, v: {ft}) void {{ {set}(self, v); }}"
        ));
        self.extern_fns.append_slice(a, fmt.alloc_print(a, $"extern fn {set}(p: *{name}, v: {ft}) void;\n"));
    }

    // typedef：结构体 / 枚举没有自己名字时它们就用这个名字；别的是类型的别名。给出 basalt 里的名字（翻不了给空）
    fn typedef_decl(self: *Tr, td: Cursor) []const u8 {
        const api = self.api;
        const a = self.a;
        const k = self.key(td);
        if (self.typedefs.get(k)) |n| return n;
        self.typedefs.put(a, k, ""); // 翻的过程中又用到自己：先当翻不了
        const cn = self.spelling(td);
        const u = api.get_typedef_decl_underlying_type(td);
        const ut = api.get_canonical_type(u);
        const name = self.name_of(cn);
        if (ut.kind == T.record) { // typedef struct { … } Foo; / typedef struct Foo Foo;
            const r = self.record(api.get_type_declaration(ut));
            if (r == name) {
                self.typedefs.put(a, k, name);
                return name;
            }
        }
        if (ut.kind == T.enum_) {
            const ed = api.get_type_declaration(ut);
            if (self.unnamed(ed) and self.in_module(ed)) {
                const e = self.enum_decl(ed, cn);
                if (e.len != 0) {
                    self.typedefs.put(a, k, e);
                    return e;
                }
            }
        }
        if (ut.kind == T.function_proto or ut.kind == T.function_no_proto) { // typedef int cb(int);：只有指向它的指针有用
            self.skip(cn, "a function type (its pointers are translated where they're used)");
            return "";
        }
        var why: []const u8 = "";
        const t = self.ty(u, &why);
        if (t == null) {
            self.skip(cn, why);
            return "";
        }
        if (t == name) {
            self.typedefs.put(a, k, name);
            return name;
        }
        if (!self.claim(name)) {
            self.skip(cn, fmt.alloc_print(a, $"the name '{name}' is taken"));
            return "";
        }
        self.emit(fmt.alloc_print(a, $"pub const {name} = {t};"));
        self.typedefs.put(a, k, name);
        return name;
    }

    // 枚举：类型是整数的别名，常量是同名的编译期常量；给出类型的名字（匿名的给底下的整数类型）
    fn enum_decl(self: *Tr, ed0: Cursor, named: []const u8) []const u8 {
        const api = self.api;
        const a = self.a;
        var ed = ed0;
        const def = api.get_cursor_definition(ed0);
        if (!self.is_null(def)) ed = def;
        const k = self.key(ed);
        if (self.enums.get(k)) |n| return n;
        var why: []const u8 = "";
        const it = self.ty(api.get_enum_decl_integer_type(ed), &why) ?? "i32";
        const cname = if (named.len != 0) named else if (self.unnamed(ed)) "" else self.spelling(ed);
        var name = it;
        if (cname.len != 0) {
            name = self.name_of(cname);
            if (!self.claim(name)) name = fmt.alloc_print(a, $"enum_{name}");
            _ = self.claim(name);
            self.emit(fmt.alloc_print(a, $"pub const {name} = {it};"));
        }
        self.enums.put(a, k, name);
        for cc in children(a, api, ed) {
            if (cc.kind != K.enum_constant_decl) continue;
            const ccn = self.spelling(cc);
            const n = self.own_name(ccn) ?? {
                self.skip(ccn, fmt.alloc_print(a, $"the name '{self.name_of(ccn)}' is taken"));
                continue;
            };
            const v = if (it.starts_with("u")) fmt.alloc_print(a, $"{api.get_enum_constant_decl_unsigned_value(cc)}")
                else fmt.alloc_print(a, $"{api.get_enum_constant_decl_value(cc)}");
            self.emit(fmt.alloc_print(a, $"pub const {n}: {name} = {v};"));
        }
        return name;
    }

    // 按值传时调用约定照我们这边的翻译算会不对的类型：翻成一块的结构体 / 联合，和含着它们的
    fn by_value_unsafe(self: *Tr, t0: CType) bool {
        const api = self.api;
        const t = api.get_canonical_type(t0);
        if (t.kind == T.constant_array) return self.by_value_unsafe(api.get_array_element_type(t));
        if (t.kind != T.record) return false;
        const def = api.get_cursor_definition(api.get_type_declaration(t));
        if (self.is_null(def)) return false;
        if (self.blobs.contains(self.key(def))) return true;
        var kids = Kids{ .a = self.a };
        _ = api.type_visit_fields(t, on_field, &kids as ?*anyopaque);
        for f in kids.list.items {
            if (self.by_value_unsafe(api.get_cursor_type(f))) return true;
        }
        return false;
    }

    // C 包装里的类型：clang 给的拼写放进 __typeof__（函数指针、数组也成立）
    fn ctype(self: *Tr, t: CType) []const u8 {
        return fmt.alloc_print(
            self.a, $"__typeof__({self.type_spelling(if (self.canonical) self.api.get_canonical_type(t) else t)})"
        );
    }

    // d 所在的文件的内容，at 是它在里面的位置
    fn text_of(self: *Tr, d: Cursor, at: *usize) []const u8 {
        var f: ?*anyopaque = null;
        var offset: u32 = 0;
        self.api.get_expansion_location(self.api.get_cursor_location(d), &f, null, null, &offset);
        at.* = offset;
        const path = self.api.take(self.a, self.api.get_file_name(f));
        if (!self.texts.contains(path))
            self.texts.put(self.a, path, io.read_file(io.blocking(), self.a, path) catch "");
        return self.texts.get(path).!;
    }

    // 模块的函数式的宏写成 C 的 static inline 函数（cmacro.bsl）；没有是空的
    fn macro_functions(
        self: *Tr, idx: ?*anyopaque, args: []const [*:0]const u8, includes: []const u8, top: []const Cursor
    ) []const u8 {
        const api = self.api;
        const a = self.a;
        var macros = List(cmacro.Macro).init(a);
        var tags = List([2][]const u8).init(a);
        for d in top {
            if (d.kind in .{ K.struct_decl, K.union_decl, K.enum_decl } and !self.unnamed(d) and self.tagged(d)) {
                const word = if (d.kind == K.struct_decl) "struct" else if (d.kind == K.union_decl) "union" else "enum";
                tags.push(.{ word, self.spelling(d) });
            }
            if (d.kind != K.macro_definition or api.cursor_is_macro_function_like(d) == 0) continue;
            if (api.cursor_is_macro_builtin(d) != 0 or !self.in_module(d)) continue;
            const n = self.spelling(d);
            if (n.starts_with("__")) continue;
            var at: usize = 0;
            const text = self.text_of(d, &at);
            var why: []const u8 = "";
            if (cmacro.read(a, text, at, n, &why)) |m| macros.push(m) else self.untyped.put(a, n, why);
        }
        if (macros.items.len == 0) return "";
        self.known_structs(top, macros.items);
        // 同样的参数当 C++ 读
        var cxx = List([*:0]const u8).init(a);
        for x, i in args, [0..) {
            const w = c.span(x);
            cxx.push(if (w == "-std=gnu23") "-std=gnu++23"
                else if (w == "c" and i != 0 and c.span(args[i - 1]) == "-x") "c++"
                else x);
        }
        for x in [_][*:0]const u8{ "-nostdinc++", "-w", "-ferror-limit=0" } { cxx.push(x); }
        var bad: Set(u32) = .{};
        defer bad.deinit(a);
        var ignored: ?[]const u8 = null;
        const text = cmacro.probes(a, includes, macros.items);
        const tu = parse(
            a, api, idx, cxx.items, "basalt-c-probe.cpp", text, clang.tu_keep_going, &ignored, &bad
        ) ?? return "";
        defer api.dispose_translation_unit(tu);
        cmacro.settle(a, api, children(a, api, api.get_translation_unit_cursor(tu)), &bad, macros.items);
        return cmacro.functions(a, tags.items, macros.items);
    }

    // 取字段的参数是哪个结构体的指针：模块里只有一个结构体有那几个字段的才算
    fn known_structs(self: *Tr, top: []const Cursor, macros: []cmacro.Macro) void {
        const api = self.api;
        const a = self.a;
        const Shape = struct { name: []const u8, id: []const u8, fields: []const []const u8 };
        var shapes = List(Shape).init(a);
        for d in top { // typedef struct { … } Foo、struct Foo { … }：都经 typedef / 标签的名字
            if (d.kind != K.typedef_decl and d.kind != K.struct_decl) continue;
            if (!self.in_module(d) or self.unnamed(d)) continue;
            const t = api.get_canonical_type(api.get_cursor_type(d));
            if (t.kind != T.record) continue;
            var kids = Kids{ .a };
            _ = api.type_visit_fields(t, on_field, &kids as ?*anyopaque);
            if (kids.list.items.len == 0) continue;
            const names = mem.alloc(a, []const u8, kids.list.items.len);
            for *n, f in names, kids.list.items { n.* = self.spelling(f); }
            const id = self.type_spelling(t); // typedef 和它底下的 struct 是一个
            if (!shapes.items.any(|x| => x.id == id)) shapes.push(.{ .name = self.spelling(d), .id, .fields = names });
        }
        for *m in macros {
            const known = mem.alloc(a, []const u8, m.params.len);
            for *k, used in known, cmacro.fields_of(a, m) {
                k.* = "";
                if (used.len == 0) continue;
                for s in shapes.items {
                    if (!used.all(|f| => s.fields.contains(f))) continue;
                    if (k.*.len != 0) { k.* = ""; break; } // 不止一个
                    k.* = fmt.alloc_print(a, $"{s.name} *");
                }
            }
            m.known = known;
        }
        cmacro.spread(macros);
    }

    // 接在头文件后面的那些 static inline 函数里，没报错的
    fn made_functions(self: *Tr, top: []const Cursor, bad: *const Set(u32)) []const Cursor {
        const api = self.api;
        var out = List(Cursor).init(self.a);
        for d in top {
            if (d.kind != K.function_decl) continue;
            var f: ?*anyopaque = null;
            var line: u32 = 0;
            api.get_expansion_location(api.get_cursor_location(d), &f, &line, null, null);
            if (f == null or api.take(self.a, api.get_file_name(f)) != "basalt-c-import.c") continue;
            if (bad.contains(line) or api.is_invalid_declaration(d) != 0) continue;
            self.typed.put(self.a, self.spelling(d));
            out.push(d);
        }
        return out.items;
    }

    fn function(self: *Tr, fd: Cursor) void {
        const api = self.api;
        const a = self.a;
        if (!self.seen.put(a, self.key(fd))) return;
        const cname = self.spelling(fd);
        const def = api.get_cursor_definition(fd);
        const inline_def = !self.is_null(def)
            and (api.cursor_is_function_inlined(def) != 0 or api.cursor_get_storage_class(def) == clang.sc_static); // static inline → C 包装
        if (!inline_def and api.cursor_get_storage_class(fd) == clang.sc_static) {
            self.skip(cname, "a static function without a body");
            return;
        }
        const ft = api.get_cursor_type(fd);
        if (ft.kind != T.function_proto) {
            self.skip(cname, "a function without a prototype");
            return;
        }
        var why: []const u8 = "";
        const rt = api.get_result_type(ft);
        const ret = self.ty(rt, &why);
        if (ret == null) {
            self.skip(cname, why);
            return;
        }
        var ps = List(Param).init(a);
        var pnames: Set([]const u8) = .{};
        const np = api.get_num_arg_types(ft);
        for i in [0..non_neg(np)) {
            const pt = api.get_arg_type(ft, i as u32);
            const t = self.arg_ty(pt, &why);
            if (t == null) {
                self.skip(cname, why);
                pnames.deinit(a);
                ps.deinit();
                return;
            }
            var pn = if (i < non_neg(api.cursor_get_num_arguments(fd))) self.spelling(api.cursor_get_argument(
                fd, i as u32
            ))
                else "";
            if (pn.len == 0) pn = fmt.alloc_print(a, $"p{i}");
            if (reserved(pn)) pn = fmt.alloc_print(a, $"{pn}_");
            while (!pnames.put(a, pn)) pn = fmt.alloc_print(a, $"{pn}_");
            ps.push(.{ .name = pn, .ty = t, .by_ptr = self.by_value_unsafe(pt), .cty = pt });
        }
        for i in [1..ps.items.len) { // const char *s, size_t len：长度另外给，不要求结尾有 0
            const s = &ps.items[i - 1];
            const text = s.ty.strip_prefix("?[*:0]const ") ?? continue;
            if (says_length(s.name, &ps.items[i])) s.ty = fmt.alloc_print(a, $"?[*]const {text}");
        }
        const ret_by_ptr = self.by_value_unsafe(rt);
        var by_ptr = ret_by_ptr;
        for p in ps.items { by_ptr = by_ptr or p.by_ptr; }
        const variadic = api.is_function_type_variadic(ft) != 0;
        if ((inline_def or by_ptr) and variadic) {
            self.skip(
                cname,
                if (inline_def) "a variadic inline function"
                    else "a variadic function passing a packed / aligned struct by value"
            );
            pnames.deinit(a);
            ps.deinit();
            return;
        }
        const name = self.own_name(cname) ?? {
            self.skip(cname, fmt.alloc_print(a, $"the name '{self.name_of(cname)}' is taken"));
            pnames.deinit(a);
            ps.deinit();
            return;
        };
        self.functions.put(a, cname, name);
        if (!inline_def and !by_ptr) { // 直接调
            var params = List(u8).init(a);
            for p, i in ps.items, [0..) {
                params.append_slice(fmt.alloc_print(a, $"{if (i == 0) "" else ", "}{p.name}: {p.ty}"));
            }
            if (variadic) params.append_slice(if (ps.items.len == 0) "..." else ", ...");
            const attr = if (cname != name) fmt.alloc_print(a, $"@link_name(\"{cname}\") ") else "";
            self.emit(fmt.alloc_print(a, $"{attr}pub extern fn {name}({params.items}) {ret};"));
            params.deinit();
            pnames.deinit(a);
            ps.deinit();
            return;
        }
        // C 包装（weak：两个包读同一个头文件时各有一份，链接时留一份）：static inline 的给它一个外部的名字（__bs_w_）；
        // 按值传布局不自然的结构体的，包装按指针收、由 clang 照真的声明按值转交（__bs_v_），basalt 这边再包一层按值的签名
        const sym = fmt.alloc_print(a, $"{if (by_ptr) "__bs_v_" else "__bs_w_"}{cname}");
        var cparams = List(u8).init(a);
        var cargs = List(u8).init(a);
        var xparams = List(u8).init(a);
        var xargs = List(u8).init(a);
        var pre = List(u8).init(a);
        if (ret_by_ptr) {
            cparams.append_slice(fmt.alloc_print(a, $"{self.ctype(api.get_unqualified_type(rt))} *out"));
            xparams.append_slice(fmt.alloc_print(a, $"out: *{ret}"));
            xargs.append_slice("&out");
        }
        for p, i in ps.items, [0..) {
            const sep = if (cparams.items.len == 0) "" else ", ";
            const xsep = if (xparams.items.len == 0) "" else ", ";
            if (i != 0) cargs.append_slice(", ");
            if (p.by_ptr) {
                cparams.append_slice(fmt.alloc_print(
                    a, $"{sep}const {self.ctype(api.get_unqualified_type(p.cty))} *a{i}"
                ));
                cargs.append_slice(fmt.alloc_print(a, $"*a{i}"));
                xparams.append_slice(fmt.alloc_print(a, $"{xsep}{p.name}: *const {p.ty}"));
                pre.append_slice(fmt.alloc_print(a, $" var v{i} = {p.name};"));
                xargs.append_slice(fmt.alloc_print(a, $"{xsep}&v{i}"));
            } else {
                cparams.append_slice(fmt.alloc_print(a, $"{sep}{self.ctype(p.cty)} a{i}"));
                cargs.append_slice(fmt.alloc_print(a, $"a{i}"));
                xparams.append_slice(fmt.alloc_print(a, $"{xsep}{p.name}: {p.ty}"));
                xargs.append_slice(fmt.alloc_print(a, $"{xsep}{p.name}"));
            }
        }
        const void_ret = api.get_canonical_type(rt).kind == T.void_;
        const call = fmt.alloc_print(a, $"{cname}({cargs.items})");
        const cbody = if (ret_by_ptr) fmt.alloc_print(a, $"*out = {call};")
            else fmt.alloc_print(a, $"{if (void_ret) "" else "return "}{call};");
        const cps = if (cparams.items.len == 0) "void" else cparams.items;
        const crt = if (ret_by_ptr) fmt.alloc_print(a, $"void {sym}({cps})")
            else fmt.alloc_print(a, $"{self.ctype(rt)} {sym}({cps})");
        self.wrappers.append_slice(a, fmt.alloc_print(a, $"__attribute__((weak)) {crt} {{ {cbody} }}\n"));
        if (!by_ptr) { // static inline：包装的签名和原来的一样
            self.emit(fmt.alloc_print(a, $"@link_name(\"{sym}\") pub extern fn {name}({xparams.items}) {ret};"));
            pre.deinit();
            xargs.deinit();
            xparams.deinit();
            cargs.deinit();
            cparams.deinit();
            pnames.deinit(a);
            ps.deinit();
            return;
        }
        self.extern_fns.append_slice(
            a, fmt.alloc_print(a, $"extern fn {sym}({xparams.items}) {if (ret_by_ptr) "void" else ret};\n")
        );
        var params = List(u8).init(a);
        for p, i in ps.items, [0..) {
            params.append_slice(fmt.alloc_print(a, $"{if (i == 0) "" else ", "}{p.name}: {p.ty}"));
        }
        const body = if (ret_by_ptr)
            fmt.alloc_print(a, $"{pre.items} var out: {ret} = undefined; {sym}({xargs.items}); return out;")
        else
            fmt.alloc_print(a, $"{pre.items} {if (void_ret) "" else "return "}{sym}({xargs.items});");
        self.emit(fmt.alloc_print(a, $"pub fn {name}({params.items}) {ret} {{{body} }}"));
        params.deinit();
        pre.deinit();
        xargs.deinit();
        xparams.deinit();
        cargs.deinit();
        cparams.deinit();
        pnames.deinit(a);
        ps.deinit();
    }

    fn variable(self: *Tr, vd: Cursor) void {
        const api = self.api;
        const a = self.a;
        if (!self.seen.put(a, self.key(vd))) return;
        const cn = self.spelling(vd);
        if (api.get_cursor_tls_kind(vd) != clang.tls_none) {
            self.skip(cn, "a thread-local variable");
            return;
        }
        if (api.cursor_get_storage_class(vd) == clang.sc_static) {
            const n = self.name_of(cn);
            const line = if (self.fixed(vd)) self.evaluated(vd, n) else null;
            if (line == null or !self.claim(n)) {
                self.skip(cn, "a static variable (each C file has its own)");
                return;
            }
            self.emit(line);
            return;
        }
        var why: []const u8 = "";
        const t = self.ty(api.get_cursor_type(vd), &why);
        if (t == null) {
            self.skip(cn, why);
            return;
        }
        const name = self.own_name(cn) ?? {
            self.skip(cn, fmt.alloc_print(a, $"the name '{self.name_of(cn)}' is taken"));
            return;
        };
        const attr = if (cn != name) fmt.alloc_print(a, $"@link_name(\"{cn}\") ") else "";
        self.emit(fmt.alloc_print(a, $"{attr}pub extern var {name}: {t};"));
    }

    // static const 的一个数、一段字符串（C 里代替宏的写法）：值变不了，每个 C 文件各有一份也不要紧，当常量
    fn fixed(self: *Tr, vd: Cursor) bool {
        const api = self.api;
        const t = api.get_canonical_type(api.get_cursor_type(vd));
        if (t.kind == T.constant_array or t.kind == T.incomplete_array) {
            const e = api.get_array_element_type(t); // 规范的类型里 const 挂在数组上，不在元素上
            return (api.is_const_qualified_type(t) != 0 or api.is_const_qualified_type(e) != 0)
                and (e.kind == T.char_s or e.kind == T.char_u);
        }
        if (api.is_const_qualified_type(t) == 0) return false;
        if (t.kind != T.pointer) return t.kind != T.record;
        const e = api.get_canonical_type(api.get_pointee_type(t));
        return e.kind == T.char_s or e.kind == T.char_u;
    }

    // 不在这个模块、在包给的文件夹里的头文件：记下它声明了哪些名字
    fn note_outside(self: *Tr, d: Cursor) void {
        const api = self.api;
        var f: ?*anyopaque = null;
        api.get_expansion_location(api.get_cursor_location(d), &f, null, null, null);
        if (f == null) return;
        const header = self.own.beside(slashes(self.a, api.take(self.a, api.get_file_name(f)))) ?? return;
        if (!self.unnamed(d)) self.outside.push(self.a, .{ .name = self.name_of(self.spelling(d)), .header });
        if (d.kind != K.enum_decl) return;
        for x in children(self.a, api, d) {
            if (x.kind == K.enum_constant_decl)
                self.outside.push(self.a, .{ .name = self.name_of(self.spelling(x)), .header });
        }
    }

    pub fn top(self: *Tr, d: Cursor) void {
        if (d.kind == K.linkage_spec) { // extern "C" { … }
            for x in children(self.a, self.api, d) { self.top(x); }
            return;
        }
        if (!self.in_module(d)) return self.note_outside(d);
        const anonymous = self.unnamed(d);
        switch (d.kind) {
            K.function_decl => self.function(d),
            K.var_decl => self.variable(d),
            K.typedef_decl => _ = self.typedef_decl(d),
            K.struct_decl, K.union_decl => if (!anonymous) {
                _ = self.record(d);
            },
            K.enum_decl => if (!(anonymous and self.anon_names.contains(self.key(d)))) { // typedef enum { … } X; 留给 typedef，类型用它的名字
                _ = self.enum_decl(d, "");
            },
            else => {},
        }
    }

    // 初值是一个字符串字面量（外面可能套着括号、隐式转换）时它的内容
    fn string_in(self: *Tr, cur: Cursor) ?[]const u8 {
        for k in children(self.a, self.api, cur) {
            if (k.kind == K.string_literal) return c_string(self.a, self.spelling(k)); // libclang 不单独求字面量的值：照它的源码解
            if (self.string_in(k)) |s| return s;
        }
        return null;
    }

    // 第二趟的 __bs_m_X：算得出的成了常量
    pub fn macros(self: *Tr, decls: []const Cursor) void {
        const api = self.api;
        for vd in decls {
            if (vd.kind != K.var_decl) continue;
            const vn = self.spelling(vd);
            if (!vn.starts_with("__bs_m_")) continue;
            const cn = vn[7..];
            const name = self.name_of(cn);
            if (self.used.contains(name)) continue; // 和翻过的声明同名（#define open sqlite3_open 这类别名）
            if (self.aliases.get(cn)) |to| if (self.functions.get(to)) |target| { // #define lua_strlen lua_rawlen
                _ = self.claim(name);
                self.emit(fmt.alloc_print(self.a, $"pub const {name} = {target};"));
                continue;
            };
            if (api.is_invalid_declaration(vd) != 0) {
                self.skip(cn, "a macro that isn't a constant");
                continue;
            }
            const l = self.evaluated(vd, name) ?? {
                const t = api.get_unqualified_type(api.get_cursor_type(vd));
                var why: []const u8 = "";
                if (api.get_canonical_type(t).kind == T.pointer) if (self.ty(t, &why)) |ty| {
                    const bare = self.ty(api.get_canonical_type(t), &why) ?? ty;
                    self.pointers.push(self.a, .{ .name = cn, .ty, .bare });
                    continue;
                };
                self.skip(cn, "a macro that isn't a number or a string");
                continue;
            };
            _ = self.claim(name);
            self.emit(l);
        }
    }

    // 第三趟的 __bs_p_X：指针宏的地址
    fn addresses(self: *Tr, decls: []const Cursor) void {
        const api = self.api;
        for vd in decls {
            if (vd.kind != K.var_decl) continue;
            const cn = self.spelling(vd).strip_prefix("__bs_p_") ?? continue;
            const x = self.pointers.items.find(|p| => p.name == cn) ?? continue;
            const r = api.cursor_evaluate(vd);
            defer { if (r != null) api.eval_result_dispose(r); }
            if (r == null or api.eval_result_get_kind(r) != clang.eval_int or !x.bare.starts_with("?")) {
                self.skip(cn, "a macro that isn't a number or a string");
                continue;
            }
            const name = self.name_of(cn);
            _ = self.claim(name);
            const at = api.eval_result_get_as_unsigned(r);
            self.emit(if (at == 0) fmt.alloc_print(self.a, $"pub const {name}: {x.ty} = null;")
                else fmt.alloc_print(self.a, $"pub const {name}: {x.ty} = #ptr_from_int({x.bare[1..]}, {at});"));
        }
    }

    // 初值求得出来的变量写成一行常量；不是整数、浮点、字符串的是 null
    fn evaluated(self: *Tr, vd: Cursor, name: []const u8) ?[]const u8 {
        const api = self.api;
        const a = self.a;
        if (self.string_in(vd)) |str| { // 字符串：__auto_type 让它退化成了指针，整个变量求不出来，看初值里的字面量
            return fmt.alloc_print(a, $"pub const {name} = {string_lit(a, str) ?? return null};");
        }
        const r = api.cursor_evaluate(vd);
        if (r == null) return null;
        defer api.eval_result_dispose(r);
        var why: []const u8 = "";
        const t = self.ty(api.get_unqualified_type(api.get_cursor_type(vd)), &why) ?? return null;
        const kind = api.eval_result_get_kind(r);
        if (kind == clang.eval_int and t != "bool") {
            const v = if (api.eval_result_is_unsigned_int(r) != 0) fmt.alloc_print(
                a, $"{api.eval_result_get_as_unsigned(r)}"
            )
                else fmt.alloc_print(a, $"{api.eval_result_get_as_long_long(r)}");
            return fmt.alloc_print(a, $"pub const {name}: {t} = {v};");
        }
        if (kind != clang.eval_float or (t != "f32" and t != "f64")) return null;
        const f = api.eval_result_get_as_double(r);
        if (f != f or f - f != 0) return null; // nan / inf
        var lit = fmt.alloc_print(a, $"{f}");
        if (lit.index_of(".") == null and lit.index_of("e") == null) lit = fmt.alloc_print(a, $"{lit}.0");
        return fmt.alloc_print(a, $"pub const {name}: {t} = {lit};");
    }
};

// 非负的 i32 → usize（libclang 的个数出错时是 -1）
fn non_neg(n: i32) usize {
    return if (n < 0) 0 else n as usize;
}

import std.io;
import std.core.testing;
import basalt.platform.toolchain;
import basalt.platform.target as platform;

test "读 C 头文件：package_c 的 geo.h 翻出来的样子（结构体、枚举、packed、位域、联合、函数指针、变参、static inline、宏）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const dir = toolchain.compiler_dir(a);
    if (dir == null) return; // 不经 basalt 跑时没有
    const tc = toolchain.find(a, dir) ?? return error.not_found;
    const cl = clang.open(a, tc.root) ?? return error.not_found;
    const root = load_root(tc.runtime);
    const pkg = fmt.alloc_print(a, $"{root}tests/cases/run/package_c");
    const flags = [_][]const u8{ fmt.alloc_print(a, $"-I{pkg}"), "-DSHIM_FACTOR=2" };
    const r = import_module(a, &cl, .{
        .clang_exe = tc.clang,
        .triple = c.span(platform.host.triple()),
        .headers = &.{"geo.h"},
        .flags = &flags,
        .strip_prefix = &.{ "geo_", "GEO_" }
    });
    if (r.failure) |f| io.eprintln(f);
    try #expect(r.failure == null);
    const want = [_][]const u8{
        "pub const vec = struct { x: f64, y: f64 };",
        "pub const color = u32;",
        "pub const GREEN: color = 5;",
        "pub const BLUE: color = 6;",
        "pub const world = struct {};",
        "pub const tight = struct { _opaque: [5]u8 = #zero([5]u8),",
        "    pub fn set_i(self: *tight, v: i32) void { __bs_set_geo_tight_i(self, v); }",
        "pub const flags = struct { _opaque: [2]u32 = #zero([2]u32),",
        "pub const num = struct { _opaque: [1]u32 = #zero([1]u32),",
        "@link_name(\"geo_flags_sum\") pub extern fn flags_sum(f: ?*const flags) i32;",
        "pub const cb = ?*fn (i32) i32;",
        "pub const vmap = ?*fn (vec) vec;",
        "@link_name(\"geo_counter\") pub extern var counter: i32;",
        "@link_name(\"geo_len\") pub extern fn len(s: ?[*:0]const u8) usize;",
        "pub extern fn GEO_len(s: ?[*:0]const u8) i32;",
        "pub const grow = ?*fn (?*anyopaque, usize) ?*anyopaque;",
        "@link_name(\"geo_world_new\") pub extern fn world_new() ?*world;",
        "@link_name(\"geo_sum\") pub extern fn sum(n: i32, ...) i32;",
        "pub fn tight_size(t: tight) i32 { var v0 = t; return __bs_v_geo_tight_size(&v0); }",
        "@link_name(\"geo_negator\") pub extern fn negator() vmap;",
        "@link_name(\"__bs_w_geo_twice\") pub extern fn twice(x: i32) i32;",
        "extern fn __bs_v_geo_tight_size(t: *const tight) i32;",
        "pub const NAME = \"geo\";",
        "pub const SCALE: f64 = 2.5;",
        "pub const VERSION: i32 = 3;",
        "pub const BIG: u64 = 4294967296;",
        "pub const HALF: f64 = 0.5;",
        "pub const TITLE = \"geometry\";",
        "pub const CODE = \"g1\";",
        "//   geo_calls: a static variable (each C file has its own)",
    };
    var missing: u32 = 0;
    for w in want {
        if (r.source.index_of(w) == null) {
            io.eprintln($"missing: {w}");
            missing += 1;
        }
    }
    if (missing != 0) io.eprintln(r.source);
    try #expect(missing == 0);
    try #expect(r.wrappers.index_of("__bs_w_geo_twice") != null
        and r.wrappers.index_of("__bs_get_geo_flags_kind") != null);
    try #expect(r.headers_read.len != 0);
}

// runtime/ 的上一层是仓库（工具链给的路径规整过，分隔符是 /）
pub fn load_root(runtime: []const u8) []const u8 {
    var i = runtime.len - 1;
    while (i > 0 and runtime[i] != '/') i -= 1;
    return runtime[0 .. i + 1];
}
