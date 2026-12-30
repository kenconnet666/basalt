//*
C 的语法树，clang 解析好的（隐式转换、运算的种类都写着，比 libclang 的游标全）。两种来处，读进来一样：
进程内的 clang 写的紧凑的一段字节（native/ast.cpp，格式两边对着改；整个 Lua 十几 MB、不到两秒）；
没有进程内 clang 的平台（macOS）读 clang -Xclang -ast-dump=json 吐的文字（同一份 787 MB、一分多钟）。
*//
import std.core.fmt;
import std.core.io;
import std.core.json;
import std.core.mem;
import std.core.collections.{RawList};

/// 类型在 C 里怎么写；real：去掉 typedef 以后的样子，一样时是空的
pub const Qual = struct { text: []const u8 = "", real: []const u8 = "" };

/// 源文件里的一处；offset 是 null：没有位置（编译器自己加的）。宏里来的说的是宏用在哪
pub const Spot = struct {
    file: []const u8 = "", offset: ?u32 = null, line: u32 = 0, col: u32 = 0, macro: ?*const Macro = null
};

/// 这几个字在宏的定义里哪一处；宏的名字多长；写在宏的参数里的；从头到尾都是这一个宏给的
pub const Macro = struct { file: []const u8, offset: u32, name_len: u32, is_arg: bool, whole: bool };

/// 提到的一个声明
pub const Named = struct { id: []const u8 = "", kind: []const u8 = "", name: []const u8 = "", type: Qual = .{} };

pub const Node = struct {
    kind: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    type: Qual = .{},
    loc: Spot = .{}, // 声明的名字在哪
    begin: Spot = .{},
    value: []const u8 = "", // 数、字符串照写的样子；offsetof 括号里的
    code: u64 = 0, // 'a'
    word: []const u8 = "", // 运算符、转换的种类；声明的是 static、extern；struct、union
    other: ?*const Qual = null, // 复合赋值算的时候是什么类型；sizeof (T) 的 T
    decl: ?*const Named = null, // 提到的变量、函数、类型；联合初始化的是哪个字段
    label: []const u8 = "", // 标号、取的字段：声明的编号
    inner: []Node = &.{},
    filler: bool = false, // 数组的初值没写全：inner 的头一个是没写的那些的值，后面是写了的
    is_postfix: bool = false, is_arrow: bool = false, is_complete: bool = false, is_bitfield: bool = false,
    is_variadic: bool = false, is_implicit: bool = false, has_else: bool = false, selected: bool = false,
    is_thread: bool = false,

    pub fn first(self: *const Node) *Node { return &self.inner[0]; }

    pub fn is(self: *const Node, kind: []const u8) bool { return self.kind == kind; }

    /// 在第几行：宏里来的是宏用在哪一行
    pub fn line(self: *const Node) u32 { return if (self.begin.line != 0) self.begin.line else self.loc.line; }

    /// 初值列表里写了的那些
    pub fn given(self: *const Node) []Node { return if (self.filler) self.inner[1..] else self.inner; }
};

pub fn read(@arena a: mem.Allocator, bytes: []const u8) !Node {
    if (!bytes.starts_with(magic)) return read_json(a, bytes);
    var r = Packed{ .a, .in = .init(bytes[magic.len..]) };
    const words = mem.alloc(a, []const u8, try r.number());
    for *w in words { w.* = try r.in.take(try r.number()); }
    r.words = words;
    var out: RawList(Node) = .{};
    _ = try r.node(&out);
    return if (out.items.len == 1) out.items[0] else error.bad_tree;
}

// ---------------------------------------------------------------- 紧凑的

const magic = "BAST1";

@flags
const Has = enum(u32) {
    id, name, type, loc, begin, value, code, word, other, decl, label,
    postfix, arrow, complete, bitfield, variadic, implicit, has_else, selected, filler, thread
};

