//*
从值推类型（syntax.md 第 16.3 节，zod 的做法）：schema 是编译期算出来的常量值，一份定义同时得到类型（Infer）和校验（check）。
字段的限制只写在 schema 这边（语言里没有库定义的注解）；check 用 反射循环 走字段，展开成一个字段一段的代码（没有运行时的反射）。

    const user_schema = comptime schema.object(.{
        .name = schema.str().min(1).max(32),
        .age = schema.int(u8).range(0, 150),
        .email = schema.str().email().optional(),
    });
    pub const User = schema.Infer(user_schema);    // struct { name: []const u8, age: u8, email: ?[]const u8 }
    var issues: [4]schema.Issue = undefined;
    const n = user_schema.check(&u, &issues);       // 一共几处不对，前面的记进 issues
    io.println($"{issues[0].at}: {issues[0].reason}");   // address.lines[2].text: too long——嵌套的、数组里的每一处都有，带着在哪

每种 schema 是一个结构体：`Out` 是它描述的类型，`reason(v)` 给不对的原因（对的给 null），限制的方法返回改过的一份（在编译期跑）。
原因默认是一句英文（"too short"）；要给人看的，在限制后面接 `.msg(…)`，改的是刚加的那条限制的（还没加限制时是全部的）：

    schema.str().min(1).msg("请填写邮箱").email().msg("邮箱格式不对")

字符串的长度按字数（码点，不是字节：同数据库的 VARCHAR(n)）。没有现成的限制自己写一个函数：.must(f, 原因)，f 说行不行。

parse 是 std.core.json 按描述的类型解析、再 check。

反过来，已经有结构体时从类型推 schema（Out 就是那个结构体），要加限制的字段用 with 换掉：

    const s = comptime schema.of(User).with(.{ .name = schema.str().min(1) });
*//

import std.core.io;
import std.core.fmt;
import std.core.mem;
import std.core.fmt.json;
import std.core.text.count as count_chars;

/// 一处不对的。field 是最外面那层的字段名（表单按它认）；at 是完整的位置，能直接印
pub const Issue = struct { field: []const u8 = "", reason: []const u8, at: Path = .{} };

