//*
函数体：C 的式子和语句 → basalt 的。先求意思一模一样，好看交给后面的人（或者模型）改：
- C 的式子里能藏赋值、++、逗号，basalt 的不能：藏着的先写成单独的语句（out 里攒着的），式子只剩一个值；
  && || ?: 的另一边藏着语句时展开成 if。
- 比较、逻辑的结果在 C 里是 int，这里先留着 bool（Ex.truth），真当数用时才写 as。
- 无符号的加减乘写 +% -% *%；窄的截、换符号写 #trunc、#bit_cast；下标是有符号的，经 off() 当偏移。
- goto、switch 的贯穿都写成带标签的 switch：一段一段是分支，continue :go 3 就是跳到第 3 段。
*//
import std.core.collections.{HashMap, List, RawList, Set};
import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import .ctype.{CType, Record, align_up, safe, same};
import .tree.{Named, Node};
import .index.{Module, align_of, va_tagged};

/// 指针写出来的是哪一种
pub const Shape = enum {
    maybe, // 可空的（变量、字段、函数给的）
    many, // [*]T
    one, // *T：&x
    whole, // *[N]T：数组退化来的，&xs
};

/// 一个值写出来的样子
pub const Ex = struct {
    s: []const u8,
    t: *const CType,
    loose: bool = false, // 有运算符：放进更大的式子里要括起来
    num: ?i128 = null, // 整数常量
    named: bool = false, // 有名字的常量（枚举的）：换了类型还写名字
    truth: bool = false, // s 是 bool，C 里是 int 的 0 / 1
    not: []const u8 = "", // truth 的反面，有现成的写法
    shape: Shape = .maybe,
    literal: bool = false, // 字符串字面量：[*:0]const u8
    slim: ?*const Ex = null, // 展宽以前的
    s_op: []const u8 = "", // 最外面的运算符
    bits: ?u16 = null, // 位域：几位
};

const Frame = struct {
    kind: enum { loop, choice, jumps }, // 循环、C 的 switch、goto 分的段
    label: []const u8 = "",
    used: bool = false, // 标签真用到了
    once: []const u8 = "", // continue 写成 break :这个（步子写不进 while 的那种循环）
    once_used: bool = false,
    marks: []const Mark = &.{}, // jumps：标号在第几段
};
const Mark = struct { id: []const u8, at: []const u8 }; // at：继续到哪个值就是跳过去

pub const Global = struct { name: []const u8, is_fn: bool = false };