const Packed = struct {
    @arena a: mem.Allocator,
    in: io.BytesReader,
    words: []const []const u8 = &.{},
    file: []const u8 = "", // 上一处位置的

    fn number(self: *Packed) !usize { return try self.in.uleb() as usize; }

    fn text(self: *Packed) ![]const u8 {
        const i = try self.number();
        return if (i < self.words.len) self.words[i] else error.bad_tree;
    }

    fn qual(self: *Packed) !Qual { return .{ .text = try self.text(), .real = try self.text() }; }

    fn spot(self: *Packed) !Spot {
        const how = try self.number();
        if (how == 0) return .{};
        if (how & 4 == 0) self.file = try self.text();
        var s = Spot{ .file = self.file };
        s.line = #trunc(u32, try self.number());
        s.col = #trunc(u32, try self.number());
        s.offset = #trunc(u32, try self.number());
        if (how & 2 == 0) return s;
        const name_len = #trunc(u32, try self.number());
        const m = mem.create(self.a, Macro);
        m.* = .{
            .file = try self.text(),
            .offset = #trunc(u32, try self.number()),
            .name_len,
            .is_arg = false,
            .whole = false
        };
        const which = try self.number();
        m.is_arg = which & 1 != 0;
        m.whole = which & 2 != 0;
        s.macro = m;
        return s;
    }

    // 一个节点和它的孩子，接在 out 后面；给它是不是“没写的那些的值”
    fn node(self: *Packed, out: *RawList(Node)) !bool {
        const kind = try self.number();
        if (kind == 0 or kind > self.words.len) return error.bad_tree;
        const has = #trunc(u32, try self.number()) as Has;
        var n = Node{
            .kind = self.words[kind - 1],
            .is_postfix = has.postfix, .is_arrow = has.arrow, .is_complete = has.complete, .is_bitfield = has.bitfield,
            .is_variadic = has.variadic, .is_implicit = has.implicit, .has_else = has.has_else,
            .selected = has.selected,
            .is_thread = has.thread
        };
        if (has.id) n.id = try self.text();
        if (has.name) n.name = try self.text();
        if (has.type) n.type = try self.qual();
        if (has.loc) n.loc = try self.spot();
        if (has.begin) n.begin = try self.spot();
        if (has.value) n.value = try self.text();
        if (has.code) n.code = try self.in.uleb();
        if (has.word) n.word = try self.text();
        if (has.other) n.other = self.kept(try self.qual());
        if (has.decl) n.decl = self.kept(
            Named{ .id = try self.text(), .kind = try self.text(), .name = try self.text(), .type = try self.qual() }
        );
        if (has.label) n.label = try self.text();
        var inner: RawList(Node) = .{};
        while (self.in.peek() != 0) {
            const is = try self.node(&inner);
            if (inner.items.len == 1) n.filler = is;
        }
        _ = try self.in.byte();
        n.inner = inner.items;
        out.push(self.a, n);
        return has.filler;
    }

    fn kept(self: *Packed, x: $T) *const T {
        const p = mem.create(self.a, T);
        p.* = x;
        return p;
    }
};

// ---------------------------------------------------------------- JSON 的：照它的键名读进来，再换成上面的样子

@allow(.naming)
const JsonQual = struct { qualType: []const u8 = "", desugaredQualType: []const u8 = "" };
@allow(.naming)
const JsonBare = struct {
    offset: ?u32 = null, file: []const u8 = "", line: u32 = 0, col: u32 = 0, tokLen: u32 = 0,
    isMacroArgExpansion: bool = false
};
@allow(.naming)
const JsonSpot = struct {
    offset: ?u32 = null, file: []const u8 = "", line: u32 = 0, col: u32 = 0, tokLen: u32 = 0,
    spellingLoc: ?JsonBare = null, expansionLoc: ?JsonBare = null // 宏里来的：字写在哪、宏用在哪
};
const JsonRange = struct { begin: JsonSpot = .{}, end: JsonSpot = .{} };
const JsonNamed = struct { id: []const u8 = "", kind: []const u8 = "", name: []const u8 = "", type: JsonQual = .{} };
@allow(.naming)
const JsonNode = struct {
    id: []const u8 = "", kind: []const u8 = "", name: []const u8 = "",
    loc: JsonSpot = .{}, range: JsonRange = .{}, type: JsonQual = .{},
    value: json.Value = .nil,
    inner: []JsonNode = &.{},
    array_filler: []JsonNode = &.{},
    opcode: []const u8 = "", castKind: []const u8 = "", isPostfix: bool = false, isArrow: bool = false,
    computeLHSType: ?JsonQual = null, argType: ?JsonQual = null,
    referencedDecl: ?JsonNamed = null, decl: ?JsonNamed = null, field: ?JsonNamed = null,
    referencedMemberDecl: []const u8 = "", targetLabelDeclId: []const u8 = "", declId: []const u8 = "",
    tagUsed: []const u8 = "", completeDefinition: bool = false, isBitfield: bool = false,
    tls: []const u8 = "", storageClass: []const u8 = "", variadic: bool = false, isImplicit: bool = false,
    hasElse: bool = false, selected: bool = false
};

