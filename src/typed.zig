//! 移植自 zig-world `src/core/data/typed.zig`（提交 0cea81c，2026-12-03；同一作者的项目，Apache-2.0）。
//!
//! 按类型读写 jsonc：严格解码、写回、从类型生成 JSON Schema。三件事按同一套类型规则走，写在一起。
//!
//! 类型规则（自己定的）：
//! | Zig 类型 | jsonc |
//! |---|---|
//! | bool / 整数 / 浮点 | 布尔 / 整数（按原文精确转换，越界报错）/ 数字 |
//! | 枚举 | 成员名字符串（非穷尽枚举也接受数字） |
//! | `?T` | `null` 或 T |
//! | `[]const u8` | 字符串 |
//! | `[]const T`、`[N]T`、`@Vector(N, T)` | 数组（后两者长度必须是 N） |
//! | `*const T` | T（写的时候，指向 u8 数组的指针——字符串字面量——是字符串；basalt 加的，JSON 列的部分修改里常写 `.theme = "dark"`） |
//! | 结构体 | 对象：不认识的键报错；没有默认值的字段必须写 |
//! | 带标签的联合 | 只有一个键的对象 `{ "成员": 值 }`；没有载荷的成员也可以写成字符串 |
//!
//! 扩展（上层类型自己决定怎么读写，比如颜色写成 `"#rrggbb"`）：类型里声明
//! `pub fn jsoncDecode(d: *Decoder, v: jsonc.Value) DecodeError!@This()`、
//! `pub fn jsoncEncode(self: @This(), e: *Encoder) Encoder.Error!void`、
//! `pub fn jsoncSchema(s: *SchemaWriter) SchemaWriter.Error!void`（写这个类型的 Schema 对象）。
//! 说明文字：结构体 / 枚举 / 联合里 `pub const docs = .{ .字段名 = "说明" }` 给成员，`pub const description = "..."` 给类型本身；
//! 会写进 Schema 的 `description`，编辑器里悬停就能看到。
const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("jsonc.zig");
const Value = jsonc.Value;

pub const DecodeError = error{ InvalidValue, OutOfMemory };

/// 解析并按类型解码。结果引用 `text` 和 `arena`（没有转义的字符串直接切原文）。
pub fn parseAs(comptime T: type, arena: Allocator, text: []const u8, diag: *jsonc.Diagnostic) (jsonc.ParseError || DecodeError)!T {
    const v = try jsonc.parse(arena, text, diag);
    return decode(T, arena, text, v, diag);
}

/// 按类型解码一个已经解析的值。`text` 是解析它的原文（报错时换算行列号）。
pub fn decode(comptime T: type, arena: Allocator, text: []const u8, v: Value, diag: *jsonc.Diagnostic) DecodeError!T {
    var d: Decoder = .{ .arena = arena, .text = text, .diag = diag };
    return d.decode(T, v);
}

