//*
把一个 C 文件机械地翻成 basalt（同 Zig 的 translate-c）：先求跑起来一模一样，再由人（或者模型）改成地道的写法。
    const got = try translate(a, tree_json, .{ .path = "lz4.c", .read = |p| => …, .system = &.{ 工具链的头文件夹 } });
做法：clang 吐完整的语法树（tree.bsl），类型照着对（ctype.bsl），函数体逐句翻（body.bsl）；这里管整个文件——
结构体、枚举、全局变量、用到的外面的函数（extern fn）、注释。翻不了的写成走到就停的 #panic，列在 problems 里。
*//
import std.core.collections.{HashMap, List, RawList, Set};
import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import builtin;
import .body.{Body, init_of};
import .ctype.{CType, Field, Record, Types, nameless, safe};
import .tree.{Named, Node, Spot, read};

pub const Problem = struct { line: u32, why: []const u8 };
pub const Options = struct {
    path: []const u8, // 翻哪个文件：树里照这个名字认。它 include 进来的（不在 system 里的）用到什么翻什么
    read: Fn([]const u8) ?[]const u8, // 源文件的字：注释、offsetof 要看
    printed: ?Fn() []const u8 = null, // clang -Xclang -ast-print 印出来的：offsetof 取的是哪个字段只有那里有。用到才叫
    /// 这几个宏各是多少：给名字，回 clang 对 `static const __auto_type tc_名字 = (名字);` 吐的树（一个接一个）。不给就只写数
    macros: ?Fn([]const []const u8) []const u8 = null,
    system: []const []const u8 = &.{}, // 这些文件夹底下的是系统的头文件：里面的函数写成 extern
    short: []const u8 = "", // 提到它时怎么叫；不写是文件名
};
pub const Translated = struct { text: []const u8, problems: []const Problem, functions: usize };

const Comment = struct { from: usize, to: usize };

// 一个源文件
const File = struct {
    source: []const u8,
    comments: []const Comment = &.{},
    spoken: usize = 0, // 注释写到第几条了
};

