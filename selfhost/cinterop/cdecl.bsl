//*
自己读 C 头文件（toolchain.md 第 4 节“常用声明子集”）：cpp.bsl 预处理好的词 → 声明 → basalt 源码，翻法、次序、名字、跳过的说明都同
cimport.bsl 照 libclang 翻的（同一个头文件两边翻出来逐字一样：测试对照）。认的：typedef、自然布局的结构体（不带属性、位域）、前置声明、
枚举、函数原型（变参、函数指针）、extern 变量、对象式的宏（整数、浮点、字符串常量：自己按 C 的类型规则求值）、函数式的宏（跳过）。
要 clang 才翻得了的（联合、packed / 位域、static inline、__attribute__、认不了的宏……）报 error.unsupported：读 C 头文件退回 libclang。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap};
import basalt.front.load;
import .cpp;
import .cimport;

const Tok = cpp.Tok;

// ------------------------------------------------------------ 类型

const Int = struct { bits: u16, signed: bool };
const Char = enum { plain, signed, unsigned };

// C 的类型（限定符在 Qual 上）
const Ty = union(enum) {
    nothing, // void
    boolean,
    byte: Char, // char：signed char 翻成 i8，别的 u8；指针里 plain char 带 const 的是 C 的字符串
    int: Int,
    float: []const u8, // basalt 的名字：f16、bf16、f32、f64、f80、f128
    pointer: Qual,
    array: Arr,
    func: *Func,
    record: *Rec,
    enumeration: *Enm,
    named: *Typedef,
    known: Known, // stddef.h、stdint.h 里的（size_t……）：cimport 的 known_typedef
};

const Qual = struct { ty: *Ty, is_const: bool = false, is_volatile: bool = false };
const Arr = struct { elem: Qual, len: ?u64 };
const Known = struct { name: []const u8, int: Int };
const Param = struct { name: []const u8, ty: Qual };
const Func = struct { ret: Qual, params: []Param, variadic: bool };
const Field = struct { name: []const u8, ty: Qual };

const Rec = struct {
    tag: []const u8, // struct 后面的名字；没有是空
    typedef_name: []const u8 = "", // 没有名字时给它起名的 typedef（libclang 拼成这个名字）
    is_union: bool,
    fields: ?[]Field = null, // 没有定义（只有前置声明）是 null
    emitted: ?[]const u8 = null,
};

const EnumConst = struct { name: []const u8, value: i64 };

const Enm = struct {
    tag: []const u8,
    typedef_name: []const u8 = "",
    consts: []EnumConst = &.{},
    int: Int = .{ .bits = 32, .signed = false },
    file: u32 = 0,
    emitted: ?[]const u8 = null,
};

const Typedef = struct { name: []const u8, under: Qual, file: u32, state: u8 = 0, emitted: []const u8 = "" }; // state：0 没翻、1 翻着、2 翻完

// 顶层的一项：声明或者宏定义，按在词里的位置排
const Item = union(enum) {
    record: *Rec,
    enumeration: *Enm,
    typedef: *Typedef,
    func: FuncDecl,
    variable: VarDecl,
};

const FuncDecl = struct { name: []const u8, ty: *Func, file: u32, static: bool };
const VarDecl = struct { name: []const u8, ty: Qual, file: u32, static: bool };

pub const Setup = struct {
    triple: []const u8,
    headers: []const []const u8,
    flags: []const []const u8 = &.{},
    strip_prefix: []const []const u8 = &.{},
};