pub const Decoder = struct {
    arena: Allocator,
    text: []const u8,
    diag: *jsonc.Diagnostic,
    /// 当前在解码哪里（报错时写成 `button.parts[2].look`）
    path: [jsonc.max_depth + 2]Segment = undefined,
    depth: usize = 0,

    const Segment = union(enum) { key: []const u8, index: usize };

    /// 报错：位置取 `v` 在原文里的行列号，消息前面加上路径。
    pub fn fail(d: *Decoder, v: Value, comptime fmt: []const u8, args: anytype) DecodeError {
        var buf: [160]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        d.writePath(&w) catch {};
        d.diag.set(d.text, v.at, "{s}: " ++ fmt, .{w.buffered()} ++ args);
        return error.InvalidValue;
    }

    fn writePath(d: *const Decoder, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (d.depth == 0) return w.writeAll("(root)");
        for (d.path[0..d.depth], 0..) |seg, i| switch (seg) {
            .key => |k| {
                if (i > 0) try w.writeByte('.');
                try w.writeAll(k);
            },
            .index => |n| try w.print("[{d}]", .{n}),
        };
    }

    fn push(d: *Decoder, seg: Segment) void {
        d.path[d.depth] = seg;
        d.depth += 1;
    }

    fn pop(d: *Decoder) void {
        d.depth -= 1;
    }

    pub fn decode(d: *Decoder, comptime T: type, v: Value) DecodeError!T {
        if (comptime hasHook(T, "jsoncDecode")) return T.jsoncDecode(d, v);
        switch (@typeInfo(T)) {
            .bool => return if (v.data == .bool) v.data.bool else d.mismatch("a boolean", v),
            .int => {
                if (v.data != .number) return d.mismatch("an integer", v);
                return std.fmt.parseInt(T, v.data.number, 10) catch |err| switch (err) {
                    error.Overflow => d.fail(v, "{s} is out of range for {s} ({d}..{d})", .{ v.data.number, @typeName(T), std.math.minInt(T), std.math.maxInt(T) }),
                    error.InvalidCharacter => d.fail(v, "expected an integer, found {s}", .{v.data.number}),
                };
            },
            .float => {
                if (v.data != .number) return d.mismatch("a number", v);
                return std.fmt.parseFloat(T, v.data.number) catch d.fail(v, "invalid number {s}", .{v.data.number});
            },
            .@"enum" => |info| {
                if (info.mode == .nonexhaustive and v.data == .number) return @enumFromInt(try d.decode(info.tag_type, v));
                if (v.data != .string) return d.mismatch("a string", v);
                return std.meta.stringToEnum(T, v.data.string) orelse d.fail(v, "unknown value \"{s}\"; expected one of: {s}", .{ v.data.string, comptime nameList(info.field_names) });
            },
            .optional => |info| return if (v.data == .null) null else try d.decode(info.child, v),
            .pointer => |info| switch (info.size) {
                .one => {
                    const p = try d.arena.create(info.child);
                    p.* = try d.decode(info.child, v);
                    return p;
                },
                .slice => {
                    if (info.child == u8 and info.attrs.@"const") {
                        return if (v.data == .string) v.data.string else d.mismatch("a string", v);
                    }
                    if (v.data != .array) return d.mismatch("an array", v);
                    const out = try d.arena.alloc(info.child, v.data.array.len);
                    for (v.data.array, out, 0..) |item, *o, i| {
                        d.push(.{ .index = i });
                        defer d.pop();
                        o.* = try d.decode(info.child, item);
                    }
                    return out;
                },
                else => @compileError("jsonc: unsupported pointer type " ++ @typeName(T)),
            },
            .array => |info| return d.fixedArray(T, info.child, info.len, v),
            .vector => |info| return d.fixedArray(T, info.child, info.len, v),
            .@"struct" => |info| return d.object(T, info, v),
            .@"union" => |info| return d.taggedUnion(T, info, v),
            else => @compileError("jsonc: unsupported type " ++ @typeName(T)),
        }
    }

    fn mismatch(d: *Decoder, comptime expected: []const u8, v: Value) DecodeError {
        return d.fail(v, "expected " ++ expected ++ ", found {s}", .{v.kind()});
    }

    fn fixedArray(d: *Decoder, comptime T: type, comptime Child: type, comptime len: usize, v: Value) DecodeError!T {
        if (v.data != .array) return d.mismatch("an array", v);
        if (v.data.array.len != len) return d.fail(v, "expected {d} items, found {d}", .{ len, v.data.array.len });
        // 先解进数组：向量（@Vector）不能用运行期下标写，最后整个转过去
        var out: [len]Child = undefined;
        for (v.data.array, 0..) |item, i| {
            d.push(.{ .index = i });
            defer d.pop();
            out[i] = try d.decode(Child, item);
        }
        return out;
    }

    fn object(d: *Decoder, comptime T: type, comptime info: std.lang.Type.Struct, v: Value) DecodeError!T {
        if (info.is_tuple) @compileError("jsonc: tuples are not supported: " ++ @typeName(T));
        if (v.data != .object) return d.mismatch("an object", v);
        var out: T = undefined;
        var seen: [info.field_names.len]bool = @splat(false);
        member: for (v.data.object) |m| {
            inline for (info.field_names, info.field_types, 0..) |name, FT, i| {
                if (std.mem.eql(u8, m.key, name)) {
                    d.push(.{ .key = name });
                    defer d.pop();
                    @field(out, name) = try d.decode(FT, m.value);
                    seen[i] = true;
                    continue :member;
                }
            }
            return d.fail(.{ .at = m.key_at, .data = .null }, "unknown key \"{s}\"; expected one of: {s}", .{ m.key, comptime nameList(info.field_names) });
        }
        inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FT, attrs, i| {
            if (!seen[i]) {
                if (comptime attrs.defaultValue(FT)) |default| {
                    @field(out, name) = default;
                } else return d.fail(v, "missing key \"{s}\"", .{name});
            }
        }
        return out;
    }

    fn taggedUnion(d: *Decoder, comptime T: type, comptime info: std.lang.Type.Union, v: Value) DecodeError!T {
        if (info.tag_type == null) @compileError("jsonc: untagged unions are not supported: " ++ @typeName(T));
        const names = comptime nameList(info.field_names);
        switch (v.data) {
            .string => |s| inline for (info.field_names, info.field_types) |name, FT| {
                if (FT == void and std.mem.eql(u8, s, name)) return @unionInit(T, name, {});
            },
            .object => |members| if (members.len == 1) {
                const m = members[0];
                inline for (info.field_names, info.field_types) |name, FT| {
                    if (std.mem.eql(u8, m.key, name)) {
                        if (FT == void) return d.fail(.{ .at = m.key_at, .data = .null }, "variant \"{s}\" has no payload; write it as the string \"{s}\"", .{ name, name });
                        d.push(.{ .key = name });
                        defer d.pop();
                        return @unionInit(T, name, try d.decode(FT, m.value));
                    }
                }
                return d.fail(.{ .at = m.key_at, .data = .null }, "unknown variant \"{s}\"; expected one of: {s}", .{ m.key, names });
            },
            else => {},
        }
        return d.fail(v, "expected an object with exactly one key (one of: {s}), or the name of a variant without payload", .{names});
    }
};