pub const Module = struct {
    @arena a: mem.Allocator,
    path: []const u8,
    short: []const u8,
    opts: Options,
    files: HashMap([]const u8, *File) = .{},
    types: Types,
    out: RawList(u8) = .{},
    tail: RawList(u8) = .{}, // 外面的声明、局部提出来的，放在最后
    names: HashMap([]const u8, []const u8) = .{}, // C 的名字 → 这里叫什么（函数、全局变量、枚举常量）
    decls: HashMap([]const u8, *Node) = .{}, // 名字 → 声明（有函数体、有初值的优先）
    constants: HashMap([]const u8, i128) = .{},
    macros: HashMap([]const u8, i128) = .{}, // 值是整数常量的宏
    top: RawList(u8) = .{}, // 放在最前面的：宏来的常量
    jumped: HashMap([]const u8, u32) = .{}, // 有 goto 跳过来的标号 → 几处
    offsets: ?[]const []const u8 = null, // 每个 offsetof 括号里的
    offset_count: u32 = 0,
    mentioned: Set([]const u8) = .{}, // 提到过的函数、全局变量：局部变量不能和它们重名
    variadic: Set([]const u8) = .{}, // 自己写的变参函数
    waiting: RawList(*Node) = .{}, // 别的文件里的，提到了、还没翻
    asked: Set([]const u8) = .{},
    problems: RawList(Problem) = .{},
    functions: usize = 0,
    int_t: *const CType, bool_t: *const CType, size_t: *const CType,
    needs_off: bool = false, needs_gap: bool = false, needs_va: bool = false,

    pub fn problem(self: *Module, line: u32, why: []const u8) void { self.problems.push(self.a, .{ .line, .why }); }

    pub fn cut(self: *Module, at: *const Spot, most: usize) []const u8 {
        const s = self.file(at.file).source;
        const from = #min(at.offset ?? 0, s.len);
        return s[from..#min(from + most, s.len)];
    }

    /// 第 n 个 offsetof 括号里写的什么："struct A, z.y[2]"
    pub fn offset_text(self: *Module, n: u32) ?[]const u8 {
        if (self.offsets == null) {
            var out = List([]const u8).init(self.a);
            const s = (self.opts.printed ?? return null)();
            const mark = "__builtin_offsetof(";
            var at: usize = 0;
            while (s.index_of_from(mark, at)) |i| {
                const from = i + mark.len;
                var deep: usize = 1;
                var to = from;
                while (to < s.len) : (to += 1) {
                    if (s[to] == '(') deep += 1;
                    if (s[to] == ')') { deep -= 1; if (deep == 0) break; }
                }
                out.push(s[from..to]);
                at = to;
            }
            self.offsets = if (out.items.len == self.offset_count) out.items else &.{}; // 对不上数就都不信
        }
        return if (n < self.offsets.!.len) self.offsets.![n] else null;
    }

    // 先走一遍：offsetof 编号、提到了哪些名字、哪些数是宏来的
    fn survey(self: *Module, n: *Node, seen: *Set([]const u8)) void {
        if (n.kind in .{ "IntegerLiteral", "CharacterLiteral" })
            if (self.macro_at(n)) |name| _ = seen.put(self.a, name);
        if (n.referencedDecl) |*d|
            if (d.kind in .{ "FunctionDecl", "VarDecl" } and n.is("DeclRefExpr") and self.decls.contains(d.name))
                _ = self.mentioned.put(self.a, d.name);
        if (n.is("OffsetOfExpr")) { n.ordinal = self.offset_count; self.offset_count += 1; }
        for *k in n.inner { self.survey(k, seen); }
        for *k in n.array_filler { self.survey(k, seen); }
    }

    /// 整个来自一个宏（不带参数的）：叫什么
    pub fn macro_at(self: *Module, n: *const Node) ?[]const u8 {
        const x = n.range.begin.expansionLoc ?? return null;
        const y = n.range.end.expansionLoc ?? return null;
        if (x.offset != y.offset or x.isMacroArgExpansion or x.file != y.file) return null;
        if (self.is_system(x.file)) return null;
        const text = self.cut(&.{ .offset = x.offset, .file = x.file }, x.tokLen as usize + 1);
        if (text.len == 0 or text[^1] == '(' or !ascii.is_ident_start(text[0])) return null;
        return text[0..#min(x.tokLen as usize, text.len)];
    }

    /// 这个宏当常量叫什么；头一次用到时声明
    pub fn macro_name(self: *Module, name: []const u8, v: i128) []const u8 {
        const mark = fmt.alloc_print(self.a, $"#{name}");
        if (self.names.get(mark)) |s| return s;
        const own = self.types.claim(name);
        self.names.put(self.a, mark, own);
        self.top.print(self.a, $"const {own} = {v};\n");
        return own;
    }

    fn value_macros(self: *Module, seen: *const Set([]const u8)) void {
        const ask = self.opts.macros ?? return;
        const names = seen.to_slice(self.a);
        if (names.len == 0) return;
        names.sort_by(|x, y| => x.*.compare(y.*) < 0);
        const text = fmt.alloc_print(self.a, $"{{\"inner\":[{ask(names).replace(self.a, "\n}\n{", "\n},\n{")}]}}");
        var root = read(self.a, text) catch return;
        var b = Body{ .m = self, .a = self.a, .ret = self.int_t, .at_module = true };
        for *d in root.inner {
            const name = d.name.strip_prefix("tc_") ?? continue;
            const e = b.value_of(init_of(d) ?? continue);
            if (e.t.is == .int) if (e.num) |v| self.macros.put(self.a, name, v);
        }
        self.problems.clear(); // 不是常量的宏算不出来，不是翻译的毛病
    }

    /// 同 cut；宏里来的看宏的定义里那一段
    pub fn cut_spelled(self: *Module, at: *const Spot, most: usize) []const u8 {
        const x = at.spellingLoc ?? return self.cut(at, most);
        return self.cut(&.{ .offset = x.offset, .file = x.file }, most);
    }

    fn file(self: *Module, path: []const u8) *File {
        if (self.files.get(path)) |f| return f;
        const f = mem.create(self.a, File);
        f.* = .{ .source = self.opts.read(path) ?? "" };
        f.comments = find_comments(self.a, f.source);
        self.files.put(self.a, path, f);
        return f;
    }

    fn mine(self: *const Module, n: *const Node) bool { return n.loc.offset != null and n.loc.file == self.path; }

    fn is_system(self: *const Module, path: []const u8) bool {
        const at = path.strip_prefix("./") ?? path;
        for s in self.opts.system { if (at.len > s.len and same_path(at[0..s.len], s)) return true; }
        return false;
    }

    // 这个项目的：不是系统的头文件
    fn ours(self: *const Module, n: *const Node) bool {
        if (n.loc.offset == null) return false;
        return !self.is_system(n.loc.file);
    }

    /// 外面的函数：不是这个项目里写着的
    pub fn is_outside(self: *Module, name: []const u8) bool {
        const d = self.decls.get(name) ?? return true;
        return !(self.ours(d) and defined(d));
    }

    // ------------------------------------------------ 名字

    /// 提到了一个函数、全局变量、枚举常量：这里叫什么；外面的第一次提到时声明
    pub fn refer(self: *Module, d: *const Named) []const u8 {
        if (self.names.get(d.name)) |s| {
            if (self.asked.put(self.a, d.name)) return s;
            if (self.decls.get(d.name)) |n|
                if (!self.mine(n) and self.ours(n) and defined(n)) self.waiting.push(self.a, n);
            return s;
        }
        if (d.kind == "EnumConstantDecl") {
            const name = self.types.claim(d.name);
            self.names.put(self.a, d.name, name);
            self.tail.print(self.a, $"const {name} = {self.constants.get(d.name) ?? 0};\n");
            return name;
        }
        const plain = d.name.strip_prefix("__builtin_") ?? d.name; // __builtin_memcpy：C 库里的那个
        if (self.names.get(plain)) |s| return s;
        if (self.decls.get(plain)) |n| return self.outside(n);
        const name = safe(self.a, plain);
        self.names.put(self.a, plain, name);
        const t = self.types.of(d.type);
        if (t.is == .function) self.extern_fn(name, plain, t);
        return name;
    }

    /// 外面的函数、变量：声明一次
    pub fn outside(self: *Module, n: *const Node) []const u8 {
        if (self.names.get(n.name)) |s| return s;
        const name = self.types.claim(n.name);
        self.names.put(self.a, n.name, name);
        const t = self.types.of(n.type);
        if (n.is("FunctionDecl")) self.extern_fn(name, n.name, t)
        else {
            if (name != n.name) self.tail.print(self.a, $"@link_name(\"{n.name}\")\n");
            self.tail.print(self.a, $"extern var {name}: {self.types.text(t)};\n");
        }
        return name;
    }

    fn extern_fn(self: *Module, name: []const u8, c_name: []const u8, t: *const CType) void {
        const f = if (t.is is .function x) x
            else return self.problem(0, fmt.alloc_print(self.a, $"the type of the function '{c_name}'"));
        if (name != c_name) self.tail.print(self.a, $"@link_name(\"{c_name}\")\n");
        self.tail.print(self.a, $"extern fn {name}(");
        for p, i in f.params, [0..) {
            const tagged = p.is == .va and va_tagged;
            if (tagged) self.needs_va = true;
            self.tail.print(
                self.a, $"{if (i == 0) "" else ", "}p{i}: {if (tagged) "*const VaTag" else self.types.text(p)}"
            );
        }
        if (f.variadic) self.tail.append_slice(self.a, if (f.params.len == 0) "..." else ", ...");
        self.tail.print(self.a, $") {self.types.text(f.ret)};\n");
    }

    // ------------------------------------------------ 先走一遍：类型、名字

    fn gather(self: *Module, n: *Node) void {
        for *d in n.inner {
            switch (d.kind) {
                "TypedefDecl" => self.types.typedefs.put(self.a, d.name, d.type),
                "RecordDecl" => self.record(d, null, ""),
                "EnumDecl" => self.enumeration(d),
                "FunctionDecl", "VarDecl" => {
                    const had = self.decls.get(d.name);
                    if (had == null
                            or defined(d) and (d.is("FunctionDecl") or init_of(d) != null)
                            or had.storageClass == "extern")
                        self.decls.put(self.a, d.name, d);
                    self.gather_inside(d);
                },
                else => {},
            }
        }
        // 没名字的结构体借 typedef 的名字
        for *d in n.inner {
            if (!d.is("TypedefDecl")) continue;
            for *k in d.inner {
                const o = owned(k) ?? continue;
                const r = self.types.by_id.get(o.id) ?? continue;
                self.aligned(d, r);
                if (o.name.len == 0) self.types.records.put(self.a, fmt.alloc_print(
                    self.a, $"{if (r.is_union) "union" else "struct"} {d.name}"
                ), r);
                if (r.name.len != 0 and !(r.name.starts_with("_") or r.name.ends_with("_"))) continue;
                r.name = d.name;
            }
        }
    }

    // 函数里面声明的类型
    fn gather_inside(self: *Module, n: *Node) void {
        for *k in n.inner {
            if (k.is("RecordDecl")) self.record(k, null, "") else if (k.is("EnumDecl")) self.enumeration(k)
            else if (k.is("TypedefDecl")) self.types.typedefs.put(self.a, k.name, k.type);
            self.gather_inside(k);
        }
    }

    fn record(self: *Module, d: *Node, outer: ?*Record, role: []const u8) void {
        const r = self.types.by_id.get(d.id) ?? self.types.records.get(self.key(d)) ?? mem.create(self.a, Record);
        if (!self.types.by_id.contains(d.id)) {
            if (!self.types.records.contains(self.key(d)))
                r.* = .{ .id = d.id, .name = d.name, .is_union = d.tagUsed == "union" };
            self.types.by_id.put(self.a, d.id, r);
            self.types.records.put(self.a, self.key(d), r);
        }
        r.outer = outer;
        r.role = role;
        if (!d.completeDefinition or r.known) return;
        r.known = true;
        r.line = d.line();
        r.file = base_name(d.loc.file);
        self.aligned(d, r);
        for *k, i in d.inner, [0..) {
            const next = if (i + 1 < d.inner.len and d.inner[i + 1].is("FieldDecl")) d.inner[i + 1].name else "";
            if (k.is("RecordDecl")) self.record(k, r, next)
            else if (k.is("EnumDecl")) self.enumeration(k);
        }
    }

    // alignas、packed
    fn aligned(self: *Module, d: *const Node, r: *Record) void {
        r.align_to = #max(r.align_to, align_of(d));
        for *k in d.inner {
            if (k.is("PackedAttr")) r.is_packed = true;
            if (k.is("MaxFieldAlignmentAttr") and !r.is_packed and self.ours(d))
                self.problem(d.line(), "'#pragma pack' other than 1");
        }
    }

    // 类型的写法里怎么叫它
    fn key(self: *Module, d: *const Node) []const u8 {
        if (d.name.len != 0) return fmt.alloc_print(self.a, $"{d.tagUsed} {d.name}");
        return nameless(
            self.a, fmt.alloc_print(self.a, $"{d.tagUsed} (unnamed at {d.loc.file}:{d.loc.line}:{d.loc.col})")
        );
    }

    fn enumeration(self: *Module, d: *Node) void {
        var v: i128 = 0;
        var negative = false;
        for *k in d.inner {
            if (!k.is("EnumConstantDecl")) continue;
            if (init_of(k)) |x| if (x.value is .string s) v = fmt.parse_int(i128, s) catch v;
            self.constants.put(self.a, k.name, v);
            negative = negative or v < 0;
            v += 1;
        }
        self.types.enums.put(self.a, if (d.name.len != 0) fmt.alloc_print(self.a, $"enum {d.name}")
            else nameless(self.a, fmt.alloc_print(self.a, $"enum (unnamed at {d.loc.file}:{d.loc.line}:{d.loc.col})")),
            negative);
    }

    // 字段的类型：都登记完了再看
    fn fill(self: *Module, n: *Node) void {
        for *d in n.inner {
            if (d.is("RecordDecl") and d.completeDefinition) self.fields(d);
            self.fill(d);
        }
    }

    fn fields(self: *Module, d: *Node) void {
        const r = self.types.by_id.get(d.id).!;
        if (r.fields.items.len != 0) return;
        var group: []const u8 = "";
        var left: u64 = 0; // 这一组还能放几位
        var unit: u64 = 0;
        var groups: u32 = 0;
        for *k in d.inner {
            if (!k.is("FieldDecl")) continue;
            const t = self.types.of(k.type);
            var f = Field{ .name = safe(self.a, k.name), .c_name = k.name, .id = k.id, .type = t };
            if (k.name.len == 0 and !k.isBitfield) { f.name = fmt.alloc_print(self.a, $"part{k.line()}"); }
            if (k.isBitfield) {
                const width = if (init_of(k)) |x| (if (x.value is .string s) fmt.parse_int(u16, s) catch 0 else 0)
                    else 0;
                const whole = self.types.layout(t)[0] * 8;
                if (width == 0 or whole != unit or width > left) {
                    groups += 1;
                    group = fmt.alloc_print(self.a, $"bits{groups}");
                    unit = whole;
                    left = whole;
                }
                if (width == 0) { unit = 0; continue; }
                left -= width;
                f.bits = width;
                f.group = group;
                if (k.name.len == 0) f.name = fmt.alloc_print(self.a, $"gap{left}");
            } else unit = 0;
            r.fields.push(self.a, f);
        }
    }

    // ------------------------------------------------ 写声明

    fn write_record(self: *Module, r: *Record) void {
        if (r.written) return;
        r.written = true;
        const w = &self.out;
        const a = self.a;
        const t = &self.types;
        if (!r.known) return w.print(a, $"const {r.name} = opaque {{}};\n\n");
        if (r.line != 0) w.print(a, $"// {r.file}:{r.line}\n");
        if (r.is_union) {
            const box = CType{ .is = .{ .record = r } };
            const size = t.layout(&box);
            w.print(a, $"const {r.name} = struct {{ // union：");
            for f, i in r.fields.items, [0..) { w.print(a, $"{if (i == 0) "" else ", "}{f.name}: {t.text(f.type)}"); }
            const n = size[0] / size[1];
            return w.print(a, $"\n    raw: [{n}]u{size[1] * 8} = #zero([{n}]u{size[1] * 8}),\n}};\n\n");
        }
        if (r.align_to != 0) w.print(a, $"@align({r.align_to})\n");
        if (r.is_packed) w.append_slice(a, "@layout(.packed)\n");
        w.print(a, $"const {r.name} = struct {{\n");
        var group: []const u8 = "";
        var used: u64 = 0;
        var whole: u64 = 0;
        for *f in r.fields.items {
            if (group.len != 0 and f.group != group) { self.close_bits(whole, used); group = ""; }
            if (f.bits) |bits| {
                if (group.len == 0) {
                    group = f.group;
                    whole = t.layout(f.type)[0] * 8;
                    used = 0;
                    w.print(a, $"    {group}: packed struct(u{whole}) {{ ");
                }
                const signed = if (f.type.is is .int k) k.signed else false;
                w.print(a, $"{f.name}: {if (signed) "i" else "u"}{bits} = 0, ");
                used += bits;
                continue;
            }
            w.print(a, $"    {f.name}: {t.text(f.type)} = {t.zero(f.type)},\n");
        }
        if (group.len != 0) self.close_bits(whole, used);
        w.append_slice(a, "};\n\n");
    }

    fn close_bits(self: *Module, whole: u64, used: u64) void {
        if (used < whole) self.out.print(self.a, $"rest: u{whole - used} = 0 ");
        self.out.append_slice(self.a, "} = .{},\n");
    }

    pub fn local_type(self: *Module, d: *const Node) void {
        if (d.is("EnumDecl")) return self.write_enum(d);
    }

    fn write_enum(self: *Module, d: *const Node) void {
        for *k in d.inner {
            if (!k.is("EnumConstantDecl") or self.names.contains(k.name)) continue;
            const name = self.types.claim(k.name);
            self.names.put(self.a, k.name, name);
            self.out.print(self.a, $"const {name} = {self.constants.get(k.name).!};\n");
        }
        self.out.append_slice(self.a, "\n");
    }

    /// 全局变量（和 static 的局部变量）
    pub fn global(self: *Module, d: *const Node, name: []const u8) void {
        const t = self.types.of(d.type);
        var b = Body{ .m = self, .a = self.a, .ret = self.int_t, .at_module = true };
        var v = self.types.zero(t);
        if (init_of(d)) |x| {
            const e = b.value_of(x);
            v = b.plain(&e);
            if (b.out.items.len != 0) { self.problem(d.line(), "a global's value that needs statements"); }
        }
        const to = if (d.storageClass == "static" and d.loc.offset != null and self.in_function) &self.tail
            else &self.out;
        const is_pub = d.storageClass != "static";
        if (align_of(d) != 0) to.print(self.a, $"@align({align_of(d)})\n");
        to.print(
            self.a,
            $"{if (is_pub) "pub " else ""}{if (d.tls.len != 0) "threadlocal var" else if (t.is_const or element_const(t)) "const" else "var"} {name}: {self.types.text(t)} = {v};\n\n"
        );
    }

    in_function: bool = false,

    fn function(self: *Module, d: *Node) void {
        const t = self.types.of(d.type);
        const f = if (t.is is .function x) x else return;
        const body = body_of(d) ?? return;
        self.functions += 1;
        const name = self.names.get(d.name).!;
        var b = Body{ .m = self, .a = self.a, .ret = f.ret, .owner = d.name };
        self.changes(body, &b.changed);
        self.jumps(body);
        self.speak(d, "///");
        self.out.print(self.a, $"/// {base_name(d.range.begin.file)}:{d.line()}\n");
        var head = List(u8).init(self.a);
        const w = &head;
        w.print($"{if (d.storageClass == "static") "" else "pub "}fn {name}(");
        var copies = List(u8).init(self.a);
        var i: usize = 0;
        for *p in d.inner {
            if (!p.is("ParmVarDecl")) continue;
            const pt = self.types.of(p.type);
            const own = b.unique(if (p.name.len != 0) p.name else "unused");
            var shown = own;
            if (b.changed.contains(p.id)) {
                shown = b.unique(fmt.alloc_print(self.a, $"{own}_in"));
                copies.print($"var {own} = {shown};\n");
            }
            b.names.put(self.a, p.id, own);
            w.print($"{if (i == 0) "" else ", "}{shown}: {self.types.text(pt)}");
            i += 1;
        }
        if (f.variadic) { // 变参：一排 u64，每个参数一格
            const rest = b.unique("rest");
            b.rest = rest;
            w.print($"{if (i == 0) "" else ", "}{rest}: []const u64");
        }
        w.print($") {self.types.text(f.ret)} {{\n{copies.items}");
        self.in_function = true;
        b.block(body.inner);
        self.in_function = false;
        if (!b.ended and f.ret.is != .void_)
            b.out.append_slice(self.a, if (d.name == "main") "return 0;\n" else "unreachable;\n");
        // C 里解引用、做除法都不查：发布版照它来。改写成地道的写法以后去掉这一行
        const code = b.out.items as []const u8;
        if (code.contains(".!") or code.contains(" / ") or code.contains(" % "))
            self.out.append_slice(self.a, "@unchecked\n");
        self.out.append_slice(self.a, head.items);
        self.out.append_slice(self.a, code);
        self.out.append_slice(self.a, "}\n\n");
    }

    // 赋过值、++、取过地址的变量：要写 var
    fn changes(self: *Module, n: *const Node, out: *Set([]const u8)) void {
        const written = n.is("CompoundAssignOperator") or n.is("BinaryOperator") and n.opcode == "="
            or n.is("UnaryOperator") and n.opcode in .{ "++", "--", "&" }
            or n.is("ImplicitCastExpr") and n.castKind == "ArrayToPointerDecay"
            or n.is("MemberExpr") and !n.isArrow and self.is_union(n.first()); // union 的字段经地址取
        if (written
                or n.is("VAArgExpr")
                or n.is("CallExpr") and n.inner.len > 1 and self.types.of(n.inner[1].type).is == .va
                or n.is("DeclRefExpr") and self.types.of(n.type).is_volatile) {
            var x: *const Node = if (n.is("DeclRefExpr")) n else &n.inner[if (n.is("CallExpr")) 1 else 0];
            while (true) {
                if (x.is("DeclRefExpr")) { _ = out.put(self.a, x.referencedDecl.!.id); break; }
                if (x.is("ParenExpr")
                        or x.is("MemberExpr") and !x.isArrow
                        or x.is("ImplicitCastExpr") and self.types.of(x.type).is == .va) {
                    x = x.first();
                    continue;
                }
                if (x.is("ArraySubscriptExpr")) {
                    const base = x.first();
                    if (base.is("ImplicitCastExpr") and base.castKind == "ArrayToPointerDecay") {
                        x = base.first();
                        continue;
                    }
                }
                break;
            }
        }
        for *k in n.inner { self.changes(k, out); }
    }

    fn is_union(self: *Module, n: *const Node) bool {
        const t = self.types.of(n.type);
        return if (t.is is .record r) r.is_union else false;
    }

    fn jumps(self: *Module, n: *const Node) void {
        if (n.is("GotoStmt")) self.jumped.get_or_put(self.a, n.targetLabelDeclId, 0).* += 1;
        for *k in n.inner { self.jumps(k); }
    }

    // ------------------------------------------------ 注释

    pub fn comments_before(self: *Module, b: *Body, n: *const Node) void {
        const at = n.range.begin.offset ?? return;
        const f = self.file(n.range.begin.file);
        while (f.spoken < f.comments.len and f.comments[f.spoken].to <= at) : (f.spoken += 1) {
            const c = f.comments[f.spoken];
            const raw = f.source[c.from..c.to];
            const line_from = if (f.source[0..c.from].last_index_of("\n")) |i| i + 1 else 0;
            const before = f.source[line_from..c.from].trim();
            // 写在一行代码后面的：还写在那行后面
            if (before.len != 0 and !before.starts_with("#") and !raw.contains("\n") and b.out.items.ends_with(";\n")) {
                b.out.truncate(b.out.items.len - 1);
                b.out.print(self.a, $" // {raw.trim("/* ")}\n");
            } else self.put_comment(&b.out, raw, "//");
        }
    }

    fn speak(self: *Module, n: *const Node, mark: []const u8) void {
        const at = n.range.begin.offset ?? return;
        const f = self.file(n.range.begin.file);
        if (!self.mine(n)) { // 别的文件里挑着翻的：只要紧挨着它的那段
            f.spoken = f.comments.partition_point(|c| => c.to <= at);
            if (f.spoken > 0) f.spoken -= 1;
        }
        while (f.spoken < f.comments.len and f.comments[f.spoken].to <= at) : (f.spoken += 1) {
            const c = f.comments[f.spoken];
            const next = f.source[c.to..at].trim();
            const near = next.len == 0 or next == "typedef" or next == "static"; // 紧挨着的才是它的说明
            if (!near and !self.mine(n)) continue;
            self.put_comment(&self.out, f.source[c.from..c.to], if (near) mark else "//");
            if (!near) self.out.push(self.a, '\n');
        }
    }

    fn put_comment(self: *Module, out: *RawList(u8), raw: []const u8, mark: []const u8) void {
        var text = raw;
        text = text.strip_prefix("//") ?? (text.strip_prefix("/*") ?? text).strip_suffix("*/") ?? text;
        for raw_line in text.trim().lines() {
            const line = raw_line.trim();
            const bare = line.trim_start("*").trim();
            if (bare.trim("-=*/ ").len == 0) continue;
            out.print(self.a, $"{mark} {bare}\n");
        }
    }
};

fn find_comments(@arena a: mem.Allocator, s: []const u8) []const Comment {
    var out = List(Comment).init(a);
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '"' or c == '\'') { // 字面量里的不算
            i += 1;
            while (i < s.len and s[i] != c and s[i] != '\n') i += if (s[i] == '\\') 2 else 1;
            i += 1;
        } else if (c == '/' and i + 1 < s.len and s[i + 1] == '/') {
            const to = s.line_end(i);
            out.push(.{ .from = i, .to });
            i = to;
        } else if (c == '/' and i + 1 < s.len and s[i + 1] == '*') {
            const to = i + 2 + (s[i + 2 ..].index_of("*/") ?? s.len - i - 4) + 2;
            out.push(.{ .from = i, .to });
            i = to;
        } else i += 1;
    }
    return out.items;
}

/// 本机的 va_list 是一块记着寄存器用到哪的结构体（System V、AArch64 的 Linux）；Windows、苹果的 ARM 就是指着一排参数的指针
pub const va_tagged = builtin.os == .linux;

// 路径一样吗：斜杠两种写法、Windows 上大小写不分
fn same_path(x: []const u8, y: []const u8) bool {
    for a, b in x, y {
        const slash = a in .{ '/', '\\' } and b in .{ '/', '\\' };
        if (a != b and !slash and !(builtin.os == .windows and ascii.to_lower(a) == ascii.to_lower(b))) return false;
    }
    return true;
}

fn defined(d: *const Node) bool {
    if (d.is("VarDecl")) return d.storageClass != "extern" or init_of(d) != null;
    return body_of(d) != null;
}

fn body_of(d: *const Node) ?*Node { // 后面可能还跟着属性
    for *k in d.inner { if (k.is("CompoundStmt")) return k; }
    return null;
}

fn owned(k: *const Node) ?*const Named { // typedef struct { … } Foo 里的那个
    if (k.decl) |*d| if (d.kind == "RecordDecl") return d;
    if (k.ownedTagDecl) |*d| return d;
    for *x in k.inner { if (owned(x)) |d| return d; }
    return null;
}

pub fn align_of(d: *const Node) u64 {
    for *k in d.inner {
        if (!k.is("AlignedAttr") or k.inner.len == 0) continue;
        if (k.first().value is .string s) return fmt.parse_int(u64, s) catch 0;
    }
    return 0;
}

fn element_const(t: *const CType) bool { return if (t.is is .array x) x.of.is_const or element_const(x.of) else false; }

pub fn translate(@arena a: mem.Allocator, tree: []const u8, opts: Options) !Translated {
    var root = try read(a, tree);
    var types = Types{ .a };
    var m = Module{
        .a, .path = opts.path, .short = if (opts.short.len != 0) opts.short else base_name(opts.path), .opts, .types,
        .int_t = types.made(.{ .int = .{ .bits = 32, .signed = true } }), .bool_t = types.made(.bool_),
        .size_t = types.made(.{ .int = .{ .bits = 64, .signed = false } })
    };
    for x in [_][2][]const u8{ // clang 自己的叫法，树里没有它们的 typedef
        .{ "__size_t", "unsigned long long" }, .{ "__ptrdiff_t", "long long" }, .{ "__signed_size_t", "long long" }
    } { m.types.typedefs.put(a, x[0], .{ .qualType = x[1] }); }
    m.gather(&root);
    var seen: Set([]const u8) = .{};
    m.survey(&root, &seen);
    m.fill(&root);
    m.value_macros(&seen);
    // 这个文件里的名字先占上：局部变量不能和它们一样
    for *d in root.inner {
        if (!m.ours(d) or m.names.contains(d.name)) continue;
        if (d.is("FunctionDecl") or d.is("VarDecl")) {
            const real = m.decls.get(d.name) ?? d;
            if (d.is("FunctionDecl") and !defined(real) or d.is("VarDecl") and real.storageClass == "extern") continue;
            m.names.put(a, d.name, m.types.claim(if (d.name == "main") "c_main" else d.name));
            if (d.is("FunctionDecl") and d.variadic) _ = m.variadic.put(a, d.name);
        }
    }
    var records = m.types.by_id.values(a);
    records.sort_by_key(|r| => .{ r.*.line, r.*.name });
    for r in records {
        if (r.settled) continue;
        r.settled = true;
        r.name = m.types.claim(if (r.name.len != 0) r.name else if (r.outer) |o| joined(a, o.name, r.role)
            else fmt.alloc_print(a, $"Struct{r.line}"));
    }
    for *d in root.inner {
        if (!m.mine(d)) continue;
        switch (d.kind) {
            "RecordDecl" => { m.speak(d, "//"); m.write_record(m.types.by_id.get(d.id).!); },
            "EnumDecl" => { m.speak(d, "//"); m.write_enum(d); },
            "VarDecl" => {
                if (m.decls.get(d.name) != d) continue;
                if (d.storageClass == "extern" and init_of(d) == null) continue;
                m.speak(d, "//");
                m.global(d, m.names.get(d.name).!);
            },
            "FunctionDecl" => if (defined(d)) m.function(d),
            else => {},
        }
    }
    // 自己什么也没写、只是把几个 .c 包在一起的：从 main 起；没有 main 就是给外面用的那些函数
    if (m.functions == 0) {
        for *d in root.inner {
            if (!m.ours(d) or !d.is("FunctionDecl") or !defined(d) or d.storageClass == "static") continue;
            if (d.name != "main" and m.decls.get("main") != null and defined(m.decls.get("main").!)) continue;
            _ = m.asked.put(a, d.name);
            m.waiting.push(a, d);
        }
    }
    while (m.waiting.pop()) |d| { // 别的文件里的，提到了的
        if (d.is("FunctionDecl")) m.function(d) else { m.speak(d, "//"); m.global(d, m.names.get(d.name).!); }
    }
    // 用到了、不在这个文件里的结构体
    var more = true;
    while (more) {
        more = false;
        const body = fmt.alloc_print(a, $"{m.out.items}{m.tail.items}");
        for r in records { if (!r.written and mentions(body, r.name)) { m.write_record(r); more = true; } }
    }
    m.out.append_slice(a, m.tail.items);
    helpers(&m);
    if (m.top.items.len != 0) m.top.push(a, '\n');
    m.top.append_slice(a, m.out.items);
    return .{ .text = m.top.items, .problems = m.problems.items, .functions = m.functions };
}

// Value 的 as 字段 → ValueAs
fn joined(@arena a: mem.Allocator, outer: []const u8, role: []const u8) []const u8 {
    if (role.len == 0) return fmt.alloc_print(a, $"{outer}Part");
    return fmt.alloc_print(a, $"{outer}{ascii.to_upper(role[0]):c}{role[1..]}");
}

fn mentions(s: []const u8, name: []const u8) bool {
    var at: usize = 0;
    while (s.index_of_from(name, at)) |i| {
        const end = i + name.len;
        if ((i == 0 or !ascii.is_ident(s[i - 1])) and (end == s.len or !ascii.is_ident(s[end]))) return true;
        at = end;
    }
    return false;
}

fn base_name(p: []const u8) []const u8 {
    return if (p.last_index_of("/") ?? p.last_index_of("\\")) |i| p[i + 1 ..] else p;
}

// 末尾补的几个小函数：用到了才写
fn helpers(m: *Module) void {
    const w = &m.out;
    const a = m.a;
    if (m.needs_off) w.append_slice(a,
        \\
        \\// 有符号的下标：负的往前
        \\fn off(n: i64) usize { return #bit_cast(usize, n); }
        \\
    );
    if (m.needs_gap) w.append_slice(a,
        \\
        \\// 两个指针隔几个字节
        \\fn gap(p: ?*const anyopaque, q: ?*const anyopaque) i64 {
        \\    return #bit_cast(i64, #int_from_ptr(p) as u64 -% #int_from_ptr(q));
        \\}
        \\
    );
    if (m.needs_va) w.append_slice(a, if (builtin.arch == "aarch64")
        \\
        \\// C 的 va_list：寄存器那两块说已经用完了，后面的都从 stack 里一格格取
        \\const VaTag = struct {
        \\    stack: ?[*]const u64, general: ?*anyopaque = null, vector: ?*anyopaque = null, general_left: i32 = 0,
        \\    vector_left: i32 = 0,
        \\};
        \\
        else
        \\
        \\// C 的 va_list：寄存器那块说已经用完了，后面的都从 stack 里一格格取
        \\const VaTag = struct { general: u32 = 48, vector: u32 = 176, stack: ?[*]const u64, saved: ?*anyopaque = null };
        \\
    );
    if (m.names.get("main")) |name| if (m.decls.get("main")) |d| {
        const t = m.types.of(d.type);
        const n = if (t.is is .function f) f.params.len else 0;
        w.append_slice(a, "\n// 程序从这里进\npub fn main() u8 {\n");
        if (n >= 2) w.append_slice(a,
            \\    const a = bsl_mem.c_allocator();
            \\    const args = bsl_process.args(a) catch return 1;
            \\    const argv = bsl_mem.alloc(a, ?[*]u8, args.list.len + 1);
            \\    for s, i in args.list, [0..) { argv[i] = bsl_c.dupe_z(a, s).ptr; }
            \\    argv[args.list.len] = null;
            \\
        );
        w.print(
            a,
            $"    return #trunc(u8, #bit_cast(u32, {name}({if (n >= 2) "args.list.len as i32, argv.ptr" else ""})));\n}}\n"
        );
        if (n >= 2) {
            const was = m.top.items;
            m.top = .{};
            m.top.append_slice(
                a,
                "import std.core.c as bsl_c;\nimport std.core.mem as bsl_mem;\nimport std.io.process as bsl_process;\n\n"
            );
            m.top.append_slice(a, was);
        }
    };
}
