//*
JSON（std.md 第 5 节，自己写，参考 yyjson / simdjson 的做法）：按编译期反射直接解析成结构体（不经 DOM），生成同理。

    const cfg = try json.parse(Config, a, text, .{});    // 字符串、切片从 a 分配；用完 json.free(Config, a, cfg)（或者用 Arena）
    try json.write(w, cfg);                              // w 是 io.Writer

类型对应：bool、整数（装不下报 overflow）、浮点、[]const u8（字符串，转义、\u 和代理对都认）、切片 / 数组（JSON 的数组）、
?T（null）、结构体（对象：缺的字段有默认值用默认值、?T 给 null，不然报 missing_field；多的字段默认忽略）、枚举（成员名的字符串）。
字段名撞上关键字时后面加 _（error_、type_，同读 C 头文件的规矩），对应的 JSON 键去掉这个 _。
边界：重复的键取最后一个；嵌套默认最多 512 层；出错时 Parser.at 是出错的字节位置；解析到一半出错时已经分配的不收回（要干净就用 Arena）。
不知道形状时（第十三批，JSON-RPC 的 id / params、LSP 的 LSPAny）：json.Value 是动态的值（null / 布尔 / 整数 / 浮点 / 字符串 / 数组 / 对象），
json.Raw 原样留下一个值的文字（先解析外层、知道类型以后再 json.parse 里面那段；写的时候原样写出去）。
还没做：出错的路径（users[3].name）、带标签的联合、SIMD 的快速路径（第六批）。
*//

import std.core.mem;
import std.core.io;
import std.core.fmt;
import std.core.collections;

pub const Error = error{ syntax, unexpected_end, invalid_number, invalid_string, wrong_type, missing_field, unknown_field, too_deep, overflow, out_of_memory };

// 动态的 JSON 值。整数：没有小数点和指数、装得下 i64 的数；别的数是浮点。对象的成员照原来的顺序（重复的键都留着）
pub const Value = union(enum) {
    nil,
    boolean: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    array: []Value,
    object: []Member,

    // 对象里键是 key 的值（找不到是 null；重复的键取最后一个，同 parse 成结构体）
    pub fn get(self: Value, key: []const u8) ?Value {
        if (self != .object) return null;
        var found: ?Value = null;
        for (self.object) |m| {
            if (m.key == key) found = m.value;
        }
        return found;
    }
};

pub const Member = struct {
    key: []const u8,
    value: Value,
};

// 原样的一段 JSON（一个完整的值，去掉了前后的空白），从分配器拷一份
pub const Raw = struct {
    text: []const u8,
};

pub const Options = struct {
    ignore_unknown: bool = true, // 多出来的字段：false 时报 unknown_field
    max_depth: u32 = 512,
};

// 解析整段文字成 T（后面只能有空白）
pub fn parse(T: type, a: mem.Allocator, text: []const u8, opts: Options) Error!T {
    var p = Parser{ .s = text, .a = a, .opts = opts };
    const v = try value(T, &p);
    if (p.peek() != 0) return p.fail(error.syntax);
    return v;
}