fn hasHook(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union" => @hasDecl(T, name),
        else => false,
    };
}

/// `a, b, c`（报错和文档用）
fn nameList(comptime names: []const [:0]const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (names, 0..) |n, i| out = out ++ (if (i > 0) ", " else "") ++ n;
        return out;
    }
}

// ─── 写回 ───

pub const EncodeOptions = struct {
    /// 0 表示写成一行
    indent: u8 = 2,
    /// 和默认值相同的字段不写（写补丁、用户设置时只留改过的）
    skip_defaults: bool = false,
};

/// 把值写成 jsonc（标准 JSON 的子集，没有注释）。
pub fn encode(w: *std.Io.Writer, value: anytype, options: EncodeOptions) Encoder.Error!void {
    var e: Encoder = .{ .s = .{ .writer = w, .options = .{ .whitespace = whitespace(options.indent) } }, .options = options };
    try e.write(value);
}

fn whitespace(indent: u8) @FieldType(std.json.Stringify.Options, "whitespace") {
    return switch (indent) {
        0 => .minified,
        1 => .indent_1,
        2 => .indent_2,
        3 => .indent_3,
        4 => .indent_4,
        else => .indent_8,
    };
}

pub const Encoder = struct {
    /// 底层的 JSON 写入器（缩进、逗号、转义由它管），自定义的 `jsoncEncode` 也用它写
    s: std.json.Stringify,
    options: EncodeOptions,

    pub const Error = std.Io.Writer.Error || error{NonFiniteFloat};

    pub fn write(e: *Encoder, value: anytype) Error!void {
        const T = @TypeOf(value);
        if (comptime hasHook(T, "jsoncEncode")) return value.jsoncEncode(e);
        switch (@typeInfo(T)) {
            .bool => try e.s.write(value),
            .int, .comptime_int => try e.s.print("{d}", .{value}),
            .float, .comptime_float => {
                if (!std.math.isFinite(value)) return error.NonFiniteFloat;
                try e.s.print("{d}", .{value});
            },
            .@"enum" => |info| {
                if (info.mode == .nonexhaustive) {
                    if (std.enums.tagName(T, value)) |name| try e.s.write(name) else try e.s.print("{d}", .{@intFromEnum(value)});
                } else try e.s.write(@tagName(value));
            },
            .optional => if (value) |v| try e.write(v) else try e.s.write(null),
            .pointer => |info| switch (info.size) {
                .one => if (comptime @typeInfo(info.child) == .array and @typeInfo(info.child).array.child == u8) try e.s.write(@as([]const u8, value)) else try e.write(value.*),
                .slice => if (info.child == u8) try e.s.write(value) else try e.items(value),
                else => @compileError("jsonc: unsupported pointer type " ++ @typeName(T)),
            },
            .array => try e.items(&value),
            .vector => |info| {
                const arr: [info.len]info.child = value;
                try e.items(&arr);
            },
            .@"struct" => |info| {
                try e.s.beginObject();
                inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attrs| {
                    const field = @field(value, name);
                    const skip = e.options.skip_defaults and if (comptime attrs.defaultValue(FT)) |default| deepEql(field, default) else false;
                    if (!skip) {
                        try e.s.objectField(name);
                        try e.write(field);
                    }
                }
                try e.s.endObject();
            },
            .@"union" => |info| {
                if (info.tag_type == null) @compileError("jsonc: untagged unions are not supported: " ++ @typeName(T));
                switch (value) {
                    inline else => |payload, tag| if (@TypeOf(payload) == void) {
                        try e.s.write(@tagName(tag));
                    } else {
                        try e.s.beginObject();
                        try e.s.objectField(@tagName(tag));
                        try e.write(payload);
                        try e.s.endObject();
                    },
                }
            },
            else => @compileError("jsonc: unsupported type " ++ @typeName(T)),
        }
    }

    fn items(e: *Encoder, slice: anytype) Error!void {
        try e.s.beginArray();
        for (slice) |item| try e.write(item);
        try e.s.endArray();
    }
};