/// 翻一个函数
pub const Body = struct {
    m: *Module,
    @arena a: mem.Allocator,
    out: RawList(u8) = .{},
    names: HashMap([]const u8, []const u8) = .{}, // 局部变量的号 → 名字
    used: Set([]const u8) = .{},
    changed: Set([]const u8) = .{}, // 赋过值、取过地址的
    frames: RawList(Frame) = .{},
    ret: *const CType,
    owner: []const u8 = "", // 函数叫什么：static 的局部变量提到外面时带着它
    ended: bool = false, // 刚写的那句走不到后面
    rest: []const u8 = "", // 变参函数：后面那些参数叫什么

    // ------------------------------------------------ 写

    fn line(self: *Body, s: fmt.Interp) void {
        self.out.print(self.a, s);
        self.out.push(self.a, '\n');
        self.ended = false;
    }

    fn text(self: *Body, s: fmt.Interp) []const u8 { return fmt.alloc_print(self.a, s); }

    // 从这里起写的单独收着
    fn begin(self: *Body) RawList(u8) {
        return mem.replace(&self.out, .{});
    }

    fn end(self: *Body, was: RawList(u8)) []const u8 {
        return mem.replace(&self.out, was).items;
    }

    pub fn unique(self: *Body, name: []const u8) []const u8 {
        const want = safe(self.a, name);
        var s = want;
        var n: u32 = 2;
        while (self.used.contains(s) or self.m.types.taken.contains(s) or self.m.mentioned.contains(s)) {
            s = self.text($"{want}_{n}");
            n += 1;
        }
        _ = self.used.put(self.a, s);
        return s;
    }

    // 翻不了的：记下来，写成走到就停
    fn stuck(self: *Body, n: *const Node, why: []const u8) []const u8 {
        self.m.problem(n.line(), why);
        return self.text($"#panic(\"not translated ({self.m.short}:{n.line()}): {why}\")");
    }

    fn stuck_value(self: *Body, n: *const Node, why: []const u8) Ex {
        return .{ .s = self.stuck(n, why), .t = self.type_of(n), .shape = .maybe };
    }

    fn type_of(self: *Body, n: *const Node) *const CType { return self.m.types.of(n.type); }

    // ------------------------------------------------ 值

    fn wrap(self: *Body, e: *const Ex) []const u8 { return if (e.loose) self.text($"({e.s})") else e.s; }

    fn number(self: *Body, v: i128, t: *const CType) Ex {
        return .{ .s = self.text($"{v}"), .t, .num = v, .loose = v < 0 };
    }

    // 从十六进制的数算出来的还写成十六进制（掩码写成十进制就没法读了）
    fn number_like(self: *Body, v: i128, t: *const CType, from: []const *const Ex) Ex {
        var out = self.number(v, t);
        if (v > 9) for e in from { if (is_hex(e.s)) { out.s = self.text($"0x{v:x}"); break; } }
        return out;
    }

    // C 里写的 0x00FF00FF、宏里写的，照样写成十六进制，几位还是几位
    fn hex_as_written(self: *Body, n: *const Node, v: i128) ?[]const u8 {
        const s = self.m.cut_spelled(&n.begin, 24);
        if (!s.starts_with("0x") and !s.starts_with("0X")) return null;
        const digits = s[2..][0 .. s[2..].index_where(|c| => !ascii.is_hex(c)) ?? s.len - 2];
        if ((fmt.parse_int(i128, digits, 16) catch return null) != v) return null;
        return self.text($"0x{digits.to_lower_ascii(self.a)}");
    }

    // 光一个数、没有类型的地方要类型：1 as i32
    fn typed(self: *Body, e: *const Ex) []const u8 {
        const v = self.value(e);
        return if (v.num != null) self.text($"({v.s} as {self.m.types.text(v.t)})") else self.wrap(&v);
    }

    // 比较的结果当数用
    fn value(self: *Body, e: *const Ex) Ex {
        if (!e.truth) return e.*;
        return .{ .s = self.text($"{self.wrap(e)} as {self.m.types.text(e.t)}"), .t = e.t, .loose = true };
    }

    // 当条件用：bool
    fn cond(self: *Body, e: *const Ex) Ex {
        const b = self.m.bool_t;
        if (e.truth) return .{ .s = e.s, .t = b, .loose = e.loose, .not = e.not, .s_op = e.s_op };
        if (e.num) |v| return .{ .s = if (v != 0) "true" else "false", .t = b, .not = if (v != 0) "false" else "true" };
        const s = self.wrap(if (e.slim) |x| x else e);
        return switch (e.t.is) {
            .bool_ => .{ .s = e.s, .t = b, .loose = e.loose, .s_op = e.s_op },
            .pointer => if (e.shape == .maybe) .{
                .s = self.text($"{s} != null"),
                .t = b,
                .loose = true,
                .not = self.text($"{s} == null")
            }
                else .{ .s = "true", .t = b, .not = "false" },
            else => .{ .s = self.text($"{s} != 0"), .t = b, .loose = true, .not = self.text($"{s} == 0") },
        };
    }

    fn opposite(self: *Body, c: *const Ex) []const u8 {
        return if (c.not.len != 0) c.not else self.text($"!{self.wrap(c)}");
    }

    fn truth(self: *Body, c: *const Ex) Ex {
        return .{ .s = c.s, .t = self.m.int_t, .truth = true, .loose = c.loose, .not = c.not };
    }

    // ------------------------------------------------ 指针的几种样子

    // 能给 basalt 里这个类型的变量、参数的
    pub fn plain(self: *Body, e: *const Ex) []const u8 {
        const v = self.value(e);
        const to = v.t.pointee() ?? return v.s;
        const record = to.is == .record;
        const s = self.wrap(&v);
        if (v.literal and !to.is_const and to.is != .void_) return self.text($"#const_cast({s} as [*]const u8)"); // C 的字面量不带 const
        return switch (v.shape) {
            .maybe => v.s,
            .many => if (record) self.text($"{s} as {self.m.types.one(to)}") else v.s,
            .one => if (record or to.is in .{ .void_, .function }) v.s
                else self.text($"{s} as {self.m.types.many(to)}"),
            .whole => if (record) self.text($"{s} as {self.m.types.one(to)}") else v.s,
        };
    }

    fn many(self: *Body, e: *const Ex) []const u8 {
        const to = e.t.pointee() ?? return e.s;
        const s = self.wrap(e);
        if (e.literal) return self.text($"({s} as [*]const u8)");
        return switch (e.shape) {
            .maybe => if (to.is == .record) self.text($"({s}.! as {self.m.types.many(to)})") else self.text($"{s}.!"),
            .many => s,
            .one, .whole => self.text($"({s} as {self.m.types.many(to)})"),
        };
    }

    // 光拿来比、转成数的：类型写明
    fn address(self: *Body, e: *const Ex) []const u8 {
        const to = e.t.pointee() ?? return e.s;
        if (e.shape == .maybe or e.shape == .one and to.is in .{ .record, .void_ }) return e.s;
        if (to.is == .function) return self.text($"({self.wrap(e)} as {self.m.types.solid(to)})");
        return if (to.is == .record) self.text($"({self.wrap(e)} as {self.m.types.one(to)})") else self.many(e);
    }

    // 指着的那一个，当一个位置写
    fn target(self: *Body, e: *const Ex) []const u8 {
        const to = e.t.pointee() ?? return e.s;
        if (e.shape == .one) if (e.s.strip_prefix("&")) |x| return x;
        if (e.shape == .one) return self.text($"{self.wrap(e)}.*");
        if (e.shape == .maybe and to.is == .record) return self.text($"{self.wrap(e)}.!.*");
        if (e.shape == .whole) if (e.s.strip_prefix("&")) |x| return self.text($"{x}[0]");
        return self.text($"{self.many(e)}[0]");
    }

    // 下标 / 偏移的数：无符号的直接用
    fn index(self: *Body, given: *const Ex, in_array: bool) []const u8 {
        const e = self.value(given);
        if (e.num) |v| if (v >= 0) return e.s;
        const x = if (e.slim) |y| y else &e;
        const i = if (x.t.is is .int k) k else return self.text($"{self.wrap(x)} as usize");
        if (!i.signed and !i.char and i.bits < 64) return x.s;
        if (!i.signed or in_array) return self.text($"{self.wrap(x)} as usize");
        self.m.needs_off = true;
        return self.text($"off({self.value(&e).s})");
    }

    fn moved(self: *Body, p: *const Ex, by: *const Ex, back: bool) Ex {
        const n = self.value(by);
        var op = if (back) "-" else "+";
        if (n.num) |v| if (v < 0) {
            op = if (back) "+" else "-";
            return .{ .s = self.text($"{self.many(p)} {op} {-v}"), .t = p.t, .loose = true, .shape = .many };
        };
        const far = self.index(&n, false);
        const tight = ascii_name(far) or far.starts_with("off(") or n.num != null;
        return .{
            .s = self.text($"{self.many(p)} {op} {if (tight) far else self.text($"({far})")}"),
            .t = p.t,
            .loose = true,
            .shape = .many
        };
    }

    fn kept(self: *Body, e: *const Ex) *const Ex {
        const x = mem.create(self.a, Ex);
        x.* = e.*;
        return x;
    }

    // ------------------------------------------------ 转换

    fn to_int(self: *Body, e: *const Ex, to: *const CType) Ex {
        if (to.is == .bool_) return self.cond(e);
        const want = if (to.is is .int k) k else return e.*;
        const name = self.m.types.text(to);
        if (e.truth) { // 比较的结果换个宽度：到当数用的地方再写 as
            var same_truth = e.*;
            same_truth.t = to;
            return same_truth;
        }
        if (e.t.is == .bool_) return .{ .s = self.text($"{self.wrap(e)} as {name}"), .t = to, .loose = true };
        if (e.num) |v| {
            const got = fit(if (is_char(e.t)) fit(v, 8, true) else v, want.bits, want.signed and !want.char);
            return if ((e.named or is_hex(e.s)) and got == v) .{ .s = e.s, .t = to, .num = v, .named = e.named }
                else self.number_like(got, to, &.{e});
        }
        const from = if (e.t.is is .int k) k else return e.*;
        const s = self.wrap(e);
        if (from.char and !want.char) { // char：摆着是 u8，算的时候有符号
            if (want.bits == 8 and !want.signed) return .{ .s = e.s, .t = to, .loose = e.loose };
            const narrow = self.text($"#bit_cast(i8, {e.s})");
            if (want.bits == 8) return .{ .s = narrow, .t = to };
            const wide = if (want.signed) self.text($"{narrow} as {name}")
                else self.text($"#bit_cast({name}, {narrow} as i{want.bits})");
            return .{ .s = wide, .t = to, .loose = want.signed, .slim = self.kept(e) };
        }
        if (want.bits < from.bits) return .{ .s = self.text($"#trunc({name}, {e.s})"), .t = to };
        if (want.bits == from.bits) {
            const alike = (want.signed and !want.char) == (from.signed and !from.char);
            return if (alike) .{ .s = e.s, .t = to, .loose = e.loose }
                else .{ .s = self.text($"#bit_cast({name}, {e.s})"), .t = to };
        }
        if (from.signed and !want.signed)
            return .{ .s = self.text($"#bit_cast({name}, {s} as i{want.bits})"), .t = to };
        const slim = if (e.slim) |x| x else self.kept(e);
        return .{ .s = self.text($"{s} as {name}"), .t = to, .loose = true, .slim = if (from.signed) null else slim };
    }

    // 位置里的值；位域的先展宽成它写的类型
    fn loaded(self: *Body, p: Ex, t: *const CType) Ex {
        if (p.bits != null) return .{ .s = self.text($"{p.s} as {self.m.types.text(t)}"), .t, .loose = true };
        var x = p;
        x.t = t;
        return x;
    }

    fn cast(self: *Body, n: *const Node) Ex {
        const to = self.type_of(n);
        const x = n.first();
        if (to.is == .va and self.type_of(x).is == .va) return self.place(x);
        switch (n.word) {
            "LValueToRValue" => {
                return self.loaded(self.place(x), to);
            },
            "ArrayToPointerDecay" => {
                if (stripped(x).kind in .{ "StringLiteral", "PredefinedExpr" }) {
                    const s = self.string(stripped(x));
                    return .{ .s, .t = to, .literal = true, .shape = .many };
                }
                const p = self.place(x);
                if (p.s.ends_with(".*") and !p.loose) return .{ .s = p.s[0..^2], .t = to, .shape = .whole };
                return .{ .s = self.text($"&{self.wrap(&p)}"), .t = to, .shape = .whole };
            },
            "FunctionToPointerDecay", "BuiltinFnToFnPtr" => {
                const star = stripped(x);
                if (star.is("UnaryOperator") and star.word == "*") return self.value_of(star.first()); // (*f)(…)
                if (star.decl) |d| if (!self.calling and self.m.variadic.contains(d.name)) { // 自己的变参函数翻成了收一排 u64 的，没有 C 那样的地址
                    self.m.problem(
                        n.line(), self.text($"the address of '{d.name}', a variadic function written here: null")
                    );
                    return .{ .s = "null", .t = to };
                }
                var f = self.value_of(x);
                f.t = to;
                f.shape = .one;
                return f;
            },
            "NullToPointer" => return .{ .s = "null", .t = to },
            "ToVoid" => { self.drop(x); return .{ .s = "", .t = to }; },
            else => {},
        }
        const e = self.value_of(x);
        switch (n.word) {
            "NoOp", "LValueBitCast", "BitCast", "CPointerToObjCPointerCast" => return self.to_pointer(&e, to),
            "IntegralCast", "BooleanToSignedIntegral" => return self.to_int(&e, to),
            "IntegralToBoolean", "PointerToBoolean", "FloatingToBoolean" => return self.cond(&e),
            "IntegralToFloating" => {
                if (e.num) |v| return .{ .s = self.text($"{v}.0"), .t = to, .loose = v < 0 };
                const v = self.value(&e);
                const s = if (v.t.is == .bool_) self.text($"({self.wrap(&v)} as i32)")
                    else if (is_char(v.t)) self.text($"#bit_cast(i8, {v.s})")
                    else self.wrap(&v);
                return .{ .s = self.text($"{s} as {self.m.types.text(to)}"), .t = to, .loose = true };
            },
            "FloatingToIntegral" => {
                if (is_char(to)) return .{ .s = self.text($"#bit_cast(u8, {self.wrap(&e)} as i8)"), .t = to };
                return .{ .s = self.text($"{self.wrap(&e)} as {self.m.types.text(to)}"), .t = to, .loose = true };
            },
            "FloatingCast" => return .{
                .s = self.text($"{self.wrap(&e)} as {self.m.types.text(to)}"),
                .t = to,
                .loose = true
            },
            "IntegralToPointer" => {
                if (e.num == 0) return .{ .s = "null", .t = to };
                const v = self.to_int(&e, self.m.size_t);
                return .{
                    .s = self.text($"#ptr_from_int({self.m.types.text(to)}, {self.wrap(&v)} as usize)"), .t = to
                };
            },
            "PointerToIntegral" => {
                if (e.s == "null") return self.number(0, to);
                const wide = Ex{
                    .s = self.text($"#int_from_ptr({self.address(&e)}) as u64"),
                    .t = self.m.size_t,
                    .loose = true
                };
                return self.to_int(&wide, to);
            },
            else => return self.stuck_value(n, self.text($"the cast {n.word}")),
        }
    }

    fn to_pointer(self: *Body, e: *const Ex, to: *const CType) Ex {
        const from = e.t.pointee() ?? { var x = e.*; x.t = to; return x; };
        const want = to.pointee() ?? { var x = e.*; x.t = to; return x; };
        if (e.s == "null") return .{ .s = "null", .t = to };
        const was_const = from.is_const or e.literal;
        var x = e.*;
        if (e.literal and !want.is_const and want.is != .void_) {
            x.s = self.text($"#const_cast({e.s} as [*]const u8)");
            x.literal = false;
            x.loose = false;
        } else if (was_const and !want.is_const and want.is != .function) {
            x.s = self.text($"#const_cast({e.s})");
            x.loose = false;
        }
        if (from.is_volatile and !want.is_volatile and want.is != .function) {
            x.s = self.text($"#volatile_cast({x.s})");
            x.loose = false;
        }
        x.t = to;
        if (same(from, want) or x.shape == .whole and same_but_const(from, want)) return x;
        if (same_but_const(from, want)) return x;
        // 换了指着的类型
        const s = if (x.literal) self.text($"({x.s} as [*]const u8)") else self.wrap(&x);
        if (x.shape == .maybe) return .{ .s = self.text($"{s} as {self.m.types.text(to)}"), .t = to, .loose = true };
        return .{
            .s = self.text($"{s} as {self.m.types.solid(want)}"), .t = to, .loose = true,
            .shape = if (want.is in .{ .record, .void_, .function }) .one else .many
        };
    }

    // char s[8] = "abc"：数组有多长补多少个 0
    fn chars(self: *Body, n: *const Node, t: *const CType) Ex {
        const s = self.string(n);
        const n_have = c_bytes(self.a, n.value).len;
        const want = if (t.is is .array x) x.n as usize else n_have;
        if (want == n_have + 1) return .{ .s = self.text($"{s[0..^1]}\\x00\".*"), .t };
        if (want <= n_have) return .{ .s = self.text($"{s}.*"), .t };
        return .{ .s = self.text($"{s}.* ++ #zero([{want - n_have}]u8)"), .t, .loose = true };
    }

    fn string(self: *Body, n: *const Node) []const u8 {
        const lit = if (n.is("PredefinedExpr")) n.first() else n;
        const raw = if (lit.value.len != 0) lit.value else return "\"\"";
        return c_string(self.a, raw);
    }

    // ------------------------------------------------ 位置（左值）

    fn place(self: *Body, n: *const Node) Ex {
        const t = self.type_of(n);
        switch (n.kind) {
            "ParenExpr", "ConstantExpr" => return self.place(n.first()),
            "DeclRefExpr" => {
                const d = n.decl.!;
                const name = self.name_of(d);
                if (t.is_volatile and t.is != .record and t.is != .array)
                    return .{ .s = self.text($"(&{name} as {self.m.types.one(t)}).*"), .t };
                return .{ .s = name, .t };
            },
            "UnaryOperator" => switch (n.word) {
                "*" => {
                    const p = self.settled(n.first());
                    return .{ .s = self.target(&p), .t };
                },
                "++", "--" => return self.step(n),
                "__extension__" => return self.place(n.first()),
                else => {},
            },
            "ArraySubscriptExpr" => {
                const flip = self.type_of(&n.inner[0]).pointee() == null; // 2[xs]
                const base = &n.inner[if (flip) 1 else 0];
                const at = &n.inner[if (flip) 0 else 1];
                const p = self.settled(base);
                const i = self.settled(at);
                if (p.shape == .whole and !self.trailing(base)) {
                    if (p.s.strip_prefix("&")) |x| return .{ .s = self.text($"{x}[{self.index(&i, true)}]"), .t };
                }
                const v = self.value(&i);
                if (v.num) |k| if (k < 0) return .{ .s = self.text($"({self.many(&p)} - {-k})[0]"), .t };
                return .{ .s = self.text($"{self.many(&p)}[{self.index(&i, false)}]"), .t };
            },
            "MemberExpr" => return self.member(n),
            "CompoundLiteralExpr" => {
                const v = self.value_of(n.first());
                const name = self.unique("made");
                self.line($"var {name}: {self.m.types.text(t)} = {self.plain(&v)};");
                return .{ .s = name, .t };
            },
            "StringLiteral", "PredefinedExpr" => return .{ .s = self.text($"{self.string(n)}.*"), .t },
            "BinaryOperator", "CompoundAssignOperator" => {
                if (n.word != ",") return self.assign(n);
                self.drop(&n.inner[0]);
                return self.place(&n.inner[1]);
            },
            "StmtExpr", "CallExpr", "ConditionalOperator", "MaterializeTemporaryExpr" => { // 函数给的结构体、?: 选的：先放进变量
                const v = self.value_of(n);
                if (t.is != .record) return v;
                const name = self.unique("got");
                self.line($"var {name} = {v.s};");
                return .{ .s = name, .t };
            },
            "ImplicitCastExpr", "CStyleCastExpr" => return self.value_of(n),
            else => {},
        }
        return self.stuck_value(n, self.text($"{n.kind} {n.word} as a place"));
    }

    fn member(self: *Body, n: *const Node) Ex {
        const t = self.type_of(n);
        const base_t = self.type_of(n.first());
        const of = if (n.is_arrow) base_t.pointee() ?? base_t else base_t;
        const r = if (of.is is .record x) x
            else return self.stuck_value(n, "a member of something that isn't a struct");
        const f = r.field_by_id(n.label) ?? r.field(n.name) ?? return self.stuck_value(
            n, self.text($"the member '{n.name}'")
        );
        var holder: []const u8 = undefined;
        var pointer: []const u8 = undefined; // 指着它的，union 要
        if (n.is_arrow) {
            const p = self.settled(n.first());
            const one = if (p.shape == .maybe) self.text($"{self.wrap(&p)}.!")
                else if (p.shape == .one) self.wrap(&p)
                else "";
            holder = if (one.len == 0) self.target(&p) else if (one.starts_with("&")) one[1..] else one;
            pointer = if (one.len == 0) self.text($"&{holder}") else one;
        } else {
            const p = self.place(n.first());
            holder = self.wrap(&p);
            pointer = self.text($"&{holder}");
        }
        if (r.is_union) {
            const to = if (of.is_const and !f.type.is_const) constant(self.a, f.type) else f.type;
            return .{ .s = self.text($"({pointer} as {self.m.types.one(to)}).*"), .t };
        }
        const group = if (f.group.len != 0) self.text($"{f.group}.") else "";
        return .{ .s = self.text($"{holder}.{group}{f.name}"), .t, .bits = f.bits };
    }

    // 结构体末尾 [0]、[1] 的数组：后面接着的都是它的，下标不能查界
    fn trailing(self: *Body, base: *const Node) bool {
        const x = stripped(base);
        const inner = if (x.kind == "ImplicitCastExpr") stripped(x.first()) else x;
        if (inner.kind != "MemberExpr") return false;
        const t = self.type_of(inner);
        const n = if (t.is is .array k) k.n else return false;
        if (n > 1) return false;
        const base_t = self.type_of(inner.first());
        const of = if (inner.is_arrow) base_t.pointee() ?? return false else base_t;
        const r = if (of.is is .record k) k else return false;
        return r.fields.items.len != 0 and r.fields.items[^1].c_name == inner.name;
    }

    // 要写两遍的（a = a + b 的 a）里不能有函数调用：先放进变量
    fn settled(self: *Body, n: *const Node) Ex {
        const e = self.value_of(n);
        if (!calls(n)) return e;
        const name = self.unique("at");
        self.line($"const {name}: {self.m.types.text(e.t)} = {self.plain(&e)};");
        return .{ .s = name, .t = e.t };
    }

    fn name_of(self: *Body, d: *const Named) []const u8 {
        if (self.names.get(d.id)) |s| return s;
        return self.m.refer(d);
    }

    // ------------------------------------------------ 式子

    pub fn value_of(self: *Body, n: *const Node) Ex {
        const t = self.type_of(n);
        if (t.is is .int k) if (self.m.macro_at(n)) |name| if (self.m.macros.get(name)) |v| { // 宏来的常量留着名字
            const got = fit(v, k.bits, k.signed and !k.char);
            return if (got == v) .{ .s = self.m.macro_name(name, v), .t, .num = v, .named = true }
                else self.number(got, t);
        };
        switch (n.kind) {
            "ParenExpr", "FullExpr", "ExprWithCleanups", "MaterializeTemporaryExpr" => return self.value_of(n.first()),
            "ConstantExpr" => {
                if (fmt.parse_int(i128, n.value)) |v| {
                    if (t.is == .int) return self.number(v, t);
                } else |_| {}
                return self.value_of(n.first());
            },
            "IntegerLiteral" => {
                const s = if (n.value.len != 0) n.value else "0";
                const v = fmt.parse_int(i128, s) catch 0;
                var e = self.number(v, t);
                if (self.hex_as_written(n, v)) |x| e.s = x;
                return e;
            },
            "CharacterLiteral" => {
                const v: i128 = n.code;
                var e = self.number(v, t);
                if (v in [32..126] and v != '\\' and v != '\'') e.s = self.text($"'{#trunc(u8, v as u32):c}'");
                return e;
            },
            "FloatingLiteral" => {
                const s = if (n.value.len != 0) n.value else "0";
                const dotted = if (s.contains(".") or s.contains("E") or s.contains("e") or s.contains("n")) s
                    else self.text($"{s}.0");
                return .{ .s = dotted.to_lower_ascii(self.a).replace(self.a, "e+", "e"), .t };
            },
            "StringLiteral" => return self.chars(n, t),
            "DeclRefExpr" => {
                const d = n.decl.!;
                if (d.kind == "EnumConstantDecl") {
                    const name = self.m.refer(d);
                    return .{ .s = name, .t, .num = self.m.constants.get(d.name), .named = true };
                }
                return .{ .s = self.name_of(d), .t };
            },
            "ImplicitCastExpr", "CStyleCastExpr" => return self.cast(n),
            "UnaryOperator" => return self.unary(n, t),
            "BinaryOperator" => return self.binary(n, t),
            "CompoundAssignOperator" => return self.loaded(self.assign(n), t),
            "ConditionalOperator" => return self.choose(n, t),
            "BinaryConditionalOperator" => return self.elvis(n, t),
            "OpaqueValueExpr" => return self.opaque_value ?? self.stuck_value(n, "an opaque value"),
            "CallExpr" => return self.call(n, t),
            "MemberExpr", "ArraySubscriptExpr", "CompoundLiteralExpr" => { var p = self.place(n); p.t = t; return p; },
            "InitListExpr" => return self.list(n, t),
            "ImplicitValueInitExpr" => return .{ .s = self.m.types.zero(t), .t, .num = if (t.is == .int) 0 else null },
            "UnaryExprOrTypeTraitExpr" => {
                const of = if (n.other) |q| self.m.types.of(q.*) else self.type_of(n.first());
                const what = if (n.name == "sizeof") "#size_of" else "#align_of";
                return .{
                    .s = self.text($"{what}({self.m.types.text(of)}) as {self.m.types.text(t)}"),
                    .t,
                    .loose = true
                };
            },
            "ChooseExpr" => if (n.code != 0) return self.value_of(&n.inner[n.code as usize]), // __builtin_choose_expr：编译期就挑好了
            "OffsetOfExpr" => return self.offset_of(n, t),
            "VAArgExpr" => return self.next_arg(n, t),
            "PredefinedExpr" => return .{ .s = self.string(n), .t, .literal = true, .shape = .many },
            "StmtExpr" => {
                const body = n.first();
                for *x, i in body.inner, [0..) {
                    if (i + 1 == body.inner.len and t.is != .void_) return self.value_of(x);
                    self.stmt(x);
                }
                return .{ .s = "", .t };
            },
            "AtomicExpr" => return self.atomic(n, t),
            "GenericSelectionExpr" => for *x in n.inner { if (x.selected) return self.value_of(&x.inner[^1]); },
            else => {},
        }
        return self.stuck_value(n, n.kind);
    }

    fn unary(self: *Body, n: *const Node, t: *const CType) Ex {
        const x = n.first();
        switch (n.word) {
            "&" => {
                const inner = stripped(x);
                if (inner.is("UnaryOperator") and inner.word == "*") {
                    var p = self.value_of(inner.first());
                    p.t = t;
                    return p;
                }
                const to = t.pointee() ?? return self.stuck_value(n, "the address of something of this type");
                if (to.is == .function) { const f = self.place(x); return .{ .s = f.s, .t, .shape = .one }; }
                if (inner.is("ArraySubscriptExpr") and self.type_of(&inner.inner[0]).pointee() != null) {
                    const base = self.value_of(&inner.inner[0]);
                    const i = self.value_of(&inner.inner[1]);
                    var p = self.moved(&base, &i, false);
                    if (i.num == 0) p = .{ .s = self.many(&base), .t, .shape = .many };
                    p.t = t;
                    return p;
                }
                const p = self.place(x);
                if (p.s.ends_with(".*") and !p.loose) return .{ .s = p.s[0..^2], .t, .shape = .one };
                return .{ .s = self.text($"&{self.wrap(&p)}"), .t, .shape = .one };
            },
            "*" => { var p = self.place(n); p.t = t; return p; },
            "++", "--" => {
                if (!n.is_postfix) return self.loaded(self.step(n), t);
                const p = self.place(x);
                const was = self.unique("was");
                self.line($"const {was}: {self.m.types.text(t)} = {p.s};");
                self.step_at(&p, n.word == "++");
                return .{ .s = was, .t };
            },
            "!" => {
                const e = self.value_of(x);
                const c = self.cond(&e);
                return .{
                    .s = self.opposite(&c),
                    .t,
                    .truth = true,
                    .loose = c.not.len != 0 and c.not.len > 5,
                    .not = c.s
                };
            },
            "-" => {
                const v = self.value(&self.value_of(x));
                if (v.num) |k| if (t.is is .int i) return self.number_like(fit(-k, i.bits, i.signed), t, &.{&v});
                if (t.is is .int i)
                    if (!i.signed) return .{ .s = self.text($"0 -% {self.wrap(&v)}"), .t, .loose = true };
                return .{ .s = self.text($"-{self.wrap(&v)}"), .t, .loose = true };
            },
            "~" => {
                const v = self.value(&self.value_of(x));
                if (v.num) |k| if (t.is is .int i) return self.number_like(fit(~k, i.bits, i.signed), t, &.{&v});
                return .{ .s = self.text($"~{self.wrap(&v)}"), .t, .loose = true };
            },
            "+", "__extension__" => return self.value_of(x),
            else => return self.stuck_value(n, self.text($"the operator {n.word}")),
        }
    }

    fn binary(self: *Body, n: *const Node, t: *const CType) Ex {
        const x = &n.inner[0];
        const y = &n.inner[1];
        switch (n.word) {
            "=" => return self.loaded(self.assign(n), t),
            "," => { self.drop(x); return self.value_of(y); },
            "&&", "||" => return self.logic(n),
            else => {},
        }
        const a = self.value_of(x);
        const b = self.value_of(y);
        if (n.word in .{ "==", "!=", "<", ">", "<=", ">=" }) return self.compare(n.word, &a, &b);
        // 指针的加减
        if (a.t.pointee()) |to| {
            if (b.t.pointee() != null) {
                self.m.needs_gap = true;
                const far = self.text($"gap({self.plain(&a)}, {self.plain(&b)})");
                const size = self.m.types.layout(to)[0];
                const v = Ex{ .s = if (size == 1) far else self.text($"#div_exact({far}, {size})"), .t };
                return if (size == 1) v else .{ .s = self.text($"{far} / {size}"), .t, .loose = true };
            }
            return self.moved(&a, &b, n.word == "-");
        }
        if (b.t.pointee() != null) return self.moved(&b, &a, false);
        return self.arith(n.word, &a, &b, t);
    }

    fn arith(self: *Body, op: []const u8, first: *const Ex, second: *const Ex, t: *const CType) Ex {
        const a = self.value(first);
        const b = self.value(second);
        if (op in .{ "<<", ">>" }) return self.shift(op, &a, &b, t);
        if (a.num != null and b.num != null)
            if (t.is is .int k) if (folded(op, a.num, b.num)) |v| return self.number_like(
                fit(v, k.bits, k.signed),
                t,
                &.{ &a, &b }
            );
        const wraps = if (t.is is .int k) !k.signed and op in .{ "+", "-", "*" } else false;
        const left = if (a.loose and !(chained(op) and a.s_op == op)) self.text($"({a.s})") else a.s;
        return .{
            .s = self.text($"{left} {op}{if (wraps) "%" else ""} {self.wrap(&b)}"), .t, .loose = true, .s_op = op
        };
    }

    fn shift(self: *Body, op: []const u8, a: *const Ex, b: *const Ex, t: *const CType) Ex {
        if (a.num != null and b.num != null) if (t.is is .int k) {
            const v = if (op == "<<") a.num << (b.num as u7) else a.num >> (b.num as u7);
            return self.number_like(fit(v, k.bits, k.signed), t, &.{ a, b });
        };
        const x = if (b.slim) |s| s else b;
        const k = if (x.t.is is .int i) i else return a.*;
        const by = if (b.num != null) b.s
            else if (k.signed or k.char) self.text($"#bit_cast(u{k.bits}, {x.s})")
            else self.wrap(x);
        return .{ .s = self.text($"{self.typed(a)} {op} {by}"), .t, .loose = true };
    }

    fn compare(self: *Body, op: []const u8, first: *const Ex, second: *const Ex) Ex {
        const int = self.m.int_t;
        if (first.truth and second.num == 0 and op in .{ "==", "!=" }) { // (x > 1) != 0，!!x：就是它自己、它的反面
            const c = self.cond(first);
            if (op == "!=") return self.truth(&c);
            return .{
                .s = self.opposite(&c),
                .t = int,
                .truth = true,
                .loose = c.not.len != 0,
                .not = self.wrap(&c)
            };
        }
        const back = switch (op) { "==" => "!=", "!=" => "==", "<" => ">=", ">=" => "<", ">" => "<=", else => ">" };
        var x: []const u8 = undefined;
        var y: []const u8 = undefined;
        if (first.t.pointee() != null or second.t.pointee() != null) {
            if (op in .{ "==", "!=" }) {
                x = if (first.shape == .maybe) self.wrap(first) else self.address(first);
                y = if (second.shape == .maybe) self.wrap(second) else self.address(second);
                if (first.shape != .maybe and second.s == "null" or second.shape != .maybe and first.s == "null")
                    return .{
                        .s = if (op == "==") "false" else "true",
                        .t = int,
                        .truth = true,
                        .not = if (op == "==") "true" else "false"
                    };
            } else {
                const row = if (first.t.pointee()) |p| p.is not in .{ .record, .void_, .function } else false;
                x = if (row) self.many(first) else self.text($"#int_from_ptr({self.plain(first)})");
                y = if (row) self.many(second) else self.text($"#int_from_ptr({self.plain(second)})");
            }
        } else {
            var a = self.value(first);
            var b = self.value(second);
            // c == 'x'：展宽以前就能比
            if (b.num) |v| { if (a.slim) |s| { if (fits_slim(s, v, op)) a = s.*; } }
            else if (a.num) |v| { if (b.slim) |s| { if (fits_slim(s, v, op)) b = s.*; } }
            else if (a.slim) |p| {
                if (b.slim) |q| {
                    if (same(p.t, q.t) and (!is_char(p.t) or op in .{ "==", "!=" })) { a = p.*; b = q.*; }
                }
            }
            x = if (a.num != null and b.num != null) self.typed(&a) else self.wrap(&a);
            y = self.wrap(&b);
            // 浮点：NaN 时反面不是反过来的那个
            const float = a.t.is == .float;
            return .{
                .s = self.text($"{x} {op} {y}"), .t = int, .truth = true, .loose = true,
                .not = if (float and op not in .{ "==", "!=" }) "" else self.text($"{x} {back} {y}")
            };
        }
        return .{
            .s = self.text($"{x} {op} {y}"),
            .t = int,
            .truth = true,
            .loose = true,
            .not = self.text($"{x} {back} {y}")
        };
    }

    // a && b：b 里藏着语句时，a 成立才能做
    fn logic(self: *Body, n: *const Node) Ex {
        const is_and = n.word == "&&";
        const a = self.cond(&self.value_of(&n.inner[0]));
        const was = self.begin();
        const b = self.cond(&self.value_of(&n.inner[1]));
        const extra = self.end(was);
        const int = self.m.int_t;
        if (extra.len == 0) {
            const op = if (is_and) "and" else "or";
            const left = if (a.loose and a.s_op != op and a.s_op in .{ "and", "or" }) self.text($"({a.s})") else a.s;
            const right = if (b.loose and b.s_op in .{ "and", "or" }) self.text($"({b.s})") else b.s;
            return .{ .s = self.text($"{left} {op} {right}"), .t = int, .truth = true, .loose = true, .s_op = op };
        }
        const name = self.unique("both");
        self.line($"var {name} = {a.s};");
        self.line($"if ({if (is_and) name else self.text($"!{name}")}) {{");
        self.out.append_slice(self.a, extra);
        self.line($"{name} = {b.s};");
        self.line($"}}");
        return .{ .s = name, .t = int, .truth = true };
    }

    // c ? a : b
    fn choose(self: *Body, n: *const Node, t: *const CType) Ex {
        const c = self.cond(&self.value_of(&n.inner[0]));
        if (t.is == .void_) {
            self.line($"if ({c.s}) {{");
            self.drop(&n.inner[1]);
            self.line($"}} else {{");
            self.drop(&n.inner[2]);
            self.line($"}}");
            return .{ .s = "", .t };
        }
        var was = self.begin();
        const x = self.value_of(&n.inner[1]);
        const xs = self.end(was);
        was = self.begin();
        const y = self.value_of(&n.inner[2]);
        const ys = self.end(was);
        if (xs.len == 0 and ys.len == 0 and x.s == y.s and x.num == null and same(x.t, y.t)) { // c ? 0 : 0：只剩条件做的事
            if (calls(&n.inner[0])) self.line($"_ = {c.s};");
            return x;
        }
        if (xs.len == 0 and ys.len == 0) {
            if (c.s == "true") return x;
            if (c.s == "false") return y;
            const vx = self.value(&x);
            const vy = self.value(&y);
            const left = if (vx.num != null) self.typed(&vx) else self.branch(&x);
            const right = if (vy.num != null and vx.num == null) self.typed(&vy) else self.branch(&y);
            return .{ .s = self.text($"if ({c.s}) {left} else {right}"), .t, .loose = true };
        }
        const name = self.unique("chosen");
        self.line($"var {name}: {self.m.types.text(t)} = undefined;");
        self.line($"if ({c.s}) {{");
        self.out.append_slice(self.a, xs);
        self.line($"{name} = {self.plain(&x)};");
        self.line($"}} else {{");
        self.out.append_slice(self.a, ys);
        self.line($"{name} = {self.plain(&y)};");
        self.line($"}}");
        return .{ .s = name, .t };
    }

    // ?: 的一边：两边要是同一个类型，指针都写成可空的那种
    fn branch(self: *Body, e: *const Ex) []const u8 {
        if (e.t.pointee() == null) return self.value(e).s;
        const s = self.plain(e);
        if (e.shape == .one and e.t.pointee().!.is == .function)
            return self.text($"({s} as {self.m.types.solid(e.t.pointee().!)})");
        return if (e.shape == .maybe) s else self.text($"({s}) as {self.m.types.text(e.t)}");
    }

    opaque_value: ?Ex = null,

    // a ?: b（GNU）
    fn elvis(self: *Body, n: *const Node, t: *const CType) Ex {
        const x = self.value_of(&n.inner[0]);
        const name = self.unique("some");
        self.line($"var {name}: {self.m.types.text(x.t)} = {self.plain(&x)};");
        const kept = Ex{ .s = name, .t = x.t };
        const c = self.cond(&kept);
        self.line($"if ({self.opposite(&c)}) {{");
        const y = self.value_of(&n.inner[^1]);
        self.line($"{name} = {self.plain(&y)};");
        self.line($"}}");
        return .{ .s = name, .t };
    }

    fn call(self: *Body, n: *const Node, t: *const CType) Ex {
        const head = stripped_casts(n.first());
        if (head.is("DeclRefExpr")) {
            const name = head.decl.!.name;
            if (name.starts_with("__builtin_") or name.starts_with("__sync_") or name == "_byteswap_ulong")
                if (self.builtin(n, name, t)) |e| return e;
        }
        self.calling = true;
        const f = self.value_of(n.first());
        self.calling = false;
        const sig = if (f.t.pointee()) |p| (if (p.is is .function s) s else null) else null;
        var args = List([]const u8).init(self.a);
        for *x, i in n.inner[1..], [0..) {
            const e = self.value_of(x);
            const extra = sig == null or i >= sig.params.len;
            if (va_tagged
                    and e.t.is == .va
                    and head.is("DeclRefExpr")
                    and self.m.is_outside(head.decl.!.name)) {
                args.push(self.text($"&VaTag{{ .stack = {e.s} }}"));
                continue;
            }
            args.push(if (extra) self.loose_arg(&e) else self.plain(&e));
        }
        if (head.is("DeclRefExpr") and self.m.variadic.contains(head.decl.!.name)) { // 自己的变参函数：一格一个
            const fixed = sig.!.params.len;
            var slots = List([]const u8).init(self.a);
            for *x in n.inner[1 + fixed ..] { const e = self.value_of(x); slots.push(self.slot(&e)); }
            args.items[fixed..].fill("");
            args.truncate(fixed);
            args.push(self.text($"&.{{ {slots.items.join(self.a, ", ")} }}"));
        }
        const callee = if (f.shape == .maybe) self.text($"{self.wrap(&f)}.!") else self.wrap(&f);
        return .{ .s = self.text($"{callee}({args.items.join(self.a, ", ")})"), .t };
    }

    // 自己的变参函数的一个实参：放进 u64 的一格
    fn slot(self: *Body, e: *const Ex) []const u8 {
        if (e.t.pointee() != null) {
            if (e.s == "null") return "0";
            return self.text($"#int_from_ptr({self.address(e)})");
        }
        if (e.t.is == .float) return self.text($"#bit_cast(u64, {self.typed_float(e)})");
        const v = self.value(e);
        if (v.num) |k| return self.text($"{fit(k, 64, false)}");
        if (v.t.is == .bool_) return self.text($"{self.wrap(&v)} as u64");
        const k = if (v.t.is is .int i) i else return v.s;
        return if (k.signed) self.text($"#bit_cast(u64, {self.wrap(&v)} as i64)")
            else self.text($"{self.wrap(&v)} as u64");
    }

    // va_arg(ap, T)
    fn next_arg(self: *Body, n: *const Node, t: *const CType) Ex {
        const p = self.place(n.first());
        const got = self.unique("arg");
        self.line($"const {got} = {p.s}.![0];");
        self.line($"{p.s} = {p.s}.! + 1;");
        return switch (t.is) {
            .pointer => .{ .s = self.text($"#ptr_from_int({self.m.types.text(t)}, {got} as usize)"), .t },
            .float => .{ .s = self.text($"#bit_cast(f64, {got})"), .t },
            .int => |k| .{ .s = if (k.bits == 64) (if (k.signed) self.text($"#bit_cast(i64, {got})") else got)
                else if (k.signed) self.text($"#bit_cast(i{k.bits}, #trunc(u{k.bits}, {got}))")
                else self.text($"#trunc(u{k.bits}, {got})"),
                .t },
            else => self.stuck_value(n, "va_arg of this type"),
        };
    }

    // 变参：没有类型的数、字面量要写类型
    fn loose_arg(self: *Body, e: *const Ex) []const u8 {
        if (e.t.is == .float and e.s.len != 0 and ascii.is_digit(e.s[0])) return self.text($"{e.s} as f64");
        if (e.t.pointee() == null) { const v = self.value(e); return if (v.num != null) self.typed(&v) else v.s; }
        if (e.s == "null") return self.text($"null as {self.m.types.text(e.t)}");
        if (e.shape == .maybe) return e.s;
        return self.many(e);
    }

    // __builtin_expect(比较, 0 / 1)：#unlikely、#likely；别的照它的值
    fn expected(self: *Body, x: *const Node, want: *const Node) Ex {
        const usual = self.value_of(want).num;
        var core = x;
        while (core.kind in .{ "ImplicitCastExpr", "ParenExpr", "CStyleCastExpr" }) core = core.first();
        const yes_no = core.is("BinaryOperator") and core.word in .{ "==", "!=", "<", ">", "<=", ">=", "&&", "||" }
            or core.is("UnaryOperator") and core.word == "!";
        if (!yes_no or usual == null or (usual != 0 and usual != 1)) return self.value_of(x);
        const c = self.cond(&self.value_of(core));
        const names = if (usual == 1) .{ "likely", "unlikely" } else .{ "unlikely", "likely" };
        return .{
            .s = self.text($"#{names.0}({c.s})"),
            .t = self.type_of(x),
            .truth = true,
            .not = self.text($"#{names.1}({self.opposite(&c)})")
        };
    }

    fn builtin(self: *Body, n: *const Node, full: []const u8, t: *const CType) ?Ex {
        const args = n.inner[1..];
        const name = full.strip_prefix("__builtin_") ?? full;
        const type_text = self.m.types.text(t);
        switch (name) {
            "va_start", "c23_va_start" => {
                const p = self.place(&args[0]);
                self.line($"{p.s} = {self.rest}.ptr;");
                return .{ .s = "", .t };
            },
            "va_end" => return .{ .s = "", .t },
            "va_copy" => {
                const p = self.place(&args[0]);
                const from = self.place(&args[1]);
                self.line($"{p.s} = {from.s};");
                return .{ .s = "", .t };
            },
            "frame_address" => return .{ .s = "null", .t }, // setjmp 拿它：空的是“别展开栈”
            "assume_aligned" => return self.value_of(&args[0]),
            "__sync_synchronize" => { self.line($"#fence(.seq_cst);"); return .{ .s = "", .t }; },
            "expect", "expect_with_probability" => return self.expected(&args[0], &args[1]),
            "clz", "clzl", "clzll", "ctz", "ctzl", "ctzll", "popcount", "popcountl", "popcountll" => {
                const what = if (name.starts_with("clz")) "clz" else if (name.starts_with("ctz")) "ctz" else "popcount";
                const x = self.value_of(&args[0]);
                return .{ .s = self.text($"#{what}({self.typed(&x)}) as {type_text}"), .t, .loose = true };
            },
            "bswap16", "bswap32", "bswap64" => {
                const x = self.value_of(&args[0]);
                return .{ .s = self.text($"#byte_swap({self.typed(&x)})"), .t };
            },
            "rotateleft32", "rotateleft64", "rotateright32", "rotateright64" => {
                const x = self.value_of(&args[0]);
                const by = self.value_of(&args[1]);
                return .{
                    .s = self.text($"#{if (name.starts_with("rotatel")) "rotl" else "rotr"}({self.typed(&x)}, {by.s})"),
                    .t
                };
            },
            "constant_p" => return self.number(0, t),
            "unreachable" => return .{ .s = "unreachable", .t },
            "trap", "abort" => return .{ .s = "#panic(\"trap\")", .t },
            "prefetch", "assume" => return .{ .s = "", .t },
            "inf", "huge_val" => return .{ .s = "#bit_cast(f64, 0x7ff0000000000000 as u64)", .t },
            "inff", "huge_valf" => return .{ .s = "#bit_cast(f32, 0x7f800000 as u32)", .t },
            "nan" => return .{ .s = "#bit_cast(f64, 0x7ff8000000000000 as u64)", .t },
            "nanf" => return .{ .s = "#bit_cast(f32, 0x7fc00000 as u32)", .t },
            "fabs", "fabsf", "sqrt", "sqrtf", "floor", "floorf", "ceil", "ceilf" => {
                const x = self.value_of(&args[0]);
                const base = name.strip_suffix("f") ?? name;
                return .{ .s = self.text($"#{if (base == "fabs") "abs" else base}({self.typed(&x)})"), .t };
            },
            else => {},
        }
        // 就是 C 库里的那个：memcpy、strlen……
        if (name in .{
            "memcpy", "memmove", "memset", "memcmp", "memchr", "strlen", "strcmp", "strncmp", "strcpy", "strchr", "abs",
            "malloc", "free", "alloca"
        }
            and name != "alloca") return null;
        return self.stuck_value(n, self.text($"the builtin {full}"));
    }

    // __atomic_*、C11 的 atomic_*：内存次序不管写了哪种，都照最严的
    fn atomic(self: *Body, n: *const Node, t: *const CType) Ex {
        const what = n.name.strip_prefix("__atomic_") ?? n.name.strip_prefix("__c11_atomic_") ?? n.name;
        const p = self.value_of(&n.inner[0]);
        const at = if (p.shape == .one) self.wrap(&p) else self.text($"&{self.target(&p)}");
        if (what in .{ "load_n", "load" } and t.is != .void_)
            return .{ .s = self.text($"#atomic_load({at}, .seq_cst)"), .t };
        if (what in .{ "store_n", "store" } and n.inner.len > 2) {
            const v = self.value_of(&n.inner[2]);
            if (n.name == "__atomic_store") return self.stuck_value(n, n.name);
            self.line($"#atomic_store({at}, {self.plain(&v)}, .seq_cst);");
            return .{ .s = "", .t };
        }
        const op: []const u8 = switch (what) {
            "exchange_n", "exchange" => ".xchg", "fetch_add" => ".add", "fetch_sub" => ".sub", "fetch_and" => ".and_",
            "fetch_or" => ".or_", "fetch_xor" => ".xor", else => return self.stuck_value(n, n.name)
        };
        const v = self.value_of(&n.inner[2]);
        const was = self.unique("was");
        self.line($"const {was} = #atomic_rmw({at}, {op}, {self.plain(&v)}, .seq_cst);");
        return .{ .s = was, .t };
    }

    // offsetof(T, a.b[2])
    fn offset_of(self: *Body, n: *const Node, t: *const CType) Ex {
        const parts = n.value.split_once(",") ??
            return self.stuck_value(n, "offsetof");
        var of = self.m.types.parse(parts.head.trim());
        var rest = parts.tail.trim();
        var sum = List(u8).init(self.a);
        while (rest.len != 0) {
            if (sum.items.len != 0) sum.append_slice(" + ");
            if (rest.strip_prefix("[")) |x| {
                const end = x.index_of("]") ?? return self.stuck_value(n, "offsetof");
                const each = if (of.is is .array k) k.of else return self.stuck_value(n, "offsetof");
                sum.print($"{x[0..end]} * #size_of({self.m.types.text(each)})");
                of = each;
                rest = x[end + 1 ..];
                continue;
            }
            rest = rest.strip_prefix(".") ?? rest;
            var end: usize = 0;
            while (end < rest.len and ascii.is_ident(rest[end])) end += 1;
            const r = if (of.is is .record x) x else return self.stuck_value(n, "offsetof");
            const f = r.field(rest[0..end]) ?? return self.stuck_value(n, self.text($"offsetof of '{rest}'"));
            if (r.is_union) sum.append_slice("0") else sum.print($"#offset_of({r.name}, \"{f.name}\")");
            of = f.type;
            rest = rest[end..];
        }
        return .{ .s = self.text($"({sum.items}) as {self.m.types.text(t)}"), .t, .loose = true };
    }

    // { 1, 2 }：全的那种（没写的 clang 补了 0）
    pub fn list(self: *Body, n: *const Node, t: *const CType) Ex {
        switch (t.is) {
            .array => |x| {
                const elem = self.m.types.text(x.of);
                var given = n.inner;
                var rest: usize = 0;
                if (n.filler) { given = n.given(); rest = x.n as usize -| given.len; }
                if (given.len == 1 and stripped(&given[0]).is("StringLiteral")) return self.value_of(&given[0]); // char s[] = { "abc" }
                if (given.len == 0) return .{ .s = self.m.types.zero(t), .t };
                var out = List(u8).init(self.a);
                out.print($"[_]{elem}{{ ");
                for *k, i in given, [0..) {
                    const e = self.value_of(k);
                    out.print($"{if (i == 0) "" else ", "}{self.plain(&e)}");
                }
                out.append_slice(" }");
                if (rest != 0) out.print($" ++ #zero([{rest}]{elem})");
                return .{ .s = out.items, .t, .loose = rest != 0 };
            },
            .record => |r| {
                if (r.is_union) return self.union_list(n, t, r);
                var out = List(u8).init(self.a);
                out.print($"{r.name}{{ ");
                var groups: []const u8 = "";
                var count: usize = 0;
                for *k, i in n.inner, [0..) {
                    if (i >= r.fields.items.len) break;
                    const f = &r.fields.items[i];
                    if (k.is("ImplicitValueInitExpr") and f.group.len == 0) continue;
                    const e = self.value_of(k);
                    if (f.group.len != 0) {
                        if (groups != f.group) {
                            if (groups.len != 0) out.append_slice(" }");
                            out.print($"{if (count == 0) "" else ", "}.{f.group} = .{{ ");
                            groups = f.group;
                            count = 0;
                        }
                        out.print($"{if (count == 0) "" else ", "}.{f.name} = {self.plain(&e)}");
                        count += 1;
                        continue;
                    }
                    if (groups.len != 0) { out.append_slice(" }"); groups = ""; count = 1; }
                    out.print($"{if (count == 0) "" else ", "}.{f.name} = {self.plain(&e)}");
                    count += 1;
                }
                if (groups.len != 0) out.append_slice(" }");
                out.append_slice(" }");
                return .{ .s = if (count == 0) self.text($"{r.name}{{}}") else out.items, .t };
            },
            else => return if (n.inner.len != 0) self.value_of(n.first()) else .{ .s = self.m.types.zero(t), .t },
        }
    }

    fn union_list(self: *Body, n: *const Node, t: *const CType, r: *Record) Ex {
        if (n.inner.len == 0) return .{ .s = self.text($"{r.name}{{}}"), .t };
        if (self.at_module) return self.union_words(n, t, r);
        const want = if (n.decl) |d| d.name else "";
        const f = r.field(want) ?? &r.fields.items[0];
        const e = self.value_of(n.first());
        const name = self.unique("made");
        self.line($"var {name} = {r.name}{{}};");
        self.line($"(&{name} as {self.m.types.one(f.type)}).* = {self.plain(&e)};");
        return .{ .s = name, .t };
    }

    // 全局变量里的 union：照布局摆成字节，写成底下那几个字的常量。放着地址的写不成
    fn union_words(self: *Body, n: *const Node, t: *const CType, r: *Record) Ex {
        const size = self.m.types.layout(t);
        const bytes = mem.alloc(self.a, u8, size[0] as usize);
        bytes.fill(0);
        if (!self.freeze(n, t, bytes)) return self.stuck_value(n, "an address inside a union in a global's value");
        const each = size[1] as usize;
        var out = List(u8).init(self.a);
        var at: usize = 0;
        while (at < bytes.len) : (at += each) {
            var v: u128 = 0;
            for k in [0..each) { v |= bytes[at + k] as u128 << ((k * 8) as u7); }
            out.print($"{if (at == 0) "" else ", "}{v}");
        }
        return .{ .s = self.text($"{r.name}{{ .raw = .{{ {out.items} }} }}"), .t };
    }

    fn freeze(self: *Body, n: *const Node, t: *const CType, out: []u8) bool {
        if (n.is("ImplicitValueInitExpr")) return true;
        if (n.is("InitListExpr")) switch (t.is) {
            .array => |x| {
                const size = self.m.types.layout(x.of)[0] as usize;
                const given = n.given();
                for *k, i in given, [0..) { if (!self.freeze(k, x.of, out[i * size ..][0..size])) return false; }
                return true;
            },
            .record => |r| {
                if (r.is_union) {
                    if (n.inner.len == 0) return true;
                    const f = r.field(if (n.decl) |d| d.name else "") ?? &r.fields.items[0];
                    return self.freeze(n.first(), f.type, out[0 .. self.m.types.layout(f.type)[0] as usize]);
                }
                var at: u64 = 0;
                for *k, i in n.inner, [0..) {
                    if (i >= r.fields.items.len) break;
                    const f = &r.fields.items[i];
                    if (f.bits != null) return false;
                    const e = self.m.types.layout(f.type);
                    at = align_up(at, e[1]);
                    if (!self.freeze(k, f.type, out[at as usize ..][0 .. e[0] as usize])) return false;
                    at += e[0];
                }
                return true;
            },
            else => return n.inner.len == 0 or self.freeze(n.first(), t, out),
        };
        const lit = stripped_casts(n);
        if (lit.is("StringLiteral") and t.is == .array) {
            const s = c_bytes(self.a, lit.value);
            const m = #min(s.len, out.len);
            mem.copy(out[0..m], s[0..m]);
            return true;
        }
        const e = self.value_of(n);
        var v: i128 = 0;
        if (t.is is .float bits) {
            const x = fmt.parse_float(f64, e.s) catch return false;
            v = if (bits == 32) #bit_cast(u32, x as f32) else #bit_cast(u64, x);
        } else if (e.s != "null") v = e.num ?? return false;
        for *b, i in out, [0..) { b.* = #trunc(u8, #bit_cast(u128, v) >> ((i * 8) as u7)); }
        return true;
    }

    fn typed_float(self: *Body, e: *const Ex) []const u8 {
        return if (e.t.is == .float) self.text($"{self.wrap(e)} as {self.m.types.text(e.t)}") else self.typed(e);
    }

    calling: bool = false, // 正在翻被调的那个函数
    at_module: bool = false, // 正在翻全局变量的初值：不能有语句

    // ------------------------------------------------ 当语句做的式子

    // 只要它做的事，不要值
    pub fn drop(self: *Body, n: *const Node) void {
        switch (n.kind) {
            "ParenExpr", "FullExpr", "ExprWithCleanups" => return self.drop(n.first()),
            "CStyleCastExpr" => if (n.word == "ToVoid") return self.drop(n.first()),
            "CompoundAssignOperator" => { _ = self.assign(n); return; },
            "UnaryOperator" => {
                if (n.word in .{ "++", "--" }) { _ = self.step(n); return; }
                if (n.word == "__extension__") return self.drop(n.first());
            },
            "BinaryOperator" => switch (n.word) {
                "=" => { _ = self.assign(n); return; },
                "," => { self.drop(&n.inner[0]); return self.drop(&n.inner[1]); },
                "&&", "||" => { // a && f()
                    const c = self.cond(&self.value_of(&n.inner[0]));
                    const was = self.begin();
                    self.drop(&n.inner[1]);
                    const inside = self.end(was);
                    if (inside.len == 0) return;
                    self.line($"if ({if (n.word == "&&") c.s else self.opposite(&c)}) {{");
                    self.out.append_slice(self.a, inside);
                    return self.line($"}}");
                },
                else => {},
            },
            "ConditionalOperator" => {
                const c = self.cond(&self.value_of(&n.inner[0]));
                self.line($"if ({c.s}) {{");
                self.drop(&n.inner[1]);
                self.line($"}} else {{");
                self.drop(&n.inner[2]);
                return self.line($"}}");
            },
            else => {},
        }
        const e = self.value_of(n);
        if (e.s.len == 0 or !calls(n) and !e.s.starts_with("#panic") and e.s != "unreachable") return;
        if (e.t.is == .void_ or e.s.starts_with("#panic") or e.s == "unreachable") {
            self.line($"{e.s};");
            self.ended = e.s == "unreachable" or e.s.starts_with("#panic");
        } else self.line($"_ = {e.s};");
    }

    // ++x；给它落在哪（下标里也藏着 ++ 的只能算一遍）
    fn step(self: *Body, n: *const Node) Ex {
        const p = self.place(n.first());
        self.step_at(&p, n.word == "++");
        return p;
    }

    fn step_at(self: *Body, p: *const Ex, plus: bool) void {
        if (p.bits != null) return self.line($"{p.s} {if (plus) "+" else "-"}%= 1;");
        if (p.t.pointee() != null) {
            const by = self.number(1, self.m.int_t);
            const next = self.moved(p, &by, !plus);
            return self.line($"{p.s} = {self.plain(&next)};");
        }
        if (p.t.is == .bool_) return self.line($"{p.s} = {if (plus) "true" else self.text($"!{p.s}")};");
        const wraps = if (p.t.is is .int k) !k.signed or k.char or k.bits < 32 else false; // 窄的在 C 里提到 int 算再截回来
        self.line($"{p.s} {if (plus) "+" else "-"}{if (wraps) "%" else ""}= 1{if (p.t.is == .float) ".0" else ""};");
    }

    // x = y、x += y；给 x 落在哪
    fn assign(self: *Body, n: *const Node) Ex {
        const x = &n.inner[0];
        const y = &n.inner[1];
        if (n.word == "=") {
            const v = self.value_of(y); // 右边先算：左边的下标里有调用的话次序 C 不管
            const p = self.place(x);
            self.store(&p, self.plain(&v), v.num);
            return p;
        }
        const op = n.word[0 .. n.word.len - 1];
        const p = self.place(x);
        const v = self.value_of(y);
        if (p.t.pointee() != null) {
            const next = self.moved(&p, &v, op == "-");
            self.line($"{p.s} = {self.plain(&next)};");
            return p;
        }
        const compute = if (n.other) |q| self.m.types.of(q.*) else p.t;
        const b = self.value(&v);
        if (p.bits != null) {
            const now = Ex{ .s = self.text($"{p.s} as {self.m.types.text(p.t)}"), .t = p.t, .loose = true };
            const got = self.arith(op, &self.to_int(&now, compute), &b, compute);
            self.store(&p, self.to_int(&got, p.t).s, null);
            return p;
        }
        if (same(p.t, compute) and op not in .{ "<<", ">>" }) {
            const wraps = if (p.t.is is .int k) !k.signed and op in .{ "+", "-", "*" } else false;
            self.line($"{p.s} {op}{if (wraps) "%" else ""}= {self.wrap(&b)};");
            return p;
        }
        const wide = if (compute.is == .float) self.as_float(&p, compute) else self.to_int(&p, compute);
        const got = self.arith(op, &wide, &b, compute);
        const back = if (p.t.is == .float) Ex{
            .s = self.text($"{self.wrap(&got)} as {self.m.types.text(p.t)}"),
            .t = p.t
        }
            else if (compute.is == .float) Ex{
                .s = self.text($"{self.wrap(&got)} as {self.m.types.text(p.t)}"),
                .t = p.t
            }
            else self.to_int(&got, p.t);
        self.line($"{p.s} = {back.s};");
        return p;
    }

    // 存进一个位置；位域截到那么多位
    // number：右边是个常数，多少
    fn store(self: *Body, p: *const Ex, v: []const u8, number: ?i128) void {
        const bits = p.bits ?? return self.line($"{p.s} = {v};");
        const signed = if (p.t.is is .int k) k.signed else false;
        if (number) |x| return self.line($"{p.s} = {fit(x, bits, signed)};");
        self.line($"{p.s} = #trunc({if (signed) "i" else "u"}{bits}, {v});");
    }

    fn as_float(self: *Body, e: *const Ex, to: *const CType) Ex {
        if (same(e.t, to)) return e.*;
        const s = if (is_char(e.t)) self.text($"#bit_cast(i8, {e.s})") else self.wrap(e);
        return .{ .s = self.text($"{s} as {self.m.types.text(to)}"), .t = to, .loose = true };
    }

    // ------------------------------------------------ 语句

    pub fn stmt(self: *Body, n: *const Node) void {
        self.m.comments_before(self, n);
        switch (n.kind) {
            "NullStmt" => {},
            "CompoundStmt" => self.block(n.inner),
            "DeclStmt" => for *d in n.inner { self.declare(d, false); },
            "ReturnStmt" => {
                if (n.inner.len == 0) self.line($"return;")
                else {
                    const v = self.value_of(n.first());
                    if (self.ret.is == .void_) { if (v.s.len != 0) self.line($"{v.s};"); self.line($"return;"); }
                    else self.line($"return {self.plain(&v)};");
                }
                self.ended = true;
            },
            "IfStmt" => self.if_stmt(n),
            "WhileStmt" => self.while_stmt(n),
            "DoStmt" => self.do_stmt(n),
            "ForStmt" => self.for_stmt(n),
            "SwitchStmt" => self.switch_stmt(n),
            "BreakStmt" => self.leave(n),
            "ContinueStmt" => self.again(),
            "GotoStmt" => self.jump(n),
            "LabelStmt" => self.stmt(n.first()), // 没人跳过来的
            "AttributedStmt" => for *x in n.inner { if (!x.kind.ends_with("Attr")) self.stmt(x); },
            "GCCAsmStmt", "MSAsmStmt" => {
                const s = self.m.cut_spelled(&n.begin, 80);
                const inside_of = s[(s.index_of("(") ?? 0) ..];
                if (inside_of.len > 3 and inside_of[1..].trim_start().starts_with("\"\"")) return; // 空的：拦着编译器别挪，不用管
                self.line($"{self.stuck(n, "inline assembly")};");
            },
            "IndirectGotoStmt" => self.line($"{self.stuck(n, "a computed goto")};"),
            "CaseStmt", "DefaultStmt" => self.line($"{self.stuck(n, "a case label inside another statement")};"),
            else => self.drop(n),
        }
    }

    // 一块里的几句；有 goto 跳到这一层的标号时分成几段
    pub fn block(self: *Body, nodes: []Node) void {
        const items = self.flat(nodes);
        var marks = List(Mark).init(self.a);
        var starts = List(usize).init(self.a); // 每一段从第几句起
        starts.push(0);
        for n, i in items, [0..) {
            var x = n;
            var any = false;
            while (x.is("LabelStmt")) : (x = x.first()) {
                if (!self.m.jumped.contains(x.label)) continue;
                if (!any and i != 0) starts.push(i);
                any = true;
                marks.push(.{ .id = x.label, .at = self.text($"{starts.items.len - 1}") });
            }
        }
        if (marks.items.len == 0) {
            for n in items { self.stmt(n); }
            return;
        }
        for n in items { if (unlabeled(n).is("DeclStmt")) self.hoist(unlabeled(n)); }
        const label = self.unique("go");
        self.frames.push(self.a, .{ .kind = .jumps, .label, .marks = marks.items });
        self.line($"{label}: switch (0 as u32) {{");
        const count = starts.items.len;
        for from, k in starts.items, [0..) {
            const to = if (k + 1 < count) starts.items[k + 1] else items.len;
            if (k + 1 == count) self.line($"else => {{") else self.line($"{k} => {{");
            for n in items[from..to] { self.stmt_hoisted(n); }
            if (k + 1 < count and !self.ended) self.line($"continue :{label} {k + 1};");
            self.line($"}},");
        }
        self.line($"}}");
        _ = self.frames.pop();
    }

    // 里面有标号、有 goto 从外面跳过来的小块（case 1: { … ret: … }）拆开：名字都不重，不怕串
    fn flat(self: *Body, nodes: []Node) []const *const Node {
        var out = List(*const Node).init(self.a);
        for *n in nodes { self.flatten(n, &out); }
        return out.items;
    }

    fn flatten(self: *Body, n: *const Node, out: *List(*const Node)) void {
        if (n.is("CompoundStmt") and self.opens(n)) { for *k in n.inner { self.flatten(k, out); } return; }
        if (n.is("LabelStmt") and self.opens(unlabeled(n))) { // 标号后面就是要拆开的
            out.push(self.label_at(n.label, self.made(.{ .kind = "NullStmt" })));
            return self.flatten(n.first(), out);
        }
        if (!self.entered(n)) return out.push(n);
        // 从外面跳进循环、if 的里头：拆成标号和跳转
        const parts = n.inner;
        const top = self.made_label("top");
        const next = self.made_label("next");
        const end = self.made_label("end");
        const none = self.made(.{ .kind = "NullStmt" });
        switch (n.kind) {
            "IfStmt" => {
                out.push(self.branch_to(&parts[0], next));
                self.flatten(&parts[1], out);
                if (n.has_else) out.push(self.goto_to(end));
                out.push(self.label_at(next, none));
                if (n.has_else) { self.flatten(&parts[2], out); out.push(self.label_at(end, none)); }
            },
            else => {
                const inside_of = &parts[if (n.is("DoStmt")) 0 else parts.len - 1];
                self.retarget(inside_of, end, next, true, true);
                if (n.is("ForStmt") and !empty(&parts[0])) out.push(&parts[0]);
                out.push(self.label_at(top, none));
                const test_at_top: ?*const Node = if (n.is("DoStmt")) null
                    else if (n.is("ForStmt")) (if (empty(&parts[2])) null else &parts[2])
                    else &parts[parts.len - 2];
                if (test_at_top) |c| out.push(self.branch_to(c, end));
                self.flatten(inside_of, out);
                out.push(self.label_at(next, if (n.is("ForStmt") and !empty(&parts[3])) &parts[3] else none));
                if (n.is("DoStmt")) out.push(self.branch_to(&parts[1], end));
                out.push(self.goto_to(top));
                out.push(self.label_at(end, none));
            },
        }
    }

    // 要拆开的一句
    fn opens(self: *Body, n: *const Node) bool {
        return if (n.is("CompoundStmt")) self.has_mark(n) or has_case(n) else self.entered(n);
    }

    // 循环、if 的里头有标号，跳过来的有在它外面的（从 if 的另一边跳进来也算）；或者有外面那个 switch 的 case
    fn entered(self: *Body, n: *const Node) bool {
        if (n.kind not in .{ "IfStmt", "ForStmt", "WhileStmt", "DoStmt" }) return false;
        if (has_case(n)) return true;
        for *part in n.inner {
            var labels = List([]const u8).init(self.a);
            collect_labels(part, &labels);
            for id in labels.items { if ((self.m.jumped.get(id) ?? 0) > count_jumps(part, id)) return true; }
        }
        return false;
    }

    fn made(self: *Body, n: Node) *Node {
        const x = mem.create(self.a, Node);
        x.* = n;
        return x;
    }

    fn made_label(self: *Body, what: []const u8) []const u8 {
        const id = self.fresh(what);
        self.m.jumped.put(self.a, id, 1);
        return id;
    }

    fn goto_to(self: *Body, id: []const u8) *Node {
        return self.made(.{ .kind = "GotoStmt", .label = id });
    }

    fn label_at(self: *Body, id: []const u8, n: *const Node) *Node {
        return self.made(.{ .kind = "LabelStmt", .label = id, .inner = mem.dupe(self.a, Node, &.{n.*}) });
    }

    // 条件不成立就跳到 id
    fn branch_to(self: *Body, c: *const Node, id: []const u8) *Node {
        return self.made(.{ .kind = "IfStmt", .has_else = true, .begin = c.begin, .inner = mem.dupe(
            self.a, Node, &.{ c.*, Node{ .kind = "CompoundStmt" }, self.goto_to(id).* }
        ) });
    }

    // 属于这个循环的 break、continue 改成跳转
    fn retarget(self: *Body, n: *Node, end: []const u8, next: []const u8, breaks: bool, goes_on: bool) void {
        if (n.is("BreakStmt") and breaks) { n.kind = "GotoStmt"; n.label = end; return; }
        if (n.is("ContinueStmt") and goes_on) { n.kind = "GotoStmt"; n.label = next; return; }
        const loop = n.kind in .{ "ForStmt", "WhileStmt", "DoStmt" };
        for *k in n.inner { self.retarget(k, end, next, breaks and !loop and !n.is("SwitchStmt"), goes_on and !loop); }
    }

    fn has_mark(self: *Body, n: *const Node) bool {
        for *k in n.inner {
            if (self.opens(unlabeled(k))) return true;
            var x: *const Node = k;
            while (x.is("LabelStmt")) : (x = x.first()) { if (self.m.jumped.contains(x.label)) return true; }
        }
        return false;
    }

    // 声明提到了前面：这里只剩赋初值
    fn stmt_hoisted(self: *Body, n: *const Node) void {
        const x = unlabeled(n);
        if (x.is("DeclStmt")) { for *d in x.inner { self.declare(d, true); } } else self.stmt(x);
    }

    fn hoist(self: *Body, n: *const Node) void {
        for *d in n.inner {
            if (!d.is("VarDecl") or d.word in .{ "static", "extern" }) continue;
            const name = self.unique(d.name);
            self.names.put(self.a, d.id, name);
            self.line($"var {name}: {self.m.types.text(self.m.types.of(d.type))} = undefined;");
        }
    }

    fn declare(self: *Body, d: *const Node, hoisted: bool) void {
        switch (d.kind) {
            "VarDecl" => {},
            "RecordDecl", "EnumDecl", "TypedefDecl" => return self.m.local_type(d),
            else => return,
        }
        if (d.word == "extern") { self.names.put(self.a, d.id, self.m.outside(d)); return; }
        if (d.word == "static") {
            const name = self.m.types.claim(self.text($"{self.owner}_{d.name}"));
            self.names.put(self.a, d.id, name);
            self.m.global(d, name);
            return;
        }
        const t = self.m.types.of(d.type);
        const start = init_of(d);
        const e: ?Ex = if (start) |x| self.value_of(x) else null;
        const v = if (e) |*x| self.plain(x) else "undefined";
        if (hoisted) {
            const name = self.names.get(d.id).!;
            if (start != null) self.line($"{name} = {v};");
            return;
        }
        const name = self.unique(d.name);
        self.names.put(self.a, d.id, name);
        const keeps = start != null and !self.changed.contains(d.id);
        if (align_of(d) != 0) self.line($"@align({align_of(d)})");
        self.line($"{if (keeps) "const" else "var"} {name}: {self.m.types.text(t)} = {v};");
    }

    // 一条语句当一块写：{ … }
    fn body(self: *Body, n: *const Node) void {
        if (n.is("CompoundStmt")) self.block(n.inner) else self.stmt(n);
    }

    fn if_stmt(self: *Body, n: *const Node) void {
        const parts = n.inner;
        const c = self.cond(&self.value_of(&parts[0]));
        self.line($"if ({c.s}) {{");
        self.body(&parts[1]);
        var ended = self.ended;
        if (n.has_else and !empty(&parts[2])) {
            const was = self.begin();
            self.stmt(&parts[2]);
            const got = self.end(was);
            ended = ended and self.ended;
            if (parts[2].is("IfStmt") and got.starts_with("if ")) {
                self.out.append_slice(self.a, "} else ");
                self.out.append_slice(self.a, got);
            } else {
                self.line($"}} else {{");
                self.out.append_slice(self.a, got);
                self.line($"}}");
            }
        } else {
            self.line($"}}");
            ended = false;
        }
        self.ended = ended;
    }

    fn open_loop(self: *Body, once: bool) void {
        self.frames.push(self.a, .{
            .kind = .loop,
            .label = self.fresh("loop"),
            .once = if (once) self.fresh("turn") else ""
        });
    }

    var_labels: u32 = 0,

    fn fresh(self: *Body, what: []const u8) []const u8 {
        self.var_labels += 1;
        return self.text($"{what}{self.var_labels}");
    }

    // 循环体写在 got 里：标签用到了才写
    fn close_loop(self: *Body, head: []const u8, got: []const u8, after: []const u8) void {
        const f = self.frames.pop().!;
        const label = if (f.used) self.text($"{f.label}: ") else "";
        self.line($"{label}{head} {{");
        if (f.once_used) {
            self.line($"{f.once}: while (true) {{");
            self.out.append_slice(self.a, got);
            if (!self.ended) self.line($"break;");
            self.line($"}}");
        } else self.out.append_slice(self.a, got);
        self.out.append_slice(self.a, after);
        self.line($"}}");
        self.ended = false;
    }

    // 循环的条件：藏着语句时每圈开头做，不成立就出去
    fn tested(self: *Body, n: ?*const Node) struct { head: []const u8, inside: []const u8 } {
        const x = n ?? return .{ .head = "while (true)", .inside = "" };
        const was = self.begin();
        const c = self.cond(&self.value_of(x));
        const extra = self.end(was);
        if (extra.len == 0) return .{ .head = self.text($"while ({c.s})"), .inside = "" };
        return .{ .head = "while (true)", .inside = self.text($"{extra}if ({self.opposite(&c)}) break;\n") };
    }

    fn while_stmt(self: *Body, n: *const Node) void {
        const test_at_top = self.tested(&n.inner[n.inner.len - 2]);
        self.open_loop(false);
        const was = self.begin();
        self.out.append_slice(self.a, test_at_top.inside);
        self.body(&n.inner[^1]);
        const got = self.end(was);
        self.close_loop(test_at_top.head, got, "");
    }

    fn do_stmt(self: *Body, n: *const Node) void {
        const inside_of = &n.inner[0];
        self.open_loop(continues(inside_of));
        var was = self.begin();
        self.body(inside_of);
        const got = self.end(was);
        const ended = self.ended;
        was = self.begin();
        const c = self.cond(&self.value_of(&n.inner[1]));
        if (c.s != "true") self.line($"if ({self.opposite(&c)}) break;");
        const after = self.end(was);
        self.ended = ended;
        const once_used = self.frames.items[^1].once_used;
        self.close_loop("while (true)", got, if (ended and !once_used) "" else after);
    }

    fn for_stmt(self: *Body, n: *const Node) void {
        if (!empty(&n.inner[0])) self.stmt(&n.inner[0]);
        const test_at_top = self.tested(if (empty(&n.inner[2])) null else &n.inner[2]);
        var was = self.begin();
        if (!empty(&n.inner[3])) self.drop(&n.inner[3]);
        const next_step = self.end(was);
        const simple = next_step.len == 0 or next_step.count("\n") == 1 and !next_step.contains("{");
        self.open_loop(!simple and continues(&n.inner[4]));
        was = self.begin();
        self.out.append_slice(self.a, test_at_top.inside);
        self.body(&n.inner[4]);
        const got = self.end(was);
        const head = if (simple
            and next_step.len != 0) self.text($"{test_at_top.head} : ({next_step.trim().strip_suffix(";") ?? next_step})")
            else test_at_top.head;
        const ended = self.ended;
        const once_used = self.frames.items[^1].once_used;
        self.close_loop(head, got, if (simple or ended and !once_used) "" else next_step);
    }

    // switch 里的一句：case 开头的另起一个分支，别的接在上一个分支后面
    fn part_of(self: *Body, top: *const Node, parts: *List(Part), numbers: *RawList([2]i128)) void {
        var at = top;
        var opened = false;
        while (at.is("CaseStmt") or at.is("DefaultStmt")) {
            if (!opened) { parts.push(.{}); opened = true; }
            const p = &parts.items[^1];
            if (at.is("DefaultStmt")) p.other = true
            else {
                const lo = self.value(&self.value_of(at.first()));
                if (at.inner.len == 3) {
                    const hi = self.value(&self.value_of(&at.inner[1]));
                    p.values.push(self.a, self.text($"in [{lo.s}..{hi.s}]"));
                    numbers.push(self.a, .{ lo.num ?? 0, hi.num ?? 0 });
                } else {
                    p.values.push(self.a, lo.s);
                    numbers.push(self.a, .{ lo.num ?? 0, lo.num ?? 0 });
                }
                if (p.entry.len == 0) p.entry = lo.s;
            }
            at = &at.inner[^1];
        }
        if (parts.items.len == 0) { // 头一个 case 以前的：走不到，声明还算
            if (at.is("DeclStmt")) self.hoist(at);
            return;
        }
        var pieces = List(*const Node).init(self.a);
        self.flatten(at, &pieces);
        for piece in pieces.items {
            var x = piece;
            if (x.is("CaseStmt") or x.is("DefaultStmt")) { // case 写在上一个 case 的大括号里
                self.part_of(x, parts, numbers);
                opened = false;
                continue;
            }
            while (x.is("LabelStmt")) : (x = x.first()) {
                if (!self.m.jumped.contains(x.label)) continue;
                if (!opened) { parts.push(.{}); opened = true; }
                parts.items[^1].labels.push(self.a, x.label);
            }
            parts.items[^1].list.push(self.a, x);
            opened = false;
        }
    }

    fn switch_stmt(self: *Body, n: *const Node) void {
        const v = self.value(&self.value_of(&n.inner[n.inner.len - 2]));
        const inside_of = &n.inner[^1];
        var parts = List(Part).init(self.a);
        var numbers: RawList([2]i128) = .{}; // 写了的值、范围
        var lone = [_]Node{inside_of.*};
        for *top in if (inside_of.is("CompoundStmt")) inside_of.inner else lone[0..] {
            self.part_of(top, &parts, &numbers);
        }
        // 没有自己的值的（default、标号起头的）给一个没人用的数；default 写成 else，继续到它的数就落到那里
        // 没人用的数要是真来了一个就会误进标号那段：换成更宽的整数、数从它够不着的地方起
        const inner = parts.items.any(|p| => p.entry.len == 0 and !p.other);
        const wide = if (!inner) ""
            else if (v.t.is is .int k) (if (k.bits < 64) " as i64" else " as i128")
            else " as i64";
        var free: i128 = if (inner) 1 as i128 << (if (wide == " as i64") 40 as u7 else 70) else 0;
        for *p in parts.items {
            if (p.entry.len != 0) continue;
            while (numbers.items.any(|r| => free >= r[0] and free <= r[1])) free += 1;
            p.entry = self.text($"{free}");
            if (!p.other) p.values.push(self.a, p.entry);
            free += 1;
        }
        for *p in parts.items { for x in p.list.items { if (x.is("DeclStmt")) self.hoist(x); } }
        var marks = List(Mark).init(self.a);
        for *p in parts.items { for id in p.labels.items { marks.push(.{ .id, .at = p.entry }); } }
        self.frames.push(self.a, .{ .kind = .choice, .label = self.fresh("sw"), .marks = marks.items });
        const was = self.begin();
        var other = false;
        for *p, i in parts.items, [0..) {
            const last = i + 1 == parts.items.len;
            other = other or p.other;
            self.line($"{if (p.other) "else" else p.values.items.join(self.a, ", ")} => {{");
            const items = p.list.items;
            for x, k in items, [0..) {
                if (k + 1 == items.len and x.is("BreakStmt")) { self.ended = true; break; } // 末尾的 break：本来就不贯穿
                self.stmt_hoisted(x);
            }
            if (!self.ended and !last) {
                const f = &self.frames.items[^1];
                f.used = true;
                self.line($"continue :{f.label} {parts.items[i + 1].entry};");
            }
            self.line($"}},");
        }
        if (!other) self.line($"else => {{}},");
        const got = self.end(was);
        const f = self.frames.pop().!;
        self.line($"{if (f.used) self.text($"{f.label}: ") else ""}switch ({if (v.num != null) self.typed(&v) else if (wide.len != 0) self.wrap(&v) else v.s}{wide}) {{");
        self.out.append_slice(self.a, got);
        self.line($"}}");
        self.ended = false;
    }

    fn leave(self: *Body, n: *const Node) void {
        var i = self.frames.items.len;
        var crossed = false;
        while (i > 0) {
            i -= 1;
            const f = &self.frames.items[i];
            if (f.kind == .jumps) { crossed = true; continue; }
            if (f.kind == .loop and !crossed and !f.once_used and f.once.len == 0) self.line($"break;")
            else { f.used = true; self.line($"break :{f.label};"); }
            self.ended = true;
            return;
        }
        self.line($"{self.stuck(n, "a break with nothing to leave")};");
    }

    fn again(self: *Body) void {
        var i = self.frames.items.len;
        var crossed = false;
        while (i > 0) {
            i -= 1;
            const f = &self.frames.items[i];
            if (f.kind != .loop) { crossed = true; continue; }
            if (f.once.len != 0) { f.once_used = true; self.line($"break :{f.once};"); }
            else if (crossed) { f.used = true; self.line($"continue :{f.label};"); }
            else self.line($"continue;");
            self.ended = true;
            return;
        }
    }

    fn jump(self: *Body, n: *const Node) void {
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;
            const f = &self.frames.items[i];
            for m in f.marks {
                if (m.id != n.label) continue;
                f.used = true;
                self.line($"continue :{f.label} {m.at};");
                self.ended = true;
                return;
            }
        }
        self.line($"{self.stuck(n, "a goto into another block")};");
        self.ended = true;
    }
};

