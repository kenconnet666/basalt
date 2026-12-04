//! 移植自 zig-world `src/core/data/jsonc.zig`（提交 0cea81c，2026-12-03；同一作者的项目，Apache-2.0）。
//! 用户 2026-12-03 定：和 zig-world 一样用强类型的 JSON（按类型严格解码、写回、生成 JSON Schema）。
//!
//! jsonc：带注释和尾逗号的 JSON。主题、资源、配置这类给人手写的文件用（用户定：资源格式继续 jsonc + JSON Schema）。
//! 这个文件只管语法：文本 ↔ `Value`。按类型解码、写回、生成 Schema 在 `typed.zig`。
//!
//! 移植自 world_engine `crates/core/src/jsonc.rs`（本项目自己的代码），改进：
//! - 每个值记住在文本里的位置，按类型解码报错时也能给出行列号；
//! - 数字保留原文，整数按原文精确转换（不经 f64，大于 2^53 的 u64 不丢精度），语法按 JSON 严格检查；
//! - 没有转义的字符串直接切原文不复制；结果全部分配在调用方给的 arena 里，用完整体释放。
//! 生命周期：`Value` 引用原文和 arena，两者都要比它活得久。
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = struct {
    /// 在原文里的字节偏移（报错时换算成行列号）
    at: u32,
    data: Data,

    pub const Data = union(enum) {
        null,
        bool: bool,
        /// 数字的原文（已按 JSON 语法检查过）
        number: []const u8,
        string: []const u8,
        array: []const Value,
        /// 保持文件里的顺序，键不重复
        object: []const Member,
    };

    /// 对象里按键取值；不是对象或没有这个键时为 null。
    pub fn get(v: *const Value, key: []const u8) ?*const Value {
        if (v.data != .object) return null;
        for (v.data.object) |*m| if (std.mem.eql(u8, m.key, key)) return &m.value;
        return null;
    }

    /// 类型名（报错用）。
    pub fn kind(v: Value) []const u8 {
        return switch (v.data) {
            .null => "null",
            .bool => "a boolean",
            .number => "a number",
            .string => "a string",
            .array => "an array",
            .object => "an object",
        };
    }
};

pub const Member = struct {
    key: []const u8,
    key_at: u32,
    value: Value,
};

/// 出错的位置和说明。消息写在自带的缓冲里（超长截断），不分配。
pub const Diagnostic = struct {
    /// 从 1 开始；0 表示没有位置
    line: u32 = 0,
    /// 从 1 开始，按 Unicode 字符数
    column: u32 = 0,
    buffer: [320]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buffer[0..d.len];
    }

    /// 记下位置和消息。
    pub fn set(d: *Diagnostic, text: []const u8, at: usize, comptime fmt: []const u8, args: anytype) void {
        const loc = locate(text, at);
        d.line = loc.line;
        d.column = loc.column;
        if (std.mem.print(&d.buffer, fmt, args)) |s| {
            d.len = s.len;
        } else |_| {
            // 太长了：缓冲已写满，末尾换成省略号（可能切断一个多字节字符，只影响显示）
            const ellipsis = "…";
            @memcpy(d.buffer[d.buffer.len - ellipsis.len ..], ellipsis);
            d.len = d.buffer.len;
        }
    }

    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (d.line != 0) try w.print("{d}:{d}: ", .{ d.line, d.column });
        try w.writeAll(d.message());
    }
};

pub const Location = struct { line: u32, column: u32 };

/// 字节偏移 → 行列号（都从 1 开始，列按 Unicode 字符数）。
pub fn locate(text: []const u8, at: usize) Location {
    const before = text[0..@min(at, text.len)];
    const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
    const column = std.unicode.utf8CountCodepoints(before[line_start..]) catch before.len - line_start;
    return .{ .line = @intCast(std.mem.countScalar(u8, before, '\n') + 1), .column = @intCast(column + 1) };
}

pub const ParseError = error{ SyntaxError, OutOfMemory };

/// 嵌套太深直接拒绝，免得递归爆栈
pub const max_depth = 128;

/// 解析一段 jsonc 文本。结果分配在 `arena`，并引用 `text`。出错时 `diag` 里有行列号和说明。
pub fn parse(arena: Allocator, text: []const u8, diag: *Diagnostic) ParseError!Value {
    if (text.len > std.math.maxInt(u32)) {
        diag.set(text, 0, "file too large", .{});
        return error.SyntaxError;
    }
    if (!std.unicode.utf8ValidateSlice(text)) {
        diag.set(text, firstInvalidUtf8(text), "invalid UTF-8", .{});
        return error.SyntaxError;
    }
    var p: Parser = .{ .text = text, .arena = arena, .diag = diag };
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) p.pos = 3; // BOM
    try p.skipTrivia();
    const v = try p.value(0);
    try p.skipTrivia();
    if (p.pos < text.len) return p.fail(p.pos, "unexpected content after the value", .{});
    return v;
}