// 放掉 parse 分配的字符串和切片
pub fn free(T: type, a: mem.Allocator, v: T) void {
    if (T == Value) {
        switch (v) {
            .string => |x| mem.free(a, x),
            .array => |xs| {
                for (xs) |x| free(Value, a, x);
                mem.free(a, xs);
            },
            .object => |ms| {
                for (ms) |m| {
                    mem.free(a, m.key);
                    free(Value, a, m.value);
                }
                mem.free(a, ms);
            },
            else => {},
        }
    } else if (#type_kind(T) == .slice) {
        if (#elem(T) != u8) for (v) |x| free(#elem(T), a, x);
        mem.free(a, v);
    } else if (#type_kind(T) == .optional) {
        if (v) |x| free(#elem(T), a, x);
    } else if (#type_kind(T) == .array) {
        for (v) |x| free(#elem(T), a, x);
    } else if (#type_kind(T) == .struct_) {
        inline for (#fields(T)) |f| free(f.type, a, #field(v, f.name));
    }
}

// 解析的状态；出错时 at 是出错的字节位置
pub const Parser = struct {
    s: []const u8,
    i: usize = 0,
    at: usize = 0,
    a: mem.Allocator,
    opts: Options,
    depth: u32 = 0,

    fn fail(self: *Parser, e: Error) Error {
        self.at = self.i;
        return e;
    }

    fn ws(self: *Parser) void {
        while (self.i < self.s.len) : (self.i += 1) {
            const c = self.s[self.i];
            if (c != ' ' and c != '\t' and c != '\n' and c != '\r') return;
        }
    }

    // 下一个不是空白的字节（到头了是 0）
    fn peek(self: *Parser) u8 {
        self.ws();
        return if (self.i < self.s.len) self.s[self.i] else 0;
    }

    fn eat(self: *Parser, c: u8) bool {
        if (self.peek() != c) return false;
        self.i += 1;
        return true;
    }

    fn expect(self: *Parser, c: u8) Error!void {
        if (self.eat(c)) return;
        return self.fail(if (self.i >= self.s.len) error.unexpected_end else error.syntax);
    }

    // true / false / null 这样的词
    fn word(self: *Parser, w: []const u8) bool {
        self.ws();
        if (self.s.len - self.i < w.len) return false;
        if (self.s[self.i .. self.i + w.len] != w) return false;
        self.i += w.len;
        return true;
    }

    fn enter(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth > self.opts.max_depth) return self.fail(error.too_deep);
    }

    // 一个数的文字（照 JSON 的写法查：-?(0|[1-9]数字*)(.数字+)?([eE][+-]?数字+)?）
    fn number(self: *Parser) Error![]const u8 {
        self.ws();
        const start = self.i;
        if (self.i < self.s.len and self.s[self.i] == '-') self.i += 1;
        if (self.i >= self.s.len) return self.fail(error.unexpected_end);
        if (self.s[self.i] == '0') {
            self.i += 1;
        } else if (is_digit(self.s[self.i])) {
            while (self.i < self.s.len and is_digit(self.s[self.i])) self.i += 1;
        } else {
            return self.fail(error.wrong_type);
        }
        if (self.i < self.s.len and self.s[self.i] == '.') {
            self.i += 1;
            if (self.i >= self.s.len or !is_digit(self.s[self.i])) return self.fail(error.invalid_number);
            while (self.i < self.s.len and is_digit(self.s[self.i])) self.i += 1;
        }
        if (self.i < self.s.len and (self.s[self.i] == 'e' or self.s[self.i] == 'E')) {
            self.i += 1;
            if (self.i < self.s.len and (self.s[self.i] == '+' or self.s[self.i] == '-')) self.i += 1;
            if (self.i >= self.s.len or !is_digit(self.s[self.i])) return self.fail(error.invalid_number);
            while (self.i < self.s.len and is_digit(self.s[self.i])) self.i += 1;
        }
        return self.s[start..self.i];
    }

    // 一个字符串（去掉引号、转义展开），从 a 分配
    fn string(self: *Parser) Error![]u8 {
        if (self.peek() != '"') return self.fail(if (self.i >= self.s.len) error.unexpected_end else error.wrong_type);
        self.i += 1;
        var out: collections.List(u8) = .{};
        errdefer out.deinit(self.a);
        while (true) {
            if (self.i >= self.s.len) return self.fail(error.unexpected_end);
            const c = self.s[self.i];
            self.i += 1;
            if (c == '"') break;
            if (c < 0x20) return self.fail(error.invalid_string);
            if (c != '\\') {
                try out.push(self.a, c);
                continue;
            }
            if (self.i >= self.s.len) return self.fail(error.unexpected_end);
            const e = self.s[self.i];
            self.i += 1;
            switch (e) {
                '"' => try out.push(self.a, '"'),
                '\\' => try out.push(self.a, '\\'),
                '/' => try out.push(self.a, '/'),
                'b' => try out.push(self.a, 8),
                'f' => try out.push(self.a, 12),
                'n' => try out.push(self.a, '\n'),
                'r' => try out.push(self.a, '\r'),
                't' => try out.push(self.a, '\t'),
                'u' => {
                    var cp = try self.hex4();
                    if (cp >= 0xD800 and cp < 0xDC00) { // 代理对：后面要跟着 \uDC00..\uDFFF
                        if (!self.word("\\u")) return self.fail(error.invalid_string);
                        const lo = try self.hex4();
                        if (lo < 0xDC00 or lo >= 0xE000) return self.fail(error.invalid_string);
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    } else if (cp >= 0xDC00 and cp < 0xE000) {
                        return self.fail(error.invalid_string);
                    }
                    try utf8(self.a, &out, cp);
                },
                else => return self.fail(error.invalid_string),
            }
        }
        return out.to_owned_slice(self.a);
    }

    fn hex4(self: *Parser) Error!u32 {
        if (self.s.len - self.i < 4) return self.fail(error.unexpected_end);
        var v: u32 = 0;
        for (self.s[self.i .. self.i + 4]) |c| {
            const d: u32 = if (is_digit(c)) (c - '0') as u32 else if (c >= 'a' and c <= 'f') (c - 'a' + 10) as u32 else if (c >= 'A' and c <= 'F') (c - 'A' + 10) as u32 else return self.fail(error.invalid_string);
            v = v * 16 + d;
        }
        self.i += 4;
        return v;
    }

    // 跳过一个值（忽略的字段）
    fn skip(self: *Parser) Error!void {
        const c = self.peek();
        if (c == '"') {
            const s = try self.string();
            mem.free(self.a, s);
        } else if (c == '{' or c == '[') {
            try self.enter();
            const close: u8 = if (c == '{') '}' else ']';
            self.i += 1;
            if (!self.eat(close)) {
                while (true) {
                    if (c == '{') {
                        const k = try self.string();
                        mem.free(self.a, k);
                        try self.expect(':');
                    }
                    try self.skip();
                    if (self.eat(',')) continue;
                    try self.expect(close);
                    break;
                }
            }
            self.depth -= 1;
        } else if (!self.word("true") and !self.word("false") and !self.word("null")) {
            _ = try self.number();
        }
    }
};

// 一个不知道形状的值
fn any(p: *Parser) Error!Value {
    const c = p.peek();
    if (c == '{' or c == '[') {
        p.i += 1;
        try p.enter();
        defer p.depth -= 1;
        if (c == '[') {
            var items: collections.List(Value) = .{};
            errdefer items.deinit(p.a);
            if (!p.eat(']')) {
                while (true) {
                    try items.push(p.a, try any(p));
                    if (p.eat(',')) continue;
                    try p.expect(']');
                    break;
                }
            }
            return .{ .array = try items.to_owned_slice(p.a) };
        }
        var members: collections.List(Member) = .{};
        errdefer members.deinit(p.a);
        if (!p.eat('}')) {
            while (true) {
                const key = try p.string();
                try p.expect(':');
                try members.push(p.a, .{ .key = key, .value = try any(p) });
                if (p.eat(',')) continue;
                try p.expect('}');
                break;
            }
        }
        return .{ .object = try members.to_owned_slice(p.a) };
    }
    if (c == '"') return .{ .string = try p.string() };
    if (p.word("null")) return Value.nil;
    if (p.word("true")) return .{ .boolean = true };
    if (p.word("false")) return .{ .boolean = false };
    const tok = try p.number();
    var integral = true;
    for (tok) |ch| {
        if (ch == '.' or ch == 'e' or ch == 'E') integral = false;
    }
    if (integral) {
        if (fmt.parse_int(i64, tok, 10)) |n| return .{ .integer = n } else |_| {}
    }
    return .{ .float = fmt.parse_f64(tok) catch return p.fail(error.invalid_number) };
}

// 一个值按 T 解析（按类型分开写成 if / else if 的一串：条件编译期就知道，只查走得到的那支，最后的 else 是不支持的类型）
fn value(T: type, p: *Parser) Error!T {
    if (T == Value) {
        return try any(p);
    } else if (T == Raw) {
        p.ws();
        const start = p.i;
        try p.skip();
        return Raw{ .text = try mem.dupe(p.a, u8, p.s[start..p.i]) };
    } else if (#type_kind(T) == .bool) {
        if (p.word("true")) return true;
        if (p.word("false")) return false;
        return p.fail(error.wrong_type);
    } else if (#type_kind(T) == .int) {
        const tok = try p.number();
        return fmt.parse_int(T, tok, 10) catch |e| return p.fail(if (e == error.overflow) error.overflow else error.invalid_number);
    } else if (#type_kind(T) == .float) {
        const tok = try p.number();
        if (#bits(T) == 32) return fmt.parse_f32(tok) catch return p.fail(error.invalid_number);
        return fmt.parse_f64(tok) catch return p.fail(error.invalid_number);
    } else if (#type_kind(T) == .optional) {
        if (p.word("null")) return null;
        return try value(#elem(T), p);
    } else if (#type_kind(T) == .slice) {
        if (#elem(T) == u8) return try p.string();
        try p.expect('[');
        try p.enter();
        var list: collections.List(#elem(T)) = .{};
        errdefer list.deinit(p.a);
        if (!p.eat(']')) {
            while (true) {
                try list.push(p.a, try value(#elem(T), p));
                if (p.eat(',')) continue;
                try p.expect(']');
                break;
            }
        }
        p.depth -= 1;
        return list.to_owned_slice(p.a);
    } else if (#type_kind(T) == .array) {
        var out: T = undefined;
        try p.expect('[');
        try p.enter();
        for (&out, 0..) |*x, i| {
            if (i > 0) try p.expect(',');
            x.* = try value(#elem(T), p);
        }
        try p.expect(']');
        p.depth -= 1;
        return out;
    } else if (#type_kind(T) == .enum_) {
        const s = try p.string();
        defer mem.free(p.a, s);
        inline for (#fields(T)) |m| {
            if (s == m.name) return m.value as T;
        }
        return p.fail(error.wrong_type);
    } else if (#type_kind(T) == .struct_) {
        var out: T = undefined;
        var seen: [#fields(T).len]bool = undefined;
        for (&seen) |*x| x.* = false;
        try p.expect('{');
        try p.enter();
        if (!p.eat('}')) {
            while (true) {
                const key = try p.string();
                defer mem.free(p.a, key);
                try p.expect(':');
                var hit = false;
                inline for (#fields(T), 0..) |f, i| {
                    if (!hit and key == json_key(f.name)) {
                        #field(out, f.name) = try value(f.type, p);
                        seen[i] = true;
                        hit = true;
                    }
                }
                if (!hit) {
                    if (!p.opts.ignore_unknown) return p.fail(error.unknown_field);
                    try p.skip();
                }
                if (p.eat(',')) continue;
                try p.expect('}');
                break;
            }
        }
        p.depth -= 1;
        inline for (#fields(T), 0..) |f, i| {
            if (!seen[i]) {
                if (#has_default(T, f.name)) {
                    #field(out, f.name) = f.default;
                } else if (#type_kind(f.type) == .optional) {
                    #field(out, f.name) = null;
                } else {
                    return p.fail(error.missing_field);
                }
            }
        }
        return out;
    } else {
        #compile_error($"json.parse can't read {#type_name(T)}");
    }
}

// 把 v 写成 JSON（紧凑的，没有空白）
pub fn write(w: io.Writer, v: $T) io.Error!void {
    if (T == Raw) {
        return w.write(v.text);
    } else if (T == Value) {
        switch (v) {
            .nil => return w.write("null"),
            .boolean => |b| return w.write(if (b) "true" else "false"),
            .integer => |n| return w.print($"{n}"),
            .float => |x| return w.print($"{x}"),
            .string => |str| return write_string(w, str),
            .array => |xs| {
                try w.write("[");
                for (xs, 0..) |x, i| {
                    if (i > 0) try w.write(",");
                    try write(w, x);
                }
                return w.write("]");
            },
            .object => |ms| {
                try w.write("{");
                for (ms, 0..) |m, i| {
                    if (i > 0) try w.write(",");
                    try write_string(w, m.key);
                    try w.write(":");
                    try write(w, m.value);
                }
                return w.write("}");
            },
        }
    } else if (#type_kind(T) == .bool) {
        return w.write(if (v) "true" else "false");
    } else if (#type_kind(T) == .int or #type_kind(T) == .float) {
        return w.print($"{v}");
    } else if (#type_kind(T) == .optional) {
        if (v) |x| return write(w, x);
        return w.write("null");
    } else if (#type_kind(T) == .enum_) {
        return write_string(w, #tag_name(v));
    } else if (#type_kind(T) == .slice or #type_kind(T) == .array) {
        if (#elem(T) == u8) return write_string(w, v);
        try w.write("[");
        for (v, 0..) |x, i| {
            if (i > 0) try w.write(",");
            try write(w, x);
        }
        return w.write("]");
    } else if (#type_kind(T) == .struct_) {
        try w.write("{");
        inline for (#fields(T), 0..) |f, i| {
            if (i > 0) try w.write(",");
            try write_string(w, json_key(f.name));
            try w.write(":");
            try write(w, #field(v, f.name));
        }
        return w.write("}");
    } else {
        #compile_error($"json.write can't write {#type_name(T)}");
    }
}

// 一个 JSON 字符串（带引号，转义 " \ 和控制字符）
pub fn write_string(w: io.Writer, s: []const u8) io.Error!void {
    try w.write("\"");
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c != '"' and c != '\\' and c >= 0x20) continue;
        if (i > start) try w.write(s[start..i]);
        switch (c) {
            '"' => try w.write("\\\""),
            '\\' => try w.write("\\\\"),
            '\n' => try w.write("\\n"),
            '\r' => try w.write("\\r"),
            '\t' => try w.write("\\t"),
            else => try w.print($"\\u{c as u32:04x}"),
        }
        start = i + 1;
    }
    if (start < s.len) try w.write(s[start..]);
    return w.write("\"");
}

// 字段名对应的 JSON 键：撞关键字加的结尾的 _ 去掉（error_ → "error"）
fn json_key(name: []const u8) []const u8 {
    return if (name.len > 1 and name[name.len - 1] == '_') name[0 .. name.len - 1] else name;
}

fn is_digit(c: u8) bool {
    return c >= '0' and c <= '9';
}

// 码点编成 UTF-8
fn utf8(a: mem.Allocator, out: *collections.List(u8), cp: u32) mem.Error!void {
    if (cp < 0x80) return out.push(a, cp as u8);
    if (cp < 0x800) {
        try out.push(a, (0xC0 | (cp >> 6)) as u8);
        return out.push(a, (0x80 | (cp & 0x3F)) as u8);
    }
    if (cp < 0x10000) {
        try out.push(a, (0xE0 | (cp >> 12)) as u8);
        try out.push(a, (0x80 | ((cp >> 6) & 0x3F)) as u8);
        return out.push(a, (0x80 | (cp & 0x3F)) as u8);
    }
    try out.push(a, (0xF0 | (cp >> 18)) as u8);
    try out.push(a, (0x80 | ((cp >> 12) & 0x3F)) as u8);
    try out.push(a, (0x80 | ((cp >> 6) & 0x3F)) as u8);
    return out.push(a, (0x80 | (cp & 0x3F)) as u8);
}
