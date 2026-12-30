//*
C 的类型：clang 给的是写法（"const struct Node *(*[4])(int)"），在这里读成一棵树，再写成 basalt 的。
char 当 u8 放（字符串好用），参加运算以前照有符号的展宽——规矩和 C 一样，只是摆着的样子不同。
指针都可空：指着结构体的是 ?*T，别的是 ?[*]T（C 里分不出指着一个还是一排）。
*//
import std.core.collections.{HashMap, List, RawList};
import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import builtin;
import .tree.{Qual};

pub const Int = struct { bits: u16, signed: bool, char: bool = false };
pub const Sig = struct { ret: *const CType, params: []*const CType, variadic: bool };
pub const Is = union(enum) {
    void_, bool_, int: Int, float: u16, pointer: *const CType, array: struct { of: *const CType, n: u64 },
    function: *const Sig, record: *Record,
    va, // va_list：指着一排 u64，每个参数一格（自己的变参函数收的是 []const u64）
    odd: []const u8, // 翻不了的
};
pub const CType = struct {
    is: Is,
    is_const: bool = false,
    is_volatile: bool = false,

    pub fn pointee(self: *const CType) ?*const CType { return if (self.is is .pointer p) p else null; }
    pub fn is_int(self: *const CType) bool { return self.is == .int or self.is == .bool_; }
};

pub const Field = struct {
    name: []const u8, // basalt 里叫什么
    c_name: []const u8,
    id: []const u8 = "", // clang 给字段的号：没名字的靠它认
    type: *const CType,
    bits: ?u16 = null, // 位域
    group: []const u8 = "", // 位域在哪一组里
};
pub const Record = struct {
    id: []const u8, name: []const u8, is_union: bool, fields: RawList(Field) = .{}, known: bool = false,
    written: bool = false,
    settled: bool = false, // 名字定了（先声明后定义的，几个号是同一个）
    line: u32 = 0,
    file: []const u8 = "",
    outer: ?*Record = null, // 写在谁里面、是它的哪个字段：自己没名字的借来起名
    role: []const u8 = "",
    align_to: u64 = 0, // 写了 alignas
    is_packed: bool = false,

    pub fn field_by_id(self: *const Record, id: []const u8) ?*const Field {
        for *f in self.fields.items { if (f.id == id) return f; }
        return null;
    }

    pub fn field(self: *const Record, c_name: []const u8) ?*const Field {
        for *f in self.fields.items { if (f.c_name == c_name) return f; }
        return null;
    }
};

const reserved = [_][]const u8{
    "Self", "and", "as", "break", "catch", "comptime", "const", "continue", "defer", "distinct", "else", "enum",
    "errdefer", "error", "export", "extern", "false", "fn", "for", "if", "import", "interface", "null", "opaque", "or",
    "pub", "return", "struct", "switch", "threadlocal", "true", "try", "undefined", "union", "unreachable", "var",
    "volatile", "while", "in", "is", "not", "test", "type", "void", "bool", "usize", "isize", "noreturn", "anyopaque",
    "anytype", "anyerror", "off", "addr", "gap"
};

pub fn safe(@arena a: mem.Allocator, name: []const u8) []const u8 {
    if (reserved[0..].contains(name)) return fmt.alloc_print(a, $"{name}_");
    if (name.len > 1 and name[0] in .{ 'i', 'u', 'f' }) { // i32、u8、f64 是类型
        const digits = name[1..];
        if (digits.all(|c| => ascii.is_digit(c))) return fmt.alloc_print(a, $"{name}_");
    }
    return name;
}