/// 按值比较（切片比内容、指针比指向的值），判断字段是不是等于默认值。
pub fn deepEql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    return switch (@typeInfo(T)) {
        .optional => if (a) |x| (if (b) |y| deepEql(x, y) else false) else b == null,
        .pointer => |info| switch (info.size) {
            .one => deepEql(a.*, b.*),
            .slice => a.len == b.len and for (a, b) |x, y| {
                if (!deepEql(x, y)) break false;
            } else true,
            else => a == b,
        },
        .array => for (a, b) |x, y| {
            if (!deepEql(x, y)) break false;
        } else true,
        .vector => @reduce(.And, a == b),
        .@"struct" => |info| inline for (info.field_names) |name| {
            if (!deepEql(@field(a, name), @field(b, name))) break false;
        } else true,
        .@"union" => switch (a) {
            inline else => |pa, tag| if (std.meta.activeTag(b) != tag) false else deepEql(pa, @field(b, @tagName(tag))),
        },
        else => a == b,
    };
}

// ─── JSON Schema ───

pub const SchemaOptions = struct {
    title: ?[]const u8 = null,
    indent: u8 = 2,
};

/// 从类型生成 JSON Schema（draft 2020-12）。命名的类型（结构体、枚举、联合）放进 `$defs`，用 `$ref` 引用，
/// 自己引用自己的类型也能表示。不认识的键在 Schema 里也是错（`additionalProperties: false`），和解码一致。
pub fn writeSchema(comptime T: type, w: *std.Io.Writer, options: SchemaOptions) SchemaWriter.Error!void {
    var sw: SchemaWriter = .{ .s = .{ .writer = w, .options = .{ .whitespace = whitespace(options.indent) } } };
    const s = &sw.s;
    try s.beginObject();
    try s.objectField("$schema");
    try s.write("https://json-schema.org/draft/2020-12/schema");
    if (options.title) |t| {
        try s.objectField("title");
        try s.write(t);
    }
    try sw.typeBody(T, true);
    const named = comptime namedTypes(T);
    if (named.len > 1 or (named.len == 1 and named[0] != T)) {
        try s.objectField("$defs");
        try s.beginObject();
        inline for (named) |N| if (N != T) {
            try s.objectField(comptime defName(N));
            try s.beginObject();
            try sw.typeBody(N, true);
            try s.endObject();
        };
        try s.endObject();
    }
    try s.endObject();
}