fn firstInvalidUtf8(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch return i;
        if (i + n > text.len) return i;
        // 单个序列也要查：过长编码、代理项、超出范围
        if (!std.unicode.utf8ValidateSlice(text[i..][0..n])) return i;
        i += n;
    }
    return text.len;
}

const Parser = struct {
    text: []const u8,
    pos: usize = 0,
    arena: Allocator,
    diag: *Diagnostic,

    fn fail(p: *Parser, at: usize, comptime fmt: []const u8, args: anytype) ParseError {
        p.diag.set(p.text, at, fmt, args);
        return error.SyntaxError;
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else null;
    }

    fn eat(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.pos += 1;
        return true;
    }

    /// 跳过空白和注释
    fn skipTrivia(p: *Parser) ParseError!void {
        while (p.peek()) |c| switch (c) {
            ' ', '\t', '\n', '\r' => p.pos += 1,
            '/' => {
                const start = p.pos;
                p.pos += 1;
                if (p.eat('/')) {
                    p.pos = std.mem.findScalarPos(u8, p.text, p.pos, '\n') orelse p.text.len;
                } else if (p.eat('*')) {
                    const end = std.mem.findPos(u8, p.text, p.pos, "*/") orelse return p.fail(start, "unterminated block comment", .{});
                    p.pos = end + 2;
                } else return p.fail(start, "unexpected `/`", .{});
            },
            else => return,
        };
    }

    fn value(p: *Parser, depth: u32) ParseError!Value {
        if (depth > max_depth) return p.fail(p.pos, "nested too deeply (more than {d} levels)", .{max_depth});
        const at: u32 = @intCast(p.pos);
        const c = p.peek() orelse return p.fail(p.pos, "unexpected end of input", .{});
        const data: Value.Data = switch (c) {
            '{' => .{ .object = try p.object(depth) },
            '[' => .{ .array = try p.array(depth) },
            '"' => .{ .string = try p.string() },
            '-', '0'...'9' => .{ .number = try p.number() },
            'a'...'z', 'A'...'Z' => try p.word(),
            else => return p.fail(p.pos, "unexpected `{s}`", .{p.text[p.pos..][0 .. std.unicode.utf8ByteSequenceLength(c) catch 1]}),
        };
        return .{ .at = at, .data = data };
    }

    fn word(p: *Parser) ParseError!Value.Data {
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) if (!std.ascii.isAlphanumeric(c) and c != '_') break;
        const w = p.text[start..p.pos];
        if (std.mem.eql(u8, w, "true")) return .{ .bool = true };
        if (std.mem.eql(u8, w, "false")) return .{ .bool = false };
        if (std.mem.eql(u8, w, "null")) return .null;
        return p.fail(start, "unknown word `{s}` (strings need quotes)", .{w});
    }

    /// JSON 数字：-?(0|[1-9][0-9]*)(.[0-9]+)?([eE][+-]?[0-9]+)?
    fn number(p: *Parser) ParseError![]const u8 {
        const start = p.pos;
        _ = p.eat('-');
        if (p.eat('0')) {} else if (p.digits() == 0) return p.badNumber(start);
        if (p.eat('.') and p.digits() == 0) return p.badNumber(start);
        if (p.eat('e') or p.eat('E')) {
            _ = p.eat('+') or p.eat('-');
            if (p.digits() == 0) return p.badNumber(start);
        }
        // 数字后面紧跟字母数字（`012`、`1x`）也算错
        if (p.peek()) |c| if (std.ascii.isAlphanumeric(c) or c == '.') return p.badNumber(start);
        return p.text[start..p.pos];
    }

    fn digits(p: *Parser) usize {
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) if (!std.ascii.isDigit(c)) break;
        return p.pos - start;
    }

    fn badNumber(p: *Parser, start: usize) ParseError {
        var end = p.pos;
        while (end < p.text.len and (std.ascii.isAlphanumeric(p.text[end]) or std.mem.findScalar(u8, ".+-", p.text[end]) != null)) end += 1;
        return p.fail(start, "invalid number `{s}`", .{p.text[start..end]});
    }

    fn string(p: *Parser) ParseError![]const u8 {
        const start = p.pos;
        p.pos += 1; // 开头的引号
        // 快路径：没有转义就直接切原文
        const body = p.pos;
        while (p.peek()) |c| switch (c) {
            '"' => {
                p.pos += 1;
                return p.text[body .. p.pos - 1];
            },
            '\\' => break,
            '\n' => return p.fail(start, "unterminated string", .{}),
            0...0x09, 0x0b...0x1f => return p.fail(p.pos, "unescaped control character in string", .{}),
            else => p.pos += 1,
        } else return p.fail(start, "unterminated string", .{});

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(p.arena, p.text[body..p.pos]);
        while (p.peek()) |c| {
            switch (c) {
                '"' => {
                    p.pos += 1;
                    return out.items;
                },
                '\\' => {
                    const esc_at = p.pos;
                    p.pos += 1;
                    const e = p.peek() orelse break;
                    p.pos += 1;
                    switch (e) {
                        'n' => try out.append(p.arena, '\n'),
                        't' => try out.append(p.arena, '\t'),
                        'r' => try out.append(p.arena, '\r'),
                        'b' => try out.append(p.arena, 0x08),
                        'f' => try out.append(p.arena, 0x0c),
                        '"', '\\', '/' => try out.append(p.arena, e),
                        'u' => {
                            var buf: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(try p.unicodeEscape(esc_at), &buf) catch unreachable; // 安全：unicodeEscape 只返回合法码点
                            try out.appendSlice(p.arena, buf[0..n]);
                        },
                        else => return p.fail(esc_at, "invalid escape `\\{c}`", .{e}),
                    }
                },
                '\n' => break,
                0...0x09, 0x0b...0x1f => return p.fail(p.pos, "unescaped control character in string", .{}),
                else => {
                    try out.append(p.arena, c);
                    p.pos += 1;
                },
            }
        }
        return p.fail(start, "unterminated string", .{});
    }

    fn hex4(p: *Parser, esc_at: usize) ParseError!u21 {
        if (p.pos + 4 > p.text.len) return p.fail(esc_at, "expected 4 hex digits after `\\u`", .{});
        const v = std.fmt.parseInt(u16, p.text[p.pos..][0..4], 16) catch return p.fail(esc_at, "expected 4 hex digits after `\\u`", .{});
        p.pos += 4;
        return v;
    }

    /// `\uXXXX`，代理对要成对
    fn unicodeEscape(p: *Parser, esc_at: usize) ParseError!u21 {
        const hi = try p.hex4(esc_at);
        if (hi >= 0xdc00 and hi < 0xe000) return p.fail(esc_at, "unpaired low surrogate", .{});
        if (hi < 0xd800 or hi >= 0xdc00) return hi;
        if (!(p.eat('\\') and p.eat('u'))) return p.fail(esc_at, "a high surrogate must be followed by a low surrogate", .{});
        const lo = try p.hex4(esc_at);
        if (lo < 0xdc00 or lo >= 0xe000) return p.fail(esc_at, "invalid low surrogate", .{});
        return 0x10000 + ((hi - 0xd800) << 10) + (lo - 0xdc00);
    }

    fn array(p: *Parser, depth: u32) ParseError![]const Value {
        p.pos += 1;
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            try p.skipTrivia();
            if (p.eat(']')) return items.items;
            try items.append(p.arena, try p.value(depth + 1));
            try p.skipTrivia();
            if (!p.eat(',')) {
                if (p.eat(']')) return items.items;
                return p.fail(p.pos, "expected `,` or `]`", .{});
            }
        }
    }

    fn object(p: *Parser, depth: u32) ParseError![]const Member {
        p.pos += 1;
        var members: std.ArrayList(Member) = .empty;
        while (true) {
            try p.skipTrivia();
            if (p.eat('}')) return members.items;
            if (p.peek() != '"') return p.fail(p.pos, "expected a quoted key", .{});
            const key_at = p.pos;
            const key = try p.string();
            for (members.items) |m| if (std.mem.eql(u8, m.key, key)) return p.fail(key_at, "duplicate key `{s}`", .{key});
            try p.skipTrivia();
            if (!p.eat(':')) return p.fail(p.pos, "expected `:` after the key", .{});
            try p.skipTrivia();
            try members.append(p.arena, .{ .key = key, .key_at = @intCast(key_at), .value = try p.value(depth + 1) });
            try p.skipTrivia();
            if (!p.eat(',')) {
                if (p.eat('}')) return members.items;
                return p.fail(p.pos, "expected `,` or `}}`", .{});
            }
        }
    }
};