const Parser = struct {
    arena: *mem.Arena,
    pre: *cpp.Pre,
    toks: []const Tok,
    at: usize = 0,
    windows: bool,
    long_double: []const u8, // f80（x86_64）、f128（aarch64……）；Windows 的 arm64 是 f64
    tags: ArenaMap([]const u8, *Rec), // struct / union 的名字 → 记录
    enum_tags: ArenaMap([]const u8, *Enm),
    typedefs: ArenaMap([]const u8, *Typedef),
    enum_values: ArenaMap([]const u8, i64), // 枚举常量（数组长度、后面的枚举值里用）
    items: ArenaList(Item),
    item_pos: ArenaList(usize), // items 各项开头的词的下标（和宏定义排先后）
    nesting: u32 = 0, // 在结构体的字段、参数里：这里第一次出现的 struct / enum 名字 libclang 怎么列不确定，不认

    @arena
    fn al(self: *Parser) mem.Allocator {
        return self.arena.allocator();
    }

    fn peek(self: *Parser) []const u8 {
        return if (self.at < self.toks.len) self.toks[self.at].text else "";
    }

    fn eat(self: *Parser, s: []const u8) bool {
        if (self.at < self.toks.len and self.toks[self.at].text == s and self.toks[self.at].kind != .string) {
            self.at += 1;
            return true;
        }
        return false;
    }

    fn expect(self: *Parser, s: []const u8) !void {
        if (!self.eat(s)) return error.unsupported;
    }

    fn new_ty(self: *Parser, t: Ty) *Ty {
        const p = mem.create(self.al(), Ty);
        p.* = t;
        return p;
    }

    // ------------------------------------------------------------ 声明

    fn top_level(self: *Parser) !void {
        while (self.at < self.toks.len) {
            if (self.eat(";")) continue;
            try self.declaration();
        }
    }

    fn declaration(self: *Parser) !void {
        const start = self.at;
        const file = self.toks[self.at].file;
        var typedef = false;
        var static = false;
        var is_inline = false;
        var base = try self.specifiers(&typedef, &static, &is_inline, start, file);
        if (self.eat(";")) return; // struct X { … }; / enum { … };
        while (true) {
            var name: []const u8 = "";
            var param_names: ?[]Param = null;
            const ty = try self.declarator(base, &name, &param_names);
            if (name.len == 0) return error.unsupported;
            if (typedef) {
                const td = mem.create(self.al(), Typedef);
                td.* = .{ .name, .under = ty, .file };
                // typedef struct { … } X; 这类：没名字的结构体 / 枚举用这个名字（libclang 也是这样拼）
                switch (ty.ty.*) {
                    .record => |r| if (r.tag.len == 0 and r.typedef_name.len == 0) {
                        r.typedef_name = name;
                    },
                    .enumeration => |e| if (e.tag.len == 0 and e.typedef_name.len == 0) {
                        e.typedef_name = name;
                    },
                    else => {},
                }
                self.typedefs.put(name, td);
                self.add(.{ .typedef = td }, start);
            } else if (canonical(ty.ty).* == .func and ty.ty.* != .func) {
                return error.unsupported; // 用函数类型的 typedef 声明的函数
            } else if (ty.ty.* == .func) {
                if (is_inline) return error.unsupported; // inline 的要 C 包装：照旧 libclang
                self.add(.{ .func = .{ .name, .ty = ty.ty.func, .file, .static } }, start);
                if (self.peek() == "{") return error.unsupported; // 头文件里的函数体：照旧 libclang
            } else {
                if (self.eat("=")) return error.unsupported; // 带初值的：照旧 libclang
                self.add(.{ .variable = .{ .name, .ty, .file, .static } }, start);
            }
            if (self.eat(",")) continue;
            try self.expect(";");
            return;
        }
    }

    fn add(self: *Parser, it: Item, pos: usize) void {
        self.items.push(it);
        self.item_pos.push(pos);
    }

    // 说明符：存储类、限定符、类型；结构体 / 枚举的定义在这里登记（顶层的按位置记成一项）
    fn specifiers(self: *Parser, typedef: *bool, static: *bool, is_inline: *bool, start: usize, file: u32) !Qual {
        var q = Qual{ .ty = undefined };
        var have: ?*Ty = null;
        var signed: ?bool = null;
        var longs: u8 = 0;
        var short = false;
        var int_seen = false;
        var char_seen = false;
        var double_seen = false;
        while (self.at < self.toks.len) {
            const t = self.toks[self.at];
            if (t.kind != .ident) break;
            const w = t.text;
            if (w == "typedef") {
                typedef.* = true;
            } else if (w == "extern") {
            } else if (w == "static") {
                static.* = true;
            } else if (w == "inline" or w == "__inline" or w == "__is_inline_") {
                is_inline.* = true;
            } else if (w == "const" or w == "__const") {
                q.is_const = true;
            } else if (w == "volatile" or w == "__volatile__") {
                q.is_volatile = true;
            } else if (w == "restrict" or w == "__restrict" or w == "__restrict__" or w == "__extension__") {
            } else if (w == "signed" or w == "__signed__") {
                signed = true;
            } else if (w == "unsigned") {
                signed = false;
            } else if (w == "short") {
                short = true;
            } else if (w == "long") {
                longs += 1;
            } else if (w == "int") {
                int_seen = true;
            } else if (w == "char") {
                char_seen = true;
            } else if (w == "double") {
                double_seen = true;
            } else if (have == null
                    and (w == "void"
                        or w == "_Bool"
                        or w == "bool"
                        or w == "float"
                        or w == "_Float16"
                        or w == "__bf16"
                        or w == "__float128"
                        or w == "_Float128")) {
                have = self.new_ty(if (w == "void") .nothing
                    else if (w == "_Bool" or w == "bool") .boolean
                    else .{ .float = if (w == "float") "f32"
                        else if (w == "_Float16") "f16"
                        else if (w == "__bf16") "bf16"
                        else "f128" });
            } else if (have == null and (w == "struct" or w == "union")) {
                self.at += 1;
                have = self.new_ty(.{ .record = try self.record_spec(w == "union", start) });
                continue;
            } else if (have == null and w == "enum") {
                self.at += 1;
                have = self.new_ty(.{ .enumeration = try self.enum_spec(start, file) });
                continue;
            } else if (have == null
                    and !int_seen
                    and !char_seen
                    and !double_seen
                    and signed == null
                    and longs == 0
                    and !short
                    and self.typedefs.contains(w)) {
                have = self.new_ty(.{ .named = self.typedefs.get(w).! });
            } else if (have == null
                    and !int_seen
                    and !char_seen
                    and !double_seen
                    and signed == null
                    and longs == 0
                    and !short
                    and known_type(w) != null) {
                have = self.new_ty(.{ .known = .{ .name = w, .int = known_type(w).! } });
            } else if (w.starts_with("__")
                    or w == "_Thread_local"
                    or w == "thread_local"
                    or w == "_Alignas"
                    or w == "alignas"
                    or w == "_Atomic"
                    or w == "_Noreturn"
                    or w == "noreturn"
                    or w == "typeof"
                    or w == "_BitInt"
                    or w == "auto"
                    or w == "register"
                    or w == "constexpr"
                    or w == "_Complex"
                    or w == "wchar_t") {
                return error.unsupported; // __attribute__、__declspec、线程局部、对齐……：照旧 libclang
            } else break;
            self.at += 1;
        }
        if (have) |h| {
            q.ty = h;
            return q;
        }
        if (char_seen) {
            q.ty = self.new_ty(.{ .byte = if (signed) |sg| (if (sg) Char.signed else Char.unsigned) else Char.plain });
            return q;
        }
        if (double_seen) {
            q.ty = self.new_ty(.{ .float = if (longs != 0) self.long_double else "f64" });
            return q;
        }
        if (!(int_seen or short or longs != 0 or signed != null)) return error.unsupported; // 隐式 int、认不了的名字
        const bits: u16 = if (short) 16
            else if (longs >= 2) 64
            else if (longs == 1) (if (self.windows) 32 else 64)
            else 32;
        q.ty = self.new_ty(.{ .int = .{ .bits, .signed = signed ?? true } });
        return q;
    }

    fn record_spec(self: *Parser, is_union: bool, start: usize) !*Rec {
        var tag: []const u8 = "";
        if (self.at < self.toks.len and self.toks[self.at].kind == .ident) {
            tag = self.toks[self.at].text;
            self.at += 1;
        }
        if (tag.len != 0 and self.peek() != "{") {
            if (self.tags.get(tag)) |r| return r;
        }
        var r: *Rec = undefined;
        if (tag.len != 0 and self.tags.get(tag) != null) {
            r = self.tags.get(tag).!;
            if (self.peek() == "{" and r.fields != null) return error.unsupported; // 重复定义
        } else {
            if (self.nesting != 0) return error.unsupported;
            r = mem.create(self.al(), Rec);
            r.* = .{ .tag, .is_union };
            if (tag.len != 0) self.tags.put(tag, r);
            self.add(.{ .record = r }, start); // 前置声明、定义都是顶层的一项（同 libclang 的 struct_decl）
        }
        if (!self.eat("{")) return r;
        if (is_union) return error.unsupported; // 联合翻成一块、字段经 C 包装：照旧 libclang
        var fields = self.arena.list(Field);
        self.nesting += 1;
        defer self.nesting -= 1;
        while (!self.eat("}")) {
            var td = false;
            var st = false;
            var il = false;
            const base = try self.specifiers(&td, &st, &il, start, 0);
            if (td or st or il) return error.unsupported;
            while (true) {
                var name: []const u8 = "";
                var pn: ?[]Param = null;
                const ft = try self.declarator(base, &name, &pn);
                if (name.len == 0 or self.peek() == ":") return error.unsupported; // 匿名成员、位域
                fields.push(.{ .name, .ty = ft });
                if (self.eat(",")) continue;
                try self.expect(";");
                break;
            }
        }
        r.fields = fields.items();
        return r;
    }

    fn enum_spec(self: *Parser, start: usize, file: u32) !*Enm {
        var tag: []const u8 = "";
        if (self.at < self.toks.len and self.toks[self.at].kind == .ident) {
            tag = self.toks[self.at].text;
            self.at += 1;
        }
        if (self.peek() == ":") return error.unsupported; // 写明底下类型的（C23）
        if (tag.len != 0 and self.peek() != "{") return self.enum_tags.get(tag) ?? return error.unsupported;
        if (self.nesting != 0) return error.unsupported;
        const e = mem.create(self.al(), Enm);
        e.* = .{ .tag, .file };
        if (tag.len != 0) self.enum_tags.put(tag, e);
        self.add(.{ .enumeration = e }, start);
        try self.expect("{");
        var consts = self.arena.list(EnumConst);
        var next: i64 = 0;
        var neg = false;
        var big = false;
        while (!self.eat("}")) {
            if (self.at >= self.toks.len or self.toks[self.at].kind != .ident) return error.unsupported;
            const n = self.toks[self.at].text;
            self.at += 1;
            if (self.eat("=")) {
                const s = self.at;
                while (self.at < self.toks.len and self.peek() != "," and self.peek() != "}") self.at += 1;
                const v = try const_int(self, self.toks[s..self.at]);
                next = v;
            }
            consts.push(.{ .name = n, .value = next });
            self.enum_values.put(n, next);
            if (next < 0) neg = true;
            if (next > 0xffffffff or next < -0x80000000) big = true;
            next +%= 1;
            _ = self.eat(",");
        }
        if (big or (neg and consts.items().len != 0 and max_of(consts.items()) > 0x7fffffff)) return error.unsupported; // 要 64 位的：照旧 libclang
        e.consts = consts.items();
        e.int = .{ .bits = 32, .signed = neg }; // 同 clang（非 MSVC）：有负数是 int，不然 unsigned int
        return e;
    }

    // 声明符：指针、名字、括号、函数的参数、数组。base 是说明符给的类型
    fn declarator(self: *Parser, base: Qual, name: *[]const u8, params_out: *?[]Param) !Qual {
        var t = base;
        while (self.eat("*")) {
            var p = Qual{ .ty = self.new_ty(.{ .pointer = t }) };
            while (true) {
                if (self.eat("const")) p.is_const = true
                else if (self.eat("volatile")) p.is_volatile = true
                else if (self.eat("restrict") or self.eat("__restrict") or self.eat("__restrict__")) {} else break;
            }
            t = p;
        }
        // 括号里的是内层的声明符（函数指针）：先记下位置，后缀作用于 t，括号里的再套在外面
        if (self.peek() == "(" and self.at + 1 < self.toks.len and self.toks[self.at + 1].text == "*") {
            self.at += 1;
            const inner_start = self.at;
            var depth: u32 = 1;
            while (self.at < self.toks.len and depth != 0) : (self.at += 1) {
                if (self.peek() == "(") depth += 1;
                if (self.peek() == ")") depth -= 1;
            }
            const inner_end = self.at - 1;
            t = try self.suffixes(t, params_out);
            const save = self.at;
            const save_toks = self.toks;
            self.toks = self.toks[0..inner_end];
            self.at = inner_start;
            var dummy: ?[]Param = null;
            const r = try self.declarator(t, name, &dummy);
            if (self.at != inner_end) return error.unsupported;
            self.toks = save_toks;
            self.at = save;
            return r;
        }
        if (self.at < self.toks.len and self.toks[self.at].kind == .ident and !is_keyword(self.peek())) {
            name.* = self.toks[self.at].text;
            self.at += 1;
        }
        return self.suffixes(t, params_out);
    }

    fn suffixes(self: *Parser, t0: Qual, params_out: *?[]Param) !Qual {
        var t = t0;
        if (self.eat("(")) {
            const f = mem.create(self.al(), Func);
            var ps = self.arena.list(Param);
            var variadic = false;
            if (self.peek() == "void" and self.at + 1 < self.toks.len and self.toks[self.at + 1].text == ")")
                self.at += 1;
            self.nesting += 1;
            defer self.nesting -= 1;
            while (!self.eat(")")) {
                if (self.eat("...")) {
                    variadic = true;
                    continue;
                }
                var td = false;
                var st = false;
                var il = false;
                const pb = try self.specifiers(&td, &st, &il, self.at, 0);
                if (td or st or il) return error.unsupported;
                var pname: []const u8 = "";
                var inner: ?[]Param = null;
                const pt = try self.declarator(pb, &pname, &inner);
                // 数组参数照写的样子（libclang 给的是调整成指针以前的类型）；函数类型的参数不认
                if (pt.ty.* == .func) return error.unsupported;
                ps.push(.{ .name = pname, .ty = pt });
                _ = self.eat(",");
            }
            f.* = .{ .ret = t, .params = ps.items(), .variadic };
            params_out.* = f.params;
            return .{ .ty = self.new_ty(.{ .func = f }) };
        }
        // 数组：从外往里（int a[2][3] 是 2 个 [3]int）
        var dims = self.arena.list(?u64);
        while (self.eat("[")) {
            if (self.eat("]")) {
                dims.push(null);
                continue;
            }
            const s = self.at;
            while (self.at < self.toks.len and self.peek() != "]") self.at += 1;
            const n = try const_int(self, self.toks[s..self.at]);
            try self.expect("]");
            if (n < 0) return error.unsupported;
            dims.push(n as u64);
        }
        var k = dims.len();
        while (k > 0) {
            k -= 1;
            t = .{ .ty = self.new_ty(.{ .array = .{ .elem = t, .len = dims.items()[k] } }) };
        }
        return t;
    }
};