pub const SchemaWriter = struct {
    s: std.json.Stringify,

    pub const Error = Encoder.Error;

    /// 写一个完整的 Schema 对象（命名类型写成 `$ref`）。自定义的 `jsoncSchema` 里引用别的类型用它。
    pub fn schemaOf(sw: *SchemaWriter, comptime T: type) Error!void {
        try sw.s.beginObject();
        if (comptime isNamed(T)) {
            try sw.s.objectField("$ref");
            try sw.s.write("#/$defs/" ++ comptime defName(T));
        } else try sw.typeBody(T, false);
        try sw.s.endObject();
    }

    /// 当前对象里写类型的内容（不写大括号）。`top` 为真时命名类型也展开。
    fn typeBody(sw: *SchemaWriter, comptime T: type, comptime top: bool) Error!void {
        const s = &sw.s;
        if (!top and comptime isNamed(T)) {
            try s.objectField("$ref");
            return s.write("#/$defs/" ++ comptime defName(T));
        }
        if (comptime hasDescription(T)) {
            try s.objectField("description");
            try s.write(T.description);
        }
        if (comptime hasHook(T, "jsoncSchema")) return T.jsoncSchema(sw);
        switch (@typeInfo(T)) {
            .bool => try sw.typeName("boolean"),
            .int => {
                try sw.typeName("integer");
                try s.objectField("minimum");
                try s.print("{d}", .{std.math.minInt(T)});
                try s.objectField("maximum");
                try s.print("{d}", .{std.math.maxInt(T)});
            },
            .float => try sw.typeName("number"),
            .@"enum" => |info| {
                // 带说明时写成 oneOf + const，每个取值都能悬停看说明
                if (comptime @hasDecl(T, "docs")) {
                    try s.objectField("oneOf");
                    try s.beginArray();
                    inline for (info.field_names) |name| {
                        try s.beginObject();
                        try s.objectField("const");
                        try s.write(name);
                        try sw.memberDoc(T, name);
                        try s.endObject();
                    }
                    try s.endArray();
                } else {
                    try s.objectField("enum");
                    try s.beginArray();
                    inline for (info.field_names) |name| try s.write(name);
                    try s.endArray();
                }
            },
            .optional => |info| {
                try s.objectField("anyOf");
                try s.beginArray();
                try sw.schemaOf(info.child);
                try s.beginObject();
                try sw.typeName("null");
                try s.endObject();
                try s.endArray();
            },
            .pointer => |info| switch (info.size) {
                .one => try sw.typeBody(info.child, false),
                .slice => if (info.child == u8) try sw.typeName("string") else {
                    try sw.typeName("array");
                    try s.objectField("items");
                    try sw.schemaOf(info.child);
                },
                else => @compileError("jsonc: unsupported pointer type " ++ @typeName(T)),
            },
            inline .array, .vector => |info| {
                try sw.typeName("array");
                try s.objectField("items");
                try sw.schemaOf(info.child);
                try s.objectField("minItems");
                try s.print("{d}", .{info.len});
                try s.objectField("maxItems");
                try s.print("{d}", .{info.len});
            },
            .@"struct" => |info| {
                try sw.typeName("object");
                try s.objectField("properties");
                try s.beginObject();
                inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attrs| {
                    try s.objectField(name);
                    try s.beginObject();
                    try sw.typeBody(FT, false);
                    try sw.memberDoc(T, name);
                    if (comptime attrs.defaultValue(FT)) |default| {
                        try s.objectField("default");
                        var e: Encoder = .{ .s = s.*, .options = .{} };
                        try e.write(default);
                        s.* = e.s; // 保持写入器的缩进和逗号状态
                    }
                    try s.endObject();
                }
                try s.endObject();
                const required = comptime requiredFields(info);
                if (required.len > 0) {
                    try s.objectField("required");
                    try s.beginArray();
                    inline for (required) |name| try s.write(name);
                    try s.endArray();
                }
                try s.objectField("additionalProperties");
                try s.write(false);
            },
            .@"union" => |info| {
                try s.objectField("oneOf");
                try s.beginArray();
                inline for (info.field_names, info.field_types) |name, FT| {
                    try s.beginObject();
                    if (FT == void) {
                        try s.objectField("const");
                        try s.write(name);
                    } else {
                        try sw.typeName("object");
                        try s.objectField("properties");
                        try s.beginObject();
                        try s.objectField(name);
                        try sw.schemaOf(FT);
                        try s.endObject();
                        try s.objectField("required");
                        try s.beginArray();
                        try s.write(name);
                        try s.endArray();
                        try s.objectField("additionalProperties");
                        try s.write(false);
                    }
                    try sw.memberDoc(T, name);
                    try s.endObject();
                }
                try s.endArray();
            },
            else => @compileError("jsonc: unsupported type " ++ @typeName(T)),
        }
    }

    fn typeName(sw: *SchemaWriter, name: []const u8) Error!void {
        try sw.s.objectField("type");
        try sw.s.write(name);
    }

    fn memberDoc(sw: *SchemaWriter, comptime Container: type, comptime name: []const u8) Error!void {
        if (comptime @hasDecl(Container, "docs") and @hasField(@TypeOf(Container.docs), name)) {
            try sw.s.objectField("description");
            try sw.s.write(@field(Container.docs, name));
        }
    }
};