// switch 的一个分支：哪些值、是不是 default、几句。goto 跳过来的标号在半截里的，从那里另起一个分支
const Part = struct {
    values: RawList([]const u8) = .{}, other: bool = false, list: RawList(*const Node) = .{},
    labels: RawList([]const u8) = .{},
    entry: []const u8 = "", // 继续到哪个值就是来这里
};

// ---------------------------------------------------------------- 小事

// 里面有外面那个 switch 的 case（case 1: { … case 2: … }、循环里的 case）
fn has_case(n: *const Node) bool {
    if (n.is("SwitchStmt")) return false;
    for *k in n.inner { if (k.is("CaseStmt") or k.is("DefaultStmt") or has_case(k)) return true; }
    return false;
}

fn stripped(n: *const Node) *const Node {
    var x = n;
    while (x.kind in .{ "ParenExpr", "ConstantExpr", "FullExpr" }) x = x.first();
    return x;
}

fn stripped_casts(n: *const Node) *const Node {
    var x = n;
    while (x.kind in .{ "ParenExpr", "ConstantExpr", "FullExpr", "ImplicitCastExpr" }) x = x.first();
    return x;
}

fn unlabeled(n: *const Node) *const Node {
    var x = n;
    while (x.is("LabelStmt")) x = x.first();
    return x;
}

