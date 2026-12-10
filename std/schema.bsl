//! 从值推类型（syntax.md 第 16.3 节，zod 的做法）：schema 是编译期算出来的常量值，一份定义同时得到类型（Infer）和校验（check）。
//! 字段的限制只写在 schema 这边（语言里没有库定义的注解）；check 用 inline for 走字段，展开成一个字段一段的代码（没有运行时的反射）。
//!
//!     const user_schema = comptime schema.object(.{
//!         .name = schema.str().min(1).max(32),
//!         .age = schema.int(u8).range(0, 150),
//!         .email = schema.str().email().optional(),
//!     });
//!     pub const User = schema.Infer(user_schema);    // struct { name: []const u8, age: u8, email: ?[]const u8 }
//!     var issues: [4]schema.Issue = undefined;
//!     const n = user_schema.check(&u, &issues);       // 不对的字段有几个，前面的记进 issues（字段名 + 原因）
//!
//! 每种 schema 是一个结构体：`Out` 是它描述的类型，`reason(v)` 给不对的原因（对的给 null），限制的方法返回改过的一份（在编译期跑）。
//! parse 是 std.json 按描述的类型解析、再 check。还没做：从已有的结构体推 schema 的 of(T)。

import std.mem;
import std.json;

/// 一个不对的字段
pub const Issue = struct { field: []const u8, reason: []const u8 };

/// 字符串：长度范围、要不要像邮箱
pub const Str = struct {
    min_len: usize = 0,
    max_len: ?usize = null,
    is_email: bool = false,

    pub const Out = []const u8;

    pub fn min(self: Str, n: usize) Str {
        var s = self;
        s.min_len = n;
        return s;
    }

    pub fn max(self: Str, n: usize) Str {
        var s = self;
        s.max_len = n;
        return s;
    }

    pub fn email(self: Str) Str {
        var s = self;
        s.is_email = true;
        return s;
    }

    pub fn optional(self: Str) Optional(Str) {
        return .{ .inner = self };
    }

    pub fn reason(self: *const Str, v: []const u8) ?[]const u8 {
        if (v.len < self.min_len) return "too short";
        if (self.max_len) |m| if (v.len > m) return "too long";
        if (self.is_email and !looks_like_email(v)) return "not an email address";
        return null;
    }
};

/// 整数：取值范围
pub const Int(T: type) = struct {
    lo: ?T = null,
    hi: ?T = null,

    pub const Out = T;

    pub fn range(self: Self, lo: T, hi: T) Self {
        var s = self;
        s.lo = lo;
        s.hi = hi;
        return s;
    }

    pub fn optional(self: Self) Optional(Self) {
        return .{ .inner = self };
    }

    pub fn reason(self: *const Self, v: T) ?[]const u8 {
        if (self.lo) |lo| if (v < lo) return "too small";
        if (self.hi) |hi| if (v > hi) return "too large";
        return null;
    }
};

/// bool：没有限制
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

/// 可以没有：null 算对，有值时按里面的 schema 查
pub const Optional(S: type) = struct {
    inner: S,

    pub const Out = ?S.Out;

    pub fn reason(self: *const Self, v: ?S.Out) ?[]const u8 {
        if (v) |x| return self.inner.reason(x);
        return null;
    }
};

/// 对象：每个字段一个 schema（F 是传给 object 的那个没写类型的结构体的类型）
pub const Object(F: type) = struct {
    fields: F,

    pub const Out = Shape(F);

    /// 不对的字段有几个；前 out.len 个记进 out
    pub fn check(self: *const Self, v: *const Shape(F), out: []Issue) usize {
        var n: usize = 0;
        inline for (#fields(F)) |f| {
            if (#field(self.fields, f.name).reason(#field(v, f.name))) |why| {
                if (n < out.len) out[n] = .{ .field = f.name, .reason = why };
                n += 1;
            }
        }
        return n;
    }

    /// 解析 JSON（std.json，按描述的类型直接解析）再校验：有不对的字段时返回 error.invalid，前 out.len 个记进 out；
    /// 结果里的字符串、切片从 a 分配，用完 json.free(Shape, a, v)
    pub fn parse(self: *const Self, a: mem.Allocator, text: []const u8, out: []Issue) !Shape(F) {
        const v = try json.parse(Shape(F), a, text, .{});
        if (self.check(&v, out) > 0) {
            json.free(Shape(F), a, v);
            return error.invalid;
        }
        return v;
    }

    /// 嵌套在别的对象里：第一个不对的字段的原因
    pub fn reason(self: *const Self, v: Shape(F)) ?[]const u8 {
        var one: [1]Issue = undefined;
        if (self.check(&v, &one) > 0) return one[0].reason;
        return null;
    }
};

pub fn str() Str {
    return .{};
}

pub fn int(T: type) Int(T) {
    return .{};
}

pub fn boolean() Bool {
    return .{};
}

/// object(.{ .name = str(), … })：字段和它们的 schema（在编译期跑：const S = comptime schema.object(…)）
pub fn object(fields: $F) Object(F) {
    return .{ .fields = fields };
}

/// schema 描述的类型
pub fn Infer(comptime s: $S) type {
    _ = s;
    return OutOf(S);
}

/// 一种 schema 的 Out
fn OutOf(S: type) type {
    return S.Out;
}

/// 对象的字段做成的结构体：同名的字段，类型是各自 schema 的 Out
fn Shape(F: type) type {
    comptime var fs: [#fields(F).len]#StructField = undefined;
    inline for (#fields(F), 0..) |f, i| fs[i] = .{ .name = f.name, .type = OutOf(f.type) };
    return #Struct(&fs);
}

// 像邮箱：有一个 @，前面不空，后面有点且不在头尾
fn looks_like_email(v: []const u8) bool {
    var at: ?usize = null;
    for (v, 0..) |c, i| {
        if (c == '@') {
            if (at != null) return false;
            at = i;
        }
    }
    const a = at orelse return false;
    if (a == 0) return false;
    const host = v[a + 1 ..];
    for (host, 0..) |c, i| if (c == '.' and i > 0 and i + 1 < host.len) return true;
    return false;
}