fn hasDescription(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union" => @hasDecl(T, "description"),
        else => false,
    };
}

fn isNamed(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| !info.is_tuple,
        .@"enum", .@"union" => true,
        else => false,
    };
}

/// `$defs` 里的名字：完整类型名，字母数字和 `.` 以外的字符换成 `_`（`$ref` 是 JSON Pointer，要避开 `/` 和 `~`）。
fn defName(comptime T: type) []const u8 {
    // 每个类型的名称独立求值并复用，组件变多时不会把所有名称的分支都算在生成循环里。
    return &struct {
        const name = blk: {
            const full = @typeName(T);
            @setEvalBranchQuota(1000 + full.len * 2);
            var out: [full.len]u8 = undefined;
            for (full, 0..) |c, i| out[i] = switch (c) {
                'a'...'z', 'A'...'Z', '0'...'9', '.', '_' => c,
                else => '_',
            };
            break :blk out;
        };
    }.name;
}

fn requiredFields(comptime info: std.lang.Type.Struct) []const []const u8 {
    comptime {
        var out: []const []const u8 = &.{};
        for (info.field_names, info.field_attrs) |name, attrs| {
            if (attrs.default_value_ptr == null) out = out ++ &[_][]const u8{name};
        }
        return out;
    }
}

/// 从 T 能走到的所有命名类型（去重，遇到已经记下的就停，所以自己引用自己不会死循环）。
fn namedTypes(comptime T: type) []const type {
    comptime {
        // 类型多时（如界面主题：上百个组件参数 × 各分组）去重的线性查找按类型数的平方增长：
        // 2026-12-03 组件到 120 个左右时超过了 20 万次分支
        @setEvalBranchQuota(2_000_000);
        var list: []const type = &.{};
        collect(T, &list);
        return list;
    }
}

fn collect(comptime T: type, comptime list: *[]const type) void {
    switch (@typeInfo(T)) {
        .optional => |info| collect(info.child, list),
        .pointer => |info| collect(info.child, list),
        .array => |info| collect(info.child, list),
        .vector => |info| collect(info.child, list),
        .@"struct", .@"enum", .@"union" => {
            if (!isNamed(T)) return;
            for (list.*) |S| if (S == T) return;
            list.* = list.* ++ &[_]type{T};
            if (hasHook(T, "jsoncSchema")) return; // 自定义 Schema 自己负责引用到的类型
            switch (@typeInfo(T)) {
                .@"struct" => |info| for (info.field_types) |FT| collect(FT, list),
                .@"union" => |info| for (info.field_types) |FT| collect(FT, list),
                else => {},
            }
        },
        else => {},
    }
}

// ─── 测试 ───

const testing = std.testing;

const Tone = enum {
    neutral,
    accent,
    danger,

    pub const docs = .{ .neutral = "普通", .accent = "强调", .danger = "危险操作" };
};

const Fill = union(enum) {
    none,
    solid: [4]u8,
    gradient: struct { from: [4]u8, to: [4]u8, angle: f32 = 0 },
};

const Node = struct {
    name: []const u8,
    children: []const Node = &.{},
};