// 跟着 typedef 走到底的类型（cimport 的 get_canonical_type）
fn canonical(t: *Ty) *Ty {
    var x = t;
    while (x.* == .named) x = x.named.under.ty;
    return x;
}

fn max_of(cs: []const EnumConst) i64 {
    var m: i64 = 0;
    for c in cs { m = #max(m, c.value); }
    return m;
}

fn is_keyword(w: []const u8) bool {
    for k in ([_][]const u8{
        "const", "volatile", "restrict", "int", "char", "long", "short", "unsigned", "signed", "void", "struct",
        "union", "enum"
    }) {
        if (w == k) return true;
    }
    return false;
}

// stddef.h、stdint.h 里的类型名（cimport 的 known_typedef 那几个）和整数的样子（算布局、宏的类型用）
fn known_type(n: []const u8) ?Int {
    if (cimport.known_typedef(n)) |b| {
        const signed = b[0] == 'i';
        const bits: u16 = if (b == "usize" or b == "isize") 64
            else (if (b[1..] == "8") 8 else if (b[1..] == "16") 16 else if (b[1..] == "32") 32 else 64);
        return .{ .bits, .signed };
    }
    return null;
}

// ------------------------------------------------------------ 常量表达式（数组长度、枚举值、宏）

const ValKind = enum { int, float, str, boolean };

// 求出来的值：整数按位宽和符号（同 C 的类型）、浮点（f32 / f64 / 长的）、字符串（内容）
const Val = struct {
    kind: ValKind,
    v: i128 = 0,
    int: Int = .{ .bits = 32, .signed = true },
    f: f64 = 0,
    fname: []const u8 = "f64",
    s: []const u8 = "",
};

const Eval = struct {
    p: *Parser,
    toks: []const Tok,
    at: usize = 0,

    fn peek(self: *Eval) []const u8 {
        return if (self.at < self.toks.len) self.toks[self.at].text else "";
    }

    fn expr(self: *Eval) !Val {
        const c = try self.binary(0);
        if (self.peek() == "?") {
            self.at += 1;
            const a = try self.expr();
            if (self.peek() != ":") return error.invalid;
            self.at += 1;
            const b = try self.expr();
            if (a.kind != b.kind or a.kind == .str) return error.unsupported;
            return if (truthy(c)) a else b;
        }
        return c;
    }

    fn binary(self: *Eval, min: u8) !Val {
        var l = try self.unary();
        while (true) {
            const op = self.peek();
            const prec = cpp.binary_prec(op);
            if (prec == 0 or prec < min) return l;
            self.at += 1;
            const r = try self.binary(prec + 1);
            l = try binop(op, l, r);
        }
    }

    fn unary(self: *Eval) !Val {
        const t = self.peek();
        if (t == "-" or t == "+" or t == "~" or t == "!") {
            self.at += 1;
            var v = try self.unary();
            if (v.kind == .str) return error.unsupported;
            if (t == "!") return .{ .kind = .int, .v = if (truthy(v)) 0 else 1 };
            if (v.kind == .boolean) v = .{ .kind = .int, .v = v.v };
            if (v.kind == .float) {
                if (t == "~") return error.invalid;
                if (t == "-") v.f = -v.f;
                return v;
            }
            v.int = promote(v.int);
            if (t == "-") v.v = wrap(0 - v.v, v.int);
            if (t == "~") v.v = wrap(~v.v, v.int);
            return v;
        }
        if (t == "(") {
            // 转换：(类型) 表达式；别的是括号
            if (self.cast_type(self.at + 1)) |ct| {
                self.at = ct.end;
                const v = try self.unary();
                return convert(v, ct.to);
            }
            self.at += 1;
            const v = try self.expr();
            if (self.peek() != ")") return error.invalid;
            self.at += 1;
            return v;
        }
        if (self.at >= self.toks.len) return error.invalid;
        const tok = self.toks[self.at];
        self.at += 1;
        switch (tok.kind) {
            .number => return number(tok.text, self.p.windows),
            .character => return .{ .kind = .int, .v = cpp.char_value(tok.text) ?? return error.unsupported },
            .string => {
                var s = tok.text;
                // 相邻的字符串拼起来
                var all = self.p.arena.list(u8);
                all.append_slice(s);
                while (self.at < self.toks.len and self.toks[self.at].kind == .string) {
                    all.push(' ');
                    all.append_slice(self.toks[self.at].text);
                    self.at += 1;
                }
                s = all.items();
                return .{ .kind = .str, .s = cimport.c_string(self.p.al(), s) ?? return error.unsupported };
            },
            .ident => {
                if (tok.text == "true" or tok.text == "false")
                    return .{ .kind = .boolean, .v = if (tok.text == "true") 1 else 0 };
                if (self.p.enum_values.get(tok.text)) |v| return .{ .kind = .int, .v = v }; // 枚举常量的类型 clang 给 int（C23 以前）
                return error.unsupported; // 函数名、变量、sizeof……：照旧 libclang
            },
            .punct => return error.invalid,
        }
    }

    // (类型)：认基本的整数、浮点和 stdint 的名字；给出转成什么、右括号后面的位置
    const Cast = struct { to: Val, end: usize };

    fn cast_type(self: *Eval, from: usize) ?Cast {
        if (from >= self.toks.len) return null;
        var i = from;
        var signed: ?bool = null;
        var longs: u8 = 0;
        var short = false;
        var chr = false;
        var any = false;
        var to: ?Val = null;
        while (i < self.toks.len and self.toks[i].text != ")") : (i += 1) {
            const w = self.toks[i].text;
            if (self.toks[i].kind != .ident) return null;
            any = true;
            if (w == "unsigned") signed = false
            else if (w == "signed") signed = true
            else if (w == "long") longs += 1
            else if (w == "short") short = true
            else if (w == "char") chr = true
            else if (w == "int" or w == "const") {} else if (w == "float") to = .{ .kind = .float, .fname = "f32" }
            else if (w == "double") to = .{ .kind = .float, .fname = "f64" }
            else if (known_type(w)) |k| to = .{ .kind = .int, .int = k }
            else return null;
        }
        if (!any or i >= self.toks.len) return null;
        if (to == null) {
            const bits: u16 = if (chr) 8
                else if (short) 16
                else if (longs >= 2) 64
                else if (longs == 1) (if (self.p.windows) 32 else 64)
                else 32;
            to = .{ .kind = .int, .int = .{ .bits, .signed = signed ?? true } };
        }
        return .{ .to = to, .end = i + 1 };
    }
};

// 整数转浮点：值都在 64 位以内（无符号的大的按 u64）；不经 128 位的转换（那要宽整数的运行时）
fn int_float(v: i128) f64 {
    return if (v < 0) (v as i64) as f64 else (v as u64) as f64;
}

fn truthy(v: Val) bool {
    return if (v.kind == .float) v.f != 0 else v.v != 0;
}

// 整数提升：比 int 窄的成 int
fn promote(t: Int) Int {
    return if (t.bits < 32) .{ .bits = 32, .signed = true } else t;
}

fn wrap(v: i128, t: Int) i128 {
    const m: i128 = (1 as i128) << (t.bits as u7);
    var x = v % m;
    if (x < 0) x += m;
    if (t.signed and x >= m / 2) x -= m;
    return x;
}

fn convert(v: Val, to: Val) !Val {
    if (v.kind == .str) return error.unsupported;
    if (to.kind == .float) {
        var f = if (v.kind == .float) v.f else int_float(v.v);
        if (to.fname == "f32") f = (f as f32) as f64;
        return .{ .kind = .float, .f, .fname = to.fname };
    }
    if (v.kind == .float) {
        if (v.f != v.f) return error.unsupported;
        if (v.f >= 9.2e18 or v.f <= -9.2e18) return error.unsupported;
        return .{ .kind = .int, .v = wrap((v.f as i64) as i128, to.int), .int = to.int };
    }
    return .{ .kind = .int, .v = wrap(v.v, to.int), .int = to.int };
}

// 通常的算术转换：两个整数类型取哪个
fn common(a: Int, b: Int) Int {
    const x = promote(a);
    const y = promote(b);
    if (x.signed == y.signed) return if (x.bits >= y.bits) x else y;
    const u = if (x.signed) y else x;
    const s = if (x.signed) x else y;
    if (u.bits >= s.bits) return u;
    return s; // 有符号的更宽：装得下无符号的全部值
}

fn binop(op: []const u8, l0: Val, r0: Val) !Val {
    if (l0.kind == .str or r0.kind == .str) return error.unsupported;
    var l = l0;
    var r = r0;
    if (l.kind == .boolean) l = .{ .kind = .int, .v = l.v };
    if (r.kind == .boolean) r = .{ .kind = .int, .v = r.v };
    if (op == "&&" or op == "||") {
        const v = if (op == "&&") truthy(l) and truthy(r) else truthy(l) or truthy(r);
        return .{ .kind = .int, .v = if (v) 1 else 0 };
    }
    if (l.kind == .float or r.kind == .float) {
        const lf = if (l.kind == .float) l.f else int_float(l.v);
        const rf = if (r.kind == .float) r.f else int_float(r.v);
        const name = if (l.kind == .float and r.kind == .float) (if (l.fname == "f64" or r.fname == "f64") "f64"
            else l.fname)
            else if (l.kind == .float) l.fname
            else r.fname;
        if (name != "f32" and name != "f64") return error.unsupported;
        var res: f64 = 0;
        if (op == "+") res = lf + rf
        else if (op == "-") res = lf - rf
        else if (op == "*") res = lf * rf
        else if (op == "/") res = lf / rf
        else {
            const c = if (op == "<") lf < rf
                else if (op == ">") lf > rf
                else if (op == "<=") lf <= rf
                else if (op == ">=") lf >= rf
                else if (op == "==") lf == rf
                else if (op == "!=") lf != rf
                else return error.invalid;
            return .{ .kind = .int, .v = if (c) 1 else 0 };
        }
        if (name == "f32") res = (res as f32) as f64;
        return .{ .kind = .float, .f = res, .fname = name };
    }
    if (op == "<<" or op == ">>") {
        const t = promote(l.int);
        if (r.v < 0 or r.v >= t.bits as i128) return error.unsupported;
        const v = if (op == "<<") wrap(l.v << (r.v as u7), t) else l.v >> (r.v as u7);
        return .{ .kind = .int, .v, .int = t };
    }
    const t = common(l.int, r.int);
    const a = wrap(l.v, t);
    const b = wrap(r.v, t);
    if (op == "==" or op == "!=" or op == "<" or op == ">" or op == "<=" or op == ">=") {
        const c = if (op == "==") a == b
            else if (op == "!=") a != b
            else if (op == "<") a < b
            else if (op == ">") a > b
            else if (op == "<=") a <= b
            else a >= b;
        return .{ .kind = .int, .v = if (c) 1 else 0 };
    }
    var v: i128 = 0;
    if (op == "+") v = a + b
    else if (op == "-") v = a - b
    else if (op == "*") v = a * b
    else if (op == "&") v = a & b
    else if (op == "|") v = a | b
    else if (op == "^") v = a ^ b
    else {
        if (b == 0) return error.unsupported;
        v = if (op == "/") a / b else if (op == "%") a % b else return error.invalid;
    }
    return .{ .kind = .int, .v = wrap(v, t), .int = t };
}

// 整数、浮点字面量 → 值和 C 的类型（同 C 的规则：十进制不带后缀的依次 int、long、long long，十六进制 / 八进制另可无符号）
fn number(text: []const u8, windows: bool) !Val {
    if (cpp.parse_int(text)) |n| {
        const long_bits: u16 = if (windows) 32 else 64;
        var cands = [_]Int{
            .{ .bits = 32, .signed = true },
            .{ .bits = 32, .signed = false },
            .{ .bits = long_bits, .signed = true },
            .{ .bits = long_bits, .signed = false },
            .{ .bits = 64, .signed = true },
            .{ .bits = 64, .signed = false }
        };
        const min_rank: usize = n.longs * 2;
        for c, k in cands, [0..) {
            if (k < min_rank) continue;
            if (n.unsigned and c.signed) continue;
            if (!n.unsigned and n.decimal and !c.signed) continue; // 十进制不带 u 的只取有符号的
            const max: u64 = if (c.signed) ((1 as u64) << ((c.bits - 1) as u6)) - 1
                else if (c.bits == 64) 0xffffffffffffffff
                else ((1 as u64) << (c.bits as u6)) - 1;
            if (n.value <= max) return .{ .kind = .int, .v = n.value as i128, .int = c };
        }
        return error.unsupported;
    }
    // 浮点：后缀 f → float，l → long double（cimport 不翻），没有 → double
    var s = text;
    var fname: []const u8 = "f64";
    const last = s[s.len - 1];
    if (last == 'f' or last == 'F') {
        fname = "f32";
        s = s[0 .. s.len - 1];
    } else if (last == 'l' or last == 'L') {
        fname = "long";
        s = s[0 .. s.len - 1];
    }
    if (s.starts_with("0x") or s.starts_with("0X")) return error.unsupported; // 十六进制的浮点
    var f = fmt.parse_float(f64, s) catch return error.unsupported;
    if (fname == "f32") f = (f as f32) as f64;
    return .{ .kind = .float, .f, .fname };
}

// 数组长度、枚举值：整数常量
fn const_int(p: *Parser, toks: []const Tok) !i64 {
    var e = Eval{ .p = p, .toks = toks };
    const v = e.expr() catch return error.unsupported;
    if (e.at != toks.len or v.kind != .int) return error.unsupported;
    return v.v as i64;
}

// ------------------------------------------------------------ 翻成 basalt（同 cimport.Tr）

const Tr = struct {
    a: mem.Allocator,
    p: *Parser,
    s: Setup,
    module: []const bool,
    out: ArenaList(u8),
    used: ArenaMap([]const u8, bool),
    called: ArenaMap([]const u8, bool), // 同 cimport 的
    seen: ArenaMap([]const u8, bool),
    skipped: ArenaList([]const u8),
    files: []const []const u8,
    own: cpp.ModuleFiles,
    outside: ArenaList(cimport.Outside), // 在模块没写的头文件里的名字
    anon: u32 = 0,
    macros: bool = false, // 跳过了函数式的宏

    fn emit(self: *Tr, text: []const u8) void {
        self.out.append_slice(text);
        self.out.push('\n');
    }

    fn skip(self: *Tr, name: []const u8, why: []const u8) void {
        self.skipped.push(fmt.alloc_print(self.a, $"{name}: {why}"));
    }

    fn claim(self: *Tr, n: []const u8) bool {
        if (self.used.contains(n)) return false;
        self.used.put(n, true);
        return true;
    }

    // 不在这个模块、在包给的文件夹里的头文件：记下它声明的名字
    fn note_outside(self: *Tr, file: u32, name: []const u8) void {
        if (name.len == 0 or file >= self.files.len) return;
        const header = self.own.beside(cpp.slashes(self.a, self.files[file])) ?? return;
        self.outside.push(.{ .name = self.name_of(name), .header });
    }

    fn in_module(self: *Tr, file: u32) bool {
        return file < self.module.len and self.module[file];
    }

    fn name_of(self: *Tr, cn: []const u8) []const u8 {
        var n = cn;
        for p in self.s.strip_prefix {
            if (cn.starts_with(p) and cn.len > p.len and !(cn[p.len] >= '0' and cn[p.len] <= '9')) {
                n = cn[p.len..];
                break;
            }
        }
        if (cimport.reserved(n)) return fmt.alloc_print(self.a, $"{n}_");
        return n;
    }

    // C 的名字 cn 在这边叫什么，占下来：去掉前缀的；去了以后撞上别的就用原来的全名（lua_error 是 error_、luaL_error 照旧叫 luaL_error）。
    // 两个都占了是 null
    fn own_name(self: *Tr, cn: []const u8) ?[]const u8 {
        const n = self.name_of(cn);
        if (self.claim(n)) return n;
        return if (n != cn and !cimport.reserved(cn) and self.claim(cn)) cn else null;
    }

    fn ty(self: *Tr, q: Qual, why: *[]const u8) !?[]const u8 {
        const a = self.a;
        switch (q.ty.*) {
            .named => |td| {
                if (cimport.known_typedef(td.name)) |k| return k;
                if (self.in_module(td.file)) {
                    const r = try self.typedef_decl(td);
                    if (r.len != 0) return r;
                }
                return self.ty(td.under, why);
            },
            .known => |k| return cimport.known_typedef(k.name).!,
            .nothing => return "void",
            .boolean => return "bool",
            .byte => |c| return if (c == .signed) "i8" else "u8",
            .float => |f| return f,
            .int => |i| return fmt.alloc_print(a, $"{if (i.signed) "i" else "u"}{i.bits}"),
            .pointer => |pe| {
                const cq = if (pe.is_const) (if (pe.is_volatile) "const volatile " else "const ")
                    else if (pe.is_volatile) "volatile "
                    else "";
                const pc = canonical(pe.ty);
                if (pc.* == .nothing) return fmt.alloc_print(a, $"?*{cq}anyopaque");
                if (pc.* == .byte)
                    return fmt.alloc_print(a, $"{if (pc.byte == .plain and cq.len != 0) "?[*:0]" else "?[*]"}{cq}u8");
                if (pc.* == .func) return self.fn_ptr(pc.func, why);
                const e = (try self.ty(pe, why)) ?? return null;
                return fmt.alloc_print(a, $"?*{cq}{e}");
            },
            .array => |ar| {
                const e = (try self.ty(ar.elem, why)) ?? return null;
                return if (ar.len) |n| fmt.alloc_print(a, $"[{n}]{e}") else fmt.alloc_print(a, $"?[*]{e}");
            },
            .record => |r| return try self.record(r),
            .enumeration => |e| {
                if (self.in_module(e.file)) {
                    const n = self.enum_decl(e, "");
                    if (n.len != 0) return n;
                }
                return fmt.alloc_print(a, $"{if (e.int.signed) "i" else "u"}{e.int.bits}");
            },
            .func => return error.unsupported,
        }
    }

    // 参数的类型：写成数组的在 C 里就是指针（同 cimport 的 arg_ty）
    fn arg_ty(self: *Tr, t: Qual, why: *[]const u8) !?[]const u8 {
        const own = canonical(t.ty);
        if (own.* != .array) return self.ty(t, why);
        const elem = own.array.elem;
        const e = (try self.ty(elem, why)) ?? return null;
        return fmt.alloc_print(self.a, $"?[*]{if (elem.is_const) "const " else ""}{e}");
    }

    fn fn_ptr(self: *Tr, f: *Func, why: *[]const u8) !?[]const u8 {
        var s = self.p.arena.list(u8);
        s.append_slice("?*fn (");
        for p, i in f.params, [0..) {
            const t = (try self.arg_ty(p.ty, why)) ?? return null;
            if (i != 0) s.append_slice(", ");
            s.append_slice(t);
        }
        if (f.variadic) s.append_slice(if (f.params.len == 0) "..." else ", ...");
        const r = (try self.ty(f.ret, why)) ?? return null;
        s.append_slice(fmt.alloc_print(self.a, $") {r}"));
        return s.items();
    }

    fn record(self: *Tr, r: *Rec) ![]const u8 {
        const a = self.a;
        if (r.emitted) |n| return n;
        if (r.is_union and r.fields != null) return error.unsupported;
        const cname = if (r.tag.len != 0) r.tag else r.typedef_name;
        var name: []const u8 = undefined;
        if (cname.len == 0) {
            self.anon += 1;
            name = fmt.alloc_print(a, $"anon_{self.anon}");
        } else {
            name = self.name_of(cname);
        }
        if (self.called.contains(name) or !self.claim(name)) {
            name = fmt.alloc_print(a, $"{if (r.is_union) "union_" else "struct_"}{name}");
            while (!self.claim(name)) name = fmt.alloc_print(a, $"{name}_");
        }
        r.emitted = name;
        const fields = r.fields ?? {
            self.emit(fmt.alloc_print(a, $"pub const {name} = struct {{}};"));
            return name;
        };
        var body = self.p.arena.list(u8);
        var why: []const u8 = "";
        for f, i in fields, [0..) {
            var fname = f.name;
            if (cimport.reserved(fname)) fname = fmt.alloc_print(a, $"{fname}_");
            const ft = (try self.ty(f.ty, &why)) ?? return error.unsupported; // 字段翻不了：libclang 那边翻成一块
            body.append_slice(fmt.alloc_print(a, $"{if (i == 0) " " else ", "}{fname}: {ft}"));
        }
        if (body.len() != 0) body.push(' ');
        self.emit(fmt.alloc_print(a, $"pub const {name} = struct {{{body.items()}}};"));
        return name;
    }

    fn typedef_decl(self: *Tr, td: *Typedef) ![]const u8 {
        const a = self.a;
        if (td.state != 0) return td.emitted;
        td.state = 1;
        const cn = td.name;
        const ut = canonical(td.under.ty);
        const name = self.name_of(cn);
        if (ut.* == .record) {
            const r = try self.record(ut.record);
            if (r == name) return self.done(td, name);
        }
        if (ut.* == .enumeration) {
            const e = ut.enumeration;
            if (e.tag.len == 0 and self.in_module(e.file)) {
                const n = self.enum_decl(e, cn);
                if (n.len != 0) return self.done(td, n);
            }
        }
        if (ut.* == .func) {
            self.skip(cn, "a function type (its pointers are translated where they're used)");
            return self.done(td, "");
        }
        var why: []const u8 = "";
        const t = (try self.ty(td.under, &why)) ?? {
            self.skip(cn, why);
            return self.done(td, "");
        };
        if (t == name) return self.done(td, name);
        if (!self.claim(name)) {
            self.skip(cn, fmt.alloc_print(a, $"the name '{name}' is taken"));
            return self.done(td, "");
        }
        self.emit(fmt.alloc_print(a, $"pub const {name} = {t};"));
        return self.done(td, name);
    }

    fn done(self: *Tr, td: *Typedef, name: []const u8) []const u8 {
        _ = self;
        td.state = 2;
        td.emitted = name;
        return name;
    }

    fn enum_decl(self: *Tr, e: *Enm, named: []const u8) []const u8 {
        const a = self.a;
        if (e.emitted) |n| return n;
        const it = fmt.alloc_print(a, $"{if (e.int.signed) "i" else "u"}{e.int.bits}");
        const cname = if (named.len != 0) named else if (e.tag.len != 0) e.tag else e.typedef_name;
        var name: []const u8 = it;
        if (cname.len != 0) {
            name = self.name_of(cname);
            if (!self.claim(name)) name = fmt.alloc_print(a, $"enum_{name}");
            _ = self.claim(name);
            self.emit(fmt.alloc_print(a, $"pub const {name} = {it};"));
        }
        e.emitted = name;
        for c in e.consts {
            const n = self.own_name(c.name) ?? {
                self.skip(c.name, fmt.alloc_print(a, $"the name '{self.name_of(c.name)}' is taken"));
                continue;
            };
            const v = if (e.int.signed) fmt.alloc_print(a, $"{c.value}")
                else fmt.alloc_print(a, $"{#bit_cast(u64, c.value) & 0xffffffff}");
            self.emit(fmt.alloc_print(a, $"pub const {n}: {name} = {v};"));
        }
        return name;
    }

    fn function(self: *Tr, d: FuncDecl) !void {
        const a = self.a;
        if (self.seen.contains(d.name)) return;
        self.seen.put(d.name, true);
        const cname = d.name;
        if (d.static) {
            self.skip(cname, "a static function without a body");
            return;
        }
        var why: []const u8 = "";
        const ret = (try self.ty(d.ty.ret, &why)) ?? {
            self.skip(cname, why);
            return;
        };
        var params = self.p.arena.list(u8);
        var pnames = self.p.arena.map([]const u8, bool);
        for p, i in d.ty.params, [0..) {
            const t = (try self.arg_ty(p.ty, &why)) ?? {
                self.skip(cname, why);
                return;
            };
            var pn = if (p.name.len != 0) p.name else fmt.alloc_print(a, $"p{i}");
            if (cimport.reserved(pn)) pn = fmt.alloc_print(a, $"{pn}_");
            while (pnames.contains(pn)) pn = fmt.alloc_print(a, $"{pn}_");
            pnames.put(pn, true);
            params.append_slice(fmt.alloc_print(a, $"{if (i == 0) "" else ", "}{pn}: {t}"));
        }
        const name = self.own_name(cname) ?? {
            self.skip(cname, fmt.alloc_print(a, $"the name '{self.name_of(cname)}' is taken"));
            return;
        };
        if (d.ty.variadic) params.append_slice(if (d.ty.params.len == 0) "..." else ", ...");
        const attr = if (cname != name) fmt.alloc_print(a, $"@link_name(\"{cname}\") ") else "";
        self.emit(fmt.alloc_print(a, $"{attr}pub extern fn {name}({params.items()}) {ret};"));
    }

    fn variable(self: *Tr, d: VarDecl) !void {
        const a = self.a;
        if (self.seen.contains(d.name)) return;
        self.seen.put(d.name, true);
        const cn = d.name;
        if (d.static) {
            self.skip(cn, "a static variable (each C file has its own)");
            return;
        }
        var why: []const u8 = "";
        const t = (try self.ty(d.ty, &why)) ?? {
            self.skip(cn, why);
            return;
        };
        const name = self.own_name(cn) ?? {
            self.skip(cn, fmt.alloc_print(a, $"the name '{self.name_of(cn)}' is taken"));
            return;
        };
        const attr = if (cn != name) fmt.alloc_print(a, $"@link_name(\"{cn}\") ") else "";
        self.emit(fmt.alloc_print(a, $"{attr}pub extern var {name}: {t};"));
    }

    // 对象式的宏：同 cimport 第二趟（clang 求 static const __auto_type __bs_m_X = (X); 的值）
    fn macro(self: *Tr, cn: []const u8) !void {
        const a = self.a;
        const name = self.name_of(cn);
        if (self.used.contains(name)) return;
        const m = self.p.pre.macros.get(cn).!;
        var list = self.p.arena.list(Tok);
        const me = [_]Tok{.{ .kind = .ident, .text = cn, .file = m.file }};
        try self.p.pre.expand_into(&me, &list);
        const expanded = list.items();
        if (expanded.len == 0) {
            self.skip(cn, "a macro that isn't a constant");
            return;
        }
        var e = Eval{ .p = self.p, .toks = expanded };
        const v = e.expr() catch |err| {
            if (err == error.invalid) {
                self.skip(cn, "a macro that isn't a constant");
                return;
            }
            return err;
        };
        if (e.at != expanded.len) return error.unsupported;
        var line: ?[]const u8 = null;
        switch (v.kind) {
            .str => if (cimport.string_lit(a, v.s)) |lit| {
                line = fmt.alloc_print(a, $"pub const {name} = {lit};");
            },
            .int => {
                const t = fmt.alloc_print(a, $"{if (v.int.signed) "i" else "u"}{v.int.bits}");
                line = fmt.alloc_print(a, $"pub const {name}: {t} = {v.v};");
            },
            .float => if ((v.fname == "f32" or v.fname == "f64") and v.f == v.f and v.f - v.f == 0) {
                var lit = fmt.alloc_print(a, $"{v.f}");
                if (lit.index_of(".") == null and lit.index_of("e") == null) lit = fmt.alloc_print(a, $"{lit}.0");
                line = fmt.alloc_print(a, $"pub const {name}: {v.fname} = {lit};");
            },
            .boolean => {},
        }
        const l = line ?? {
            self.skip(cn, "a macro that isn't a number or a string");
            return;
        };
        _ = self.claim(name);
        self.emit(l);
    }
};

// 读：成了给 cimport.Import（同 libclang 翻的）；碰到这边不认的给 error.unsupported（调用方退回 libclang）
pub fn import_module(arena: *mem.Arena, s: Setup) !cimport.Import {
    const a = arena.allocator();
    const pre = try cpp.run(arena, .{ .triple = s.triple, .headers = s.headers, .flags = s.flags });
    const windows = s.triple.index_of("windows") != null or s.triple.index_of("mingw") != null;
    var p = Parser{
        .arena, .pre, .toks = pre.out.items(), .windows,
        .long_double = if (s.triple.starts_with("x86_64")) "f80"
            else if (windows or s.triple.index_of("apple") != null) "f64"
            else "f128", // Apple、Windows 的 ARM64 上同 double
        .tags = arena.map([]const u8, *Rec), .enum_tags = arena.map([]const u8, *Enm),
        .typedefs = arena.map([]const u8, *Typedef),
        .enum_values = arena.map([]const u8, i64), .items = arena.list(Item), .item_pos = arena.list(usize),
    };
    try p.top_level();
    var tr = Tr{
        .a,
        .p = &p,
        .s,
        .module = pre.module.items(),
        .out = arena.list(u8),
        .used = arena.map([]const u8, bool),
        .called = arena.map([]const u8, bool),
        .seen = arena.map([]const u8, bool),
        .skipped = arena.list([]const u8),
        .files = pre.files.items(),
        .own = cpp.ModuleFiles.init(a, pre.files.items(), s.headers, s.flags),
        .outside = arena.list(cimport.Outside)
    };
    tr.emit(fmt.alloc_print(a, $"// 读 C 头文件生成的（selfhost/cinterop/cimport.bsl）：{s.headers.join(a, " ")}"));
    // 第一趟：声明和宏定义按先后（函数式的宏在这里跳过），记下模块里的对象式宏
    var consts = arena.list([]const u8);
    var defined = arena.list(cpp.Macro); // 留到最后的宏（#undef 掉的不算），按定义的先后
    for n in pre.order.items() {
        if (pre.macros.get(n)) |m| defined.push(m);
    }
    for it in p.items.items() {
        if (it is .func f) if (tr.in_module(f.file)) { tr.called.put(tr.name_of(f.name), true); }
    }
    var mi: usize = 0;
    const ms = defined.items();
    for it, k in p.items.items(), [0..) {
        const pos = p.item_pos.items()[k];
        while (mi < ms.len and ms[mi].pos <= pos) : (mi += 1) {
            first_pass_macro(&tr, ms[mi], &consts);
        }
        switch (it) {
            // 结构体：有名字的（typedef 起的名字 libclang 也当成它的名字）在这里翻；枚举都在这里翻
            .record => |r| {
                const name = if (r.tag.len != 0) r.tag else r.typedef_name;
                if (name.len == 0) continue;
                if (tr.in_module(item_file(&p, pos))) _ = try tr.record(r)
                else tr.note_outside(item_file(&p, pos), name);
            },
            .enumeration => |e| if (tr.in_module(e.file)) {
                _ = tr.enum_decl(e, "");
            } else {
                tr.note_outside(e.file, if (e.tag.len != 0) e.tag else e.typedef_name);
                for x in e.consts { tr.note_outside(e.file, x.name); }
            },
            .typedef => |td| if (tr.in_module(td.file)) {
                _ = try tr.typedef_decl(td);
            } else tr.note_outside(td.file, td.name),
            .func => |f| if (tr.in_module(f.file)) {
                try tr.function(f);
            } else tr.note_outside(f.file, f.name),
            .variable => |v| if (tr.in_module(v.file)) {
                try tr.variable(v);
            } else tr.note_outside(v.file, v.name),
        }
    }
    while (mi < ms.len) : (mi += 1) {
        first_pass_macro(&tr, ms[mi], &consts);
    }
    // 第二趟：对象式的宏求值
    for cn in consts.items() { try tr.macro(cn); }
    if (tr.skipped.len() != 0) {
        tr.emit(load.c_skipped_title);
        for x in tr.skipped.items() { tr.emit(fmt.alloc_print(a, $"//   {x}")); }
    }
    for line in cimport.outside_lines(a, tr.outside.items(), |n| => tr.used.contains(n)) { tr.emit(line); }
    var read = arena.list([]const u8);
    for f, i in pre.files.items(), [0..) {
        if (i != 0) read.push(f);
    }
    return .{ .source = tr.out.items(), .wrappers = "", .headers_read = read.items(), .macros = tr.macros };
}

fn item_file(p: *Parser, pos: usize) u32 {
    return if (pos < p.toks.len) p.toks[pos].file else 0;
}

fn first_pass_macro(tr: *Tr, m: cpp.Macro, consts: *ArenaList([]const u8)) void {
    const name = m.name;
    if (!tr.in_module(m.file)) return tr.note_outside(m.file, name);
    if (name.starts_with("__")) return;
    if (m.params != null) {
        tr.macros = true;
        tr.skip(name, "a function-like macro");
        return;
    }
    consts.push(name);
}

const Case = struct { dir: []const u8, header: []const u8, strip: []const []const u8, x86_only: bool = false };

test "自己读 C 头文件：常用声明子集翻出来和 libclang 的逐字一样，认不了的退回" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const dir = toolchain.compiler_dir(a);
    if (dir == null) return; // 不经 basalt 跑时没有
    const tc = toolchain.find(a, dir) ?? return error.not_found;
    const cl = clang.open(a, tc.root) ?? return error.not_found;
    const root = cimport.load_root(tc.runtime);
    const triple = cstr.span(platform.host.triple());
    const cases = [_]Case{
        .{ .dir = "tests/cimport", .header = "decls.h", .strip = &.{ "dc_", "DC_" } },
        .{ .dir = "tests/cases/run/hooks", .header = "wire.h", .strip = &.{} },
        .{ .dir = "tests/cases/run/float_kinds", .header = "floats.h", .strip = &.{"fk_"}, .x86_only = true }, // long double 是 x87 的、__float128：同用例只在 x86_64 上
    };
    var bad: u32 = 0;
    for k in cases {
        if (k.x86_only and platform.host.arch != .x86_64) continue;
        const flags = [_][]const u8{fmt.alloc_print(a, $"-I{root}{k.dir}")};
        const headers = [_][]const u8{k.header};
        const want = cimport.import_module(a, &cl, .{
            .clang_exe = tc.clang,
            .triple,
            .headers = &headers,
            .flags = &flags,
            .strip_prefix = k.strip,
            .macros = false
        });
        try #expect(want.failure == null);
        if (k.header == "decls.h") // 同一个文件夹里带进来的算这个模块的，别的文件夹里的不算
            try #expect(want.source.contains("fn more_count") and !want.source.contains("fn dep_open")
                and want.source.contains("//   dep_open: \"dep/decls_dep.h\""));
        const got = import_module(&arena, .{
            .triple,
            .headers = &headers,
            .flags = &flags,
            .strip_prefix = k.strip
        }) catch |e| {
            io.eprintln($"{k.header}: {e}");
            bad += 1;
            continue;
        };
        if (got.source != want.source) {
            io.eprintln($"{k.header} differs:\n--- libclang\n{want.source}\n--- own\n{got.source}");
            bad += 1;
        }
    }
    try #expect(bad == 0);
    const fb = [_][]const u8{fmt.alloc_print(a, $"-I{root}tests/cimport")};
    const fh = [_][]const u8{"fallback.h"};
    if (import_module(&arena, .{ .triple, .headers = &fh, .flags = &fb })) |_| return error.expected_fallback
    else |e| try #expect(e == error.unsupported);
}

import std.io;
import std.core.c as cstr;
import std.core.testing;
import basalt.platform.toolchain;
import basalt.platform.target as platform;
import .clang;
