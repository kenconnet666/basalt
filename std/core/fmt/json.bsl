//*
JSON（std.md 第 5 节，自己写，参考 yyjson / simdjson 的做法）：按编译期反射直接解析成结构体（不经 DOM），生成同理。

    const cfg = try json.parse(Config, a, text, .{});    // 字符串、切片从 a 分配；用完 json.free(Config, a, cfg)（或者用 Arena）
    try json.write(w, cfg);                              // w 是 io.Writer

类型对应：bool、整数（装不下报 overflow）、浮点、[]const u8（字符串，转义、\u 和代理对都认）、切片 / 数组（JSON 的数组）、
只在运行时用的字段标 @json.Skip：不读也不写（2026-12-31）。认不得的成员、变体有标了 @json.Other 的就归它，不是错（2027-01-01）。
向量（数组：math.Vec3 是 [1, 2, 3]，个数要对）、位标志（成员名的数组：["bold", "italic"]）、
?T（null）、*const T（读时从 a 分配一个，递归的结构用）、结构体（对象：缺的字段有默认值用默认值、?T 给 null，不然报 missing_field；多的字段默认忽略）、枚举（成员名的字符串）。
字段名撞上关键字时后面加 _（error_、type_，同读 C 头文件的规矩），对应的 JSON 键去掉这个 _。
边界：重复的键取最后一个；嵌套默认最多 512 层；出错时 Parser.at 是出错的字节位置；解析到一半出错时已经分配的不收回（要干净就用 Arena）。
不知道形状时（第十三批，JSON-RPC 的 id / params、LSP 的 LSPAny）：json.Value 是动态的值（null / 布尔 / 整数 / 浮点 / 字符串 / 数组 / 对象），
json.Raw 原样留下一个值的文字（先解析外层、知道类型以后再 json.parse 里面那段；写的时候原样写出去）。
选项（Options，读写共用；第十三批，LSP 要的）：case = .camel 时字段 text_document 对应键 "textDocument"；enums = .numbers 时枚举写成它的值
（读时数和成员名都认）；omit_null 时写结构体跳过是 null 的可选字段（写用 write_with(w, v, opts)）。
List、RawList 就是数组（读进来的元素从给的分配器要内存），嵌在结构体里也一样。键是字符串的 HashMap 是对象（键事先不知道的那种：
"limits": { "cpu": 4 }），写的时候照键排好（表自己的次序每次运行都不一样，写出来要一样）；Set 是数组，也排好。SortedMap、SortedSet 同它们一样；
ArrayHashMap 照放进去的先后写，读进来也是文件里的先后。

联合：有名字的 union(enum) 带着是哪一种（2026-12-28 改的，同 serde、Zig 的默认）——{"say": {"text": "hi"}}，没有载荷的变体就是 "typing"。
没有名字的 A | B 不带：写的时候只写载荷（没有载荷的写 null），读的时候按先后挨个试、第一个读得成的就是（同 serde 的 untagged；对象当载荷的
字段要能区分开，不然前面的先接住）。照别人的协议、有名字也不带的（LSP）：Options.unions = .untagged。
类型写了 pub fn json_tag() []const u8 { return "type"; } 时标签放在对象里面（同 serde 的 internally tagged）：写成 {"type": "变体名", 载荷的字段…}，读的时候先找那个键、再按那个变体读；带标签的变体的载荷要是结构体或者没有。
自己定怎么读写：类型有 pub fn json_parse(p: *json.Parser) !T / pub fn json_write(self: T, w: io.Writer, opts: json.Options) !void
时用它（读里面的值用 p.read(T)；自己走一个对象、数组用 p.each_member / p.each_item；试一个变体不成时用 p.mark() 记下、p.reset(m) 退回，试过的分配不收回，用 Arena）。
类型写了 pub const json_text = true; 的在 JSON 里是一个字符串：写用它的 format（给人看的那种会丢东西的，另写一个 write_exact），读用它的 parse（time.Date、time.DateTime 是这样："2026-12-31"）。
json.schema(T, a) 是这种写法的 JSON Schema：给别的程序、给模型看该怎么写（MCP 的工具、配置文件的补全），说明就是字段的文档注释。
出错的路径（users[3].name）在 parse_diag 的 Diagnostic 里。jsonc = true 时认 // 和 /* */ 注释、数组和对象最后多一个逗号
（package.jsonc、VS Code 的设置这种；C++ 引擎的 core/data/jsonc 移植过来的就是这一块，按类型读、出错的路径和行列本来就有）。读字符串时普通的字节一次看一个向量寄存器（#lanes(u8) 个，至少 16；#Vector + #bitmask 找引号、反斜杠、
控制字符）、整段拷（13 MB 都是字符串的数组 43 ms → 13 ms）。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.io;
import std.core.fmt;
import std.core.collections;
import std.core.math.decimal;
import std.core.text.{chars, count as characters, first_invalid};
import std.core.math.num;
import std.core.types;
pub import .json_edit.{change, Change, change_at, edit, erase, erasing, erasing_at}; // 只改文字里的一处，注释和排版不动