const Theme = struct {
    pub const description = "界面主题";
    pub const docs = .{ .radius = "圆角半径（像素）", .tone = "默认色调" };

    name: []const u8,
    radius: u8 = 4,
    scale: f32 = 1.0,
    tone: Tone = .neutral,
    accent: ?[3]u8 = null,
    fills: []const Fill = &.{},
    big: u64 = 0,
    tree: ?*const Node = null,
};

fn decodeText(comptime T: type, arena: Allocator, text: []const u8) !T {
    var diag: jsonc.Diagnostic = .{};
    return parseAs(T, arena, text, &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
}

fn expectDecodeError(comptime T: type, text: []const u8, line: u32, column: u32, contains: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: jsonc.Diagnostic = .{};
    try testing.expectError(error.InvalidValue, parseAs(T, arena.allocator(), text, &diag));
    try testing.expectEqual(line, diag.line);
    try testing.expectEqual(column, diag.column);
    if (std.mem.find(u8, diag.message(), contains) == null) {
        std.debug.print("message: {s}\n", .{diag.message()});
        return error.TestUnexpectedResult;
    }
}

test "typed：解码结构体、枚举、可空、联合、切片、递归类型，没写的字段用默认值" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try decodeText(Theme, arena.allocator(),
        \\{
        \\  // 注释
        \\  "name": "dark",
        \\  "tone": "accent",
        \\  "accent": [1, 2, 3],
        \\  "fills": ["none", {"solid": [0, 0, 0, 255]}, {"gradient": {"from": [1,1,1,1], "to": [2,2,2,2]}}],
        \\  "big": 18446744073709551615,
        \\  "tree": {"name": "root", "children": [{"name": "a"}]},
        \\}
    );
    try testing.expectEqualStrings("dark", t.name);
    try testing.expectEqual(4, t.radius);
    try testing.expectEqual(Tone.accent, t.tone);
    try testing.expectEqual([3]u8{ 1, 2, 3 }, t.accent.?);
    try testing.expectEqual(Fill.none, t.fills[0]);
    try testing.expectEqual(255, t.fills[1].solid[3]);
    try testing.expectEqual(0, t.fills[2].gradient.angle);
    try testing.expectEqual(std.math.maxInt(u64), t.big); // 不经 f64，不丢精度
    try testing.expectEqualStrings("a", t.tree.?.children[0].name);
}

test "typed：报错带路径和行列号" {
    try expectDecodeError(Theme, "{\"name\": \"x\", \"radius\": 300}", 1, 25, "radius: 300 is out of range for u8");
    try expectDecodeError(Theme, "{\"name\": \"x\",\n  \"colr\": 1}", 2, 3, "unknown key \"colr\"; expected one of: name, radius");
    try expectDecodeError(Theme, "{\"radius\": 1}", 1, 1, "missing key \"name\"");
    try expectDecodeError(Theme, "{\"name\": \"x\", \"tone\": \"loud\"}", 1, 23, "tone: unknown value \"loud\"; expected one of: neutral, accent, danger");
    try expectDecodeError(Theme, "{\"name\": \"x\", \"fills\": [\"none\", {\"solid\": [1, 2]}]}", 1, 43, "fills[1].solid: expected 4 items, found 2");
    try expectDecodeError(Theme, "{\"name\": \"x\", \"fills\": [{\"none\": 1, \"solid\": 2}]}", 1, 25, "fills[0]: expected an object with exactly one key");
    try expectDecodeError(Theme, "{\"name\": 5}", 1, 10, "name: expected a string, found a number");
    try expectDecodeError(Theme, "{\"name\": \"x\", \"radius\": 1.5}", 1, 25, "expected an integer, found 1.5");
    try expectDecodeError(Theme, "[]", 1, 1, "(root): expected an object, found an array");
}

test "typed：写回再读回来一致，跳过默认值时只留改过的" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const node: Node = .{ .name = "r", .children = &.{.{ .name = "c" }} };
    const t: Theme = .{ .name = "中文\"q", .scale = 1.25, .tone = .danger, .accent = .{ 9, 8, 7 }, .fills = &.{ .none, .{ .solid = .{ 1, 2, 3, 4 } } }, .tree = &node };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(&out.writer, t, .{});
    const back = try decodeText(Theme, arena.allocator(), out.written());
    try testing.expect(deepEql(t, back));

    out.clearRetainingCapacity();
    try encode(&out.writer, Theme{ .name = "x", .radius = 8 }, .{ .indent = 0, .skip_defaults = true });
    try testing.expectEqualStrings("{\"name\":\"x\",\"radius\":8}", out.written());

    out.clearRetainingCapacity();
    try testing.expectError(error.NonFiniteFloat, encode(&out.writer, Theme{ .name = "x", .scale = std.math.nan(f32) }, .{}));
}