/// 记着见过的类型的名字
pub const Types = struct {
    @arena a: mem.Allocator,
    typedefs: HashMap([]const u8, Qual) = .{},
    records: HashMap([]const u8, *Record) = .{}, // "struct Node" 这样写的 → 它
    by_id: HashMap([]const u8, *Record) = .{},
    enums: HashMap([]const u8, bool) = .{}, // 枚举 → 有没有负的
    taken: HashMap([]const u8, u32) = .{}, // 模块里用掉的名字

    pub fn made(self: *Types, is: Is) *const CType {
        const t = mem.create(self.a, CType);
        t.* = .{ .is };
        return t;
    }

    pub fn pointer_to(self: *Types, t: *const CType) *const CType { return self.made(.{ .pointer = t }); }

    /// 没人用过的名字；name 本身没被占就是它
    pub fn claim(self: *Types, name: []const u8) []const u8 {
        const want = safe(self.a, name);
        const n = self.taken.get_or_put(self.a, want, 0);
        n.* += 1;
        if (n.* == 1) return want;
        while (true) {
            const other = fmt.alloc_print(self.a, $"{want}_{n.*}");
            if (!self.taken.contains(other)) {
                self.taken.put(self.a, other, 1);
                return other;
            }
            self.taken.get_ptr(want).!.* += 1;
        }
    }

    pub fn of(self: *Types, q: Qual) *const CType {
        if (is_va(q.text)) return self.made(.va);
        return self.parse(if (q.real.len != 0) q.real else q.text);
    }

    pub fn parse(self: *Types, s: []const u8) *const CType {
        if (is_va(s.trim())) return self.made(.va);
        var p = Parser{ .t = self, .s };
        return p.whole();
    }

    /// 占多大、照多大对齐（x86-64；union、位域要自己算）
    pub fn layout(self: *Types, t: *const CType) [2]u64 {
        return switch (t.is) {
            .void_, .odd, .function => .{ 1, 1 },
            .bool_ => .{ 1, 1 },
            .int => |x| .{ x.bits / 8, x.bits / 8 },
            .float => |bits| .{ bits / 8, bits / 8 },
            .pointer, .va => .{ 8, 8 },
            .array => |x| {
                const e = self.layout(x.of);
                return .{ e[0] * x.n, e[1] };
            },
            .record => |r| {
                var size: u64 = 0;
                var align_to: u64 = #max(1, r.align_to);
                var group: []const u8 = "";
                for *f in r.fields.items {
                    if (f.bits != null and f.group.len != 0 and f.group == group) continue;
                    group = f.group;
                    var e = self.layout(f.type);
                    if (r.is_packed) e[1] = 1;
                    align_to = #max(align_to, e[1]);
                    if (r.is_union) size = #max(size, e[0]) else size = align_up(size, e[1]) + e[0];
                }
                return .{ align_up(size, align_to), align_to };
            },
        };
    }

    // ------------------------------------------------ 写成 basalt

    pub fn text(self: *Types, t: *const CType) []const u8 {
        return switch (t.is) {
            .void_ => "void",
            .bool_ => "bool",
            .int => |x| if (x.char) "u8" else fmt.alloc_print(self.a, $"{if (x.signed) "i" else "u"}{x.bits}"),
            .float => |bits| fmt.alloc_print(self.a, $"f{bits}"),
            .pointer => |to| fmt.alloc_print(self.a, $"?{self.solid(to)}"),
            .array => |x| fmt.alloc_print(self.a, $"[{x.n}]{self.text(x.of)}"),
            .function => |f| self.signature(f),
            .record => |r| r.name,
            .va => "?[*]const u64",
            .odd => |s| fmt.alloc_print(self.a, $"#compile_error(\"C type not translated: {s}\")"),
        };
    }

    /// 指着 to 的、不可空的指针
    pub fn solid(self: *Types, to: *const CType) []const u8 {
        const c = qualified(to);
        return switch (to.is) {
            .void_ => fmt.alloc_print(self.a, $"*{c}anyopaque"),
            .function => |f| fmt.alloc_print(self.a, $"*{self.signature(f)}"),
            .record => |r| fmt.alloc_print(self.a, $"*{c}{r.name}"),
            else => fmt.alloc_print(self.a, $"[*]{c}{self.text(to)}"),
        };
    }

    /// 一排的 / 单个的，明说
    pub fn many(self: *Types, to: *const CType) []const u8 {
        return fmt.alloc_print(self.a, $"[*]{qualified(to)}{self.text(to)}");
    }

    pub fn one(self: *Types, to: *const CType) []const u8 {
        return fmt.alloc_print(self.a, $"*{qualified(to)}{self.text(to)}");
    }

    fn signature(self: *Types, f: *const Sig) []const u8 {
        var out = List(u8).init(self.a);
        out.append_slice("fn (");
        for p, i in f.params, [0..) { out.print($"{if (i == 0) "" else ", "}{self.text(p)}"); }
        if (f.variadic) out.append_slice(if (f.params.len == 0) "..." else ", ...");
        out.print($") {self.text(f.ret)}");
        return out.items;
    }

    /// 全是 0 的值
    pub fn zero(self: *Types, t: *const CType) []const u8 {
        return switch (t.is) {
            .bool_ => "false",
            .int => "0",
            .float => "0.0",
            .pointer, .va => "null",
            .record => |r| fmt.alloc_print(self.a, $"{r.name}{{}}"),
            else => fmt.alloc_print(self.a, $"#zero({self.text(t)})"),
        };
    }
};