// 动态的 JSON 值。整数：没有小数点和指数、装得下 i64 的数；别的数是浮点。对象的成员照原来的顺序（重复的键都留着）
@also_called("Object", "Array", "JsonValue", "Any", "Node", "Dynamic", "Element")
pub const Value = union(enum) {
    @also_called("null", "none") nil,
    @also_called("bool") boolean: bool,
    @also_called("int", "i64", "u64") integer: i64,
    @also_called("f64", "double", "number") float: f64,
    @also_called("str", "text") string: []const u8,
    @also_called("list", "slice") array: []const Value, // 只读的切片：常量写出来的值（Value{ .array = &.{ … } }）放只读数据，能当全局、能带出函数
    @also_called("map", "dict", "members", "entries", "items", "keys") object: []const Member,

    // 对象里键是 key 的值（找不到是 null；重复的键取最后一个，同 parse 成结构体）
    pub fn get(self: Value, key: []const u8) ?Value {
        if (self != .object) return null;
        var found: ?Value = null;
        for m in self.object {
            if (m.key == key) found = m.value;
        }
        return found;
    }

    /// 顺着点隔开的路径往里走：v.at("user.name")、v.at("items.0.sku")（数字在数组里是第几个）。哪一步没有就是 null；
    /// 键自己带点的用 get
    @also_called("pointer", "path", "get_path", "dig", "query", "lookup")
    pub fn at(self: Value, path: []const u8) ?Value {
        var x = self;
        var it = path.split(".");
        while (it.next()) |name| {
            switch (x) {
                .object => |o| { x = (Value{ .object = o }).get(name) ?? return null; },
                .array => |xs| {
                    const i = fmt.parse_int(usize, name, 10) catch return null;
                    if (i >= xs.len) return null;
                    x = xs[i];
                },
                else => return null
            }
        }
        return x;
    }

    /// 是数（整数、小数都算）就给它；不是的是 null
    @also_called("as_number", "as_f64", "as_float", "to_f64", "as_double", "get_number")
    pub fn number(self: Value) ?f64 {
        return switch (self) { .integer => |n| n as f64, .float => |x| x, else => null };
    }

    /// 是文字就给它；不是的是 null
    @also_called("as_str", "as_string", "as_text", "get_string", "get_str", "to_str")
    pub fn text(self: Value) ?[]const u8 {
        return if (self is .string s) s else null;
    }

    /// 内容一样不一样：数照大小比（1 和 1.0 一样），对象不管键的先后（重复的键算最后一个，同 get）
    pub fn operator==(x: Value, y: Value) bool {
        if (x.number()) |n| return (y.number() ?? return false) == n
            and (x != .integer or y != .integer or x.integer == y.integer); // 大整数当浮点会差一点：两边都是整数的照整数
        return switch (x) {
            .nil => y == .nil,
            .boolean => |p| y is .boolean q and p == q,
            .string => |p| y is .string q and p == q,
            .array => |xs| {
                const ys = if (y is .array q) q else return false;
                if (xs.len != ys.len) return false;
                for p, q in xs, ys { if (p != q) return false; }
                return true;
            },
            .object => |ms| {
                if (y != .object) return false;
                for m in ms { if ((y.get(m.key) ?? return false) != x.get(m.key).!) return false; }
                for m in y.object { if (x.get(m.key) == null) return false; }
                return true;
            },
            else => false
        };
    }

    /// 放进插值里是一行紧凑的 JSON：io.println($"{v}")；要缩进的用 json.pretty(a, v)
    pub fn format(self: Value, w: io.Writer) !void {
        try write_with(w, self, .{ .any_number = true });
    }

    /// 换掉键 key 的值（没有的加在最后），给出新的对象；自己不变，别的成员照旧共用。不是对象的当空的对象
    @also_called("set", "put", "insert", "add", "assign", "replace", "update", "merge")
    pub fn with(self: Value, a: mem.Allocator, key: []const u8, v: Value) Value {
        const old: []const Member = if (self is .object o) o else &.{};
        var new = collections.List(Member).init(a);
        var done = false;
        for m in old {
            if (m.key != key) new.push(m) // 重复写的键只留一个
            else if (!done) { new.push(.{ .key, .value = v }); done = true; }
        }
        if (!done) new.push(.{ .key, .value = v });
        return .{ .object = new.to_owned_slice() };
    }

    /// 去掉键 key，给出新的对象；没有这个键的原样
    @also_called("remove", "delete", "erase", "unset", "omit", "drop_key")
    pub fn without(self: Value, a: mem.Allocator, key: []const u8) Value {
        if (self.get(key) == null) return self;
        var new = collections.List(Member).init(a);
        for m in self.object { if (m.key != key) new.push(m); }
        return .{ .object = new.to_owned_slice() };
    }

    /// 换掉路径（同 at）上的值，给出新的整棵，没动的照旧共用：改一项配置
    /// 'conf = try conf.with_at(a, "window.size.width", .{ .integer = 800 });'。路上没有的对象补上；数组里正好是长度的接在最后；
    /// 再远的、要从数和文字里往下走的是 error.no_such_path
    @also_called("set_at", "set_path", "put_at", "assoc_in", "set_in", "update_at", "replace_at")
    pub fn with_at(self: Value, a: mem.Allocator, path: []const u8, v: Value) !Value {
        const p = path.split_once(".");
        const name = if (p) |x| x.head else path;
        if (self is .array xs) {
            const i = fmt.parse_int(usize, name, 10) catch return error.no_such_path;
            if (i > xs.len or i == xs.len and p != null) return error.no_such_path;
            const new = mem.alloc(a, Value, #max(xs.len, i + 1));
            mem.copy(new[0..xs.len], xs);
            new[i] = if (p) |x| try xs[i].with_at(a, x.tail, v) else v;
            return .{ .array = new };
        }
        if (self != .object and self != .nil) return error.no_such_path;
        const inner = if (p) |x| try (self.get(name) ?? .{ .object = &.{} }).with_at(a, x.tail, v) else v;
        return self.with(a, name, inner);
    }

    /// 去掉路径（同 at）上的那一项，给出新的整棵；没有的原样
    @also_called("remove_at", "delete_at", "delete_path", "dissoc_in", "unset_at")
    pub fn without_at(self: Value, a: mem.Allocator, path: []const u8) Value {
        const p = path.split_once(".");
        const name = if (p) |x| x.head else path;
        if (self is .array xs) {
            const i = fmt.parse_int(usize, name, 10) catch return self;
            if (i >= xs.len) return self;
            const new = mem.alloc(a, Value, if (p == null) xs.len - 1 else xs.len);
            mem.copy(new[0..i], xs[0..i]);
            if (p) |x| { new[i] = xs[i].without_at(a, x.tail); mem.copy(new[i + 1 ..], xs[i + 1 ..]); }
            else mem.copy(new[i..], xs[i + 1 ..]);
            return .{ .array = new };
        }
        const old = self.get(name) ?? return self;
        return if (p) |x| self.with(a, name, old.without_at(a, x.tail)) else self.without(a, name);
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
    unions: Unions = .tagged, // 有名字的联合带不带是哪一种：{"say": …} 还是只有里面的
    enums: Enums = .names, // 枚举：.numbers 时写成值（读时数和名字都认）
    omit_null: bool = false, // 写：跳过是 null 的可选字段
    any_number: bool = false, // 写：NaN、无穷照样写成 nan、inf，只给人看（不是合法的 JSON）；平常是 error.invalid_number
    omit_default: bool = false, // 写：跳过和默认值一样的字段（人要改的配置、场景：只看得见写了的）
    jsonc: bool = false, // 读：认 // 和 /* */ 注释、数组和对象最后的逗号
    origin: ?Origin = null, // 读：这段 JSON 是从别的写法（YAML、TOML）转来的，问它原文里的事
};

/// 转成 JSON 来读的别的写法：JSON 里第 at 个字节，原文是哪里、怎么写的
pub const Origin = interface {
    fn place(self: *const Self, at: usize) Place;

    // 数、真假填进文字的字段时给它的字（YAML 的 version: 1.10 要 "1.10"）；null 是这种写法里不行
    fn spelled(self: *const Self, at: usize) ?[]const u8;
};

pub const Place = struct { line: u32 = 0, column: u32 = 0 }; // 都从 1 数，列按码点；0 是没有

/// 值和它写在哪：查配置的程序说得出是第几行——
///     const Job = struct { needs: json.At([]const []const u8) };
///     io.println($"ci.yml:{job.needs.line}: no such job: {job.needs.value[0]}");
/// JSON、YAML、TOML（是键的位置）读的时候都给；写出去只写值，行列是 0 的不是读来的
@also_called("Spanned", "Located", "Positioned", "WithLocation", "WithSpan", "Marked")
pub const At(T: type) = struct {
    value: T,
    line: u32 = 0,
    column: u32 = 0,

    pub const Inside = T;

    pub fn json_parse(p: *Parser) !Self {
        p.ws();
        const at = p.i;
        const v = try p.read(T);
        const w = p.place(at);
        return .{ .value = v, .line = w.line, .column = w.column };
    }

    pub fn json_write(self: Self, w: io.Writer, opts: Options) !void { return write_with(w, self.value, opts); }
};

pub const Case = enum { exact, camel };
pub const Enums = enum { names, numbers };
pub const Unions = enum { tagged, untagged };

// "a whole number from 0 to 255"
fn whole_from(T: type) []const u8 {
    return comptime $"a whole number from {comptime num.min_of(T)} to {comptime num.max_of(T)}";
}

// 解析整段文字成 T（后面只能有空白）。没读成时错误附着在哪、要什么、写的是什么，main 带着它退出就打得出来
@also_called("parse_value", "loads", "decode", "from_str", "from_slice", "unmarshal", "deserialize", "parse_str")
@allow(.deinit)
pub fn parse(T: type, a: mem.Allocator, text: []const u8, opts: Options = .{}) !T { // 没读成的，读到一半的留在 a 里：怕漏就给一个区
    errdefer explain(T, a, text, opts);
    var p = Parser{ .s = text, .a, .opts };
    const v = try value(T, &p);
    if (!p.ended()) return p.fail(error.syntax);
    return v;
}

extern fn bs_error_about(text: [*]const u8, n: usize) void;

// 没读成：再读一遍，这回记着路径。读得成的不为它付代价
@cold
fn explain(T: type, a: mem.Allocator, text: []const u8, opts: Options) void {
    var scratch = mem.Arena.init(a);
    defer scratch.deinit();
    var d: Diagnostic = .{};
    if (parse_diag(T, scratch.allocator(), text, opts, &d)) |_| return else |_| {}
    var buf: [200]u8 = undefined;
    const said = fmt.buf_print(
        &buf,
        $"line {d.line}, column {d.column}, {d.path()}{if (d.want.len != 0) ": expected " else ""}{d.want}{if (d.got.len != 0) ", found " else ""}{d.got}"
    ) catch buf[0..];
    bs_error_about(said.ptr, said.len);
}

// 出错的地方（parse_diag 填）：字节偏移、行和列（从 1 数，列按字节）、路径（$.text_document.uri、$.items[2]；键照 JSON 里的写法，
// 缺字段时是那个字段）。路径太长的截断（200 字节）
pub const Diagnostic = struct {
    offset: usize = 0,
    line: u32 = 0,
    column: u32 = 0,
    want: []const u8 = "", // 那里要的是什么、写的是什么："an array"、"a string"；说不出的是空的
    got: []const u8 = "", // 是一个数时指着原文
    one_of: []const []const u8 = &.{}, // 枚举：要的是这几个名字里的一个
    hint: []const u8 = "", // 怎么写才对（说得出来时）
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn path(self: *const Diagnostic) []const u8 {
        return self.buf[0..self.len];
    }

    /// 直接打：$"{e} {d}" 是 "wrong_type at $.a.run (line 1, column 17): expected an array, found a string"
    pub fn format(self: *const Diagnostic, w: io.Writer) !void {
        try w.print($"at {self.path()}");
        if (self.line != 0) try w.print($" (line {self.line}, column {self.column})"); // from_value 读的没有文字，说不出第几行
        if (self.want.len != 0) try w.print($": expected {self.want}");
        for x, i in self.one_of, [0..) { try w.print($"{if (i == 0) ": expected one of " else ", "}{x}"); }
        if (self.got.len != 0) try w.print($", found {self.got}");
        if (self.hint.len != 0) try w.print($" ({self.hint})");
    }

    fn append(self: *Diagnostic, s: []const u8) void {
        for c in s {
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
        for c, i in text[0..self.offset], [0..) {
            if (c == '\n') {
                line += 1;
                bol = i + 1;
            }
        }
        self.line = line;
        self.column = characters(text[bol..self.offset]) as u32 + 1; // 按码点，同编译器、别的几种格式
    }
};

/// 动态的值读成 T：先当 json.Value 收下、看了别的字段才知道该是什么（工具的参数、插件的设置）。字从 a 里另存；
/// 读不成时 d 里是哪个字段、要什么
///     const args = json.from_value(ReadFile, a, call.input, .{}, &d) catch return fail($"{d}");
@also_called("value_to", "parse_value_as", "from_json_value", "convert_value", "json_to")
pub fn from_value(T: type, a: mem.Allocator, v: Value, opts: Options = .{}, d: ?*Diagnostic = null) !T {
    const text = try to_text(a, v);
    defer mem.free(a, text);
    var own: Diagnostic = .{};
    const say = d ?? &own;
    defer say.line = 0;
    return parse_diag(T, a, text, opts, say);
}

/// from_value 的反面：随便什么值变成动态的
@also_called("value_of", "to_json_value", "into_value", "json_from")
pub fn to_value(a: mem.Allocator, x: $T, opts: Options = .{}) !Value {
    const text = try to_text(a, x, opts);
    defer mem.free(a, text);
    return parse(Value, a, text);
}

// 同 parse，出错时把位置和路径写进 d（报给用的人：LSP / MCP 的参数不对时说是哪个字段）
@allow(.deinit)
pub fn parse_diag(T: type, a: mem.Allocator, text: []const u8, opts: Options, d: *Diagnostic) !T {
    d.* = .{}; // 上一次的话不留着；给的是没填过的（undefined）也行
    d.append("$");
    var p = Parser{ .s = text, .a, .opts, .diag = d };
    const v = value(T, &p) catch |e| {
        d.locate(text, p.at);
        return e;
    };
    if (!p.ended()) {
        d.locate(text, p.i);
        return error.syntax;
    }
    return v;
}

/// 只在运行时用的字段（计数、锁、打开着的文件）：不读、不写，结构说明里也没有；读进来是默认值（?T 没写的是 null），
/// json.free 不管它。结构体里写 @json.Skip served: u64 = 0。同 serde 的 skip、Go 的 `json:"-"`
pub const Skip = struct {};

/// 认不得的名字都算这一种：别人的接口以后多一种事件、多一个状态，照样读得成。写在枚举的成员上，或者联合的没有载荷的变体上；
/// 载荷写成 json.Value 的，整个原样留在里面（带标签的连标签一起，还是只写了名字的那段文字）。结构说明里没有它。同 serde 的 other
///
///     const Event = union(enum) { text: Text, done, @json.Other other };
///     const State = enum { open, closed, @json.Other unknown };
@also_called("Unknown", "Fallback", "Default", "CatchAll", "Rest")
pub const Other = struct {};

// 标了 @json.Skip 的字段填上默认值
fn fresh(out: *$T) void {
    for f in #fields(T) {
        if (comptime #attr(f, Skip) == null) continue;
        if (comptime #has_default(T, f.name)) #field(out.*, f.name) = f.default
        else if (comptime #type_kind(f.type) == .optional) #field(out.*, f.name) = null
        else #compile_error($"json: '{f.name}' is skipped ('@json.Skip'), so reading a {#type_name(T)} needs a default for it: '{f.name}: … = …'");
    }
}

/// v 连着里面的字符串、切片另存一份，都从 a 分配；放的时候 free(T, a, …)
pub fn copy(T: type, a: mem.Allocator, v: T) T {
    if (comptime #type_kind(T) == .slice) {
        const out = mem.alloc(a, #elem(T), v.len);
        for *x, y in out, v { x.* = copy(#elem(T), a, y); }
        return out;
    } else if (comptime #type_kind(T) == .optional) {
        return if (v) |x| copy(#elem(T), a, x) else null;
    } else if (comptime #type_kind(T) == .pointer) {
        const out = mem.create(a, #elem(T));
        out.* = copy(#elem(T), a, v.*);
        return out;
    } else if (comptime #type_kind(T) == .array) {
        var out = v;
        for *x in &out { x.* = copy(#elem(T), a, x.*); }
        return out;
    } else if (comptime #type_kind(T) == .struct_ and !is_list(T) and !is_map(T)) {
        var out = v;
        for f in #fields(T) {
            if (comptime #attr(f, Skip) == null) #field(out, f.name) = copy(f.type, a, #field(v, f.name));
        }
        fresh(&out);
        return out;
    } else return v;
}

// 放掉 parse 分配的字符串和切片
@releases
pub fn free(T: type, a: mem.Allocator, v: T) void {
    if (T == Value) {
        switch (v) {
            .string => |x| mem.free(a, x),
            .array => |xs| {
                for x in xs { free(Value, a, x); }
                mem.free(a, xs);
            },
            .object => |ms| {
                for m in ms {
                    mem.free(a, m.key);
                    free(Value, a, m.value);
                }
                mem.free(a, ms);
            },
            else => {},
        }
    } else if (#type_kind(T) == .slice) {
        if (#elem(T) != u8) for x in v { free(#elem(T), a, x); }
        mem.free(a, v);
    } else if (#type_kind(T) == .optional) {
        if (v != null) free(#elem(T), a, v);
    } else if (#type_kind(T) == .pointer) {
        free(#elem(T), a, v.*);
        mem.destroy(a, v);
    } else if (#type_kind(T) == .array) {
        for x in v { free(#elem(T), a, x); }
    } else if (comptime is_map(T)) {
        var it = v.iter();
        while (it.next()) |e| {
            free(T.Key, a, e.key);
            free(T.Value, a, e.value);
        }
        var map = v;
        map.deinit(a);
    } else if (#type_kind(T) == .struct_) {
        for f in #fields(T) { if (comptime #attr(f, Skip) == null) free(f.type, a, #field(v, f.name)); }
    } else if (#type_kind(T) == .union_) {
        for f in #fields(T) {
            if (comptime f.type != void) if (#tag_name(v) == f.name) free(f.type, a, #field(v, f.name));
        }
    }
}

pub const Mark = struct {
    i: usize,
    depth: u32,
    path: usize,
};

// 扫字符串时一段几个字节：目标的向量宽度，至少 16
const scan: usize = if (#lanes(u8) > 16) #lanes(u8) else 16;
const ScanV = #Vector(scan, u8);

// 解析的状态；出错时 at 是出错的字节位置
pub const Parser = struct {
    s: []const u8,
    i: usize = 0,
    at: usize = 0,
    a: mem.Allocator,
    opts: Options,
    depth: u32 = 0,
    diag: ?*Diagnostic = null, // parse_diag 时记路径：往里读时加一段，读成了去掉（出错时留着的就是出错的地方）
    counted: usize = 0, // 数行（place）数到第几个字节、那是第几行、那一行从哪起：一个个往后问的不重数
    line: u32 = 1,
    line_at: usize = 0,
    skip_key: []const u8 = "", // 读下一个结构体时跳过这个键（带标签的联合的标签：载荷的结构体里没有它）；读的时候就清掉

    // 读一个 T（json_parse 里读载荷用）
    pub fn read(self: *Parser, T: type) !T {
        return value(T, self);
    }

    /// 自己走一个对象：一个键叫一次 each(键, 键写在哪)，它得把值读掉（p.read(V)）。键从 p.a 分配，归 each
    ///     try p.each_member(|key, at| => { kids.push(.{ .key, .at, .value = try p.read(Node) }); });
    @also_called("read_object", "visit_map", "next_key", "members")
    pub fn each_member(self: *Parser, each: Fn([]const u8, Place) !void) !void {
        try self.open('{', "an object");
        try self.enter();
        if (!self.eat('}')) {
            while (true) {
                self.ws();
                const at = self.place(self.i);
                const key = try self.key();
                try self.expect(':');
                const n = self.push_key(key);
                try each(key, at);
                self.pop(n);
                if (!try self.next('}')) break;
            }
        }
        self.depth -= 1;
    }

    /// 自己走一个数组：一项叫一次 each(第几项)，它得把这一项读掉
    @also_called("read_array", "visit_seq", "elements")
    pub fn each_item(self: *Parser, each: Fn(usize) !void) !void {
        try self.open('[', "an array");
        try self.enter();
        var i: usize = 0;
        if (!self.eat(']')) {
            while (true) : (i += 1) {
                const n = self.push_index(i);
                try each(i);
                self.pop(n);
                if (!try self.next(']')) break;
            }
        }
        self.depth -= 1;
    }

    // 第 at 个字节在原文的第几行第几列
    pub fn place(self: *Parser, at: usize) Place {
        if (self.opts.origin) |from| return from.place(at);
        if (at < self.counted) { self.counted = 0; self.line = 1; self.line_at = 0; }
        while (self.s[self.counted..at].index_of("\n")) |i| {
            self.counted += i + 1;
            self.line += 1;
            self.line_at = self.counted;
        }
        self.counted = at;
        return .{ .line = self.line, .column = characters(self.s[self.line_at..at]) as u32 + 1 };
    }

    // 记下现在读到哪（试一个变体不成时 reset 回来；分配了的不收回，读联合用 Arena）
    pub fn mark(self: *Parser) Mark {
        return .{ .i = self.i, .depth = self.depth, .path = if (self.diag) |d| d.len else 0 };
    }

    pub fn reset(self: *Parser, m: Mark) void {
        self.i = m.i;
        self.depth = m.depth;
        if (self.diag) |d| { // 这一种不成的说法也忘掉，后面再出错不能说成它
            d.len = m.path;
            d.want = "";
            d.got = "";
            d.one_of = &.{};
            d.hint = "";
        }
    }

    // 路径加一段：.键 / .字段名（照 case 写成 JSON 的键）/ [下标]；给出加之前的长度（pop 回去用）
    fn push_key(self: *Parser, key: []const u8) usize {
        const d = self.diag ?? return 0;
        const n = d.len;
        d.append(".");
        d.append(key);
        return n;
    }

    fn push_field(self: *Parser, name: []const u8) usize {
        const d = self.diag ?? return 0;
        const n = d.len;
        d.append(".");
        const k = outer_name(name);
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
        const d = self.diag ?? return 0;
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
    pub fn fail(self: *Parser, e: anyerror) anyerror {
        self.at = self.i;
        return e;
    }

    // 要的是 want（"an array"），后面写的是另一种值：wrong_type；那里根本不是一个值（{"a": ]）：syntax
    @cold
    fn mismatch(self: *Parser, want: []const u8) anyerror {
        const c = self.peek();
        const rest = self.s[#min(self.i, self.s.len)..];
        const got = switch (c) {
            '{' => "an object", '[' => "an array", '"' => "a string",
            't', 'f', 'n' => if (rest.starts_with("null")) "null" // tru、nope 是写坏了
                else if (rest.starts_with("true") or rest.starts_with("false")) "true or false"
                else "",
            '-', in ['0'..'9'] => "a number", else => ""
        };
        if (self.diag) |d| { d.want = want; d.got = got; }
        return self.fail(if (self.i >= self.s.len) error.unexpected_end
            else if (got.len == 0) error.syntax
            else error.wrong_type);
    }

    // 一个数组、对象的开头
    fn open(self: *Parser, c: u8, want: []const u8) !void {
        if (!self.eat(c)) return self.mismatch(want);
    }

    // 每个记号前面都叫一次，紧凑的 JSON 里多半没有空白：看一眼就走
    @inline(.always)
    fn ws(self: *Parser) void {
        if (self.i < self.s.len and self.s[self.i] > ' ' and self.s[self.i] != '/') return;
        self.blanks();
    }

    fn blanks(self: *Parser) void {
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
                const end = self.s[self.i + 2 ..].index_of("*/");
                if (end == null) {
                    self.i = self.s.len;
                    return;
                }
                self.i += 2 + end + 2;
            } else {
                return;
            }
        }
    }

    // 数组、对象里一个元素读完：逗号后面接着读下一个（真）；jsonc 时逗号后面直接是 close 也行（尾逗号）；不然要是 close
    fn next(self: *Parser, close: u8) !bool {
        if (self.eat(',')) {
            if (self.opts.jsonc and self.eat(close)) return false;
            return true;
        }
        try self.expect(close);
        return false;
    }

    // 后面只剩空白了。不拿 peek() == 0 当到头：文字里可能真有一个 0 字节（"8\0乱写的" 以前就这样认了）
    fn ended(self: *Parser) bool {
        self.ws();
        return self.i >= self.s.len;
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

    fn expect(self: *Parser, c: u8) !void {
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

    fn enter(self: *Parser) !void {
        self.depth += 1;
        if (self.depth > self.opts.max_depth) return self.fail(error.too_deep);
    }

    // 一个数的文字（照 JSON 的写法查：-?(0|[1-9]数字*)(.数字+)?([eE][+-]?数字+)?）
    fn number(self: *Parser) ![]const u8 {
        self.ws();
        const start = self.i;
        if (self.i < self.s.len and self.s[self.i] == '-') self.i += 1;
        if (self.i >= self.s.len) return self.fail(error.unexpected_end);
        if (self.s[self.i] == '0') {
            self.i += 1;
        } else if (ascii.is_digit(self.s[self.i])) {
            while (self.i < self.s.len and ascii.is_digit(self.s[self.i])) self.i += 1;
        } else {
            if (self.i > start) return self.fail(error.invalid_number); // 一个 - 后面不是数字
            return self.mismatch("a number");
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

    // 一个字符串（去掉引号、转义展开），从 a 分配
    // 对象里的键。不带引号的就是写坏了，不管后面那个字像什么（{not json} 不是“这里不该是 null”）
    fn key(self: *Parser) ![]u8 {
        if (self.peek() != '"') return self.fail(if (self.i >= self.s.len) error.unexpected_end else error.syntax);
        return self.string();
    }

    fn string(self: *Parser) ![]u8 {
        if (self.peek() != '"') {
            const from = self.opts.origin ?? return self.mismatch("a string");
            if (self.peek() in .{ '{', '[', 'n', 0 }) return self.mismatch("a string");
            const word = from.spelled(self.i) ?? return self.mismatch("a string");
            while (self.i < self.s.len and self.s[self.i] not in .{ ',', ']', '}', ' ', '\n' }) self.i += 1;
            return mem.dupe(self.a, u8, word);
        }
        self.i += 1;
        var out: collections.RawList(u8) = .{};
        errdefer out.deinit(self.a);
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
            if (j > start) (out.append_slice(self.a, self.s[start..j]));
            self.i = j;
            if (self.i >= self.s.len) return self.fail(error.unexpected_end);
            const c = self.s[self.i];
            self.i += 1;
            if (c == '"') break;
            if (c < 0x20) return self.fail(error.invalid_string);
            if (self.i >= self.s.len) return self.fail(error.unexpected_end);
            const e = self.s[self.i];
            self.i += 1;
            switch (e) {
                '"' => out.push(self.a, '"'),
                '\\' => out.push(self.a, '\\'),
                '/' => out.push(self.a, '/'),
                'b' => out.push(self.a, 8),
                'f' => out.push(self.a, 12),
                'n' => out.push(self.a, '\n'),
                'r' => out.push(self.a, '\r'),
                't' => out.push(self.a, '\t'),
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
                    utf8(self.a, &out, cp);
                },
                else => return self.fail(error.invalid_string),
            }
        }
        return out.to_owned_slice(self.a);
    }

    fn hex4(self: *Parser) !u32 {
        if (self.s.len - self.i < 4) return self.fail(error.unexpected_end);
        var v: u32 = 0;
        for c in self.s[self.i .. self.i + 4] {
            const d = (ascii.hex_value(c) ?? return self.fail(error.invalid_string)) as u32;
            v = v * 16 + d;
        }
        self.i += 4;
        return v;
    }

    // 跳过一个值（忽略的字段）
    pub fn skip(self: *Parser) !void {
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
                        const k = try self.key();
                        mem.free(self.a, k);
                        try self.expect(':');
                    }
                    try self.skip();
                    if (try self.next(close)) continue;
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
fn any(p: *Parser) !Value {
    const c = p.peek();
    if (c == '{' or c == '[') {
        p.i += 1;
        try p.enter();
        defer p.depth -= 1;
        if (c == '[') {
            var items = collections.List(Value).init(p.a);
            errdefer items.deinit();
            if (!p.eat(']')) {
                while (true) {
                    items.push(try any(p));
                    if (try p.next(']')) continue;
                    break;
                }
            }
            return .{ .array = items.to_owned_slice() };
        }
        var members = collections.List(Member).init(p.a);
        errdefer members.deinit();
        if (!p.eat('}')) {
            while (true) {
                const key = try p.key();
                try p.expect(':');
                members.push(.{ .key, .value = try any(p) });
                if (try p.next('}')) continue;
                break;
            }
        }
        return .{ .object = members.to_owned_slice() };
    }
    if (c == '"') return .{ .string = try p.string() };
    if (p.word("null")) return Value.nil;
    if (p.word("true")) return .{ .boolean = true };
    if (p.word("false")) return .{ .boolean = false };
    const tok = try p.number();
    var integral = true;
    for ch in tok {
        if (ch == '.' or ch == 'e' or ch == 'E') integral = false;
    }
    if (integral) {
        const n = fmt.parse_int(i64, tok, 10) catch return float_value(p, tok);
        return Value{ .integer = n };
    }
    return float_value(p, tok);
}

fn float_value(p: *Parser, tok: []const u8) !Value {
    return .{ .float = fmt.parse_float(f64, tok) catch return p.fail(error.invalid_number) };
}

// List、RawList 这样把元素放在 items（一段切片）里、能 push 的：JSON 里就是一个数组，不是 {"items": …}
fn is_list(T: type) bool {
    if (#type_kind(T) != .struct_ or !#has_method(T, "push")) return false;
    for f in #fields(T) { if (f.name == "items") return #type_kind(f.type) == .slice; }
    return false;
}

fn ItemsOf(T: type) type {
    for f in #fields(T) { if (f.name == "items") return f.type; }
    unreachable;
}

// HashMap、ArrayHashMap（照放进去的先后）、SortedMap：键是字符串的，JSON 里是对象。Set、SortedSet 是包着一张表的
fn is_map(T: type) bool {
    return #type_kind(T) == .struct_ and #has_method(T, "get_or_put") and #has_decl(T, "Value");
}

fn is_set(T: type) bool {
    if (#type_kind(T) != .struct_ or !#has_method(T, "take") or #fields(T).len != 1) return false;
    return is_map(#fields(T)[0].type);
}

fn is_text(T: type) bool {
    return #type_kind(T) == .slice and #elem(T) == u8;
}

// 对象的键总是一段文字：文字照原样；整数、枚举、写成文字的类型（日期、时长……）写成那段字，读的时候再认回来
fn is_key(K: type) bool {
    return is_text(K) or #type_kind(K) == .int or #type_kind(K) == .enum_ or #has_decl(K, "json_text");
}

fn check_key(K: type) void {
    if (comptime !is_key(K))
        #compile_error($"json: an object's keys are text: a {#type_name(K)} isn't text, a number, an enum or a date");
}

fn write_map_key(w: io.Writer, k: $K, opts: Options) !void {
    if (comptime #type_kind(K) == .int) return w.print($"\"{k}\"");
    if (comptime #type_kind(K) == .enum_) return write_string(w, #tag_name(k));
    return write_with(w, k, opts);
}

// start：键的开头（说错在哪用）
fn read_key(K: type, p: *Parser, text: []const u8, start: usize) !K {
    return fmt.parse_value(K, text) catch {
        p.i = start;
        if (p.diag) |d| { d.want = comptime $"a key that reads as {#type_name(K)}"; d.got = "one that doesn't"; }
        return p.fail(error.invalid_string);
    };
}

fn read_map(T: type, p: *Parser) !T {
    const V = T.Value;
    const K = T.Key;
    comptime check_key(K);
    var out: T = .{};
    errdefer out.deinit(p.a);
    try p.open('{', "an object");
    try p.enter();
    if (!p.eat('}')) {
        while (true) {
            p.ws();
            const start = p.i;
            const text = try p.key();
            const key = if (comptime is_text(K)) text else try read_key(K, p, text, start);
            try p.expect(':');
            const at = p.push_key(text);
            const v = try value(V, p);
            p.pop(at);
            if (out.get_ptr(key)) |old| { // 重复的键取最后一个
                free(V, p.a, old.*);
                old.* = v;
                mem.free(p.a, text);
            } else {
                out.put(p.a, key, v);
                if (comptime !is_text(K)) mem.free(p.a, text);
            }
            if (try p.next('}')) continue;
            break;
        }
    }
    p.depth -= 1;
    return out;
}

fn read_set(T: type, p: *Parser) !T {
    const K = #fields(T)[0].type.Key;
    const xs = try value([]K, p);
    defer mem.free(p.a, xs);
    var out: T = .{};
    for x in xs { if (out.contains(x)) free(K, p.a, x) else _ = out.put(p.a, x); }
    return out;
}

// 表照键的次序一项项给 each：不分配内存——一趟挑出剩下的里最小的 64 个，排好写掉，再来一趟
fn in_order(map: $T, each: Fn(*const collections.Entry(T.Key, T.Value), usize) !void) !void {
    // SortedMap 本来就是排好的；ArrayHashMap 照放进去的先后，用它就是要这个
    if (comptime #has_method(T, "pop_first") or #has_method(T, "swap_remove")) {
        var i: usize = 0;
        for e in map {
            try each(e, i);
            i += 1;
        }
        return;
    }
    const Item = collections.Entry(T.Key, T.Value);
    var page: [64]*const Item = undefined;
    var last: ?*const Item = null;
    var done: usize = 0;
    while (done < map.len()) {
        var n: usize = 0;
        var it = map.iter();
        while (it.next()) |e| {
            if (last) |x| { if (!before(x.key, e.key)) continue; }
            if (n == page.len) {
                if (!before(e.key, page[^1].key)) continue;
                n -= 1;
            }
            var i = n;
            while (i > 0 and before(e.key, page[i - 1].key)) : (i -= 1) page[i] = page[i - 1];
            page[i] = e;
            n += 1;
        }
        for e, i in page[0..n], [0..) { try each(e, done + i); }
        done += n;
        last = page[n - 1];
    }
}

fn before(a: $K, b: K) bool {
    if (comptime is_text(K)) return a.compare(b) < 0;
    if (comptime #type_kind(K) == .enum_) return a as i128 < b as i128;
    return a < b;
}

// 枚举的成员名、结构体的键（标了 @json.Skip 的不算）
fn member_names(T: type) []const []const u8 {
    const all = comptime names_in(T);
    const names: []const []const u8 = &all;
    return names[0..comptime kept(T)];
}

fn names_in(T: type) [#fields(T).len][]const u8 {
    var out: [#fields(T).len][]const u8 = undefined;
    for *x in &out { x.* = ""; }
    var n: usize = 0;
    for f in #fields(T) {
        if (skipped(T, f.name)) continue;
        out[n] = if (#type_kind(T) == .struct_) outer_name(f.name) else f.name;
        n += 1;
    }
    return out;
}

fn kept(T: type) usize {
    var n: usize = 0;
    for f in #fields(T) { if (!skipped(T, f.name)) n += 1; }
    return n;
}

// 结构体的这个字段标了 @json.Skip
fn skipped(T: type, comptime name: []const u8) bool {
    if (#type_kind(T) != .struct_) return false;
    for f in #fields(T) { if (f.name == name) return #attr(f, Skip) != null; }
    return false;
}

// 读进一个 List / RawList：元素从 p.a 要内存
fn read_list(T: type, p: *Parser) !T {
    const xs = try value(ItemsOf(T), p);
    defer mem.free(p.a, xs);
    if (comptime #has_method(T, "init")) {
        var out = T.init(p.a);
        out.append_slice(xs);
        return out;
    }
    var out: T = .{};
    out.append_slice(p.a, xs);
    return out;
}

// 一个值按 T 解析（按类型分开写成 if / else if 的一串：条件编译期就知道，只查走得到的那支，最后的 else 是不支持的类型）
fn value(T: type, p: *Parser) !T {
    if (comptime #has_method(T, "json_parse")) {
        return T.json_parse(p);
    } else if (comptime #has_decl(T, "json_text")) {
        p.ws();
        const start = p.i;
        const s = try p.string();
        defer mem.free(p.a, s);
        const got = T.parse(s);
        const ok: ?T = if (comptime #type_kind(#TypeOf(got)) == .optional) got // 只说成不成的（io.Address.parse）
            else got catch null;
        return ok ?? {
            p.i = start; // 说的是这段文字，不是它后面
            if (p.diag) |d| { d.want = comptime $"{#type_name(T)} as text"; d.got = "a string that isn't one"; }
            return p.fail(error.invalid_string);
        };
    } else if (T == Value) {
        return try any(p);
    } else if (T == Raw) {
        p.ws();
        const start = p.i;
        try p.skip();
        return Raw{ .text = mem.dupe(p.a, u8, p.s[start..p.i]) };
    } else if (#type_kind(T) == .bool) {
        if (p.word("true")) return true;
        if (p.word("false")) return false;
        return p.mismatch("true or false");
    } else if (#type_kind(T) == .int) {
        const tok = try p.number();
        return fmt.parse_int(T, tok, 10) catch |e| {
            if (p.diag) |d| { // 装不下、负数、带小数：说要哪一段的整数
                d.want = comptime whole_from(T);
                d.got = tok[0..#min(tok.len, 40)];
            }
            return p.fail(if (e == error.overflow) error.overflow else error.invalid_number);
        };
    } else if (#type_kind(T) == .float) {
        const tok = try p.number();
        return fmt.parse_float(T, tok) catch return p.fail(error.invalid_number);
    } else if (comptime decimal.is_decimal(T)) { // 十进制：数的文本原样转（0.10 就是 0.10，不经过二进制浮点）
        // 写成文字的也收（"12.50"）：钱在 JSON 里常这么写，免得对面按二进制浮点读走样
        const tok = if (p.peek() == '"') try p.string() else try p.number();
        return decimal.parse(T, tok) ?? return p.fail(error.invalid_number);
    } else if (#type_kind(T) == .optional) {
        if (p.word("null")) return null;
        return try value(#elem(T), p);
    } else if (#type_kind(T) == .pointer) { // *const T：从 a 分配一个读进去（递归的结构：SelectionRange.parent）
        const ptr = mem.create(p.a, #elem(T));
        errdefer mem.destroy(p.a, ptr);
        ptr.* = try value(#elem(T), p);
        return ptr;
    } else if (#type_kind(T) == .slice) {
        if (#elem(T) == u8) return try p.string();
        try p.open('[', "an array");
        try p.enter();
        var list = collections.List(#elem(T)).init(p.a);
        errdefer list.deinit();
        if (!p.eat(']')) {
            while (true) {
                const at = p.push_index(list.items.len);
                list.push(try value(#elem(T), p));
                p.pop(at);
                if (try p.next(']')) continue;
                break;
            }
        }
        p.depth -= 1;
        return list.to_owned_slice();
    } else if (#type_kind(T) == .array) {
        var out: T = undefined;
        if (comptime #elem(T) == u8) if (p.peek() == '"') { // 定长的字：写出去的是一段文字，要正好这么长
            const start = p.i;
            const s = try p.string();
            defer mem.free(p.a, s);
            if (s.len != out.len) {
                p.i = start;
                if (p.diag) |d| { d.want = comptime $"a string of {length_of(T)} bytes"; d.got = "another length"; }
                return p.fail(error.invalid_string);
            }
            mem.copy(&out, s);
            return out;
        };
        try p.open('[', "an array");
        try p.enter();
        for *x, i in &out, [0..) {
            if (i > 0) (try p.expect(','));
            const at = p.push_index(i);
            x.* = try value(#elem(T), p);
            p.pop(at);
        }
        if (p.opts.jsonc) _ = p.eat(',');
        try p.expect(']');
        p.depth -= 1;
        return out;
    } else if (#type_kind(T) == .vector) {
        var out: T = undefined;
        try read_vector(p, &out);
        return out;
    } else if (#type_kind(T) == .enum_) {
        p.ws();
        if (#has_method(T, "has_all")) return read_flags(T, p);
        if (p.i < p.s.len and (ascii.is_digit(p.s[p.i]) or p.s[p.i] == '-')) { // 写成值的（enums = .numbers）
            const tok = try p.number();
            const n = fmt.parse_int(i64, tok, 10) catch return p.fail(error.invalid_number);
            for m in #fields(T) {
                if (n == m.value) return m.value as T;
            }
            return other_member(T) ?? return p.fail(error.wrong_type);
        }
        const s = try p.string();
        defer mem.free(p.a, s);
        for m in #fields(T) {
            if (s == m.name) return m.value as T;
        }
        if (other_member(T)) |m| return m;
        if (p.diag) |d| { d.one_of = member_names(T); d.got = "another name"; }
        return p.fail(error.wrong_type);
    } else if (comptime is_list(T)) {
        return read_list(T, p);
    } else if (comptime is_map(T)) {
        return read_map(T, p);
    } else if (comptime is_set(T)) {
        return read_set(T, p);
    } else if (comptime types.is_tuple(T)) { // .{ A, B }：个数、各自的类型都定了的数组
        var out: T = undefined;
        try p.open('[', "an array");
        try p.enter();
        for f, i in #fields(T), [0..) {
            if (i > 0) (try p.expect(','));
            const at = p.push_index(i);
            #field(out, f.name) = try value(f.type, p);
            p.pop(at);
        }
        if (p.opts.jsonc) _ = p.eat(',');
        try p.expect(']');
        p.depth -= 1;
        return out;
    } else if (#type_kind(T) == .struct_) {
        var out: T = undefined;
        fresh(&out);
        var seen: [#fields(T).len]bool = undefined;
        for *x in &seen { x.* = false; }
        const skip_tag = p.skip_key; // 只管这一层（载荷里套着的对象有同名的键照常读）
        p.skip_key = "";
        if (p.peek() == '"') about_parse(T, p);
        try p.open('{', "an object");
        try p.enter();
        if (!p.eat('}')) {
            while (true) {
                const key = try p.key();
                defer mem.free(p.a, key); // 每读一个键放一个（continue、break 都放）
                try p.expect(':');
                var hit = skip_tag.len > 0 and key == skip_tag;
                if (hit) (try p.skip());
                for f, i in #fields(T), [0..) {
                    if (comptime #attr(f, Skip) != null) continue;
                    if (!hit and key_eq(key, f.name, p.opts.case)) {
                        const at = p.push_key(key);
                        #field(out, f.name) = try value(f.type, p);
                        p.pop(at);
                        seen[i] = true;
                        hit = true;
                    }
                }
                if (!hit) {
                    if (!p.opts.ignore_unknown) {
                        _ = p.push_key(key);
                        if (p.diag) |d| { if (p.opts.case == .exact) d.one_of = member_names(T); }
                        return p.fail(error.unknown_field);
                    }
                    try p.skip();
                }
                if (try p.next('}')) continue;
                break;
            }
        }
        p.depth -= 1;
        for f, i in #fields(T), [0..) {
            if (comptime #attr(f, Skip) != null) continue;
            if (!seen[i]) {
                if (#has_default(T, f.name)) {
                    #field(out, f.name) = copy(f.type, p.a, f.default); // 默认值里的文字也另存一份：free 不用分哪些是写死的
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
        if (comptime !is_unnamed(T)) if (p.opts.unions == .tagged) return union_labeled(T, p);
        return union_untagged(T, p);
    } else {
        #compile_error($"json.parse can't read {#type_name(T)}");
    }
}

// 标了 @json.Other 的成员；没有是 null
fn other_member(T: type) ?T {
    for m in #fields(T) { if (comptime #attr(m, Other) != null) return m.value as T; }
    return null;
}

// 联合标了 @json.Other 的变体，从 from（这个值的开头）重新读：没有载荷的跳过去，json.Value 的原样留着。没有标的是 null
fn other_variant(T: type, p: *Parser, from: Mark) !?T {
    for f in #fields(T) {
        if (comptime #attr(f, Other) == null) continue;
        if (comptime f.type != void and f.type != Value)
            #compile_error($"json: '@json.Other {f.name}' takes what isn't known: no payload, or 'json.Value' to keep it (here it's {#type_name(f.type)})");
        p.reset(from);
        if (comptime f.type == void) { try p.skip(); return #union_init(T, f.name); }
        else return #union_init(T, f.name, try value(Value, p));
    }
    return null;
}

// 有名字的联合：{"变体名": 载荷}；没有载荷的是 "变体名"（写成 {"变体名": null} 的也认）
fn union_labeled(T: type, p: *Parser) !T {
    const from = p.mark();
    const text = p.peek() == '"';
    if (!text) try p.open('{', "an object with one key, which kind it is");
    const name = if (text) try p.string() else try p.key();
    defer mem.free(p.a, name);
    if (!text) try p.expect(':');
    for f in #fields(T) {
        if (comptime #attr(f, Other) != null) continue;
        if (!key_eq(name, f.name, p.opts.case)) continue;
        if (comptime f.type == void) {
            if (!text) { try p.skip(); try p.expect('}'); }
            return #union_init(T, f.name);
        } else {
            if (text) break; // 光有名字，里面的东西没写
            const n = p.push_field(f.name);
            const v = try value(f.type, p);
            p.pop(n);
            try p.expect('}');
            return #union_init(T, f.name, v);
        }
    }
    if (try other_variant(T, p, from)) |v| return v;
    if (p.diag) |d| { d.one_of = member_names(T); d.got = "another name"; }
    if (text) about_parse(T, p);
    return p.fail(error.wrong_type);
}

// 这里写着一段文字，类型自己又会从文字读（有 parse）、只是没说 JSON 里也这么写
fn about_parse(T: type, p: *Parser) void {
    if (comptime #has_method(T, "parse") and !#has_decl(T, "json_text")) if (p.diag) |d| {
        d.hint = comptime $"to have it read by {#type_name(T)}.parse, put 'pub const json_text = true;' in the type";
    };
}

// 不带标签的联合：按声明的先后挨个试，第一个读得成的（没有载荷的变体认 null）
fn union_untagged(T: type, p: *Parser) !T {
    const m = p.mark();
    for f in #fields(T) {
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
fn union_tagged(T: type, p: *Parser, key: []const u8) !T {
    const m = p.mark();
    try p.open('{', "an object");
    var name: ?[]u8 = null;
    defer { if (name) |nm| mem.free(p.a, nm); }
    if (!p.eat('}')) {
        while (true) {
            const k = try p.key();
            defer mem.free(p.a, k);
            try p.expect(':');
            if (name == null and k == key) {
                name = try p.string();
            } else {
                try p.skip();
            }
            if (try p.next('}')) continue;
            break;
        }
    }
    const tag = name;
    if (tag == null) {
        _ = p.push_key(key);
        return p.fail(error.missing_field);
    }
    p.reset(m);
    for f in #fields(T) {
        if (comptime #attr(f, Other) != null) continue;
        if (tag == f.name) {
            if (comptime f.type == void) {
                try p.skip();
                return #union_init(T, f.name);
            } else {
                if (comptime #type_kind(f.type) != .struct_)
                    #compile_error($"json: the tagged union {#type_name(T)} needs struct payloads ('{f.name}' is {#type_name(f.type)})");
                p.skip_key = key;
                return #union_init(T, f.name, try value(f.type, p));
            }
        }
    }
    if (try other_variant(T, p, m)) |v| return v;
    _ = p.push_key(key);
    return p.fail(error.wrong_type); // 没有这个名字的变体
}

// 把 v 写成 JSON（紧凑的，没有空白）
pub fn write(w: io.Writer, v: $T) !void {
    return write_with(w, v, .{});
}

// 同 write，按 opts 写（case、enums、omit_null）
pub fn write_with(w: io.Writer, v: $T, opts: Options) !void {
    if (comptime #has_method(T, "json_write")) {
        return v.json_write(w, opts);
    } else if (comptime #has_decl(T, "json_text")) {
        try w.write("\"");
        var inner = Escaping{ .w };
        if (comptime #has_method(T, "write_exact")) try v.write_exact(&inner as io.Writer)
        else try (&inner as io.Writer).print($"{v}");
        return w.write("\"");
    } else if (T == Raw) {
        return w.write(v.text);
    } else if (T == Value) {
        switch (v) {
            .nil => return w.write("null"),
            .boolean => |b| return w.write(if (b) "true" else "false"),
            .integer => |n| return w.print($"{n}"),
            .float => |x| { // 1e999 读进来就是无穷：写出去别人读不了
                if (!opts.any_number and !(x - x == 0)) return error.invalid_number;
                return w.print($"{x}");
            },
            .string => |str| return write_string(w, str),
            .array => |xs| {
                try w.write("[");
                for x, i in xs, [0..) {
                    if (i > 0) (try w.write(","));
                    try write_with(w, x, opts);
                }
                return w.write("]");
            },
            .object => |ms| {
                try w.write("{");
                for m, i in ms, [0..) {
                    if (i > 0) (try w.write(","));
                    try write_string(w, m.key);
                    try w.write(":");
                    try write_with(w, m.value, opts);
                }
                return w.write("}");
            },
        }
    } else if (#type_kind(T) == .bool) {
        return w.write(if (v) "true" else "false");
    } else if (#type_kind(T) == .float) {
        if (!opts.any_number and !(v - v == 0)) return error.invalid_number; // NaN、无穷：JSON 里没有这样的数，写出去别人读不了
        return w.print($"{v}");
    } else if (#type_kind(T) == .int or (comptime decimal.is_decimal(T))) {
        return w.print($"{v}");
    } else if (#type_kind(T) == .optional) {
        if (v != null) return write_with(w, v, opts);
        return w.write("null");
    } else if (#type_kind(T) == .pointer) {
        return write_with(w, v.*, opts);
    } else if (#type_kind(T) == .enum_) {
        if (opts.enums == .numbers) {
            for m in #fields(T) {
                if (v == m.value as T) return w.print($"{m.value}");
            }
        }
        if (#has_method(T, "has_all")) return write_flags(w, v);
        return write_string(w, #tag_name(v));
    } else if (#type_kind(T) == .vector) {
        return write_vector(w, v, opts);
    } else if (#type_kind(T) == .slice or #type_kind(T) == .array) {
        if (comptime #elem(T) == u8) return write_string(w, if (comptime #type_kind(T) == .array) &v else v);
        try w.write("[");
        for x, i in v, [0..) {
            if (i > 0) (try w.write(","));
            try write_with(w, x, opts);
        }
        return w.write("]");
    } else if (comptime is_list(T)) {
        return write_with(w, v.items, opts);
    } else if (comptime is_map(T)) {
        comptime check_key(T.Key);
        try w.write("{");
        try in_order(v, |e, i| => {
            if (i > 0) (try w.write(","));
            try write_map_key(w, e.key, opts);
            try w.write(":");
            try write_with(w, e.value, opts);
        });
        return w.write("}");
    } else if (comptime is_set(T)) {
        try w.write("[");
        try in_order(#field(v, #fields(T)[0].name), |e, i| => {
            if (i > 0) (try w.write(","));
            try write_with(w, e.key, opts);
        });
        return w.write("]");
    } else if (comptime types.is_tuple(T)) {
        try w.write("[");
        for f, i in #fields(T), [0..) {
            if (i > 0) (try w.write(","));
            try write_with(w, #field(v, f.name), opts);
        }
        return w.write("]");
    } else if (#type_kind(T) == .struct_) {
        try w.write("{");
        try write_fields(w, v, opts, true);
        return w.write("}");
    } else if (#type_kind(T) == .union_) {
        for f in #fields(T) { // 原样留着的认不得的那种：原样写回去
            if (comptime #attr(f, Other) != null and f.type == Value)
                (if (#tag_name(v) == f.name) return write_with(w, #field(v, f.name), opts));
        }
        if (comptime #has_method(T, "json_tag")) { // 带标签：{"type":"变体名", 载荷的字段…}
            const key = comptime T.json_tag();
            for f in #fields(T) {
                if (#tag_name(v) == f.name) {
                    try w.write("{");
                    try write_string(w, key);
                    try w.write(":");
                    try write_string(w, f.name);
                    if (comptime f.type != void and f.type != Value)
                        (try write_fields(w, #field(v, f.name), opts, false));
                    return w.write("}");
                }
            }
        }
        if (comptime !is_unnamed(T) and !#has_method(T, "json_tag")) if (opts.unions == .tagged) {
            for f in #fields(T) {
                if (#tag_name(v) != f.name) continue;
                if (comptime f.type == void) return write_key(w, f.name, opts);
                try w.write("{");
                try write_key(w, f.name, opts);
                try w.write(":");
                try write_with(w, #field(v, f.name), opts);
                return w.write("}");
            }
        }
        // 只写载荷（没有载荷的变体写 null）：读回来要类型自己的 json_parse 认是哪个变体
        for f in #fields(T) {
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

// 写出来的 JSON 的指纹：两个值写出来一样不一样，不用真存下来比（切片、联合套多深都行）
const Fingerprint = struct {
    sum: u64 = 0xcbf2_9ce4_8422_2325,

    pub fn write(self: *Fingerprint, bytes: []const u8) !void {
        for b in bytes { self.sum = (self.sum ^ b) *% 0x100_0000_01b3; }
    }
};

fn fingerprint(v: $T, opts: Options) !u64 {
    var f = Fingerprint{};
    try write_with(&f as io.Writer, v, opts);
    return f.sum;
}

// 结构体的字段（不带花括号）；first 是 false 时前面已经写过东西了、先写逗号
@allow(.deinit) // usual 是字段的默认值，编译期的常量，没有要放的
fn write_fields(w: io.Writer, v: $T, opts: Options, comptime first_in: bool) !void { // first_in 编译期给：常量要内联以后才传得进来，o2-again 查到
    var first = first_in;
    for f in #fields(T) {
        if (comptime #attr(f, Skip) != null) continue;
        var emit = true;
        if (comptime #type_kind(f.type) == .optional) {
            if (opts.omit_null and #field(v, f.name) == null) emit = false;
        }
        if (comptime #has_default(T, f.name)) {
            if (opts.omit_default) {
                const usual: f.type = f.default;
                if (try fingerprint(#field(v, f.name), opts) == try fingerprint(usual, opts)) emit = false;
            }
        }
        if (emit) {
            if (!first) (try w.write(","));
            first = false;
            try write_key(w, f.name, opts);
            try w.write(":");
            try write_with(w, #field(v, f.name), opts);
        }
    }
}

fn read_vector(p: *Parser, out: *#Vector($N, $E)) !void {
    out.* = try value([N]E, p) as #Vector(N, E);
}

fn write_vector(w: io.Writer, v: #Vector($N, $E), opts: Options) !void {
    const xs = v as [N]E;
    return write_with(w, xs, opts);
}

// 位标志：选了的成员名排成数组
fn read_flags(T: type, p: *Parser) !T {
    const names = try value([]const []const u8, p);
    defer free([]const []const u8, p.a, names);
    var out: u64 = 0;
    for n in names {
        var known = false;
        for m in #fields(T) {
            if (n != m.name) continue;
            out |= m.value as u64;
            known = true;
        }
        if (!known) return p.fail(error.wrong_type);
    }
    return out as T;
}

fn write_flags(w: io.Writer, v: $T) !void {
    try w.write("[");
    var many: u32 = 0;
    for m in #fields(T) {
        if (v as u64 & m.value as u64 == 0) continue;
        if (many > 0) try w.write(",");
        try write_string(w, m.name);
        many += 1;
    }
    try w.write("]");
}

// 一个 JSON 字符串（带引号，转义 " \ 和控制字符）。写出来的总是合法的 UTF-8：坏的字节各换成一个 U+FFFD
// （同 Go；2027-01-01：原样写出去的话别的程序整份都读不了）。字节要原样带过去的写成 base64
pub fn write_string(w: io.Writer, s: []const u8) !void {
    try w.write("\"");
    try escape(w, s, true);
    return w.write("\"");
}

// 写进来的都当字符串里面的那段转义好再往下写
const Escaping = struct {
    w: io.Writer,

    pub fn write(self: *Escaping, bytes: []const u8) !void {
        return escape(self.w, bytes, false); // 一段段来的：一个字可能切在两段里，不查
    }
};

// 开头有多少个字节照原样写就行：ASCII 里不用转义的。一次看一段（同 Parser.string）
fn plain_len(s: []const u8) usize {
    var j: usize = 0;
    while (j + scan <= s.len) : (j += scan) {
        const v = #load(ScanV, s[j..]);
        const odd = (v -% #splat(ScanV, 0x20)) >= #splat(ScanV, 0x60); // 小于 0x20、不小于 0x80
        const m = #bitmask(odd | (v == #splat(ScanV, '"')) | (v == #splat(ScanV, '\\')));
        if (m != 0) return j + (#ctz(m) as usize);
    }
    while (j < s.len and s[j] -% 0x20 < 0x60 and s[j] != '"' and s[j] != '\\') j += 1;
    return j;
}

// whole：s 是整个字符串，不是 UTF-8 的字节换掉
fn escape(w: io.Writer, s: []const u8, whole: bool) !void {
    var start: usize = 0;
    var i: usize = 0;
    while (true) {
        i += plain_len(s[i..]);
        if (i == s.len) break;
        const c = s[i];
        if (c >= 0x80) { // 一串非 ASCII 的：都好就整段过去，不然停在坏的那个上
            var end = i + 1;
            while (end < s.len and s[end] >= 0x80) end += 1;
            i += (if (whole) first_invalid(s[i..end]) else null) ?? end - i;
            if (i == end) continue;
        }
        if (i > start) (try w.write(s[start..i]));
        switch (c) {
            '"' => try w.write("\\\""),
            '\\' => try w.write("\\\\"),
            '\n' => try w.write("\\n"),
            '\r' => try w.write("\\r"),
            '\t' => try w.write("\\t"),
            else => if (c >= 0x80) try w.write("\u{fffd}") else try w.print($"\\u{c as u32:04x}"),
        }
        i += 1;
        start = i;
    }
    if (start < s.len) (try w.write(s[start..]));
}

/// 把一段 JSON 排成带缩进的：每层 n 个空格，成员各占一行，冒号后面一个空格；空的 [] 和 {} 不拆开，不长的一串数（坐标、颜色）写在一行里。
/// 数、字都照原样，只挪外面的空白；注释留着（行末的还在行末，自己占一行的还占一行），成员之间的一个空行也留着。不查它对不对：
/// 写出来的紧凑 JSON、别处来的一行 JSON、人写的配置都能排（同 Go 的 json.Indent）
@also_called("reformat", "reindent", "prettify", "beautify", "format_text")
pub fn indent(w: io.Writer, text: []const u8, n: u32) !void {
    var depth: u32 = 0;
    var line = false; // 下一个记号另起一行
    var opened = false; // 前一个记号是 {、[：后面直接是 }、] 的不拆开
    var spaced = true; // 已经有空白了（开头、冒号后面）：注释前面不用再加
    var noted = false; // 前一个是注释：后面的跟不跟在同一行，照原来的
    var i: usize = 0;
    while (true) {
        const gap = i;
        while (i < text.len and text[i] in .{ ' ', '\t', '\n', '\r' }) i += 1;
        if (i == text.len) return;
        const breaks = text[gap..i].count("\n");
        const from = i;
        const c = text[i];
        if (comment_at(text, i)) |end| {
            i = end;
            if (breaks != 0 and gap != 0) {
                if (breaks > 1 and !opened) (try w.write("\n"));
                try new_line(w, depth * n);
            } else if (!spaced) try w.write(" ");
            try w.write(text[from..i].trim_end());
            line = text[from + 1] == '/' or line and breaks == 0; // // 后面一定要换行
            noted = true;
            opened = false;
            spaced = false;
            continue;
        }
        if (c == '}' or c == ']') {
            depth -|= 1;
            if (!opened) (try new_line(w, depth * n));
            try w.write(text[i .. i + 1]);
            i += 1;
            line = false;
            noted = false;
            opened = false;
            spaced = false;
            continue;
        }
        if (line or noted and breaks != 0) {
            if (breaks > 1 and !opened) (try w.write("\n"));
            try new_line(w, depth * n);
        } else if (noted and c not in .{ ',', ':' }) try w.write(" ");
        noted = false;
        line = c == ',' or c == '{' or c == '[';
        opened = c == '{' or c == '[';
        spaced = c == ':';
        i += 1;
        if (c == '[') if (numbers_end(text, i)) |end| if (text[i..end].trim().len != 0) {
            try write_row(w, text[i..end]);
            i = end + 1;
            line = false;
            opened = false;
            continue;
        };
        if (opened) depth += 1;
        if (c == '"') { // 字符串原样过去（里面的引号是 \"）
            while (i < text.len and text[i] != '"') i += if (text[i] == '\\') 2 else 1;
            i = #min(i + 1, text.len);
        } else if (!line and c != ':') { // 数、true……
            while (i < text.len and text[i] not in .{ ' ', '\t', '\n', '\r', '{', '}', '[', ']', ',', ':', '"' }
                and comment_at(text, i) == null) i += 1;
        }
        try w.write(text[from..i]);
        if (c == ':') (try w.write(" "));
    }
}

// text[i] 起是一条注释：到哪里（不含）
fn comment_at(text: []const u8, i: usize) ?usize {
    if (text[i] != '/' or i + 1 >= text.len) return null;
    if (text[i + 1] == '/') return text.line_end(i);
    if (text[i + 1] != '*') return null;
    return if (text[i + 2 ..].index_of("*/")) |k| i + k + 4 else text.len;
}

// from 是 [ 后面：里面全是数、排出来不到 96 个字的，] 在哪；别的是 null
fn numbers_end(text: []const u8, from: usize) ?usize {
    var wide: usize = 0;
    for c, k in text[from..], [from..) {
        if (c == ']') return k;
        if (c in .{ ' ', '\t', '\n', '\r' }) continue;
        if (!ascii.is_digit(c) and c not in .{ '-', '+', '.', 'e', 'E', ',' }) return null;
        wide += if (c == ',') 2 else 1;
        if (wide > 96) return null;
    }
    return null;
}

fn write_row(w: io.Writer, inside: []const u8) !void {
    try w.write("[");
    var many: u32 = 0;
    for x in inside.split(",") {
        if (many > 0) try w.write(", ");
        try w.write(x.trim());
        many += 1;
    }
    try w.write("]");
}

fn new_line(w: io.Writer, spaces: u32) !void {
    const blank = "                                                                ";
    try w.write("\n");
    var left: usize = spaces;
    while (left > 0) {
        const m = #min(left, blank.len);
        try w.write(blank[0..m]);
        left -= m;
    }
}

// 把 v 写成 JSON，一段新分配的文字（紧凑的）。写不出来的（NaN、无穷不是合法的 JSON）是错误
@also_called("stringify", "to_string", "dumps", "marshal", "serialize", "encode", "show", "print", "format", "text_of")
pub fn to_text(a: mem.Allocator, v: $T, opts: Options = .{}) ![]u8 {
    var out: collections.RawList(u8) = .{};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    try write_with(w.writer(), v, opts);
    return out.to_owned_slice(a);
}

// 同 to_text，带缩进（每层 n 个空格，不写是 2）：给人看的配置、复制出来的值
@also_called("to_string_pretty", "marshal_indent")
pub fn pretty(a: mem.Allocator, v: $T, n: u32 = 2, opts: Options = .{}) ![]u8 {
    const flat = try to_text(a, v, opts);
    defer mem.free(a, flat);
    var out: collections.RawList(u8) = .{};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    try indent(w.writer(), flat, n);
    return out.to_owned_slice(a);
}

// 同 write_string，写成一段新分配的文字（拼进别的 JSON 里用）
pub fn quote(a: mem.Allocator, s: []const u8) ![]u8 {
    var out: collections.RawList(u8) = .{};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    write_string(w.writer(), s) catch return error.out_of_memory;
    return out.to_owned_slice(a);
}

/// 字段名对应的外面的名字：撞关键字加的结尾的 _ 去掉（error_ → "error"）。JSON、CSV、表单、命令行都照它
pub fn outer_name(name: []const u8) []const u8 {
    return if (name.len > 1 and name[^1] == '_') name[0..^1] else name;
}

// 键 key 是不是字段 name 的（camel：text_document 对 "textDocument"，开头的 _ 照原样：_meta 对 "_meta"；不分配，边走边比）
fn key_eq(key: []const u8, name: []const u8, case: Case) bool {
    const n = outer_name(name);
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

fn write_key(w: io.Writer, name: []const u8, opts: Options) !void {
    return if (opts.case == .camel) write_camel_key(w, outer_name(name)) else write_string(w, outer_name(name));
}

// 写 camelCase 的键（带引号）：text_document → "textDocument"、开头的 _ 照原样（_meta → "_meta"）；攒在栈上的缓冲区里一起写（名字很长时满了先写出去）。
// 字段名是标识符，不用转义
fn write_camel_key(w: io.Writer, n: []const u8) !void {
    try w.write("\"");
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
            try w.write(buf[0..len]);
            len = 0;
        }
        buf[len] = c;
        len += 1;
    }
    try w.write(buf[0..len]);
    return w.write("\"");
}

fn ascii_upper(c: u8) u8 {
    return if (c >= 'a' and c <= 'z') c - 32 else c;
}

// 码点编成 UTF-8
fn utf8(a: mem.Allocator, out: *collections.RawList(u8), cp: u32) void {
    if (cp < 0x80) { out.push(a, cp as u8); return; }
    if (cp < 0x800) {
        out.push(a, (0xC0 | (cp >> 6)) as u8);
        out.push(a, (0x80 | (cp & 0x3F)) as u8);
        return;
    }
    if (cp < 0x10000) {
        out.push(a, (0xE0 | (cp >> 12)) as u8);
        out.push(a, (0x80 | ((cp >> 6) & 0x3F)) as u8);
        out.push(a, (0x80 | (cp & 0x3F)) as u8);
        return;
    }
    out.push(a, (0xF0 | (cp >> 18)) as u8);
    out.push(a, (0x80 | ((cp >> 12) & 0x3F)) as u8);
    out.push(a, (0x80 | ((cp >> 6) & 0x3F)) as u8);
    out.push(a, (0x80 | (cp & 0x3F)) as u8);
    return;
}

// ---------------------------------------------------------------- JSON Schema

/// 描述 T 在 JSON 里长什么样的 JSON Schema（2020-12）：
///     struct { /// 查哪张表 \n table: []const u8, limit: u8 = 50 } →
///     {"type":"object","properties":{"table":{"type":"string","description":"查哪张表"},"limit":{"type":"integer",…,"default":50}},"required":["table"]}
/// 字段的文档注释是 description；没有默认值、又不是 ?T 的进 required；枚举的名字列出来，成员的文档注释接在说明后面；递归的类型用 $ref 指回去。
/// 自己管读写的类型（json_parse）写 pub const json_schema = "{…}" 说自己长什么样，不写的是 {}（什么都行）
@also_called("json_schema", "schema_for", "to_json_schema")
pub fn schema(T: type, a: mem.Allocator, opts: Options = .{}) ![]u8 {
    var out: collections.RawList(u8) = .{};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    try write_schema(T, w.writer(), opts);
    return out.to_owned_slice(a);
}

/// 同 schema，写到 w
pub fn write_schema(T: type, w: io.Writer, opts: Options = .{}) !void {
    try w.write("{");
    _ = try describe(T, w, opts, null);
    return w.write("}");
}

// 描述到哪了：一层一个，递归的类型沿着它找回自己第一次出现的地方（JSON Pointer）
const Layer = struct {
    up: ?*const Layer,
    of: []const u8, // 哪个类型
    step: []const u8 = "", // 从外面那层走进来的一步："/items"
    key: []const u8 = "", // "/properties/" 后面的键

    fn write(self: *const Layer, w: io.Writer, opts: Options) !void {
        if (self.up) |u| try u.write(w, opts);
        try w.write(self.step);
        if (self.key.len == 0) return;
        var quoted: [130]u8 = undefined;
        var fixed = io.FixedWriter{ .buf = &quoted };
        write_key(fixed.writer(), self.key, opts) catch return;
        const text = fixed.written();
        return w.write(text[1..^1]);
    }
};

fn is_at(T: type) bool {
    return comptime #type_kind(T) == .struct_ and #has_decl(T, "Inside") and #has_method(T, "json_parse");
}

// 花括号里的那几项；一项都没有（什么都行）是 false
fn describe(
    T: type, w: io.Writer, opts: Options, up: ?*const Layer, step: []const u8 = "", key: []const u8 = ""
) !bool {
    if (comptime #type_kind(T) == .optional or #type_kind(T) == .pointer)
        return describe(#elem(T), w, opts, up, step, key); // 能不写的看 required
    if (comptime #has_decl(T, "json_schema")) {
        const text = comptime T.json_schema.trim();
        try w.write(text[1..^1]);
        return text.len > 2;
    }
    if (comptime #has_decl(T, "json_text")) return says(w, "string");
    if (comptime is_at(T)) return describe(T.Inside, w, opts, up, step, key);
    if (comptime #has_method(T, "json_parse") or T == Raw or T == Value) return false;
    const here = Layer{ .up, .of = #type_name(T), .step, .key };
    const kind = comptime #type_kind(T);
    if (comptime kind == .bool) return says(w, "boolean");
    if (comptime kind == .int) {
        try w.write("\"type\":\"integer\"");
        if (comptime !#is_signed(T)) try w.write(",\"minimum\":0") else if (comptime #bits(T) <= 16)
            try w.print($",\"minimum\":{num.min_of(T)}");
        if (comptime #bits(T) <= 16) try w.print($",\"maximum\":{num.max_of(T)}");
        return true;
    }
    if (comptime kind == .float or decimal.is_decimal(T)) return says(w, "number");
    if (comptime kind == .enum_ and #has_method(T, "has_all")) {
        try w.write("\"type\":\"array\",\"items\":{");
        try write_names(T, w, opts);
        try w.write("}");
        return true;
    }
    if (comptime kind == .enum_) { try write_names(T, w, opts); return true; }
    if (comptime kind == .slice or kind == .array or kind == .vector) {
        if (comptime #elem(T) == u8 and kind != .vector) return says(w, "string");
        try listed_as(#elem(T), w, opts, &here);
        if (comptime kind != .slice) {
            const n = comptime length_of(T);
            try w.print($",\"minItems\":{n},\"maxItems\":{n}");
        }
        return true;
    }
    if (comptime is_list(T)) { try listed_as(#elem(ItemsOf(T)), w, opts, &here); return true; }
    if (comptime is_set(T)) { try listed_as(#fields(T)[0].type.Key, w, opts, &here); return true; }
    if (comptime is_map(T)) {
        try w.write("\"type\":\"object\",\"additionalProperties\":{");
        _ = try describe(T.Value, w, opts, &here, "/additionalProperties");
        try w.write("}");
        return true;
    }
    var out = up;
    while (out) |x| : (out = x.up) {
        if (x.of != here.of) continue;
        try w.write("\"$ref\":\"#");
        try x.write(w, opts);
        try w.write("\"");
        return true;
    }
    if (comptime types.is_tuple(T)) {
        try w.write("\"type\":\"array\",\"prefixItems\":[");
        for f, i in #fields(T), [0..) {
            try w.write(if (i > 0) ",{" else "{");
            var at: [24]u8 = undefined;
            _ = try describe(f.type, w, opts, &here, fmt.buf_print(&at, $"/prefixItems/{i}") catch "");
            try w.write("}");
        }
        const n = comptime #fields(T).len;
        try w.print($"],\"items\":false,\"minItems\":{n}");
        return true;
    }
    if (comptime kind == .struct_) { try object(T, w, opts, &here, ""); return true; }
    if (comptime kind != .union_) #compile_error($"json: no JSON Schema for {#type_name(T)}");
    // 联合：几种写法里的一种
    try w.write("\"oneOf\":[");
    var nth: usize = 0;
    for f in #fields(T) {
        if (comptime #attr(f, Other) != null) continue;
        if (nth > 0) try w.write(",");
        try w.write("{");
        var at: [24]u8 = undefined;
        const inner = Layer{ .up = &here, .of = "", .step = fmt.buf_print(&at, $"/oneOf/{nth}") catch "" };
        nth += 1;
        if (comptime #has_method(T, "json_tag")) {
            if (comptime f.type == void) try object(struct {}, w, opts, &inner, f.name, T.json_tag())
            else try object(f.type, w, opts, &inner, f.name, T.json_tag());
        } else if (comptime is_unnamed(T)) {
            if (comptime f.type == void) _ = try says(w, "null") else _ = try describe(f.type, w, opts, &inner);
        } else if (opts.unions == .untagged) {
            if (comptime f.type == void) _ = try says(w, "null") else _ = try describe(f.type, w, opts, &inner);
        } else if (comptime f.type == void) {
            try w.write("\"const\":");
            try write_key(w, f.name, opts);
        } else {
            try w.write("\"type\":\"object\",\"properties\":{");
            try write_key(w, f.name, opts);
            try w.write(":{");
            _ = try describe(f.type, w, opts, &inner, "/properties/", f.name);
            try w.write("}},\"required\":[");
            try write_key(w, f.name, opts);
            try w.write("]");
        }
        _ = try remark(void, w, f.doc, true);
        try w.write("}");
    }
    try w.write("]");
    return true;
}

fn says(w: io.Writer, kind: []const u8) !bool {
    try w.print($"\"type\":\"{kind}\"");
    return true;
}

fn listed_as(E: type, w: io.Writer, opts: Options, up: *const Layer) !void {
    try w.write("\"type\":\"array\",\"items\":{");
    _ = try describe(E, w, opts, up, "/items");
    return w.write("}");
}

fn write_names(T: type, w: io.Writer, opts: Options) !void {
    const numbers = opts.enums == .numbers and !#has_method(T, "has_all");
    try w.write(if (numbers) "\"enum\":[" else "\"type\":\"string\",\"enum\":[");
    var n: usize = 0;
    for m in #fields(T) {
        if (comptime #attr(m, Other) != null) continue;
        if (n > 0) try w.write(",");
        n += 1;
        if (numbers) try w.print($"{m.value}") else try write_string(w, m.name);
    }
    return w.write("]");
}

@allow(.deinit)
fn length_of(T: type) usize {
    const x: T = undefined;
    return x.len;
}

// 结构体；tag 不空的是带标签的联合的一个变体，标签也是一个字段
@allow(.deinit) // usual 是字段的默认值，编译期的常量，没有要放的
fn object(T: type, w: io.Writer, opts: Options, at: *const Layer, name: []const u8, tag: []const u8 = "") !void {
    try w.write("\"type\":\"object\",\"properties\":{");
    var n: usize = 0;
    if (tag.len != 0) {
        try write_string(w, tag);
        try w.write(":{\"const\":");
        try write_string(w, name);
        try w.write("}");
        n = 1;
    }
    for f in #fields(T) {
        if (comptime #attr(f, Skip) != null) continue;
        if (n > 0) try w.write(",");
        n += 1;
        try write_key(w, f.name, opts);
        try w.write(":{");
        const typed = try describe(f.type, w, opts, at, "/properties/", f.name);
        const told = try remark(f.type, w, f.doc, typed);
        if (comptime #has_default(T, f.name) and #type_kind(f.type) != .optional) {
            try w.write(if (typed or told) ",\"default\":" else "\"default\":");
            const usual: f.type = f.default;
            try write_with(w, usual, opts);
        }
        try w.write("}");
    }
    try w.write("}");
    var need: usize = 0;
    if (tag.len != 0) {
        try w.write(",\"required\":[");
        try write_string(w, tag);
        need = 1;
    }
    for f in #fields(T) {
        if (comptime #has_default(T, f.name) or #type_kind(f.type) == .optional or #attr(f, Skip) != null) continue;
        try w.write(if (need == 0) ",\"required\":[" else ",");
        try write_key(w, f.name, opts);
        need += 1;
    }
    if (need != 0) try w.write("]");
    if (!opts.ignore_unknown) try w.write(",\"additionalProperties\":false");
}

// 说明：文档注释；类型是枚举的，把有说明的成员接在后面："how to sort (asc: small first; desc: large first)"
fn remark(T: type, w: io.Writer, doc: []const u8, comma: bool) !bool {
    const E = if (#type_kind(T) == .optional) #elem(T) else T;
    const told = comptime has_docs(E);
    if (doc.len == 0 and !told) return false;
    try w.write(if (comma) ",\"description\":\"" else "\"description\":\"");
    try escape(w, doc.trim(), true);
    if (comptime told) {
        var n: usize = 0;
        for m in #fields(E) {
            if (m.doc.len == 0) continue;
            try w.write(if (n != 0) "; " else if (doc.len != 0) " (" else "(");
            try w.write(m.name);
            try w.write(": ");
            try escape(w, m.doc.trim(), true);
            n += 1;
        }
        try w.write(")");
    }
    try w.write("\"");
    return true;
}

fn has_docs(E: type) bool {
    if (#type_kind(E) != .enum_) return false;
    for m in #fields(E) { if (m.doc.len != 0) return true; }
    return false;
}

// ---------------------------------------------------------------- 按形状读（query.md 第 6.1 节第 2 点，用户 2026-12-20 定）

// 共享的失败记录：读器的方法读不出来（缺字段、类型不对）时返回零值、把第一个错误记在这里，read 最后一起报——lambda 里不用处处写 try
const ShapeState = struct { err: ?anyerror = null };

/// 一个 JSON 值的读取器：json.read 的 lambda 的参数。结果的形状就是 lambda 写出来的结构体，类型由 lambda 推（不写 DTO）：
///     const u = try json.read(a, text, |j| => .{ .id = j.i64("id"), .name = j.str("name"), .city = j.obj("addr").str("city"), .tags = j.list("tags", |t| => t.string()) });
/// 方法：i64 / int(key, T) / f64 / str / boolean 取必需的成员；maybe_… 取可选的（缺或 null 是 null）；obj(key) 取子对象；
/// list(key, |x| => …) 把数组的每一项读成结果；each(|x| => …) 读自己这个数组；has(key)；本身是标量时 string() / integer() / number() / flag()。
/// 不建树：读取器只持有原文里这个值的片段，取成员时在原文里扫一遍对象、不要的值跳过（不分配），要的那个再解析——只读用到的字段，没用到的部分语法对不对不查。
pub const Reader = struct {
    a: mem.Allocator,
    src: []const u8, // 这个值的原文（从第一个非空白字节起，后面可能还有别的）
    st: *ShapeState,

    fn fail(self: Reader, e: anyerror) void {
        if (self.st.err == null) self.st.err = e;
    }

    // 在原文里找对象成员 key 的值的原文片段（重复的键取最后一个，同 parse 成结构体）；这个值不是对象、没有这个键、扫不下去都是 null（后者记错误）
    fn find(self: Reader, key: []const u8, required: bool) ?[]const u8 {
        var p = Parser{ .s = self.src, .a = self.a, .opts = .{} };
        p.ws();
        p.expect('{') catch {
            self.fail(error.type_mismatch);
            return null;
        };
        var found: ?[]const u8 = null;
        p.ws();
        if (p.peek() == '}') {
            p.i += 1;
        } else {
            while (true) {
                p.ws();
                const k = p.key() catch |e| {
                    self.fail(e);
                    return null;
                };
                p.ws();
                p.expect(':') catch |e| {
                    self.fail(e);
                    return null;
                };
                p.ws();
                const start = p.i;
                p.skip() catch |e| {
                    self.fail(e);
                    return null;
                };
                if (k == key) found = self.src[start..p.i];
                p.ws();
                const c = p.peek();
                p.i += 1;
                if (c == ',') continue;
                if (c == '}') break;
                self.fail(error.syntax);
                return null;
            }
        }
        if (found == null and required) self.fail(error.missing_field);
        return found;
    }

    fn child(self: Reader, text: []const u8) Reader {
        return .{ .a = self.a, .src = text, .st = self.st };
    }

    fn is_null(self: Reader) bool {
        var p = Parser{ .s = self.src, .a = self.a, .opts = .{} };
        p.ws();
        return p.peek() == 'n';
    }

    // 本身解析成 T（标量）：类型不对记 type_mismatch
    fn scalar(self: Reader, T: type, zero: T) T {
        var p = Parser{ .s = self.src, .a = self.a, .opts = .{} };
        return p.read(T) catch |e| {
            self.fail(if (e == error.wrong_type) error.type_mismatch else e);
            return zero;
        };
    }

    pub fn has(self: Reader, key: []const u8) bool {
        const t = self.find(key, false) ?? return false;
        return !self.child(t).is_null();
    }

    // ---- 本身是标量
    pub fn integer(self: Reader) i64 {
        return self.scalar(i64, 0);
    }

    pub fn number(self: Reader) f64 {
        return self.scalar(f64, 0);
    }

    pub fn string(self: Reader) []const u8 {
        return self.scalar([]const u8, "");
    }

    pub fn flag(self: Reader) bool {
        return self.scalar(bool, false);
    }

    // ---- 对象的必需成员
    pub fn i64(self: Reader, key: []const u8) i64 {
        const t = self.find(key, true) ?? return 0;
        return self.child(t).integer();
    }

    /// 任意整数类型：装不下报 overflow
    pub fn int(self: Reader, key: []const u8, T: type) T {
        const x = self.i64(key);
        if (!fits_int(T, x)) {
            self.fail(error.overflow);
            return 0;
        }
        return x as T;
    }

    pub fn f64(self: Reader, key: []const u8) f64 {
        const t = self.find(key, true) ?? return 0;
        return self.child(t).number();
    }

    pub fn str(self: Reader, key: []const u8) []const u8 {
        const t = self.find(key, true) ?? return "";
        return self.child(t).string();
    }

    pub fn boolean(self: Reader, key: []const u8) bool {
        const t = self.find(key, true) ?? return false;
        return self.child(t).flag();
    }

    // ---- 可选的成员：缺或者 null 是 null
    pub fn maybe_i64(self: Reader, key: []const u8) ?i64 {
        if (!self.has(key)) return null;
        return self.i64(key);
    }

    pub fn maybe_f64(self: Reader, key: []const u8) ?f64 {
        if (!self.has(key)) return null;
        return self.f64(key);
    }

    pub fn maybe_str(self: Reader, key: []const u8) ?[]const u8 {
        if (!self.has(key)) return null;
        return self.str(key);
    }

    pub fn maybe_bool(self: Reader, key: []const u8) ?bool {
        if (!self.has(key)) return null;
        return self.boolean(key);
    }

    // ---- 子对象、数组
    pub fn obj(self: Reader, key: []const u8) Reader {
        const t = self.find(key, true) ?? return self.child("null");
        return self.child(t);
    }

    /// 数组成员的每一项读成 f 的结果（结果切片从 a 分配）
    pub fn list(self: Reader, key: []const u8, f: Fn(Reader) $R) []R {
        const t = self.find(key, true) ?? return mem.alloc(self.a, R, 0);
        return self.child(t).each(f);
    }

    /// 自己是数组：每一项读成 f 的结果
    pub fn each(self: Reader, f: Fn(Reader) $R) []R {
        var out = collections.RawList(R){};
        var p = Parser{ .s = self.src, .a = self.a, .opts = .{} };
        p.ws();
        p.expect('[') catch {
            self.fail(error.type_mismatch);
            return mem.alloc(self.a, R, 0);
        };
        p.ws();
        if (p.peek() == ']') {
            p.i += 1;
        } else {
            while (true) {
                p.ws();
                const start = p.i;
                p.skip() catch |e| {
                    self.fail(e);
                    break;
                };
                out.push(self.a, f(self.child(self.src[start..p.i])));
                p.ws();
                const c = p.peek();
                p.i += 1;
                if (c == ',') continue;
                if (c == ']') break;
                self.fail(error.syntax);
                break;
            }
        }
        return out.to_owned_slice(self.a);
    }
};

fn fits_int(T: type, v: i64) bool {
    if (#is_signed(T)) {
        if (#bits(T) >= 64) return true;
        const lim: i64 = 1 << (#bits(T) - 1);
        return v >= -lim and v < lim;
    }
    if (v < 0) return false;
    if (#bits(T) >= 63) return true;
    return v < (1 << #bits(T));
}

/// 按形状读：lambda 里用读取器 j 取要的字段、写出结果的形状，结果类型由它推；只读用到的字段，别的字段不管（不建树、不分配没用到的值）。
/// 缺必需字段、类型不对、整数装不下是错误（error.missing_field / type_mismatch / overflow）；用到的部分语法不对是 syntax 这类解析错误
/// （分配都从 a，用 Arena 一起放）。没读到的部分的语法不检查：要整段校验先 json.parse(json.Value, …)
pub fn read(a: mem.Allocator, text: []const u8, f: Fn(Reader) $R) !R {
    var st = ShapeState{};
    const r = f(Reader{ .a = a, .src = text, .st = &st });
    if (st.err) |e| return e;
    return r;
}

import std.core.testing;

// 十进制（d64 … d512；#type_kind 没有单独的一类）
import std.core.time;

test const Session = struct {
    name: []const u8,
    @Skip lock: struct { held: bool = false, owner: ?*const u8 = null } = .{},
    @Skip served: u64 = 7,
    @Skip last: ?*u32,
    tags: []const []const u8 = &.{"x"},
};

test "@json.Skip：不读、不写、结构说明里没有，读进来是默认值；free、copy 不管它；写了它的键是认不得的" {
    const a = testing.allocator();
    var n: u32 = 3;
    var v = try parse(Session, a, "{\"name\":\"甲\",\"tags\":[\"y\"]}");
    defer free(Session, a, v);
    try #expect(v.served == 7 and v.last == null and !v.lock.held and v.name == "甲");
    v.served = 100;
    v.last = &n;
    const text = try to_text(a, v);
    defer mem.free(a, text);
    try #expect(text == "{\"name\":\"甲\",\"tags\":[\"y\"]}");
    const twin = copy(Session, a, v);
    defer free(Session, a, twin);
    try #expect(twin.served == 7 and twin.last == null and twin.tags[0] == "y");
    var arena = mem.Arena.init(a); // 读到一半出错，前面读好的留在区里
    defer arena.deinit();
    var d = Diagnostic{};
    try #expect_error(
        error.unknown_field,
        parse_diag(Session, arena.allocator(), "{\"name\":\"甲\",\"served\":1}", .{ .ignore_unknown = false }, &d)
    );
    try #expect(d.one_of.len == 2 and d.one_of[1] == "tags");
    const shape = try schema(Session, a);
    defer mem.free(a, shape);
    try #expect(!shape.contains("served") and shape.contains("\"tags\""));
}

const Heard = union(enum) {
    text: struct { text: []const u8 },
    done,
    @Other other: Value,

    pub fn json_tag() []const u8 { return "type"; }
};
const Wanted = union(enum) { say: struct { text: []const u8 }, stop, @Other other };
const State = enum { open, closed, @Other unknown };

test "动态的值和类型来回：工具的参数先收下再照名字读；说得出哪个字段不对" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Look = struct { path: []const u8, lines: u32 = 20, at: ?[]const u32 = null };
    const v = try parse(Value, a, "{\"path\":\"甲 \\\"乙\\\"\",\"at\":[1,2]}");
    const x = try from_value(Look, a, v);
    try #expect(x.path == "甲 \"乙\"" and x.lines == 20 and x.at.!.len == 2);
    try #expect((try to_value(a, x)).get("lines").!.number().! == 20);
    var d = Diagnostic{};
    try #expect_error(error.wrong_type, from_value(Look, a, try parse(Value, a, "{\"path\":3}"), .{}, &d));
    try #expect(fmt.alloc_print(a, $"{d}") == "at $.path: expected a string, found a number");
}

test "@json.Other：认不得的事件、状态归它，不是错；原样留着的写回去一字不差；结构说明里没有" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "[{\"type\":\"text\",\"text\":\"a\"},{\"n\":[1,{\"type\":\"x\"}],\"type\":\"later\"},{\"type\":\"done\"}]";
    const all = try parse([]const Heard, a, text);
    try #expect(all.len == 3 and all[0].text.text == "a" and all[2] is .done);
    try #expect(all[1].other.object.len == 2 and try to_text(a, all) == text);
    const asked = try parse([]const Wanted, a, "[\"stop\",\"wait\",{\"draw\":{\"x\":1}},{\"say\":{\"text\":\"b\"}}]");
    try #expect(asked[0] is .stop and asked[1] is .other and asked[2] is .other and asked[3].say.text == "b");
    const states = try parse([]const State, a, "[\"closed\",\"merged\"]");
    try #expect(states[0] == .closed and states[1] == .unknown);
    try #expect((try parse(State, a, "9", .{ .enums = .numbers })) == .unknown);
    for shape in [_][]const u8{ try schema(Heard, a), try schema(Wanted, a), try schema(State, a) } {
        try #expect(!shape.contains("other") and !shape.contains("unknown"));
    }
    try #expect_error(error.missing_field, parse(Heard, a, "{\"n\":1}")); // 连标签都没有的不是“以后多的一种”
}

const Sort = enum {
    /// small first
    asc,
    /// large first
    desc
};
const Branch = struct { name: []const u8, kids: []const Branch = &.{} };
const Figure = union(enum) { circle: struct { r: f32 }, dot };
const Asked = struct {
    /// which "table"
    table: []const u8,
    /// how to sort
    order: Sort = .asc,
    limit: u8 = 50,
    tree: ?*const Branch,
    shape: Figure,
    pos: [3]f32,
    env: collections.HashMap([]const u8, i64),
};

test "schema：结构体的 JSON Schema——文档注释、默认值、必须的、枚举的说明；递归的指回去；严格的不许多" {
    const a = testing.allocator();
    const text = try schema(Asked, a);
    defer mem.free(a, text);
    const has: Fn([]const u8) bool = |x| => text.contains(x);
    try #expect(has("\"table\":{\"type\":\"string\",\"description\":\"which \\\"table\\\"\"}"));
    try #expect(has("\"enum\":[\"asc\",\"desc\"],\"description\":\"how to sort (asc: small first; desc: large first)\",\"default\":\"asc\"}"));
    try #expect(has("\"limit\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":255,\"default\":50}"));
    try #expect(has("\"kids\":{\"type\":\"array\",\"items\":{\"$ref\":\"#/properties/tree\"},\"default\":[]}"));
    try #expect(has("\"oneOf\":[{\"type\":\"object\",\"properties\":{\"circle\":{") and has("{\"const\":\"dot\"}]"));
    try #expect(has("\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}"));
    try #expect(has("\"additionalProperties\":{\"type\":\"integer\"}}"));
    try #expect(text.ends_with(",\"required\":[\"table\",\"shape\",\"pos\",\"env\"]}"));
    var back = mem.Arena.init(a);
    defer back.deinit();
    _ = try parse(Value, back.allocator(), text); // 写出来的是合法的 JSON
    const strict = try schema(Branch, a, .{ .ignore_unknown = false });
    defer mem.free(a, strict);
    try #expect(strict.contains("\"items\":{\"$ref\":\"#\"}") and strict.ends_with("\"additionalProperties\":false}"));
    var d = Diagnostic{};
    try #expect_error(
        error.unknown_field,
        parse_diag(Branch, back.allocator(), "{\"nme\":1}", .{ .ignore_unknown = false }, &d)
    );
    try #expect(d.path() == "$.nme" and d.one_of.len == 2);
}

test "键不是文字的表（日期、整数、枚举）、定长的字：写出去再读回来一样；读不成的说在哪" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Shape = struct {
        code: [3]u8,
        days: collections.HashMap(time.Date, u32),
        by_id: collections.SortedMap(i32, bool),
        how: collections.HashMap(Sort, []const u8),
    };
    const text = "{\"code\":\"a\\\"b\",\"days\":{\"2026-12-30\":2,\"2026-12-31\":7},\"by_id\":{\"-4\":true,\"10\":false},\"how\":{\"asc\":\"x\",\"desc\":\"y\"}}";
    const v = try parse(Shape, a, text);
    try #expect(v.code == "a\"b"
        and v.days.get(.{ .year = 2026, .month = 12, .day = 31 }) == 7
        and v.by_id.get(-4) == true);
    try #expect(try to_text(a, v) == text);
    var d = Diagnostic{};
    try #expect_error(error.invalid_string, parse_diag(Shape, a, "{\"days\":{\"2026-02-30\":1}}", .{}, &d));
    try #expect(d.column == 10 and d.want == "a key that reads as Date");
    try #expect_error(error.invalid_string, parse_diag([3]u8, a, "\"abcd\"", .{}, &d));
    try #expect(d.want == "a string of 3 bytes" and (try parse([3]u8, a, "[1,2,3]"))[2] == 3);
}

test const Tag = struct {
    pub const json_text = true;

    name: []const u8,

    pub fn parse(s: []const u8) !Tag { return if (s == "bad") error.bad else .{ .name = "read" }; }
    pub fn format(self: Tag, w: io.Writer, _: fmt.Spec) !void { return w.print($"<\"{self.name}\">"); }
};

test "没写的字段用默认值，里面的文字也是另存的：放得掉" {
    const a = testing.allocator();
    const Inner = struct { path: []const u8 = "/", tags: []const []const u8 = &.{ "a", "b" } };
    const Config = struct { name: []const u8 = "demo", inner: Inner = .{}, note: ?[]const u8 = "n", n: u32 };
    const c = try parse(Config, a, "{\"n\":3}");
    defer free(Config, a, c);
    try #expect(c.name == "demo" and c.inner.tags.len == 2 and c.inner.tags[1] == "b" and c.note.! == "n");
}

test "SortedMap 是对象、SortedSet 是数组：照键的次序，读进来放得干净" {
    const a = testing.allocator();
    const Prices = struct {
        by_name: collections.SortedMap([]const u8, []const f64),
        sizes: collections.SortedSet(u32)
    };
    const text = "{\"by_name\":{\"fig\":[2.5],\"apple\":[1,1.25],\"fig\":[3]},\"sizes\":[9,3,5,3]}";
    const p = try parse(Prices, a, text);
    defer free(Prices, a, p);
    try #expect(p.by_name.len() == 2 and p.by_name.first().!.key == "apple" and p.sizes.first().! == 3);
    var out: collections.RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    try write(w.writer(), p);
    try #expect(out.items == "{\"by_name\":{\"apple\":[1,1.25],\"fig\":[3]},\"sizes\":[3,5,9]}");
}

test "At：值写在第几行第几列；写出去只写值，schema 是里面的" {
    const a = testing.allocator();
    const Placed = struct {
        name: At([]const u8),
        needs: ?At([]const u8 | []const []const u8) = null,
        n: []const At(u32) = &.{}
    };
    const text =
        \\{ "name": "甲", "needs": "乙",
        \\  "n": [1,
        \\    22] }
    ;
    const j = try parse(Placed, a, text);
    defer free(Placed, a, j);
    try #expect(j.name.value == "甲" and j.name.line == 1 and j.name.column == 11);
    try #expect(j.needs.!.line == 1
        and j.needs.!.column == 25
        and j.n[1].value == 22
        and j.n[1].line == 3
        and j.n[1].column == 5);
    const back = try to_text(a, j);
    defer mem.free(a, back);
    try #expect(back == "{\"name\":\"甲\",\"needs\":\"乙\",\"n\":[1,22]}");
    const s = try schema(At(bool), a);
    defer mem.free(a, s);
    try #expect(s.contains("\"type\":\"boolean\""));
}

test const Twig = struct {
    key: []const u8 = "",
    line: u32 = 0,
    kids: []const Twig = &.{},

    pub fn json_parse(p: *Parser) !Self {
        var kids = collections.List(Twig).init(p.a);
        errdefer kids.deinit();
        switch (p.peek()) {
            '{' => try p.each_member(|key, at| => {
                const x = try p.read(Twig);
                kids.push(.{ ..x, .key, .line = at.line });
            }),
            '[' => try p.each_item(|i| => {
                const x = try p.read(Twig);
                kids.push(.{ ..x, .key = fmt.alloc_print(p.a, $"[{i}]") });
            }),
            else => _ = try p.read(Value),
        }
        return .{ .kids = kids.to_owned_slice() };
    }
};

test "自己走对象和数组：each_member、each_item，出错的路径照样有" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const t = try parse(Twig, a, "{\"a\": 1,\n \"b\": [{\n\"c\": {}}, 2]}");
    try #expect(t.kids.len == 2 and t.kids[1].key == "b" and t.kids[1].line == 2 and t.kids[1].kids.len == 2);
    try #expect(t.kids[1].kids[0].kids[0].key == "c" and t.kids[1].kids[0].kids[0].line == 3);
    var d = Diagnostic{};
    try #expect_error(error.syntax, parse_diag(Twig, a, "{\"a\": [1, {\"b\": ]}", .{}, &d));
    try #expect(d.path() == "$.a[1].b");
}

test const Nested = struct {
    kind: []const u8,
    items: ?*const Nested = null,
    parts: collections.ArrayHashMap([]const u8, Nested) = .{}
};

test "自己套自己的：指针字段、表里又是自己；放得干净" {
    const a = testing.allocator();
    const s = try parse(
        Nested, a, "{\"kind\":\"array\",\"items\":{\"kind\":\"object\",\"parts\":{\"x\":{\"kind\":\"int\"}}}}"
    );
    defer free(Nested, a, s);
    try #expect(s.items.!.parts.get("x").!.kind == "int" and s.items.!.items == null);
    var arena = mem.Arena.init(a); // 出错时读到一半的不收回
    defer arena.deinit();
    try #expect_error(error.missing_field, parse(Nested, arena.allocator(), "{\"kind\":\"array\",\"items\":{}}"));
}

test "值后面还有东西是错的，是一个 0 字节也一样" {
    const a = testing.allocator();
    for text in [_][]const u8{ "8\x00", "8\x00 x", "[]\x00", "1 2", "\x00" } {
        if (parse(Value, a, text)) |v| { free(Value, a, v); return error.accepted; } else |_| {}
    }
    try #expect_error(error.syntax, parse(u32, a, "8\x00\n/"));
}

test "indent：注释、空行留着，数照原样；再排一遍不变" {
    const a = testing.allocator();
    const text =
        \\// 头上的
        \\{"a":1.50, // 行末的：有逗号, 有冒号
        \\  /* 一段 */ "b":[ {"c":"x // 不是注释"},2 ],
        \\
        \\
        \\    // 自己一行
        \\  "d":{}, "e" : [1,
        \\2], "f": [ /* 空的 */ ], "g":[],
        \\}
    ;
    const want =
        \\// 头上的
        \\{
        \\  "a": 1.50, // 行末的：有逗号, 有冒号
        \\  /* 一段 */ "b": [
        \\    {
        \\      "c": "x // 不是注释"
        \\    },
        \\    2
        \\  ],
        \\
        \\  // 自己一行
        \\  "d": {},
        \\  "e": [1, 2],
        \\  "f": [ /* 空的 */
        \\  ],
        \\  "g": [],
        \\}
    ;
    var out = collections.List(u8).init(a);
    defer out.deinit();
    try indent(out.writer(), text, 2);
    try #expect(out.items == want);
    var again = collections.List(u8).init(a);
    defer again.deinit();
    try indent(again.writer(), out.items, 2);
    try #expect(again.items == want);
}

test "indent：再排一遍不变的几个难处（随机测试撞出来的）" {
    const a = testing.allocator();
    for text in [_][]const u8{
        "\n\n/*+c*/0", "[222,9,90,2222222220,2222222222220,2222222222222222220,222122220,222220,222122220,22219.900]",
        "{\"a\": // x\n 1 /* y */ , /* z */\n\"b\":2}"
    } {
        var one = collections.List(u8).init(a);
        defer one.deinit();
        try indent(one.writer(), text, 2);
        var two = collections.List(u8).init(a);
        defer two.deinit();
        try indent(two.writer(), one.items, 2);
        try #expect(one.items == two.items);
    }
}

fuzz "indent：排了意思不变、再排不变" |bytes| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const v = parse(Value, a, bytes, .{ .jsonc = true }) catch return;
    var out = collections.List(u8).init(a);
    try indent(out.writer(), bytes, 2);
    try #expect(try parse(Value, a, out.items, .{ .jsonc = true }) == v);
    var again = collections.List(u8).init(a);
    try indent(again.writer(), out.items, 2);
    try #expect(again.items == out.items);
}

test "大得装不下的数：读进来是无穷，写出去是错误（别人读不了），印给人看是 inf" {
    const a = testing.allocator();
    const v = try parse(Value, a, "[1e999]");
    defer free(Value, a, v);
    try #expect_error(error.invalid_number, to_text(a, v));
    try #expect_error(error.invalid_number, to_text(a, v.array[0].number()));
    var buf: [16]u8 = undefined;
    try #expect(try fmt.buf_print(&buf, $"{v}") == "[inf]");
}

test "HashMap 是对象、Set 是数组：读进来放得干净，写出去照键排好；重复的键取最后一个" {
    const a = testing.allocator();
    const Limits = struct { limits: collections.HashMap([]const u8, []const u32), tags: collections.Set([]const u8) };
    const text = "{\"limits\":{\"memory\":[1,2],\"cpu\":[4],\"cpu\":[5]},\"tags\":[\"b\",\"a\",\"b\"]}";
    const v = try parse(Limits, a, text);
    defer free(Limits, a, v);
    try #expect(v.limits.len() == 2 and v.limits.get("cpu").![0] == 5 and v.tags.contains("a"));
    var out: collections.RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    try write(w.writer(), v);
    try #expect(out.items == "{\"limits\":{\"cpu\":[5],\"memory\":[1,2]},\"tags\":[\"a\",\"b\"]}");
    // 比一页多的也照次序
    var many: collections.HashMap([]const u8, u32) = .{};
    defer many.deinit(a);
    var names: [300][3]u8 = undefined;
    for *n, i in &names, [0 as u32 ..) {
        n.* = .{ '0' + (i / 100) as u8, '0' + (i / 10 % 10) as u8, '0' + (i % 10) as u8 };
        many.put(a, n, i);
    }
    out.clear();
    try write(w.writer(), many);
    const back = try parse(Value, a, out.items);
    defer free(Value, a, back);
    try #expect(back.object.len == 300);
    for m, i in back.object, [0..) { try #expect(m.value.integer == i as i64); }
}

test "ArrayHashMap 是对象，先后照原样：读进来再写出去一样，重复的键换值不挪位置" {
    const a = testing.allocator();
    const Steps = struct {
        env: collections.ArrayHashMap([]const u8, u32),
        more: ?collections.ArrayHashMap(u8, bool) = null
    };
    const v = try parse(Steps, a, "{\"env\":{\"z\":1,\"a\":2,\"m\":3,\"z\":4},\"more\":{\"9\":true,\"1\":false}}");
    defer free(Steps, a, v);
    var out: collections.RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    try write(w.writer(), v);
    try #expect(out.items == "{\"env\":{\"z\":4,\"a\":2,\"m\":3},\"more\":{\"9\":true,\"1\":false}}");
}

test "在 JSON 里是字符串的类型：日期、时间读得回写得出；自己的类型写 json_text，里面的引号转义；不对的说在哪" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Doc = struct { due: ?time.Date = null, at: time.DateTime, tag: ?Tag = null };
    const text = "{\"due\":\"2026-12-31\",\"at\":\"2026-12-26T09:30:00+08:00\",\"tag\":\"x\"}";
    const doc = try parse(Doc, a, text, .{});
    try #expect(doc.due.!.day == 31 and doc.at.hour == 9 and doc.at.offset == 28800 and doc.tag.!.name == "read");
    const out = try pretty(a, Doc{ .due = doc.due, .at = doc.at, .tag = .{ .name = "q" } }, 0);
    try #expect(out.contains("\"2026-12-31\"")
        and out.contains("\"2026-12-26T09:30:00+08:00\"")
        and out.contains("<\\\"q\\\">"));
    var d: Diagnostic = .{};
    if (parse_diag(Doc, a, "{\"at\":\"tomorrow\"}", .{}, &d)) |_| #panic("parsed")
    else |e| try #expect(e == error.invalid_string);
    try #expect(d.path() == "$.at");
}

test "json.parse：十进制按数的文本原样读（不经过二进制浮点）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const Price = struct { amount: d64, total: ?d128 };
    const p = try parse(Price, arena.allocator(), "{\"amount\": 0.10, \"total\": 12345678901234567.89}", .{});
    try #expect(p.amount == 0.1 and p.total.! == 12345678901234567.89);
    const s = try parse(Price, arena.allocator(), "{\"amount\": \"-12.50\", \"total\": null}"); // 写成文字的也收
    try #expect(s.amount == -12.5 and s.total == null);
    if (parse(Price, arena.allocator(), "{\"amount\": \"x\"}", .{})) |_| try #expect(false) else |_| {}
    const back = try to_text(arena.allocator(), .{ .amount = s.amount, .on = true });
    try #expect(back == "{\"amount\":-12.50,\"on\":true}");
    try #expect_error(
        error.invalid_number,
        to_text(arena.allocator(), .{ .x = #bit_cast(f64, 0x7ff8_0000_0000_0000 as u64) })
    );
}

test "json.read：按形状读，结果类型由 lambda 推" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = "{\"id\": 7, \"name\": \"ada\", \"score\": 2.5, \"ok\": true, \"addr\": {\"city\": \"Oslo\"}, \"tags\": [\"x\", \"y\"], \"extra\": [1, 2, 3], \"age\": null}";
    const u = try read(a, text, |j| => .{
        .id = j.i64("id"),
        .name = j.str("name"),
        .score = j.f64("score"),
        .ok = j.boolean("ok"),
        .city = j.obj("addr").str("city"),
        .tags = j.list("tags", |t| => t.string()),
        .age = j.maybe_i64("age"),
        .nick = j.maybe_str("nick"),
        .small = j.int("id", u8),
    });
    try #expect(u.id == 7 and u.name == "ada" and u.score == 2.5 and u.ok and u.city == "Oslo");
    try #expect(u.tags.len == 2 and u.tags[1] == "y" and u.age == null and u.nick == null and u.small == 7);
}

test "json.read：对象数组、错误" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try read(a, "[{\"n\": 1}, {\"n\": 2, \"z\": 0}]", |j| => j.each(|r| => r.i64("n") * 10));
    try #expect(rows.len == 2 and rows[0] == 10 and rows[1] == 20);
    const failed = read(a, "{\"id\": \"no\"}", |j| => .{ .id = j.i64("id") });
    try #expect(read_failed(failed));
    const missing = read(a, "{}", |j| => .{ .id = j.i64("id") });
    try #expect(read_failed(missing));
    const big = read(a, "{\"id\": 300}", |j| => .{ .id = j.int("id", u8) });
    try #expect(read_failed(big));
}

fn read_failed(r: $R) bool {
    _ = r catch return true;
    return false;
}

test "json.indent / json.pretty：成员各占一行、冒号后一个空格，空的不拆开、一串数在一行里，字符串里的括号逗号不动，原来的空白先去掉" {
    const a = testing.allocator();
    const v = Value{ .object = &.{
        .{ .key = "name", .value = .{ .string = "a,b{c}\\\"[" } },
        .{ .key = "tags", .value = .{ .array = &.{ .{ .integer = 1 }, .{ .boolean = true }, .nil } } },
        .{ .key = "empty", .value = .{ .object = &.{} } },
        .{ .key = "none", .value = .{ .array = &.{} } },
    } };
    const text = try pretty(a, v, 2);
    defer mem.free(a, text);
    try #expect(text ==
        \\{
        \\  "name": "a,b{c}\\\"[",
        \\  "tags": [
        \\    1,
        \\    true,
        \\    null
        \\  ],
        \\  "empty": {},
        \\  "none": []
        \\}
    );
    var out: collections.RawList(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    try indent(w.writer(), "{ \"a\" :\n [ 1 ,2 ] , \"b\":{ } }", 4);
    try #expect(out.items == "{\n    \"a\": [1, 2],\n    \"b\": {}\n}");
}

@flags
test const Style = enum(u8) { bold, italic, underline };

test const Marked = struct { at: #Vector(3, f32), style: Style = .{} };

test "向量是数组、位标志是成员名的数组：写得出、读得回；个数、名字不对的说在哪" {
    const a = testing.allocator();
    const text = try pretty(a, Marked{ .at = .{ 1, 2.5, -3 }, .style = .{ .bold, .underline } }, 0);
    defer mem.free(a, text);
    var d = Diagnostic{};
    const v = try parse(Marked, a, text);
    try #expect(v.at.x == 1 and v.at.y == 2.5 and v.at.z == -3 and v.style == Style{ .bold, .underline });
    const e = try parse(Marked, a, "{\"at\": [0, 0, 1]}");
    try #expect(e.at.z == 1 and e.style == Style{});
    try #expect_error(error.syntax, parse_diag(Marked, a, "{\"at\": [0, 0]}", .{}, &d));
    try #expect_error(error.wrong_type, parse(Marked, a, "{\"at\": [0, 0, 1], \"style\": [\"bald\"]}"));
}

test const Job = struct { run: []const []const u8 = &.{}, kind: enum { fast, slow } = .fast, n: u8 = 0 };

test "出错时说要的是什么、写的是什么；类型不对和语法不对分得开" {
    const a = testing.allocator();
    const rows = [_].{ []const u8, anyerror, []const u8 }{
        .{ "{\"run\": \"cc\"}", error.wrong_type, "at $.run (line 1, column 9): expected an array, found a string" },
        .{ "{\"run\": [ }", error.syntax, "at $.run[0] (line 1, column 11): expected a string" },
        .{ "{\"n\": \"3\"}", error.wrong_type, "at $.n (line 1, column 7): expected a number, found a string" },
        .{ "[]", error.wrong_type, "at $ (line 1, column 1): expected an object, found an array" },
        .{
            "{\"kind\": \"quick\"}", error.wrong_type,
            "at $.kind (line 1, column 17): expected one of fast, slow, found another name"
        },
    };
    for r in rows {
        var d = Diagnostic{};
        if (parse_diag(Job, a, r.0, .{}, &d)) |_| return error.no_error else |e| try #expect(e == r.1);
        const said = fmt.alloc_print(a, $"{&d}");
        defer mem.free(a, said);
        try #expect(said == r.2);
    }
}

test const Spot = struct {
    name: []const u8,
    at: #Vector(3, f32) = .{ 0, 0, 0 },
    tags: []const []const u8 = &.{"a"},
    size: f32 = 1
};

test "omit_default：和默认值一样的字段不写（没有默认值的照写），读回来一样" {
    const a = testing.allocator();
    const text = try pretty(
        a,
        [_]Spot{ .{ .name = "x" }, .{ .name = "", .at = .{ 0, 2, 0 }, .tags = &.{ "a", "b" } } },
        2,
        .{ .omit_default = true }
    );
    defer mem.free(a, text);
    try #expect(text ==
        \\[
        \\  {
        \\    "name": "x"
        \\  },
        \\  {
        \\    "name": "",
        \\    "at": [0, 2, 0],
        \\    "tags": [
        \\      "a",
        \\      "b"
        \\    ]
        \\  }
        \\]
    );
}

test const Cart = struct { name: []const u8, items: collections.List(Spot), marks: collections.RawList(u32) = .{} };

test "List、RawList 是数组：写得出、读得回，嵌着也行；空的是 []" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const got = try parse(
        Cart,
        arena.allocator(),
        "{\"name\":\"x\",\"items\":[{\"name\":\"a\"},{\"name\":\"b\",\"size\":3}],\"marks\":[7,8,9]}",
        .{}
    );
    try #expect(got.items.len() == 2 and got.items.items[1].size == 3 and got.marks.items[2] == 9);
    const text = try pretty(arena.allocator(), got, 0, .{ .omit_default = true });
    try #expect(text.contains("\"items\": [") and text.contains("\"marks\": [7, 8, 9]"));
    var one = try parse(collections.List(u32), a, "[1, 2, 3]", .{});
    defer one.deinit();
    one.push(4);
    try #expect(one.items.eql(&.{ 1, 2, 3, 4 }));
    try #expect(try pretty(arena.allocator(), collections.RawList(u8){}, 0) == "\"\"");
}

test const Dot = struct { at: .{ i32, f64 }, name: []const u8 = "" };

test "元组是数组：写得出、读得回、放得掉，嵌着也行；个数、类型不对的说在哪；JSON Schema 说一个个是什么" {
    const a = testing.allocator();
    const text = try to_text(a, .{ 1 as i32, "two", .{ .deep = .{.{ .x = true }} } });
    defer mem.free(a, text);
    try #expect(text == "[1,\"two\",{\"deep\":[{\"x\":true}]}]");
    const d = try parse(Dot, a, "{\"at\": [3, 4.5], \"name\": \"m\"}");
    defer free(Dot, a, d);
    try #expect(d.at.0 == 3 and d.at.1 == 4.5 and d.name == "m");
    const pairs = try parse([].{ []const u8, u8 }, a, "[[\"a\", 1], [\"b\", 2]]");
    defer free([].{ []const u8, u8 }, a, pairs);
    try #expect(pairs.len == 2 and pairs[1].0 == "b" and pairs[1].1 == 2);
    for bad in [_][2][]const u8{ .{ "[1]", "$" }, .{ "[1,2,3]", "$" }, .{ "[1,\"x\"]", "$[1]" }, .{ "{}", "$" } } {
        var why: Diagnostic = .{};
        try #expect(if (parse_diag(.{ i32, f64 }, a, bad[0], .{}, &why)) |_| false else |_| true);
        var said: [200]u8 = undefined;
        try #expect((try fmt.buf_print(&said, $"{&why}")).contains(bad[1]));
    }
    const shape = try schema(Dot, a);
    defer mem.free(a, shape);
    try #expect(shape.contains("\"prefixItems\":[{\"type\":\"integer\"},{\"type\":\"number\"}],\"items\":false,\"minItems\":2"));
}

test "动态的值：顺着路径往里走，数不分整数小数" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const v = try parse(
        Value, arena.allocator(), "{\"items\":[{\"sku\":\"x\"},{\"sku\":\"y\",\"n\":2}],\"rate\":0.5,\"a.b\":1}"
    );
    try #expect(v.at("items.1.sku").!.string == "y"
        and v.at("items.1.n").!.number() == 2
        and v.at("rate").!.number() == 0.5);
    for none in [_][]const u8{ "items.2", "items.x", "items.0.n", "rate.x", "a.b", "" } {
        try #expect(v.at(none) == null);
    }
    try #expect(v.get("a.b").!.number() == 1 and v.number() == null);
}

test "动态的值：比内容（数照大小、对象不管先后）、直接印；换掉、去掉一处给出新的，原来的不变" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const read_it: Fn([]const u8) Value = |s| => parse(Value, a, s) catch .nil;
    const v = read_it("{\"name\": \"a\", \"size\": {\"w\": 1, \"h\": 2}, \"tags\": [\"x\", \"y\"]}");
    try #expect(v == read_it("{\"tags\": [\"x\", \"y\"], \"size\": {\"h\": 2.0, \"w\": 1}, \"name\": \"a\"}"));
    for other in [_][]const u8{
        "{}", "null", "{\"name\": \"a\", \"size\": {\"w\": 1, \"h\": 3}, \"tags\": [\"x\", \"y\"]}",
        "{\"name\": \"a\", \"size\": {\"w\": 1, \"h\": 2}, \"tags\": [\"y\", \"x\"]}",
        "{\"name\": \"a\", \"size\": {\"w\": 1, \"h\": 2}, \"tags\": [\"x\", \"y\"], \"more\": null}"
    } { try #expect(v != read_it(other) and read_it(other) != v); }
    try #expect(Value{ .integer = 9007199254740993 } != Value{ .integer = 9007199254740992 });
    try #expect(v.get("name").!.text().! == "a" and v.get("size").!.text() == null);

    const wide = try v.with_at(a, "size.w", .{ .integer = 800 });
    try #expect(fmt.alloc_print(
        a, $"{wide}"
    ) == "{\"name\":\"a\",\"size\":{\"w\":800,\"h\":2},\"tags\":[\"x\",\"y\"]}");
    try #expect(v.at("size.w").!.number().! == 1); // 原来的不变
    const more = try (try v.with_at(a, "tags.2", .{ .string = "z" })).with_at(a, "new.deep", .{ .boolean = true });
    try #expect(more.at("tags.2").!.text().! == "z" and more.at("new.deep").! is .boolean b and b);
    try #expect_error(error.no_such_path, v.with_at(a, "tags.5", .nil));
    try #expect_error(error.no_such_path, v.with_at(a, "name.x", .nil));
    const less = v.without_at(a, "tags.0").without_at(a, "size.h").without(a, "name").without_at(a, "no.such");
    try #expect(less == read_it("{\"size\": {\"w\": 1}, \"tags\": [\"y\"]}"));
    const nothing: Value = .nil;
    try #expect(nothing.with(a, "k", .{ .integer = 1 }) == read_it("{\"k\": 1}"));
}

test "从一段文字读的类型：parse 给 !T、?T 的都行" {
    const Port = struct {
        pub const json_text = true;
        n: u16,
        pub fn parse(text: []const u8) ?Self { return .{ .n = (fmt.parse_int(u16, text) catch return null) }; }
    };
    const a = testing.allocator();
    try #expect((try parse(Port, a, "\"80\"")).n == 80);
    try #expect_error(error.invalid_string, parse(Port, a, "\"x\""));
}

test "写着一段文字、类型有 parse 却没说 json_text：报错里说怎么写" {
    const Every = struct {
        n: u32,
        pub fn parse(text: []const u8) !Self { return .{ .n = try fmt.parse_int(u32, text, 10) }; }
    };
    const When = union(enum) {
        every: Every,
        never,
        pub fn parse(text: []const u8) !Self { return .{ .every = try .parse(text) }; }
    };
    var d: Diagnostic = undefined;
    const a = testing.allocator();
    try #expect_error(error.wrong_type, parse_diag(struct { x: Every }, a, "{\"x\": \"3\"}", .{}, &d));
    try #expect(d.hint.contains("json_text = true"));
    try #expect_error(error.wrong_type, parse_diag(When, a, "\"3\"", .{}, &d));
    try #expect(d.hint.contains("When.parse"));
    try #expect((try parse(When, a, "\"never\"", .{})) == .never);
}

test "写字符串：一段一段地看和一个字节一个字节看的一样；读回来是换掉坏字节的那份" {
    const a = testing.allocator();
    const some = [_][]const u8{
        "a", "plain words ", "\"", "\\", "\n", "\x01", "\x7f", "汉", "😀", "\xff", "\xe6\xb1",
        "0123456789abcdef0123456789abcdef"
    };
    var seed: u64 = 3;
    for _ in [0..3000) {
        var raw: collections.RawList(u8) = .{};
        defer raw.deinit(a);
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const n = (seed >> 40) % 12;
        for _ in [0..n) {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            raw.append_slice(a, some[((seed >> 33) % some.len) as usize]);
        }
        var want: collections.RawList(u8) = .{};
        defer want.deinit(a);
        want.push(a, '"');
        var it = chars(raw.items);
        while (it.next()) |c| {
            switch (c) {
                '"' => want.append_slice(a, "\\\""),
                '\\' => want.append_slice(a, "\\\\"),
                '\n' => want.append_slice(a, "\\n"),
                1 => want.append_slice(a, "\\u0001"), else => utf8(a, &want, c)
            }
        }
        want.push(a, '"');
        const got = try to_text(a, raw.items as []const u8);
        defer mem.free(a, got);
        try #expect(got == want.items);
    }
}
