//*
clang 的语法树：clang -Xclang -ast-dump=json 吐的（隐式转换、运算的种类都写着，比 libclang 的游标全），照它的键名读进来。
位置是省着写的：文件、行和上一个一样就不写，读完照打印的先后走一遍补上。
*//
import std.core.json;
import std.core.mem;

@allow(.naming) // 照 clang 的键名
pub const Qual = struct { qualType: []const u8 = "", desugaredQualType: []const u8 = "" };

/// 源文件里的一处；offset 是 null：没有位置（编译器自己加的）
@allow(.naming)
pub const Spot = struct {
    offset: ?u32 = null, file: []const u8 = "", line: u32 = 0, col: u32 = 0, tokLen: u32 = 0,
    spellingLoc: ?Bare = null, expansionLoc: ?Bare = null // 宏里来的：字写在哪、宏用在哪
};
@allow(.naming)
pub const Bare = struct {
    offset: ?u32 = null, file: []const u8 = "", line: u32 = 0, col: u32 = 0, tokLen: u32 = 0,
    isMacroArgExpansion: bool = false,
};
pub const Extent = struct { begin: Spot = .{}, end: Spot = .{} };

/// 提到的一个声明
pub const Named = struct { id: []const u8 = "", kind: []const u8 = "", name: []const u8 = "", type: Qual = .{} };

@allow(.naming)
pub const Node = struct {
    id: []const u8 = "", kind: []const u8 = "", name: []const u8 = "",
    loc: Spot = .{}, range: Extent = .{}, type: Qual = .{},
    value: json.Value = .nil,
    inner: []Node = &.{},
    array_filler: []Node = &.{}, // 头一个是没写的那些的值，后面是写了的
    opcode: []const u8 = "", castKind: []const u8 = "", isPostfix: bool = false, isArrow: bool = false,
    computeLHSType: ?Qual = null, argType: ?Qual = null,
    referencedDecl: ?Named = null, decl: ?Named = null, ownedTagDecl: ?Named = null, field: ?Named = null,
    referencedMemberDecl: []const u8 = "", targetLabelDeclId: []const u8 = "", declId: []const u8 = "",
    tagUsed: []const u8 = "", completeDefinition: bool = false, isBitfield: bool = false,
    tls: []const u8 = "", storageClass: []const u8 = "", variadic: bool = false, isImplicit: bool = false,
    hasElse: bool = false, hasInit: bool = false, selected: bool = false,
    ordinal: u32 = 0, // 第几个 offsetof（树里没写取的是哪个字段，另看 clang 印出来的代码）

    pub fn first(self: *const Node) *Node { return &self.inner[0]; }

    pub fn is(self: *const Node, kind: []const u8) bool { return self.kind == kind; }

    /// 在第几行：宏里来的是宏用在哪一行
    pub fn line(self: *const Node) u32 {
        return if (self.range.begin.line != 0) self.range.begin.line else self.loc.line;
    }
};

pub fn read(@arena a: mem.Allocator, text: []const u8) !Node {
    var root = try json.parse(Node, a, text, .{});
    var w = Where{};
    w.settle(&root);
    return root;
}

const Where = struct {
    file: []const u8 = "",
    line: u32 = 0,

    fn settle(self: *Where, n: *Node) void {
        self.spot(&n.loc);
        self.spot(&n.range.begin);
        self.spot(&n.range.end);
        for *k in n.inner { self.settle(k); }
        for *k in n.array_filler { self.settle(k); }
    }

    fn spot(self: *Where, s: *Spot) void {
        if (s.spellingLoc) |*x| self.fill(x);
        if (s.expansionLoc) |*x| {
            self.fill(x);
            s.offset = x.offset;
            s.file = x.file;
            s.line = x.line;
            s.col = x.col;
            s.tokLen = x.tokLen;
        } else self.fill(s);
    }

    fn fill(self: *Where, s: *$S) void {
        if (s.offset == null) return;
        if (s.file.len != 0) self.file = s.file;
        if (s.line != 0) self.line = s.line;
        s.file = self.file;
        s.line = self.line;
    }
};