/// "struct (unnamed at C:\\a\\b.c:3:9)" → "struct b.c:3:9"：路径的写法（斜杠、转义）两处不一样，只认文件名和行列
pub fn nameless(@arena a: mem.Allocator, s: []const u8) []const u8 {
    // struct (unnamed at C:/x/a.c:3:9)、struct Out::(anonymous union)::(anonymous at a.c:3:9)
    const at = (s.last_index_of(" at ") ?? return s) + " at ".len;
    const path = s[at..].strip_suffix(")") ?? s[at..];
    const from = #max(path.last_index_of("/") ?? 0, path.last_index_of("\\") ?? 0);
    return fmt.alloc_print(a, $"{s[0 .. s.index_of(" ") ?? 0]} {path[from..].trim_start("/\\")}");
}

fn qualified(t: *const CType) []const u8 {
    if (t.is is .array x) return qualified(x.of); // const int (*)[4]：const 写在元素上
    if (t.is_volatile) return if (t.is_const) "const volatile " else "volatile ";
    return if (t.is_const) "const " else "";
}

// System V 上它是一个元素的数组，当参数时退化成指针
fn is_va(s: []const u8) bool {
    if (s.contains("__va_list_tag") and !s.contains("(")) return true;
    return s in .{ "va_list", "__builtin_va_list", "__gnuc_va_list" }; }

/// n 往上取到 to 的倍数；C 那边的大小、位置都是 u64，和这个编译器自己是几位的没关系
pub fn align_up(n: u64, to: u64) u64 { return (n + to - 1) / to * to; }

/// 两个类型在 basalt 里是不是同一个
pub fn same(x: *const CType, y: *const CType) bool {
    if (x == y) return true;
    return switch (x.is) {
        .void_ => y.is == .void_,
        .va => y.is == .va,
        .bool_ => y.is == .bool_,
        .int => |i| if (y.is is .int j) i.bits == j.bits
            and (i.signed == j.signed or i.char or j.char)
            and i.char == j.char
            else false,
        .float => |b| if (y.is is .float c) b == c else false,
        .pointer => |p| if (y.is is .pointer q) p.is_const == q.is_const and same(p, q) else false,
        .array => |v| if (y.is is .array w) v.n == w.n and same(v.of, w.of) else false,
        .record => |r| if (y.is is .record s) r == s else false,
        .function => |f| if (y.is is .function g) f.variadic == g.variadic
            and same(f.ret, g.ret)
            and same_params(f.params, g.params)
            else false,
        .odd => false,
    };
}

fn same_params(x: []*const CType, y: []*const CType) bool {
    if (x.len != y.len) return false;
    for p, q in x, y { if (!same(p, q)) return false; }
    return true;
}

// ---------------------------------------------------------------- 读 C 的写法

