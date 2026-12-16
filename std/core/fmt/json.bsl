//*
JSON（std.md 第 5 节，自己写，参考 yyjson / simdjson 的做法）：按编译期反射直接解析成结构体（不经 DOM），生成同理。

    const cfg = try json.parse(Config, a, text, .{});    // 字符串、切片从 a 分配；用完 json.free(Config, a, cfg)（或者用 Arena）
    try json.write(w, cfg);                              // w 是 io.Writer

类型对应：bool、整数（装不下报 overflow）、浮点、[]const u8（字符串，转义、\u 和代理对都认）、切片 / 数组（JSON 的数组）、
?T（null）、*const T（读时从 a 分配一个，递归的结构用）、结构体（对象：缺的字段有默认值用默认值、?T 给 null，不然报 missing_field；多的字段默认忽略）、枚举（成员名的字符串）。
字段名撞上关键字时后面加 _（error_、type_，同读 C 头文件的规矩），对应的 JSON 键去掉这个 _。
边界：重复的键取最后一个；嵌套默认最多 512 层；出错时 Parser.at 是出错的字节位置；解析到一半出错时已经分配的不收回（要干净就用 Arena）。
不知道形状时（第十三批，JSON-RPC 的 id / params、LSP 的 LSPAny）：json.Value 是动态的值（null / 布尔 / 整数 / 浮点 / 字符串 / 数组 / 对象），
json.Raw 原样留下一个值的文字（先解析外层、知道类型以后再 json.parse 里面那段；写的时候原样写出去）。
选项（Options，读写共用；第十三批，LSP 要的）：case = .camel 时字段 text_document 对应键 "textDocument"；enums = .numbers 时枚举写成它的值
（读时数和成员名都认）；omit_null 时写结构体跳过是 null 的可选字段（写用 write_with(w, v, opts)）。
联合（第十三批改的）：默认不带标签——写的时候只写载荷（没有载荷的变体写 null），读的时候按声明的先后挨个试、第一个读得成的就是
（同 serde 的 untagged；对象当载荷的变体字段要能区分开，不然前面的先接住）。类型写了 pub fn json_tag() []const u8 { return "type"; } 时带标签
（同 serde 的 internally tagged）：写成 {"type": "变体名", 载荷的字段…}，读的时候先找那个键、再按那个变体读；带标签的变体的载荷要是结构体或者没有。
自己定怎么读写：类型有 pub fn json_parse(p: *json.Parser) json.Error!T / pub fn json_write(self: T, w: io.Writer, opts: json.Options) io.Error!void
时用它（读里面的值用 p.read(T)；试一个变体不成时用 p.mark() 记下、p.reset(m) 退回，试过的分配不收回，用 Arena）。
出错的路径（users[3].name）在 parse_diag 的 Diagnostic 里。jsonc = true 时认 // 和 /* */ 注释、数组和对象最后多一个逗号
（package.jsonc、VS Code 的设置这种；C++ 引擎的 core/data/jsonc 移植过来的就是这一块，按类型读、出错的路径和行列本来就有）。读字符串时普通的字节一次看一个向量寄存器（#lanes(u8) 个，至少 16；#Vector + #bitmask 找引号、反斜杠、
控制字符）、整段拷（13 MB 都是字符串的数组 43 ms → 13 ms）。
*//

import std.core.mem;
import std.core.text.ascii;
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
    case: Case = .exact,   // 字段名和键：.camel 时 text_document ↔ "textDocument"
    enums: Enums = .names, // 枚举：.numbers 时写成值（读时数和名字都认）
    omit_null: bool = false, // 写：跳过是 null 的可选字段
    jsonc: bool = false, // 读：认 // 和 /* */ 注释、数组和对象最后的逗号
};

pub const Case = enum { exact, camel };
pub const Enums = enum { names, numbers };

// 解析整段文字成 T（后面只能有空白）
pub fn parse(T: type, a: mem.Allocator, text: []const u8, opts: Options) Error!T {
    var p = Parser{ .s = text, .a, .opts };
    const v = value(T, &p) catch |err| return err;
    if (p.peek() != 0) return p.fail(error.syntax);
    return v;
}