fn read_json(@arena a: mem.Allocator, text: []const u8) !Node {
    // -ast-dump-filter 吐的是一个接一个的声明：包成一个
    const many = text.trim_start().index_of("\n}\n{") != null;
    const whole = if (many) fmt.alloc_print(a, $"{{\"inner\":[{text.replace(a, "\n}\n{", "\n},\n{")}]}}") else text;
    const root = try json.parse(JsonNode, a, whole, .{});
    var s = Slim{ .a };
    return s.node(&root);
}

// 位置是省着写的：文件、行和上一个一样就不写，照打印的先后走一遍补上
const Slim = struct {
    @arena a: mem.Allocator,
    file: []const u8 = "",
    line: u32 = 0,

    fn node(self: *Slim, j: *const JsonNode) Node {
        const loc = self.spot(&j.loc, null);
        const begin = self.spot(&j.range.begin, &j.range.end);
        const kids = if (j.array_filler.len != 0) j.array_filler else j.inner;
        const inner = mem.alloc(self.a, Node, kids.len);
        for *to, *k in inner, kids { to.* = self.node(k); }
        return .{
            .kind = j.kind, .id = j.id, .name = j.name, .type = qual(&j.type), .loc, .begin,
            .value = if (j.value is .string x) x else "",
            .code = if (j.value is .integer x) x as u64 else 0,
            .word = pick(&.{ j.opcode, j.castKind, j.storageClass, j.tagUsed }),
            .other = if (j.computeLHSType) |*q| self.kept(qual(q))
                else if (j.argType) |*q| self.kept(qual(q))
                else null,
            .decl = if (j.referencedDecl) |*d| self.named(d) else if (j.decl) |*d| self.named(d)
                else if (j.field) |*d| self.named(d)
                else null,
            .label = pick(&.{ j.declId, j.targetLabelDeclId, j.referencedMemberDecl }),
            .inner, .filler = j.array_filler.len != 0, .is_postfix = j.isPostfix, .is_arrow = j.isArrow,
            .is_complete = j.completeDefinition, .is_bitfield = j.isBitfield, .is_variadic = j.variadic,
            .is_implicit = j.isImplicit, .has_else = j.hasElse, .selected = j.selected, .is_thread = j.tls.len != 0
        };
    }

    fn named(self: *Slim, d: *const JsonNamed) *const Named {
        return self.kept(Named{ .id = d.id, .kind = d.kind, .name = d.name, .type = qual(&d.type) });
    }

    // end：从头到尾是不是一个宏给的，要看末尾用的是不是同一处
    fn spot(self: *Slim, s: *const JsonSpot, end: ?*const JsonSpot) Spot {
        const x = s.expansionLoc ?? {
            const at = self.bare(&.{ .offset = s.offset, .file = s.file, .line = s.line, .col = s.col });
            if (end) |e| _ = self.spot(e, null);
            return at;
        };
        const text = if (s.spellingLoc) |*t| self.bare(t) else Spot{};
        var at = self.bare(&x);
        var last: ?u32 = null;
        if (end) |e| {
            const z = self.spot(e, null);
            if (z.macro != null and z.file == at.file) last = z.offset;
        }
        at.macro = self.kept(Macro{
            .file = text.file, .offset = text.offset ?? 0, .name_len = x.tokLen, .is_arg = x.isMacroArgExpansion,
            .whole = last != null and last == at.offset
        });
        return at;
    }

    fn bare(self: *Slim, x: *const JsonBare) Spot {
        if (x.offset == null) return .{};
        if (x.file.len != 0) self.file = x.file;
        if (x.line != 0) self.line = x.line;
        return .{ .file = self.file, .offset = x.offset, .line = self.line, .col = x.col };
    }

    fn kept(self: *Slim, x: $T) *const T {
        const p = mem.create(self.a, T);
        p.* = x;
        return p;
    }
};

fn qual(q: *const JsonQual) Qual { return .{ .text = q.qualType, .real = q.desugaredQualType }; }

fn pick(xs: []const []const u8) []const u8 {
    for x in xs { if (x.len != 0) return x; }
    return "";
}