pub fn empty(n: *const Node) bool { return n.kind.len == 0 or n.is("NullStmt"); }

// 一个十六进制的数
fn is_hex(s: []const u8) bool { return s.starts_with("0x") and s[2..].all(ascii.is_hex); }

fn ascii_name(s: []const u8) bool { return s.all(|c| => ascii.is_ident(c)); }

fn is_char(t: *const CType) bool { return if (t.is is .int k) k.char else false; }

// 里面有没有函数调用（要写两遍的不行、当语句时不能丢）
fn calls(n: *const Node) bool {
    if (n.kind in .{ "CallExpr", "StmtExpr", "VAArgExpr" }) return true;
    if (n.is("UnaryExprOrTypeTraitExpr")) return false;
    for *k in n.inner { if (calls(k)) return true; }
    return false;
}

fn collect_labels(n: *const Node, out: *List([]const u8)) void {
    if (n.is("LabelStmt")) out.push(n.label);
    for *k in n.inner { collect_labels(k, out); }
}

fn count_jumps(n: *const Node, id: []const u8) u32 {
    var c: u32 = if (n.is("GotoStmt") and n.label == id) 1 else 0;
    for *k in n.inner { c += count_jumps(k, id); }
    return c;
}

// 循环体里有没有属于这一层的 continue
fn continues(n: *const Node) bool {
    if (n.is("ContinueStmt")) return true;
    if (n.kind in .{ "WhileStmt", "DoStmt", "ForStmt" }) return false;
    for *k in n.inner { if (continues(k)) return true; }
    return false;
}