/// 写带引号的 JSON 字符串，转义引号、反斜杠和所有控制字符。
pub fn writeString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const esc: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => null,
            else => continue,
        };
        try w.writeAll(s[start..i]);
        if (esc) |e| try w.writeAll(e) else try w.print("\\u{x:0>4}", .{c});
        start = i + 1;
    }
    try w.writeAll(s[start..]);
    try w.writeByte('"');
}

// ─── 测试 ───

const testing = std.testing;

fn expectError(text: []const u8, line: u32, column: u32, contains: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), text, &diag));
    if (line != 0) {
        try testing.expectEqual(line, diag.line);
        try testing.expectEqual(column, diag.column);
    }
    if (std.mem.find(u8, diag.message(), contains) == null) {
        std.debug.print("message: {s}\n", .{diag.message()});
        return error.TestUnexpectedResult;
    }
}

test "jsonc：对象、数组、数字、字符串，键保持文件顺序" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const text = "{\"a\": 1, \"b\": [true, null, -2.5e1], \"c\": \"x\\ny\\u00e9\\ud83d\\ude00\", \"d\": \"中文\"}";
    const v = try parse(arena.allocator(), text, &diag);
    try testing.expectEqualStrings("1", v.get("a").?.data.number);
    const b = v.get("b").?.data.array;
    try testing.expectEqual(3, b.len);
    try testing.expectEqualStrings("-2.5e1", b[2].data.number);
    try testing.expectEqual(.null, std.meta.activeTag(b[1].data));
    try testing.expectEqualStrings("x\nyé😀", v.get("c").?.data.string);
    try testing.expectEqualStrings("中文", v.get("d").?.data.string);
    // 没有转义的字符串直接切原文
    const d_at = @intFromPtr(v.get("d").?.data.string.ptr);
    try testing.expect(d_at >= @intFromPtr(text.ptr) and d_at < @intFromPtr(text.ptr) + text.len);
    const keys = v.data.object;
    try testing.expectEqualStrings("a", keys[0].key);
    try testing.expectEqualStrings("d", keys[3].key);
    try testing.expectEqual(locate(text, v.get("b").?.at), Location{ .line = 1, .column = 15 });
}