// 出错的地方（parse_diag 填）：字节偏移、行和列（从 1 数，列按字节）、路径（$.text_document.uri、$.items[2]；键照 JSON 里的写法，
// 缺字段时是那个字段）。路径太长的截断（200 字节）
pub const Diagnostic = struct {
    offset: usize = 0,
    line: u32 = 0,
    column: u32 = 0,
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn path(self: *const Diagnostic) []const u8 {
        return self.buf[0..self.len];
    }

    fn append(self: *Diagnostic, s: []const u8) void {
        for (s) |c| {
            if (self.len == self.buf.len) return;
            self.buf[self.len] = c;
            self.len += 1;
        }
    }

    // 字节偏移 → 行列
    fn locate(self: *Diagnostic, text: []const u8, at: usize) void {
        self.offset = #min(at, text.len);
        var line: u32 = 1;
        var bol: usize = 0;
        for (text[0..self.offset], 0..) |c, i| {
            if (c == '\n') {
                line += 1;
                bol = i + 1;
            }
        }
        self.line = line;
        self.column = (self.offset - bol + 1) as u32;
    }
};

// 同 parse，出错时把位置和路径写进 d（报给用的人：LSP / MCP 的参数不对时说是哪个字段）
pub fn parse_diag(T: type, a: mem.Allocator, text: []const u8, opts: Options, d: *Diagnostic) Error!T {
    d.len = 0;
    d.append("$");
    var p = Parser{ .s = text, .a, .opts, .diag = d };
    const v = value(T, &p) catch |e| {
        d.locate(text, p.at);
        return e;
    };
    if (p.peek() != 0) {
        d.locate(text, p.i);
        return error.syntax;
    }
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
    } else if (#type_kind(T) == .pointer) {
        free(#elem(T), a, v.*);
        mem.destroy(a, v);
    } else if (#type_kind(T) == .array) {
        for (v) |x| free(#elem(T), a, x);
    } else if (#type_kind(T) == .struct_) {
        for (#fields(T)) |f| free(f.type, a, #field(v, f.name));
    }
}

pub const Mark = struct {
    i: usize,
    depth: u32,
    path: usize,
};

// 解析的状态；出错时 at 是出错的字节位置
pub const Parser = struct {
    s: []const u8,
    i: usize = 0,
    at: usize = 0,
    a: mem.Allocator,
    opts: Options,
    depth: u32 = 0,
    diag: ?*Diagnostic = null, // parse_diag 时记路径：往里读时加一段，读成了去掉（出错时留着的就是出错的地方）
    skip_key: []const u8 = "", // 读下一个结构体时跳过这个键（带标签的联合的标签：载荷的结构体里没有它）；读的时候就清掉

    // 读一个 T（json_parse 里读载荷用）
    pub fn read(self: *Parser, T: type) Error!T {
        return value(T, self);
    }

    // 记下现在读到哪（试一个变体不成时 reset 回来；分配了的不收回，读联合用 Arena）
    pub fn mark(self: *Parser) Mark {
        return .{ .i = self.i, .depth = self.depth, .path = if (self.diag) |d| d.len else 0 };
    }

    pub fn reset(self: *Parser, m: Mark) void {
        self.i = m.i;
        self.depth = m.depth;
        if (self.diag) |d| d.len = m.path;
    }

    // 路径加一段：.键 / .字段名（照 case 写成 JSON 的键）/ [下标]；给出加之前的长度（pop 回去用）
    fn push_key(self: *Parser, key: []const u8) usize {
        const d = self.diag orelse return 0;
        const n = d.len;
        d.append(".");
        d.append(key);
        return n;
    }

    fn push_field(self: *Parser, name: []const u8) usize {
        const d = self.diag orelse return 0;
        const n = d.len;
        d.append(".");
        const k = json_key(name);
        if (self.opts.case == .exact) {
            d.append(k);
        } else {
            var i: usize = 0;
            while (i < k.len) : (i += 1) {
                var c = k[i];
                if (c == '_' and i > 0 and i + 1 < k.len) {
                    i += 1;
                    c = ascii_upper(k[i]);
                }
                const one = [1]u8{c};
                d.append(&one);
            }
        }
        return n;
    }

    fn push_index(self: *Parser, idx: usize) usize {
        const d = self.diag orelse return 0;
        const n = d.len;
        var digits: [20]u8 = undefined;
        var k = digits.len;
        var x = idx;
        while (true) {
            k -= 1;
            digits[k] = '0' + (x % 10) as u8;
            x /= 10;
            if (x == 0) break;
        }
        d.append("[");
        d.append(digits[k..]);
        d.append("]");
        return n;
    }

    fn pop(self: *Parser, n: usize) void {
        if (self.diag) |d| d.len = n;
    }

    // 所有出错的路都经过这里：标冷，调它的分支跟着当冷的（解析对了的路排在一起）
    @cold
    pub fn fail(self: *Parser, e: Error) Error {
        self.at = self.i;
        return e;
    }

    fn ws(self: *Parser) void {
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                self.i += 1;
                continue;
            }
            // jsonc 的注释：// 到行尾、/* … */（没关上的吃到结尾，后面报 unexpected_end）
            if (!self.opts.jsonc or c != '/' or self.i + 1 >= self.s.len) return;
            const d = self.s[self.i + 1];
            if (d == '/') {
                self.i = self.s.line_end(self.i);
            } else if (d == '*') {
                const end = self.s[self.i + 2 ..].index_of("*/") orelse {
                    self.i = self.s.len;
                    return;
                };
                self.i += 2 + end + 2;
            } else {
                return;
            }
        }
    }

    // 数组、对象里一个元素读完：逗号后面接着读下一个（真）；jsonc 时逗号后面直接是 close 也行（尾逗号）；不然要是 close
    fn next(self: *Parser, close: u8) Error!bool {
        if (self.eat(',')) {
            if (self.opts.jsonc and self.eat(close)) return false;
            return true;
        }
        self.expect(close) catch |err| return err;
        return false;
    }

    // 下一个不是空白的字节（到头了是 0）
    pub fn peek(self: *Parser) u8 {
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
        } else if (ascii.is_digit(self.s[self.i])) {
            while (self.i < self.s.len and ascii.is_digit(self.s[self.i])) self.i += 1;
        } else {
            return self.fail(error.wrong_type);
        }
        if (self.i < self.s.len and self.s[self.i] == '.') {
            self.i += 1;
            if (self.i >= self.s.len or !ascii.is_digit(self.s[self.i])) return self.fail(error.invalid_number);
            while (self.i < self.s.len and ascii.is_digit(self.s[self.i])) self.i += 1;
        }
        if (self.i < self.s.len and (self.s[self.i] == 'e' or self.s[self.i] == 'E')) {
            self.i += 1;
            if (self.i < self.s.len and (self.s[self.i] == '+' or self.s[self.i] == '-')) self.i += 1;
            if (self.i >= self.s.len or !ascii.is_digit(self.s[self.i])) return self.fail(error.invalid_number);
            while (self.i < self.s.len and ascii.is_digit(self.s[self.i])) self.i += 1;
        }
        return self.s[start..self.i];
    }

    // 扫字符串时一段几个字节：目标的向量宽度，至少 16
    const scan: usize = if (#lanes(u8) > 16) #lanes(u8) else 16;
    const ScanV = #Vector(scan, u8);

    // 一个字符串（去掉引号、转义展开），从 a 分配
    fn string(self: *Parser) Error![]u8 {
        if (self.peek() != '"') return self.fail(if (self.i >= self.s.len) error.unexpected_end else error.wrong_type);
        self.i += 1;
        var out: collections.List(u8) = .{};
        const outcome: Error![]u8 = finish: {
            while (true) {
                // 普通的字节成段地找、整段拷：一次看一个向量寄存器（scan 个：SSE / NEON 16、AVX2 32、AVX-512 64；没有 SIMD 的目标也按 16
                // 一段，LLVM 拆成几个字比），引号、反斜杠、控制字符是要停的；剩下不到一段的一个个看
                const start = self.i;
                var j = self.i;
                var found = false;
                while (!found and j + scan <= self.s.len) {
                    const v = #load(ScanV, self.s[j..]);
                    const stop = (v == #splat(ScanV, '"')) | (v == #splat(ScanV, '\\')) | (v < #splat(ScanV, 0x20));
                    const m = #bitmask(stop);
                    if (m != 0) {
                        j += #ctz(m) as usize;
                        found = true;
                    } else {
                        j += scan;
                    }
                }
                if (!found) {
                    while (j < self.s.len and self.s[j] != '"' and self.s[j] != '\\' and self.s[j] >= 0x20) j += 1;
                }
                if (j > start) (out.append_slice(self.a, self.s[start..j]) catch |err| break :finish err);
                self.i = j;
                if (self.i >= self.s.len) break :finish self.fail(error.unexpected_end);
                const c = self.s[self.i];
                self.i += 1;
                if (c == '"') break;
                if (c < 0x20) break :finish self.fail(error.invalid_string);
                if (self.i >= self.s.len) break :finish self.fail(error.unexpected_end);
                const e = self.s[self.i];
                self.i += 1;
                switch (e) {
                    '"' => out.push(self.a, '"') catch |err| break :finish err,
                    '\\' => out.push(self.a, '\\') catch |err| break :finish err,
                    '/' => out.push(self.a, '/') catch |err| break :finish err,
                    'b' => out.push(self.a, 8) catch |err| break :finish err,
                    'f' => out.push(self.a, 12) catch |err| break :finish err,
                    'n' => out.push(self.a, '\n') catch |err| break :finish err,
                    'r' => out.push(self.a, '\r') catch |err| break :finish err,
                    't' => out.push(self.a, '\t') catch |err| break :finish err,
                    'u' => {
                        var cp = self.hex4() catch |err| break :finish err;
                        if (cp >= 0xD800 and cp < 0xDC00) { // 代理对：后面要跟着 \uDC00..\uDFFF
                            if (!self.word("\\u")) break :finish self.fail(error.invalid_string);
                            const lo = self.hex4() catch |err| break :finish err;
                            if (lo < 0xDC00 or lo >= 0xE000) break :finish self.fail(error.invalid_string);
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        } else if (cp >= 0xDC00 and cp < 0xE000) {
                            break :finish self.fail(error.invalid_string);
                        }
                        utf8(self.a, &out, cp) catch |err| break :finish err;
                    },
                    else => break :finish self.fail(error.invalid_string),
                }
            }
            break :finish out.to_owned_slice(self.a);
        };
        if (outcome) |_| {} else |_| { out.deinit(self.a); }
        return outcome;
    }

    fn hex4(self: *Parser) Error!u32 {
        if (self.s.len - self.i < 4) return self.fail(error.unexpected_end);
        var v: u32 = 0;
        for (self.s[self.i .. self.i + 4]) |c| {
            const d = (ascii.hex_value(c) orelse return self.fail(error.invalid_string)) as u32;
            v = v * 16 + d;
        }
        self.i += 4;
        return v;
    }

    // 跳过一个值（忽略的字段）
    pub fn skip(self: *Parser) Error!void {
        const c = self.peek();
        if (c == '"') {
            const s = self.string() catch |err| return err;
            mem.free(self.a, s);
        } else if (c == '{' or c == '[') {
            self.enter() catch |err| return err;
            const close: u8 = if (c == '{') '}' else ']';
            self.i += 1;
            if (!self.eat(close)) {
                while (true) {
                    if (c == '{') {
                        const k = self.string() catch |err| return err;
                        mem.free(self.a, k);
                        self.expect(':') catch |err| return err;
                    }
                    self.skip() catch |err| return err;
                    if (self.next(close) catch |err| return err) continue;
                    break;
                }
            }
            self.depth -= 1;
        } else if (!self.word("true") and !self.word("false") and !self.word("null")) {
            _ = self.number() catch |err| return err;
        }
    }
};

// 一个不知道形状的值
fn any(p: *Parser) Error!Value {
    const c = p.peek();
    if (c == '{' or c == '[') {
        p.i += 1;
        p.enter() catch |err| return err;
        if (c == '[') {
            var items: collections.List(Value) = .{};
            if (!p.eat(']')) {
                while (true) {
                    items.push(p.a, any(p) catch |err| { items.deinit(p.a); p.depth -= 1; return err; }) catch |err| { items.deinit(p.a); p.depth -= 1; return err; };
                    if (p.next(']') catch |err| { items.deinit(p.a); p.depth -= 1; return err; }) continue;
                    break;
                }
            }
            const exit_value: Error!Value = .{ .array = items.to_owned_slice(p.a) catch |err| { items.deinit(p.a); p.depth -= 1; return err; } };
            p.depth -= 1;
            return exit_value;
        }
        var members: collections.List(Member) = .{};
        if (!p.eat('}')) {
            while (true) {
                const key = p.string() catch |err| { members.deinit(p.a); p.depth -= 1; return err; };
                p.expect(':') catch |err| { members.deinit(p.a); p.depth -= 1; return err; };
                members.push(p.a, .{ .key, .value = any(p) catch |err| { members.deinit(p.a); p.depth -= 1; return err; } }) catch |err| { members.deinit(p.a); p.depth -= 1; return err; };
                if (p.next('}') catch |err| { members.deinit(p.a); p.depth -= 1; return err; }) continue;
                break;
            }
        }
        const exit_value: Error!Value = .{ .object = members.to_owned_slice(p.a) catch |err| { members.deinit(p.a); p.depth -= 1; return err; } };
        p.depth -= 1;
        return exit_value;
    }
    if (c == '"') return .{ .string = p.string() catch |err| return err };
    if (p.word("null")) return Value.nil;
    if (p.word("true")) return .{ .boolean = true };
    if (p.word("false")) return .{ .boolean = false };
    const tok = p.number() catch |err| return err;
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
    if (comptime #has_method(T, "json_parse")) {
        return T.json_parse(p);
    } else if (T == Value) {
        return any(p) catch |err| return err;
    } else if (T == Raw) {
        p.ws();
        const start = p.i;
        p.skip() catch |err| return err;
        return Raw{ .text = mem.dupe(p.a, u8, p.s[start..p.i]) catch |err| return err };
    } else if (#type_kind(T) == .bool) {
        if (p.word("true")) return true;
        if (p.word("false")) return false;
        return p.fail(error.wrong_type);
    } else if (#type_kind(T) == .int) {
        const tok = p.number() catch |err| return err;
        return fmt.parse_int(T, tok, 10) catch |e| return p.fail(if (e == error.overflow) error.overflow else error.invalid_number);
    } else if (#type_kind(T) == .float) {
        const tok = p.number() catch |err| return err;
        if (#bits(T) == 32) return fmt.parse_f32(tok) catch return p.fail(error.invalid_number);
        return fmt.parse_f64(tok) catch return p.fail(error.invalid_number);
    } else if (#type_kind(T) == .optional) {
        if (p.word("null")) return null;
        return value(#elem(T), p) catch |err| return err;
    } else if (#type_kind(T) == .pointer) { // *const T：从 a 分配一个读进去（递归的结构：SelectionRange.parent）
        const ptr = mem.create(p.a, #elem(T)) catch return error.out_of_memory;
        ptr.* = value(#elem(T), p) catch |err| return err;
        return ptr;
    } else if (#type_kind(T) == .slice) {
        if (#elem(T) == u8) return p.string() catch |err| return err;
        p.expect('[') catch |err| return err;
        p.enter() catch |err| return err;
        var list: collections.List(#elem(T)) = .{};
        if (!p.eat(']')) {
            while (true) {
                const at = p.push_index(list.items.len);
                list.push(p.a, value(#elem(T), p) catch |err| { list.deinit(p.a); return err; }) catch |err| { list.deinit(p.a); return err; };
                p.pop(at);
                if (p.next(']') catch |err| { list.deinit(p.a); return err; }) continue;
                break;
            }
        }
        p.depth -= 1;
        const exit_value: Error!T = list.to_owned_slice(p.a);
        if (exit_value) |_| {} else |_| { list.deinit(p.a); }
        return exit_value;
    } else if (#type_kind(T) == .array) {
        var out: T = undefined;
        p.expect('[') catch |err| return err;
        p.enter() catch |err| return err;
        for (&out, 0..) |*x, i| {
            if (i > 0) (p.expect(',') catch |err| return err);
            const at = p.push_index(i);
            x.* = value(#elem(T), p) catch |err| return err;
            p.pop(at);
        }
        if (p.opts.jsonc) _ = p.eat(',');
        p.expect(']') catch |err| return err;
        p.depth -= 1;
        return out;
    } else if (#type_kind(T) == .enum_) {
        p.ws();
        if (p.i < p.s.len and (ascii.is_digit(p.s[p.i]) or p.s[p.i] == '-')) { // 写成值的（enums = .numbers）
            const tok = p.number() catch |err| return err;
            const n = fmt.parse_int(i64, tok, 10) catch return p.fail(error.invalid_number);
            for (#fields(T)) |m| {
                if (n == m.value) return m.value as T;
            }
            return p.fail(error.wrong_type);
        }
        const s = p.string() catch |err| return err;
        for (#fields(T)) |m| {
            if (s == m.name) { const exit_value: Error!T = m.value as T; mem.free(p.a, s); return exit_value; };
        }
        const exit_value: Error!T = p.fail(error.wrong_type);
        mem.free(p.a, s);
        return exit_value;
    } else if (#type_kind(T) == .struct_) {
        var out: T = undefined;
        var seen: [#fields(T).len]bool = undefined;
        for (&seen) |*x| x.* = false;
        const skip_tag = p.skip_key; // 只管这一层（载荷里套着的对象有同名的键照常读）
        p.skip_key = "";
        p.expect('{') catch |err| return err;
        p.enter() catch |err| return err;
        if (!p.eat('}')) {
            while (true) {
                const key = p.string() catch |err| return err;
                p.expect(':') catch |err| { mem.free(p.a, key); return err; };
                var hit = skip_tag.len > 0 and key == skip_tag;
                if (hit) (p.skip() catch |err| { mem.free(p.a, key); return err; });
                for (#fields(T), 0..) |f, i| {
                    if (!hit and key_eq(key, f.name, p.opts.case)) {
                        const at = p.push_key(key);
                        #field(out, f.name) = value(f.type, p) catch |err| { mem.free(p.a, key); return err; };
                        p.pop(at);
                        seen[i] = true;
                        hit = true;
                    }
                }
                if (!hit) {
                    if (!p.opts.ignore_unknown) { const exit_value: Error!T = p.fail(error.unknown_field); mem.free(p.a, key); return exit_value; };
                    p.skip() catch |err| { mem.free(p.a, key); return err; };
                }
                if (p.next('}') catch |err| { mem.free(p.a, key); return err; }) { mem.free(p.a, key); continue; };
                mem.free(p.a, key);
                break;
            }
        }
        p.depth -= 1;
        for (#fields(T), 0..) |f, i| {
            if (!seen[i]) {
                if (#has_default(T, f.name)) {
                    #field(out, f.name) = f.default;
                } else if (#type_kind(f.type) == .optional) {
                    #field(out, f.name) = null;
                } else {
                    _ = p.push_field(f.name); // 路径指到缺的那个字段
                    return p.fail(error.missing_field);
                }
            }
        }
        return out;
    } else if (#type_kind(T) == .union_) {
        if (comptime #has_method(T, "json_tag")) return union_tagged(T, p, comptime T.json_tag());
        return union_untagged(T, p);
    } else {
        #compile_error($"json.parse can't read {#type_name(T)}");
    }
}

// 不带标签的联合：按声明的先后挨个试，第一个读得成的（没有载荷的变体认 null）
fn union_untagged(T: type, p: *Parser) Error!T {
    const m = p.mark();
    for (#fields(T)) |f| {
        if (comptime f.type == void) {
            if (p.word("null")) return #union_init(T, f.name);
        } else {
            if (value(f.type, p)) |v| return #union_init(T, f.name, v) else |_| {}
        }
        p.reset(m);
    }
    return p.fail(error.wrong_type);
}

// 带标签的联合：先在对象里找标签的键（字符串，变体的名字），再退回来按那个变体读（载荷的结构体跳过标签的键）
fn union_tagged(T: type, p: *Parser, key: []const u8) Error!T {
    const m = p.mark();
    p.expect('{') catch |err| return err;
    var name: ?[]u8 = null;
    const release: Fn() void = || => { if (name) |nm| mem.free(p.a, nm); };
    const outcome: Error!T = finish: {
        if (!p.eat('}')) {
            while (true) {
                const k = p.string() catch |err| break :finish err;
                p.expect(':') catch |err| { mem.free(p.a, k); break :finish err; };
                if (name == null and k == key) {
                    name = p.string() catch |err| { mem.free(p.a, k); break :finish err; };
                } else {
                    p.skip() catch |err| { mem.free(p.a, k); break :finish err; };
                }
                if (p.next('}') catch |err| { mem.free(p.a, k); break :finish err; }) { mem.free(p.a, k); continue; };
                mem.free(p.a, k);
                break;
            }
        }
        const tag = name orelse {
            _ = p.push_key(key);
            break :finish p.fail(error.missing_field);
        };
        p.reset(m);
        for (#fields(T)) |f| {
            if (tag == f.name) {
                if (comptime f.type == void) {
                    p.skip() catch |err| break :finish err;
                    break :finish #union_init(T, f.name);
                } else {
                    if (comptime #type_kind(f.type) != .struct_) #compile_error($"json: the tagged union {#type_name(T)} needs struct payloads ('{f.name}' is {#type_name(f.type)})");
                    p.skip_key = key;
                    break :finish #union_init(T, f.name, value(f.type, p) catch |err| break :finish err);
                }
            }
        }
        _ = p.push_key(key);
        break :finish p.fail(error.wrong_type); // 没有这个名字的变体
    };
    release();
    return outcome;
}

// 把 v 写成 JSON（紧凑的，没有空白）
pub fn write(w: io.Writer, v: $T) io.Error!void {
    return write_with(w, v, .{});
}

// 同 write，按 opts 写（case、enums、omit_null）
pub fn write_with(w: io.Writer, v: $T, opts: Options) io.Error!void {
    if (comptime #has_method(T, "json_write")) {
        return v.json_write(w, opts);
    } else if (T == Raw) {
        return w.write(v.text);
    } else if (T == Value) {
        switch (v) {
            .nil => return w.write("null"),
            .boolean => |b| return w.write(if (b) "true" else "false"),
            .integer => |n| return w.print($"{n}"),
            .float => |x| return w.print($"{x}"),
            .string => |str| return write_string(w, str),
            .array => |xs| {
                w.write("[") catch |err| return err;
                for (xs, 0..) |x, i| {
                    if (i > 0) (w.write(",") catch |err| return err);
                    write_with(w, x, opts) catch |err| return err;
                }
                return w.write("]");
            },
            .object => |ms| {
                w.write("{") catch |err| return err;
                for (ms, 0..) |m, i| {
                    if (i > 0) (w.write(",") catch |err| return err);
                    write_string(w, m.key) catch |err| return err;
                    w.write(":") catch |err| return err;
                    write_with(w, m.value, opts) catch |err| return err;
                }
                return w.write("}");
            },
        }
    } else if (#type_kind(T) == .bool) {
        return w.write(if (v) "true" else "false");
    } else if (#type_kind(T) == .int or #type_kind(T) == .float) {
        return w.print($"{v}");
    } else if (#type_kind(T) == .optional) {
        if (v) |x| return write_with(w, x, opts);
        return w.write("null");
    } else if (#type_kind(T) == .pointer) {
        return write_with(w, v.*, opts);
    } else if (#type_kind(T) == .enum_) {
        if (opts.enums == .numbers) {
            for (#fields(T)) |m| {
                if (v == m.value as T) return w.print($"{m.value}");
            }
        }
        return write_string(w, #tag_name(v));
    } else if (#type_kind(T) == .slice or #type_kind(T) == .array) {
        if (#elem(T) == u8) return write_string(w, v);
        w.write("[") catch |err| return err;
        for (v, 0..) |x, i| {
            if (i > 0) (w.write(",") catch |err| return err);
            write_with(w, x, opts) catch |err| return err;
        }
        return w.write("]");
    } else if (#type_kind(T) == .struct_) {
        w.write("{") catch |err| return err;
        write_fields(w, v, opts, true) catch |err| return err;
        return w.write("}");
    } else if (#type_kind(T) == .union_) {
        if (comptime #has_method(T, "json_tag")) { // 带标签：{"type":"变体名", 载荷的字段…}
            const key = comptime T.json_tag();
            for (#fields(T)) |f| {
                if (#tag_name(v) == f.name) {
                    w.write("{") catch |err| return err;
                    write_string(w, key) catch |err| return err;
                    w.write(":") catch |err| return err;
                    write_string(w, f.name) catch |err| return err;
                    if (comptime f.type != void) (write_fields(w, #field(v, f.name), opts, false) catch |err| return err);
                    return w.write("}");
                }
            }
        }
        // 只写载荷（没有载荷的变体写 null）：读回来要类型自己的 json_parse 认是哪个变体
        for (#fields(T)) |f| {
            if (#tag_name(v) == f.name) {
                if (comptime f.type == void) {
                    return w.write("null");
                } else {
                    return write_with(w, #field(v, f.name), opts);
                }
            }
        }
        return w.write("null");
    } else {
        #compile_error($"json.write can't write {#type_name(T)}");
    }
}

// 结构体的字段（不带花括号）；first 是 false 时前面已经写过东西了、先写逗号
fn write_fields(w: io.Writer, v: $T, opts: Options, comptime first_in: bool) io.Error!void { // first_in 编译期给：常量要内联以后才传得进来，o2-again 查到
    var first = first_in;
    for (#fields(T)) |f| {
        var emit = true;
        if (comptime #type_kind(f.type) == .optional) {
            if (opts.omit_null and #field(v, f.name) == null) emit = false;
        }
        if (emit) {
            if (!first) (w.write(",") catch |err| return err);
            first = false;
            if (opts.case == .camel) (write_camel_key(w, json_key(f.name)) catch |err| return err) else write_string(w, json_key(f.name)) catch |err| return err;
            w.write(":") catch |err| return err;
            write_with(w, #field(v, f.name), opts) catch |err| return err;
        }
    }
}

// 一个 JSON 字符串（带引号，转义 " \ 和控制字符）
pub fn write_string(w: io.Writer, s: []const u8) io.Error!void {
    w.write("\"") catch |err| return err;
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c != '"' and c != '\\' and c >= 0x20) continue;
        if (i > start) (w.write(s[start..i]) catch |err| return err);
        switch (c) {
            '"' => w.write("\\\"") catch |err| return err,
            '\\' => w.write("\\\\") catch |err| return err,
            '\n' => w.write("\\n") catch |err| return err,
            '\r' => w.write("\\r") catch |err| return err,
            '\t' => w.write("\\t") catch |err| return err,
            else => w.print($"\\u{c as u32:04x}") catch |err| return err,
        }
        start = i + 1;
    }
    if (start < s.len) (w.write(s[start..]) catch |err| return err);
    return w.write("\"");
}

// 同 write_string，写成一段新分配的文字（拼进别的 JSON 里用）
pub fn quote(a: mem.Allocator, s: []const u8) mem.Error![]u8 {
    var out: collections.List(u8) = .{};
    const outcome: mem.Error![]u8 = finish: {
        var w = io.ListWriter{ .list = &out, .a };
        write_string(w.writer(), s) catch break :finish error.out_of_memory;
        break :finish out.to_owned_slice(a);
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

// 字段名对应的 JSON 键：撞关键字加的结尾的 _ 去掉（error_ → "error"）
fn json_key(name: []const u8) []const u8 {
    return if (name.len > 1 and name[^1] == '_') name[0..^1] else name;
}

// 键 key 是不是字段 name 的（camel：text_document 对 "textDocument"，开头的 _ 照原样：_meta 对 "_meta"；不分配，边走边比）
fn key_eq(key: []const u8, name: []const u8, case: Case) bool {
    const n = json_key(name);
    if (case == .exact) return key == n;
    var i: usize = 0;
    var j: usize = 0;
    while (i < n.len) : (j += 1) {
        if (j >= key.len) return false;
        if (n[i] == '_' and i > 0 and i + 1 < n.len) {
            if (key[j] != ascii_upper(n[i + 1])) return false;
            i += 2;
        } else {
            if (key[j] != n[i]) return false;
            i += 1;
        }
    }
    return j == key.len;
}

// 写 camelCase 的键（带引号）：text_document → "textDocument"、开头的 _ 照原样（_meta → "_meta"）；攒在栈上的缓冲区里一起写（名字很长时满了先写出去）。
// 字段名是标识符，不用转义
fn write_camel_key(w: io.Writer, n: []const u8) io.Error!void {
    w.write("\"") catch |err| return err;
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (i < n.len) : (i += 1) {
        var c = n[i];
        if (c == '_' and i > 0 and i + 1 < n.len) {
            i += 1;
            c = ascii_upper(n[i]);
        }
        if (len == buf.len) {
            w.write(buf[0..len]) catch |err| return err;
            len = 0;
        }
        buf[len] = c;
        len += 1;
    }
    w.write(buf[0..len]) catch |err| return err;
    return w.write("\"");
}

fn ascii_upper(c: u8) u8 {
    return if (c >= 'a' and c <= 'z') c - 32 else c;
}

// 码点编成 UTF-8
fn utf8(a: mem.Allocator, out: *collections.List(u8), cp: u32) mem.Error!void {
    if (cp < 0x80) return out.push(a, cp as u8);
    if (cp < 0x800) {
        out.push(a, (0xC0 | (cp >> 6)) as u8) catch |err| return err;
        return out.push(a, (0x80 | (cp & 0x3F)) as u8);
    }
    if (cp < 0x10000) {
        out.push(a, (0xE0 | (cp >> 12)) as u8) catch |err| return err;
        out.push(a, (0x80 | ((cp >> 6) & 0x3F)) as u8) catch |err| return err;
        return out.push(a, (0x80 | (cp & 0x3F)) as u8);
    }
    out.push(a, (0xF0 | (cp >> 18)) as u8) catch |err| return err;
    out.push(a, (0x80 | ((cp >> 12) & 0x3F)) as u8) catch |err| return err;
    out.push(a, (0x80 | ((cp >> 6) & 0x3F)) as u8) catch |err| return err;
    return out.push(a, (0x80 | (cp & 0x3F)) as u8);
}