/// 变量的初值；没写是 null
pub fn init_of(d: *const Node) ?*const Node {
    for *k in d.inner { if (k.kind.len != 0 and !k.kind.ends_with("Attr") and !k.kind.ends_with("Comment")) return k; }
    return null;
}

fn constant(@arena a: mem.Allocator, t: *const CType) *const CType {
    const x = mem.create(a, CType);
    x.* = .{ .is = t.is, .is_const = true };
    if (t.is is .array k) x.is = .{ .array = .{ .n = k.n, .of = constant(a, k.of) } }; // 数组的 const 写在元素上
    return x;
}

fn same_but_const(x: *const CType, y: *const CType) bool {
    if (x.is is .pointer p) if (y.is is .pointer q) return p.is_const == q.is_const and same_but_const(p, q);
    return same(x, y);
}

// 收进 bits 位里（绕回去）
fn fit(v: i128, bits: u16, signed: bool) i128 {
    if (bits >= 128) return v;
    const span = 1 as i128 << (bits as u7);
    var x = v & (span - 1);
    if (signed and x >= span / 2) x -= span;
    return x;
}

fn folded(op: []const u8, a: i128, b: i128) ?i128 {
    return switch (op) {
        "+" => a +% b, "-" => a -% b, "*" => a *% b, "&" => a & b, "|" => a | b, "^" => a ^ b,
        "/" => if (b != 0) a / b else null, "%" => if (b != 0) a % b else null,
        else => null,
    };
}