const Parser = struct {
    t: *Types,
    s: []const u8,
    at: usize = 0,

    fn skip(self: *Parser) void { while (self.at < self.s.len and self.s[self.at] == ' ') self.at += 1; }

    fn peek(self: *Parser) u8 {
        self.skip();
        return if (self.at < self.s.len) self.s[self.at] else 0;
    }

    fn eat(self: *Parser, c: u8) bool {
        if (self.peek() != c) return false;
        self.at += 1;
        return true;
    }

    fn word(self: *Parser) []const u8 {
        self.skip();
        const from = self.at;
        while (self.at < self.s.len and (ascii.is_ident(self.s[self.at]) or self.s[self.at] == '$')) self.at += 1;
        return self.s[from..self.at];
    }

    // 修饰：const、volatile 要记，别的（restrict、_Nonnull）不管
    fn qualifiers(self: *Parser) [2]bool {
        var is_const = false;
        var is_volatile = false;
        while (true) {
            const from = self.at;
            const w = self.word();
            if (w == "const") is_const = true
            else if (w == "__attribute__") self.balanced()
            else if (w == "volatile") is_volatile = true
            else if (w not in .{ "restrict", "__restrict", "_Nonnull", "_Nullable", "_Atomic" }) {
                self.at = from;
                return .{ is_const, is_volatile };
            }
        }
    }

    fn whole(self: *Parser) *const CType {
        const before = self.qualifiers();
        const base = self.base();
        const after = self.qualifiers();
        return self.declarator(marked(self.t, base, .{ before[0] or after[0], before[1] or after[1] }));
    }

    fn base(self: *Parser) *const CType {
        const t = self.t;
        const from = self.at;
        const w = self.word();
        if (w in .{ "struct", "union", "enum" }) {
            self.skip();
            if (self.peek() == '(') { // struct (unnamed at a.c:3:9)
                self.balanced();
            } else _ = self.word();
            while (self.s[self.at..].starts_with("::")) { // 套在别的里面的：Out::Inner、Out::(anonymous at …)
                self.at += 2;
                if (self.peek() == '(') self.balanced() else _ = self.word();
            }
            const name = nameless(t.a, self.s[from..self.at].trim());
            if (w == "enum") return t.made(.{ .int = .{ .bits = 32, .signed = t.enums.get(name) ?? false } });
            return t.made(.{ .record = t.records.get(name) ?? return t.made(.{ .odd = name }) });
        }
        var longs: u32 = 0;
        var sign: ?bool = null;
        var kind: []const u8 = "";
        var x = w;
        var end = self.at;
        while (true) {
            switch (x) {
                "long" => longs += 1,
                "unsigned" => sign = false,
                "signed" => sign = true,
                "short", "char", "double", "__int128" => kind = x,
                "int" => { if (kind.len == 0) kind = x; },
                else => break,
            }
            end = self.at;
            _ = self.qualifiers();
            x = self.word();
        }
        if (longs != 0 or sign != null or kind.len != 0) {
            self.at = end;
            if (kind == "double")
                return if (longs != 0) t.made(.{ .odd = "long double" }) else t.made(.{ .float = 64 });
            if (kind == "char") return t.made(.{ .int = .{ .bits = 8, .signed = sign ?? true, .char = sign == null } });
            const bits: u16 = if (kind == "short") 16 else if (kind == "__int128") 128 else if (longs >= 2) 64
                else if (longs == 1) long_bits else 32;
            return t.made(.{ .int = .{ .bits, .signed = sign ?? true } });
        }
        switch (w) {
            "void" => return t.made(.void_),
            "_Bool", "bool" => return t.made(.bool_),
            "float" => return t.made(.{ .float = 32 }),
            "_Float16", "__fp16" => return t.made(.{ .float = 16 }),
            else => {},
        }
        if (is_va(w)) return t.made(.va);
        if (t.typedefs.get(w)) |q| return if (q.text == w) t.made(.{ .odd = w }) else t.of(q);
        if (t.records.get(w)) |r| return t.made(.{ .record = r });
        self.at = self.s.len;
        return t.made(.{ .odd = self.s[from..] });
    }

    // 走过一对括号
    fn balanced(self: *Parser) void {
        var deep: usize = 0;
        while (self.at < self.s.len) {
            const c = self.s[self.at];
            self.at += 1;
            if (c == '(') deep += 1;
            if (c == ')') { deep -= 1; if (deep == 0) return; }
        }
    }

    // 星号、括起来的、后面的 [n] 和 (参数)
    fn declarator(self: *Parser, from: *const CType) *const CType {
        var base = from;
        while (self.eat('*') or self.eat('^')) {
            const how = self.qualifiers();
            base = marked(self.t, self.t.pointer_to(base), how);
        }
        if (self.peek() == '(' and self.at + 1 < self.s.len and self.s[self.at + 1] in .{ '*', '^', '(' }) {
            const open = self.at;
            self.balanced();
            const close = self.at;
            base = self.suffix(base);
            const end = self.at;
            var inside = Parser{ .t = self.t, .s = self.s[open + 1 .. close - 1] };
            base = inside.declarator(base);
            self.at = end;
            return base;
        }
        return self.suffix(base);
    }

    fn suffix(self: *Parser, base: *const CType) *const CType {
        const t = self.t;
        if (self.eat('[')) {
            _ = self.qualifiers();
            const n = fmt.parse_int(u64, self.word()) catch 0;
            while (self.at < self.s.len and !self.eat(']')) self.at += 1; // 变长的数组写着变量名
            return t.made(.{ .array = .{ .of = self.suffix(base), .n } });
        }
        if (self.eat('(')) {
            var params = List(*const CType).init(t.a);
            var variadic = false;
            while (!self.eat(')')) {
                if (self.peek() == '.') { self.at += 3; variadic = true; }
                else {
                    const from = self.at;
                    var depth: usize = 0;
                    while (self.at < self.s.len) : (self.at += 1) {
                        const c = self.s[self.at];
                        if (depth == 0 and c in .{ ',', ')' }) break;
                        if (c in .{ '(', '[' }) depth += 1;
                        if (c in .{ ')', ']' }) depth -= 1;
                    }
                    const p = t.parse(self.s[from..self.at]);
                    if (p.is != .void_) params.push(p);
                }
                _ = self.eat(',');
                if (self.at >= self.s.len) break;
            }
            _ = self.qualifiers();
            const f = mem.create(t.a, Sig);
            f.* = .{ .ret = base, .params = params.items, .variadic };
            return t.made(.{ .function = f });
        }
        return base;
    }
};

const long_bits: u16 = if (builtin.os == .windows) 32 else 64; // 编译器在哪跑就当给哪编：树是这台机器的 clang 吐的

fn marked(t: *Types, x: *const CType, how: [2]bool) *const CType {
    if (!how[0] and !how[1]) return x;
    const y = mem.create(t.a, CType);
    y.* = .{ .is = x.is, .is_const = x.is_const or how[0], .is_volatile = x.is_volatile or how[1] };
    return y;
}