test "jsonc：注释、尾逗号、BOM" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const v = try parse(arena.allocator(), "\xef\xbb\xbf// 开头的注释\n{\n  /* 块注释 */ \"a\": [1, 2,], // 行尾\n  \"b\": {},\n}\n", &diag);
    try testing.expectEqual(2, v.get("a").?.data.array.len);
    try testing.expectEqual(0, v.get("b").?.data.object.len);
}

test "jsonc：出错带行列号（列按字符数）" {
    try expectError("{\n  \"a\": 1,\n  \"b\": oops\n}", 3, 8, "oops");
    try expectError("{\"中文\": oops}", 1, 8, "oops");
    try expectError("{\"a\": 1 \"b\": 2}", 1, 9, "expected `,` or `}`");
    try expectError("{\"a\": 1, \"a\": 2}", 1, 10, "duplicate key `a`");
    try expectError("[1, 2", 0, 0, "expected `,` or `]`");
    try expectError("\"abc", 1, 1, "unterminated string");
    try expectError("/* never closed", 1, 1, "unterminated block comment");
    try expectError("1 2", 1, 3, "after the value");
    try expectError("", 1, 1, "end of input");
    try expectError("[01]", 1, 2, "invalid number `01`");
    try expectError("[1.]", 1, 2, "invalid number");
    try expectError("[-]", 1, 2, "invalid number");
    try expectError("[\"\\x\"]", 1, 3, "invalid escape");
    try expectError("[\"\\ud800\"]", 1, 3, "low surrogate");
    try expectError("[\"a\tb\"]", 0, 0, "control character");
    try expectError("[\xff]", 1, 2, "invalid UTF-8");
}

test "jsonc：嵌套太深直接拒绝" {
    const deep = @as([200]u8, @splat('[')) ++ @as([200]u8, @splat(']'));
    try expectError(&deep, 0, 0, "deeply");
}

test "jsonc：写字符串转义控制字符，读回来一致" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const s = "a\"b\\c\nd\x01中";
    try writeString(&w, s);
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001中\"", w.buffered());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectEqualStrings(s, (try parse(arena.allocator(), w.buffered(), &diag)).data.string);
}