test "typed：Schema 带说明、默认值、必填、不允许多余的键，递归类型用 $ref" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeSchema(Theme, &out.writer, .{ .title = "theme" });

    // 生成的 Schema 本身是合法的 JSON，按结构检查关键内容
    var diag: jsonc.Diagnostic = .{};
    const s = try jsonc.parse(arena.allocator(), out.written(), &diag);
    try testing.expectEqualStrings("界面主题", s.get("description").?.data.string);
    try testing.expectEqual(false, s.get("additionalProperties").?.data.bool);
    try testing.expectEqualStrings("name", s.get("required").?.data.array[0].data.string);
    const props = s.get("properties").?;
    const radius = props.get("radius").?;
    try testing.expectEqualStrings("integer", radius.get("type").?.data.string);
    try testing.expectEqualStrings("255", radius.get("maximum").?.data.number);
    try testing.expectEqualStrings("4", radius.get("default").?.data.number);
    try testing.expectEqualStrings("圆角半径（像素）", radius.get("description").?.data.string);
    try testing.expectEqualStrings("\"neutral\"", out.written()[props.get("tone").?.get("default").?.at..][0..9]);
    try testing.expect(std.mem.startsWith(u8, props.get("tone").?.get("$ref").?.data.string, "#/$defs/"));

    const defs = s.get("$defs").?;
    const tone = defs.get(comptime defName(Tone)).?;
    try testing.expectEqualStrings("危险操作", tone.get("oneOf").?.data.array[2].get("description").?.data.string);
    const node = defs.get(comptime defName(Node)).?;
    // Node.children 引用 Node 自己
    try testing.expectEqualStrings("#/$defs/" ++ comptime defName(Node), node.get("properties").?.get("children").?.get("items").?.get("$ref").?.data.string);
    try testing.expectEqual(4, defs.data.object.len); // Tone、Fill、Node，加上 gradient 的匿名结构体（也算命名类型）
}

test "typed：类型自己定义读写和 Schema" {
    const Color = struct {
        rgb: u24,

        pub fn jsoncDecode(d: *Decoder, v: Value) DecodeError!@This() {
            if (v.data != .string or v.data.string.len != 7 or v.data.string[0] != '#') return d.fail(v, "expected \"#rrggbb\"", .{});
            return .{ .rgb = std.fmt.parseInt(u24, v.data.string[1..], 16) catch return d.fail(v, "expected \"#rrggbb\"", .{}) };
        }

        pub fn jsoncEncode(self: @This(), e: *Encoder) Encoder.Error!void {
            try e.s.print("\"#{x:0>6}\"", .{self.rgb});
        }

        pub fn jsoncSchema(sw: *SchemaWriter) SchemaWriter.Error!void {
            try sw.s.objectField("type");
            try sw.s.write("string");
            try sw.s.objectField("pattern");
            try sw.s.write("^#[0-9a-fA-F]{6}$");
        }
    };
    const Style = struct { bg: Color = .{ .rgb = 0x102030 } };

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const st = try decodeText(Style, arena.allocator(), "{\"bg\": \"#ff8000\"}");
    try testing.expectEqual(0xff8000, st.bg.rgb);
    try expectDecodeError(Style, "{\"bg\": \"red\"}", 1, 8, "bg: expected \"#rrggbb\"");

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(&out.writer, st, .{ .indent = 0 });
    try testing.expectEqualStrings("{\"bg\":\"#ff8000\"}", out.written());
    out.clearRetainingCapacity();
    try writeSchema(Style, &out.writer, .{ .indent = 0 });
    try testing.expect(std.mem.find(u8, out.written(), "\"pattern\":\"^#[0-9a-fA-F]{6}$\"") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\"default\":\"#102030\"") != null);
}