fn chained(op: []const u8) bool { return op in .{ "+", "*", "&", "|", "^" }; }

// 和常量 v 比：用展宽以前的行不行
fn fits_slim(s: *const Ex, v: i128, op: []const u8) bool {
    if (s.t.is == .bool_) return false;
    const k = if (s.t.is is .int i) i else return false;
    if (k.char) return v in [0..127] and op in .{ "==", "!=" };
    return if (k.signed) false else v >= 0 and v < 1 as i128 << (k.bits as u7);
}

// C 的字符串字面量（带着引号、转义）→ basalt 的：转义几乎一样，八进制、大括号不一样
fn c_string(@arena a: mem.Allocator, raw: []const u8) []const u8 {
    var out = List(u8).init(a);
    var i: usize = 0;
    while (i < raw.len and raw[i] != '"') i += 1; // u8"…"、L"…"
    while (i < raw.len) {
        const c = raw[i];
        if (c != '\\' or i + 1 >= raw.len) { out.push(c); i += 1; continue; }
        const e = raw[i + 1];
        if (e in ['0'..'7']) {
            var v: u32 = 0;
            var n: usize = 0;
            i += 1;
            while (n < 3 and i < raw.len and raw[i] in ['0'..'7']) { v = v * 8 + raw[i] - '0'; i += 1; n += 1; }
            out.print($"\\x{v & 255:02x}");
            continue;
        }
        switch (e) {
            'a' => out.append_slice("\\x07"), 'b' => out.append_slice("\\x08"), 'f' => out.append_slice("\\x0c"),
            'v' => out.append_slice("\\x0b"),
            'e' => out.append_slice("\\x1b"),
            '?' => out.push('?'),
            '\'' => out.push('\''),
            else => { out.push('\\'); out.push(e); },
        }
        i += 2;
    }
    return out.items;
}

// 字面量是哪些字节（不算末尾的 0）
fn c_bytes(@arena a: mem.Allocator, raw: []const u8) []const u8 {
    var out = List(u8).init(a);
    var i = (raw.index_of("\"") ?? 0) + 1;
    while (i + 1 < raw.len) {
        if (raw[i] != '\\') { out.push(raw[i]); i += 1; continue; }
        const e = raw[i + 1];
        i += 2;
        if (e in ['0'..'7'] or e == 'x') {
            const from = if (e == 'x') i else i - 1;
            const most: usize = if (e == 'x') raw.len else 3;
            var to = from;
            while (to < raw.len
                    and to - from < most
                    and (if (e == 'x') ascii.is_hex(raw[to]) else raw[to] in ['0'..'7']))
                to += 1;
            out.push(#trunc(u8, fmt.parse_int(u32, raw[from..to], if (e == 'x') 16 else 8) catch 0));
            i = to;
            continue;
        }
        out.push(switch (e) {
            'n' => '\n', 't' => '\t', 'r' => '\r', 'a' => 7, 'b' => 8, 'v' => 11, 'f' => 12, 'e' => 27, else => e,
        });
    }
    return out.items;
}