/// 从外到里走到哪一处：address.lines[2].text。记 8 层，更深的只说到第 8 层
pub const Path = struct {
    steps: [8]Step = undefined,
    n: usize = 0,

    pub const Step = struct { name: []const u8 = "", index: usize = 0 }; // 名字空着的是第几项

    pub fn all(self: *const Path) []const Step {
        return self.steps[0..#min(self.n, self.steps.len)];
    }

    pub fn format(self: Path, w: io.Writer, spec: fmt.Spec) !void {
        _ = spec;
        for x, i in self.all(), [0..) {
            if (x.name.len == 0) { try w.print($"[{x.index}]"); continue; }
            if (i != 0) try w.write(".");
            try w.write(x.name);
        }
    }
};

/// check 往里走时带着的：现在在哪、不对的写到哪。自己写的 schema 里面还有东西要查时，写 look(self, v, f)，用 f.into 往里走
pub const Finding = struct {
    out: []Issue,
    n: usize = 0, // 一共几处（放不下的也数）
    at: Path = .{},

    pub fn add(self: *Finding, why: []const u8) void {
        if (self.n < self.out.len)
            self.out[self.n] = .{
                .field = if (self.at.n == 0) "" else self.at.steps[0].name,
                .reason = why,
                .at = self.at
            };
        self.n += 1;
    }

    pub fn into(self: *Finding, step: Path.Step, s: *const $S, v: S.Out) void {
        const depth = self.at.n;
        if (depth < self.at.steps.len) self.at.steps[depth] = step;
        self.at.n = depth + 1;
        look_at(s, v, self);
        self.at.n = depth;
    }
};

// 里面还有字段、元素的（look）自己往里走，别的只问 reason
fn look_at(s: *const $S, v: S.Out, f: *Finding) void {
    if (#has_method(S, "look")) s.look(v, f) else if (s.reason(v)) |why| f.add(why);
}

// 刚加的是哪条限制：msg 改的是它的原因
const Last = enum { none, low, high, form };

// 字符串：几个字（码点）、要不要像邮箱、自己的条件
pub const Str = struct {
    min_len: usize = 0,
    max_len: ?usize = null,
    is_email: bool = false,
    short: []const u8 = "too short",
    long: []const u8 = "too long",
    not_email: []const u8 = "not an email address",
    test_fn: ?*const fn ([]const u8) bool = null,
    failed: []const u8 = "",
    last: Last = .none,

    pub const Out = []const u8;

    pub fn min(self: Str, n: usize) Str {
        var s = self;
        s.min_len = n;
        s.last = .low;
        return s;
    }

    pub fn max(self: Str, n: usize) Str {
        var s = self;
        s.max_len = n;
        s.last = .high;
        return s;
    }

    pub fn email(self: Str) Str {
        var s = self;
        s.is_email = true;
        s.last = .form;
        return s;
    }

    // 刚加的那条限制不满足时的原因（给人看的话）；还没加限制时是全部的
    pub fn msg(self: Str, text: []const u8) Str {
        var s = self;
        if (s.last == .low or s.last == .none) s.short = text;
        if (s.last == .high or s.last == .none) s.long = text;
        if (s.last == .form or s.last == .none) s.not_email = text;
        return s;
    }

    // 自己的条件：f 说行不行，不行时的原因是 why
    pub fn must(self: Str, f: *const fn ([]const u8) bool, why: []const u8) Str {
        var s = self;
        s.test_fn = f;
        s.failed = why;
        return s;
    }

    pub fn optional(self: Str) Optional(Str) {
        return .{ .inner = self };
    }

    pub fn reason(self: *const Str, v: []const u8) ?[]const u8 {
        // 字节数不到下限的字数一定不到；不超过上限的字数一定不超过：多数情况不用数
        if (v.len < self.min_len or (v.len < self.min_len * 4 and count_chars(v) < self.min_len)) return self.short;
        if (self.max_len) |m| if (v.len > m and count_chars(v) > m) return self.long;
        if (self.is_email and !looks_like_email(v)) return self.not_email;
        if (self.test_fn) |f| if (!f(v)) return self.failed;
        return null;
    }
};

// 数（整数、浮点）：取值范围
pub const Num(T: type) = struct {
    lo: ?T = null,
    hi: ?T = null,
    small: []const u8 = "too small",
    large: []const u8 = "too large",
    test_fn: ?*const fn (T) bool = null,
    failed: []const u8 = "",
    last: Last = .none,

    pub const Out = T;

    pub fn range(self: Self, lo: T, hi: T) Self {
        var s = self;
        s.lo = lo;
        s.hi = hi;
        s.last = .none; // 两头一起给的：msg 两头都改
        return s;
    }

    pub fn min(self: Self, lo: T) Self {
        var s = self;
        s.lo = lo;
        s.last = .low;
        return s;
    }

    pub fn max(self: Self, hi: T) Self {
        var s = self;
        s.hi = hi;
        s.last = .high;
        return s;
    }

    pub fn msg(self: Self, text: []const u8) Self {
        var s = self;
        if (s.last != .high) s.small = text;
        if (s.last != .low) s.large = text;
        return s;
    }

    // 自己的条件（同 Str 的）
    pub fn must(self: Self, f: *const fn (T) bool, why: []const u8) Self {
        var s = self;
        s.test_fn = f;
        s.failed = why;
        return s;
    }

    pub fn optional(self: Self) Optional(Self) {
        return .{ .inner = self };
    }

    pub fn reason(self: *const Self, v: T) ?[]const u8 {
        if (self.lo) |lo| if (v < lo) return self.small;
        if (self.hi) |hi| if (v > hi) return self.large;
        if (self.test_fn) |f| if (!f(v)) return self.failed;
        return null;
    }
};

// 切片：长度范围，每个元素按 inner 查（原因是第一个不对的元素的）
pub const Array(S: type) = struct {
    inner: S,
    min_len: usize = 0,
    max_len: ?usize = null,
    few: []const u8 = "too few items",
    many: []const u8 = "too many items",
    last: Last = .none,

    pub const Out = []const S.Out;

    pub fn min(self: Self, n: usize) Self {
        var s = self;
        s.min_len = n;
        s.last = .low;
        return s;
    }

    pub fn max(self: Self, n: usize) Self {
        var s = self;
        s.max_len = n;
        s.last = .high;
        return s;
    }

    pub fn msg(self: Self, text: []const u8) Self {
        var s = self;
        if (s.last != .high) s.few = text;
        if (s.last != .low) s.many = text;
        return s;
    }

    pub fn optional(self: Self) Optional(Self) {
        return .{ .inner = self };
    }

    pub fn reason(self: *const Self, v: []const S.Out) ?[]const u8 {
        if (v.len < self.min_len) return self.few;
        if (self.max_len) |m| if (v.len > m) return self.many;
        for x in v { if (self.inner.reason(x)) |why| return why; }
        return null;
    }

    pub fn look(self: *const Self, v: []const S.Out, f: *Finding) void {
        if (v.len < self.min_len) f.add(self.few);
        if (self.max_len) |m| if (v.len > m) f.add(self.many);
        for x, i in v, [0..) { f.into(.{ .index = i }, &self.inner, x); }
    }
};

// 没有限制的任何类型（of 里枚举这样的字段用它）
pub const Any(T: type) = struct {
    pub const Out = T;

    pub fn optional(self: Self) Optional(Self) {
        return .{ .inner = self };
    }

    pub fn reason(self: *const Self, v: T) ?[]const u8 {
        _ = self;
        _ = v;
        return null;
    }
};

// bool：没有限制
pub const Bool = struct {
    pub const Out = bool;

    pub fn optional(self: Bool) Optional(Bool) {
        return .{ .inner = self };
    }

    pub fn reason(self: *const Bool, v: bool) ?[]const u8 {
        _ = self;
        _ = v;
        return null;
    }
};

// 可以没有：null 算对，有值时按里面的 schema 查
pub const Optional(S: type) = struct {
    inner: S,

    pub const Out = ?S.Out;

    pub fn reason(self: *const Self, v: ?S.Out) ?[]const u8 {
        if (v != null) return self.inner.reason(v);
        return null;
    }

    pub fn look(self: *const Self, v: ?S.Out, f: *Finding) void {
        if (v != null) look_at(&self.inner, v, f);
    }
};

// 对象：每个字段一个 schema。F 是字段的 schema 做成的结构体（object 时是传进来的那个没写类型的结构体的类型），
// T 是描述的类型（object 时按 F 做一个，of 时就是已有的结构体）
pub const Object(F: type, T: type) = struct {
    fields: F,

    pub const Out = T;

    // 换掉几个字段的 schema（.{ .name = str().min(1) }）；换上的描述的类型要和原来的一样
    pub fn with(self: Self, overrides: $G) Object(Merged(F, G), T) {
        var fs: Merged(F, G) = undefined;
        for f in #fields(F) {
            if (#has_field(G, f.name)) {
                #field(fs, f.name) = #field(overrides, f.name);
            } else {
                #field(fs, f.name) = #field(self.fields, f.name);
            }
        }
        return .{ .fields = fs };
    }

    // 一共几处不对（嵌套的对象、数组里的每一处都算）；前 out.len 处记进 out
    pub fn check(self: *const Self, v: *const T, out: []Issue) usize {
        var f = Finding{ .out };
        self.walk(v, &f);
        return f.n;
    }

    pub fn look(self: *const Self, v: T, f: *Finding) void {
        self.walk(&v, f);
    }

    fn walk(self: *const Self, v: *const T, f: *Finding) void {
        for x in #fields(F) { f.into(.{ .name = x.name }, &#field(self.fields, x.name), #field(v, x.name)); }
    }

    // 解析 JSON（std.core.json，按描述的类型直接解析）再校验：有不对的字段时返回 error.invalid，前 out.len 个记进 out；
    // 结果里的字符串、切片从 a 分配，用完 json.free(T, a, v)
    pub fn parse(self: *const Self, a: mem.Allocator, text: []const u8, out: []Issue) !T {
        const v = try json.parse(T, a, text, .{});
        errdefer json.free(T, a, v);
        if (self.check(&v, out) > 0) {
            return error.invalid;
        }
        return v;
    }

    // 嵌套在别的对象里：第一个不对的字段的原因
    pub fn reason(self: *const Self, v: T) ?[]const u8 {
        var one: [1]Issue = undefined;
        if (self.check(&v, &one) > 0) return one[0].reason;
        return null;
    }
};

pub fn str() Str {
    return .{};
}

pub fn int(T: type) Num(T) {
    return .{};
}

pub fn float(T: type) Num(T) {
    return .{};
}

// array(str().min(1)).max(8)：元素按 inner 查
pub fn array(inner: $S) Array(S) {
    return .{ .inner = inner };
}

pub fn boolean() Bool {
    return .{};
}

// object(.{ .name = str(), … })：字段和它们的 schema（在编译期跑：const S = comptime schema.object(…)）
pub fn object(fields: $F) Object(F, Shape(F)) {
    return .{ .fields = fields };
}

// 已有的结构体 T 的 schema：字段按类型挑没有限制的——[]const u8 是 str()、整数 / 浮点 int / float、bool 是 boolean()、
// 别的切片 array、枚举 Any、?X 是 X 的 optional、嵌套的结构体递归 of；别的类型编译错。加限制用 with
pub fn of(T: type) Object(SchemasOf(T), T) {
    var fs: SchemasOf(T) = undefined;
    for f in #fields(T) { #field(fs, f.name) = default_for(f.type); }
    return .{ .fields = fs };
}

// of 里一个字段的类型对应的 schema 类型
fn SchemaFor(T: type) type {
    if (#type_kind(T) == .slice and #elem(T) == u8) {
        return Str;
    } else if (#type_kind(T) == .bool) {
        return Bool;
    } else if (#type_kind(T) == .int or #type_kind(T) == .float) {
        return Num(T);
    } else if (#type_kind(T) == .slice) {
        return Array(SchemaFor(#elem(T)));
    } else if (#type_kind(T) == .enum_) {
        return Any(T);
    } else if (#type_kind(T) == .optional) {
        return Optional(SchemaFor(#elem(T)));
    } else if (#type_kind(T) == .struct_) {
        return Object(SchemasOf(T), T);
    } else {
        #compile_error("schema.of: no schema for this field type (supported: strings, numbers, bool, enums, slices, ?T, structs)");
    }
}

fn default_for(T: type) SchemaFor(T) {
    if (#type_kind(T) == .optional or (#type_kind(T) == .slice and #elem(T) != u8)) {
        return .{ .inner = default_for(#elem(T)) };
    } else if (#type_kind(T) == .struct_) {
        return of(T);
    } else {
        return .{};
    }
}

// T 的字段换成各自的 schema 类型
fn SchemasOf(T: type) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    for f, i in #fields(T), [0..) { fs[i] = .{ .name = f.name, .type = SchemaFor(f.type) }; }
    return #Struct(&fs);
}

// with 之后的字段：G 里有的用 G 的（描述的类型要一样），没有的照旧；G 里多出来的字段报错
fn Merged(F: type, G: type) type {
    for g in #fields(G) {
        if (!#has_field(F, g.name)) #compile_error("schema.with: no such field");
    }
    comptime var fs: [#fields(F).len]#StructField = undefined;
    for f, i in #fields(F), [0..) {
        fs[i] = .{ .name = f.name, .type = f.type };
        for g in #fields(G) {
            if (g.name == f.name) {
                if (OutOf(g.type) != OutOf(f.type))
                    #compile_error("schema.with: the new schema describes a different type than the field");
                fs[i] = .{ .name = f.name, .type = g.type };
            }
        }
    }
    return #Struct(&fs);
}

// schema 描述的类型
pub fn Infer(comptime s: $S) type {
    _ = s;
    return OutOf(S);
}

// 一种 schema 的 Out
fn OutOf(S: type) type {
    return S.Out;
}

// 对象的字段做成的结构体：同名的字段，类型是各自 schema 的 Out
fn Shape(F: type) type {
    comptime var fs: [#fields(F).len]#StructField = undefined;
    for f, i in #fields(F), [0..) { fs[i] = .{ .name = f.name, .type = OutOf(f.type) }; }
    return #Struct(&fs);
}

// 像邮箱：有一个 @，前面不空，后面有点且不在头尾
fn looks_like_email(v: []const u8) bool {
    var at: ?usize = null;
    for c, i in v, [0..) {
        if (c == '@') {
            if (at != null) return false;
            at = i;
        }
    }
    const a = at ?? return false;
    if (a == 0) return false;
    const host = v[a + 1 ..];
    for c, i in host, [0..) { if (c == '.' and i > 0 and i + 1 < host.len) return true; }
    return false;
}
