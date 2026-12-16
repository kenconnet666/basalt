//*
语法树（第十三批“自举”的 ③ 的第二步：用 basalt 写的语法分析 parser.bsl 出它）：照 C++ 版的 compiler/syntax/ast.h。
节点是一个带标签的联合（标签的名字同 C++ 的 NK），子节点是指针；整棵树、解过转义的字符串、数组都从一个 Arena 分配，
文件改了整块扔（同 C++ 的 AstArena）。名字是指向源码的切片。

dump 照 C++ 的 dump_ast（compiler/syntax/ast.cpp）一字不差地转储：一行一个节点“角色 种类 起-止 字段……”、子节点缩进两格，
最后一行是上下文关键字的位置；包里的测试拿它和 C 接口的 bs_parse 逐行对照。
*//

import std.core.mem;
import std.core.collections.{List};
import .lexer.{Tok};

pub const Span = struct {
    begin: u32 = 0,
    end: u32 = 0,

    // 从 self 的开头到 other 的结尾
    pub fn to(self: Span, other: Span) Span {
        return .{ .begin = self.begin, .end = other.end };
    }
};

// 属性 @name(args)
pub const Attr = struct {
    name: []const u8, // 不带 @
    span: Span,
    args: []*Node = &.{},
};

// 插值字符串的一段：文字（解过转义），或者洞（expr 不为空，spec 是 {x:spec} 的格式）
pub const IStringPart = struct {
    text: []const u8 = "",
    expr: ?*Node = null,
    spec: []const u8 = "",
    span: Span = .{},
};

// .name = value；按位置的元素名字是空的；..x 是 spread
pub const InitItem = struct {
    name: []const u8 = "",
    name_span: Span = .{},
    value: *Node, // 出错时是 error_node；.a 的简写是 enum_lit 的值、名字空着
    spread: bool = false,
};

// 解构里的一个字段：.x、.x = name、.x = .{ … }
pub const PatField = struct {
    name: []const u8 = "",
    span: Span = .{},
    sub: ?*Capture = null,
};

// 捕获（也是模式）：|x|、|*x|、|_|、|.{ .x, .y = w }|、|.{ a, b }|
pub const Capture = struct {
    name: []const u8 = "",
    span: Span = .{},
    by_ref: bool = false,
    destructure: bool = false,
    positional: bool = false,
    fields: []PatField = &.{},
};

pub const LambdaParam = struct {
    pattern: *Capture,
    ty: ?*Node = null,
};

// switch 的一个分支：值, 值, a...b => |捕获| where (守卫) 体
pub const Prong = struct {
    items: []*Node = &.{},
    is_else: bool = false,
    captures: []Capture = &.{},
    guard: ?*Node = null,
    body: ?*Node = null,
    span: Span = .{},
};

pub const OrderKey = struct {
    expr: *Node,
    desc: bool = false,
};

pub const ClauseKind = enum { from, let, where, join, orderby, into };

pub const QueryClause = struct {
    kind: ClauseKind = .from,
    name: []const u8 = "",
    name_span: Span = .{},
    expr: ?*Node = null,
    key_l: ?*Node = null,
    key_r: ?*Node = null,
    keys: []OrderKey = &.{},
    span: Span = .{},
};

pub const Into = enum { none, list, map, set, count, sum, min, max, first, last, any, all, avg };

pub const Query = struct {
    clauses: []QueryClause,
    select: ?*Node = null,
    group_key: ?*Node = null,
    into: Into = .none,
    alloc: ?*Node = null,
    select_span: Span = .{},
    into_span: Span = .{},
};

// 结构体的字段、枚举的成员、联合的变体、接口的关联类型
pub const FieldDecl = struct {
    name: []const u8 = "",
    span: Span = .{},
    ty: ?*Node = null,
    value: ?*Node = null,
    attrs: []Attr = &.{},
};

pub const Param = struct {
    name: []const u8 = "",
    span: Span = .{},
    attrs: []Attr = &.{},
    ty: ?*Node = null,
    value: ?*Node = null,
    is_comptime: bool = false,
    is_noalias: bool = false,
};

pub const WhereItem = struct {
    subject: ?*Node = null,
    iface: ?*Node = null,
    span: Span = .{},
};

// 一个名字和它的位置（import 的 {a, b}、error { a, b }、#fn_box 的 [x, y]）
pub const NameSpan = struct {
    name: []const u8,
    span: Span,
};

pub const TypedInit = struct { ty: *Node, items: []InitItem };
pub const FieldExpr = struct { base: *Node, name: []const u8, name_span: Span, opt: bool = false };
pub const IndexExpr = struct { base: *Node, index: *Node, more: []*Node = &.{} };
pub const SliceExpr = struct { base: *Node, lo: *Node, hi: ?*Node };
pub const Catch = struct { lhs: *Node, rhs: *Node, capture: ?*Capture, op_span: Span };
pub const Call = struct { callee: *Node, args: []*Node };
pub const BuiltinCall = struct { name: []const u8, args: []*Node, keep: []NameSpan = &.{}, has_keep: bool = false };
pub const Binary = struct { op: Tok, op_span: Span, lhs: *Node, rhs: *Node };
pub const Unary = struct { op: Tok, operand: *Node };
pub const AsExpr = struct { value: *Node, ty: *Node };
pub const InExpr = struct { value: *Node, set: *Node, op_span: Span, negated: bool };
pub const Lambda = struct { params: []LambdaParam = &.{}, body: ?*Node = null };
pub const FnType = struct { params: []*Node, ret: ?*Node, closure: bool };
pub const If = struct { cond: *Node, then: *Node, otherwise: ?*Node, capture: ?*Capture, else_capture: ?*Capture };
pub const Block = struct { stmts: []*Node, label: []const u8 };
pub const While = struct { cond: *Node, cont: ?*Node, body: *Node, label: []const u8, capture: ?*Capture, attrs: []Attr = &.{} };
pub const For = struct { operands: []*Node, captures: []Capture, body: *Node, label: []const u8, comptime_source: bool = false, is_await: bool = false, attrs: []Attr = &.{} };
// 老式裸区间的左端一律包含。数学区间由左右括号分别决定，省略端点只允许开括号。
pub const Range = struct { lo: ?*Node, hi: ?*Node, inclusive: bool, open_left: bool = false, math: bool = false };
pub const Switch = struct { operand: *Node, prongs: []Prong, label: []const u8 = "" }; // 带标签的：分支里 continue :sw 值 再分派一次
pub const Continue = struct { label: []const u8, value: ?*Node = null }; // continue :sw 值（带标签的 switch）
pub const Break = struct { label: []const u8, value: ?*Node };
pub const PtrType = struct { elem: *Node, is_const: bool, many: bool, zero_end: bool = false, is_volatile: bool = false }; // *volatile T：syntax.md 第 19.3 节
pub const SliceType = struct { elem: *Node, is_const: bool, zero_end: bool = false };
pub const ArrayType = struct { len: *Node, elem: *Node };
pub const ErrorUnion = struct { set: *Node, payload: *Node };
pub const Defer = struct { body: *Node, on_error: bool = false, capture: ?*Capture = null };
pub const Assign = struct { op: Tok, lhs: *Node, rhs: *Node };

pub const ContainerKind = enum { struct_, enum_, union_ };

pub const Container = struct {
    kind: ContainerKind,
    tag: ?*Node = null, // enum(u8) 的 u8、union(Color) 的 Color
    tag_enum: bool = false, // union(enum)
    fields: []FieldDecl,
    decls: []*Node,
    packed: bool = false,
};

pub const Interface = struct {
    methods: []*Node, // fn_decl
    uses: []*Node,
    assoc: []FieldDecl,
};

pub const VarDecl = struct {
    name: []const u8,
    name_span: Span,
    ty: ?*Node = null,
    value: ?*Node = null,
    is_const: bool = false,
    is_pub: bool = false,
    is_threadlocal: bool = false,
    is_extern: bool = false,
    attrs: []Attr = &.{},
    params: []Param = &.{}, // 类型构造器的参数
    is_ctor: bool = false,
    pattern: ?*Capture = null, // 解构
    is_test: bool = false,
    is_comptime: bool = false,
};

pub const FnDecl = struct {
    name: []const u8,
    name_span: Span,
    params: []Param = &.{},
    ret: ?*Node = null,
    body: ?*Node = null,
    is_pub: bool = false,
    is_export: bool = false,
    is_extern: bool = false,
    is_arrow: bool = false,
    is_async: bool = false,
    is_test: bool = false,
    is_variadic: bool = false,
    attrs: []Attr = &.{},
    where: []WhereItem = &.{},
};

pub const TestDecl = struct {
    name: []const u8, // 解过转义的
    name_span: Span,
    is_bench: bool = false,
    is_fuzz: bool = false,
    fuzz: []LambdaParam = &.{}, // 模糊测试块的输入：|data|（字节），或者带类型的 |n: u16, s: []const u8|
    table: ?*Node = null, // 表测试的 for（它的体就是测试的体）
    body: ?*Node = null,
    attrs: []Attr = &.{},
};

pub const Import = struct {
    path: [][]const u8,
    path_span: Span = .{},
    dots: u32 = 0,
    is_pub: bool = false,
    is_auto: bool = false,
    glob: bool = false,
    items: []NameSpan = &.{},
    attrs: []Attr = &.{},
    alias: []const u8 = "",
    alias_span: Span = .{},
};

// 节点的种类和内容：标签的名字同 C++ 的 NK（转储用 #tag_name）
pub const Data = union(enum) {
    ident: []const u8,
    int_lit: []const u8, // 原样（带 _ 和前缀）
    float_lit: []const u8,
    char_lit: u32,
    string_lit: []const u8, // 解过转义的字节
    istring: []IStringPart,
    bool_lit: bool,
    null_lit,
    undefined_lit,
    unreachable_lit,
    self_type,
    enum_lit: []const u8,
    anon_init: []InitItem,
    typed_init: TypedInit,
    field: FieldExpr,
    index: IndexExpr,
    slice: SliceExpr,
    deref: *Node,
    unwrap: *Node,
    unwrap_error: *Node, // x.!：取 E!T 的值，出错就 panic
    error_lit: []const u8,
    catch_expr: Catch,
    call: Call,
    builtin_call: BuiltinCall,
    binary: Binary,
    unary: Unary,
    as_expr: AsExpr,
    in_expr: InExpr,
    distinct_type: *Node,
    lambda: Lambda,
    fn_type: FnType,
    comptime_expr: *Node,
    query: *Query,
    if_expr: If,
    block: Block,
    while_loop: *While,
    for_loop: *For,
    range: Range,
    switch_expr: Switch,
    switch_range: Range,
    return_expr: ?*Node,
    break_expr: Break,
    continue_expr: Continue,
    yield_expr: *Node,
    await_expr: *Node,
    ptr_type: PtrType,
    slice_type: SliceType,
    array_type: ArrayType,
    optional_type: *Node,
    error_enum_type: *Node,
    container_type: Container,
    interface_type: Interface,
    infer_type: []const u8,
    error_set_type: []NameSpan,
    error_union_type: ErrorUnion,
    var_decl: *VarDecl,
    fn_decl: *FnDecl,
    use_decl: *Node,
    test_decl: *TestDecl,
    import_decl: *Import,
    defer_stmt: Defer,
    assign: Assign,
    unsupported: []const u8, // 报错的整句话（语义层报 S005）
    error_node,
};

pub const Node = struct {
    span: Span,
    data: Data,
};

// 解析时见到的隐式依赖随语法树缓存。注释、字符串和同名的普通标识符都不引入模块。
pub const ModuleNeeds = struct {
    half_float: bool = false, // 类型或表达式中的 f16，按目标引入转换函数
    math_ops: bool = false,
    contains: bool = false,
    hash: bool = false, // #hash 或 @derive(.hash)
    frames: bool = false, // async fn 和作为值的惰性查询
    fuzz_input: bool = false, // fuzz 块
    test_assertions: bool = false, // test、bench、fuzz 块或 test fn 里的断言
    assertions: bool = false, // 普通函数里的 #expect / #expect_error 或断言入口的外部声明
};

// 一个文件
pub const Module = struct {
    decls: []*Node,
    needs: ModuleNeeds = .{},
    keywords: []Span, // 当关键字用的上下文关键字的位置（LSP 的语义着色）
    attr_args: []Span = &.{}, // 属性的 .名字 实参（@inline(.always)、@derive(.eq, .hash)）的名字的位置（LSP 当枚举成员着色）
};

// ---------------------------------------------------------------- 遍历

// 一个节点的直接子节点按写的先后放进 out（同 C++ 的 for_each_child：捕获、名字不算节点；表测试的体是表的 for 的体）
pub fn children(a: mem.Allocator, n: *const Node, out: *List(*Node)) mem.Error!void {
    switch (n.data) {
        .ident, .int_lit, .float_lit, .char_lit, .string_lit, .bool_lit, .null_lit, .undefined_lit, .unreachable_lit, .self_type,
        .enum_lit, .error_lit, .infer_type, .error_set_type, .import_decl, .unsupported, .error_node => {},
        .continue_expr => |x| (add(a, out, x.value) catch |err| return err),
        .istring => |parts| for (parts) |p| (add(a, out, p.expr) catch |err| return err),
        .anon_init => |its| for (its) |it| (add(a, out, it.value) catch |err| return err),
        .typed_init => |x| {
            out.push(a, x.ty) catch |err| return err;
            for (x.items) |it| (add(a, out, it.value) catch |err| return err);
        },
        .field => |x| (out.push(a, x.base) catch |err| return err),
        .index => |x| {
            out.push(a, x.base) catch |err| return err;
            out.push(a, x.index) catch |err| return err;
            out.append_slice(a, x.more) catch |err| return err;
        },
        .slice => |x| {
            out.push(a, x.base) catch |err| return err;
            out.push(a, x.lo) catch |err| return err;
            add(a, out, x.hi) catch |err| return err;
        },
        .deref, .unwrap, .unwrap_error, .distinct_type, .comptime_expr, .yield_expr, .await_expr, .optional_type, .error_enum_type, .use_decl => |b| (out.push(a, b) catch |err| return err),
        .catch_expr => |x| {
            out.push(a, x.lhs) catch |err| return err;
            out.push(a, x.rhs) catch |err| return err;
        },
        .call => |x| {
            out.push(a, x.callee) catch |err| return err;
            out.append_slice(a, x.args) catch |err| return err;
        },
        .builtin_call => |x| (out.append_slice(a, x.args) catch |err| return err),
        .binary => |x| {
            out.push(a, x.lhs) catch |err| return err;
            out.push(a, x.rhs) catch |err| return err;
        },
        .unary => |x| (out.push(a, x.operand) catch |err| return err),
        .as_expr => |x| {
            out.push(a, x.value) catch |err| return err;
            out.push(a, x.ty) catch |err| return err;
        },
        .in_expr => |x| {
            out.push(a, x.value) catch |err| return err;
            out.push(a, x.set) catch |err| return err;
        },
        .lambda => |x| {
            for (x.params) |p| (add(a, out, p.ty) catch |err| return err);
            add(a, out, x.body) catch |err| return err;
        },
        .fn_type => |x| {
            out.append_slice(a, x.params) catch |err| return err;
            add(a, out, x.ret) catch |err| return err;
        },
        .query => |q| {
            for (q.clauses) |c| {
                add(a, out, c.expr) catch |err| return err;
                add(a, out, c.key_l) catch |err| return err;
                add(a, out, c.key_r) catch |err| return err;
                for (c.keys) |k| (out.push(a, k.expr) catch |err| return err);
            }
            add(a, out, q.select) catch |err| return err;
            add(a, out, q.group_key) catch |err| return err;
            add(a, out, q.alloc) catch |err| return err;
        },
        .if_expr => |x| {
            out.push(a, x.cond) catch |err| return err;
            out.push(a, x.then) catch |err| return err;
            add(a, out, x.otherwise) catch |err| return err;
        },
        .block => |x| (out.append_slice(a, x.stmts) catch |err| return err),
        .while_loop => |x| {
            attr_args(a, out, x.attrs) catch |err| return err;
            out.push(a, x.cond) catch |err| return err;
            add(a, out, x.cont) catch |err| return err;
            out.push(a, x.body) catch |err| return err;
        },
        .for_loop => |x| {
            attr_args(a, out, x.attrs) catch |err| return err;
            out.append_slice(a, x.operands) catch |err| return err;
            out.push(a, x.body) catch |err| return err;
        },
        .range, .switch_range => |x| {
            add(a, out, x.lo) catch |err| return err;
            add(a, out, x.hi) catch |err| return err;
        },
        .switch_expr => |x| {
            out.push(a, x.operand) catch |err| return err;
            for (x.prongs) |p| {
                out.append_slice(a, p.items) catch |err| return err;
                add(a, out, p.guard) catch |err| return err;
                add(a, out, p.body) catch |err| return err;
            }
        },
        .return_expr => |v| (add(a, out, v) catch |err| return err),
        .break_expr => |x| (add(a, out, x.value) catch |err| return err),
        .ptr_type => |x| (out.push(a, x.elem) catch |err| return err),
        .slice_type => |x| (out.push(a, x.elem) catch |err| return err),
        .array_type => |x| {
            out.push(a, x.len) catch |err| return err;
            out.push(a, x.elem) catch |err| return err;
        },
        .container_type => |x| {
            add(a, out, x.tag) catch |err| return err;
            field_children(a, out, x.fields) catch |err| return err;
            out.append_slice(a, x.decls) catch |err| return err;
        },
        .interface_type => |x| {
            out.append_slice(a, x.methods) catch |err| return err;
            out.append_slice(a, x.uses) catch |err| return err;
            field_children(a, out, x.assoc) catch |err| return err;
        },
        .error_union_type => |x| {
            out.push(a, x.set) catch |err| return err;
            out.push(a, x.payload) catch |err| return err;
        },
        .var_decl => |v| {
            attr_args(a, out, v.attrs) catch |err| return err;
            param_children(a, out, v.params) catch |err| return err;
            add(a, out, v.ty) catch |err| return err;
            add(a, out, v.value) catch |err| return err;
        },
        .fn_decl => |f| {
            attr_args(a, out, f.attrs) catch |err| return err;
            param_children(a, out, f.params) catch |err| return err;
            for (f.where) |w| {
                add(a, out, w.subject) catch |err| return err;
                add(a, out, w.iface) catch |err| return err;
            }
            add(a, out, f.ret) catch |err| return err;
            add(a, out, f.body) catch |err| return err;
        },
        .test_decl => |t| {
            for (t.fuzz) |p| (add(a, out, p.ty) catch |err| return err);
            add(a, out, t.table orelse t.body) catch |err| return err;
        },
        .defer_stmt => |x| (out.push(a, x.body) catch |err| return err),
        .assign => |x| {
            out.push(a, x.lhs) catch |err| return err;
            out.push(a, x.rhs) catch |err| return err;
        },
    }
}

fn add(a: mem.Allocator, out: *List(*Node), n: ?*Node) mem.Error!void {
    if (n) |x| (out.push(a, x) catch |err| return err);
}

fn attr_args(a: mem.Allocator, out: *List(*Node), list: []Attr) mem.Error!void {
    for (list) |at| (out.append_slice(a, at.args) catch |err| return err);
}

fn param_children(a: mem.Allocator, out: *List(*Node), list: []Param) mem.Error!void {
    for (list) |p| {
        attr_args(a, out, p.attrs) catch |err| return err;
        add(a, out, p.ty) catch |err| return err;
        add(a, out, p.value) catch |err| return err;
    }
}

fn field_children(a: mem.Allocator, out: *List(*Node), list: []FieldDecl) mem.Error!void {
    for (list) |f| {
        attr_args(a, out, f.attrs) catch |err| return err;
        add(a, out, f.ty) catch |err| return err;
        add(a, out, f.value) catch |err| return err;
    }
}

// 先序遍历整棵子树（含 n 自己），一个个放进 out（同 C++ 的 walk 的先后）
pub fn walk(a: mem.Allocator, n: *Node, out: *List(*Node)) mem.Error!void {
    var stack: List(*Node) = .{};
    defer stack.deinit(a);
    var kids: List(*Node) = .{};
    defer kids.deinit(a);
    stack.push(a, n) catch |err| return err;
    while (stack.items.len > 0) {
        const x = stack.items[^1];
        stack.items = stack.items[0..^1];
        out.push(a, x) catch |err| return err;
        kids.clear();
        children(a, x, &kids) catch |err| return err;
        var i = kids.items.len;
        while (i > 0) {
            i -= 1;
            stack.push(a, kids.items[i]) catch |err| return err; // 倒着压，先出来的是第一个
        }
    }
}

// ---------------------------------------------------------------- 转储

// 一行一个节点：缩进、角色、内容；字段的先后、写法同 C++ 的 Dumper（compiler/syntax/ast.cpp）
const Dumper = struct {
    a: mem.Allocator,
    out: *List(u8),

    fn put(self: *Dumper, s: []const u8) mem.Error!void {
        self.out.append_slice(self.a, s) catch |err| return err;
    }

    fn num(self: *Dumper, v: u32) mem.Error!void {
        var buf: [16]u8 = undefined;
        var n: usize = 0;
        var x = v;
        while (true) {
            buf[15 - n] = #trunc(u8, '0' + x % 10);
            n += 1;
            x /= 10;
            if (x == 0) break;
        }
        self.put(buf[16 - n ..]) catch |err| return err;
    }

    fn span(self: *Dumper, s: Span) mem.Error!void {
        self.num(s.begin) catch |err| return err;
        self.put("-") catch |err| return err;
        self.num(s.end) catch |err| return err;
    }

    // 带引号：" 和 \ 前面加 \，控制字符写成 \xNN
    fn q(self: *Dumper, s: []const u8) mem.Error!void {
        const hex = "0123456789abcdef";
        self.put("\"") catch |err| return err;
        for (s) |c| {
            if (c == '"' or c == '\\') {
                self.out.push(self.a, '\\') catch |err| return err;
                self.out.push(self.a, c) catch |err| return err;
            } else if (c < 0x20 or c == 0x7f) {
                self.put("\\x") catch |err| return err;
                self.out.push(self.a, hex[c >> 4]) catch |err| return err;
                self.out.push(self.a, hex[c & 15]) catch |err| return err;
            } else {
                self.out.push(self.a, c) catch |err| return err;
            }
        }
        self.put("\"") catch |err| return err;
    }

    // 一行的开头：缩进和角色（内容由调用方接着写，最后 end）
    fn begin(self: *Dumper, d: u32, role: []const u8) mem.Error!void {
        for (0 .. d * 2) |_| (self.out.push(self.a, ' ') catch |err| return err);
        self.put(role) catch |err| return err;
    }

    fn end(self: *Dumper) mem.Error!void {
        self.out.push(self.a, '\n') catch |err| return err;
    }

    // “ 名字 起-止”（前面带空格）
    fn name_at(self: *Dumper, name: []const u8, s: Span) mem.Error!void {
        self.put(" ") catch |err| return err;
        self.q(name) catch |err| return err;
        self.put(" ") catch |err| return err;
        self.span(s) catch |err| return err;
    }

    fn flag(self: *Dumper, on: bool, name: []const u8) mem.Error!void {
        if (!on) return;
        self.put(" ") catch |err| return err;
        self.put(name) catch |err| return err;
    }

    fn attrs(self: *Dumper, d: u32, list: []Attr) mem.Error!void {
        for (list) |at| {
            self.begin(d, "attr") catch |err| return err;
            self.name_at(at.name, at.span) catch |err| return err;
            self.end() catch |err| return err;
            for (at.args) |x| (self.node(d + 1, "arg", x) catch |err| return err);
        }
    }

    fn capture(self: *Dumper, d: u32, role: []const u8, c: ?*const Capture) mem.Error!void {
        const cp = c orelse return;
        self.begin(d, role) catch |err| return err;
        self.name_at(cp.name, cp.span) catch |err| return err;
        self.flag(cp.by_ref, "ref") catch |err| return err;
        self.flag(cp.destructure, "destructure") catch |err| return err;
        self.flag(cp.positional, "positional") catch |err| return err;
        self.end() catch |err| return err;
        for (cp.fields) |f| {
            self.begin(d + 1, "patfield") catch |err| return err;
            self.name_at(f.name, f.span) catch |err| return err;
            self.end() catch |err| return err;
            self.capture(d + 2, "sub", f.sub) catch |err| return err;
        }
    }

    fn params(self: *Dumper, d: u32, list: []Param) mem.Error!void {
        for (list) |p| {
            self.begin(d, "param") catch |err| return err;
            self.name_at(p.name, p.span) catch |err| return err;
            self.flag(p.is_comptime, "comptime") catch |err| return err;
            self.flag(p.is_noalias, "noalias") catch |err| return err;
            self.end() catch |err| return err;
            self.attrs(d + 1, p.attrs) catch |err| return err;
            self.opt(d + 1, "type", p.ty) catch |err| return err;
            self.opt(d + 1, "value", p.value) catch |err| return err;
        }
    }

    fn fields(self: *Dumper, d: u32, role: []const u8, list: []FieldDecl) mem.Error!void {
        for (list) |f| {
            self.begin(d, role) catch |err| return err;
            self.name_at(f.name, f.span) catch |err| return err;
            self.end() catch |err| return err;
            self.attrs(d + 1, f.attrs) catch |err| return err;
            self.opt(d + 1, "type", f.ty) catch |err| return err;
            self.opt(d + 1, "value", f.value) catch |err| return err;
        }
    }

    fn items(self: *Dumper, d: u32, list: []InitItem) mem.Error!void {
        for (list) |it| {
            self.begin(d, "item") catch |err| return err;
            self.name_at(it.name, it.name_span) catch |err| return err;
            self.flag(it.spread, "spread") catch |err| return err;
            self.end() catch |err| return err;
            self.opt(d + 1, "value", it.value) catch |err| return err;
        }
    }

    fn nodes(self: *Dumper, d: u32, role: []const u8, list: []*Node) mem.Error!void {
        for (list) |n| (self.node(d, role, n) catch |err| return err);
    }

    fn opt(self: *Dumper, d: u32, role: []const u8, n: ?*Node) mem.Error!void {
        if (n) |x| (self.node(d, role, x) catch |err| return err);
    }

    // 一行只有角色和一段文字（lparam、key、where……）
    fn plain(self: *Dumper, d: u32, role: []const u8, text: []const u8) mem.Error!void {
        self.begin(d, role) catch |err| return err;
        if (text.len > 0) {
            self.put(" ") catch |err| return err;
            self.put(text) catch |err| return err;
        }
        self.end() catch |err| return err;
    }

    fn node(self: *Dumper, d: u32, role: []const u8, n: *const Node) mem.Error!void {
        self.begin(d, role) catch |err| return err;
        self.put(" ") catch |err| return err;
        self.put(#tag_name(n.data)) catch |err| return err;
        self.put(" ") catch |err| return err;
        self.span(n.span) catch |err| return err;
        const c = d + 1;
        switch (n.data) {
            .ident, .enum_lit, .error_lit, .infer_type => |name| {
                self.put(" ") catch |err| return err;
                self.q(name) catch |err| return err;
                self.end() catch |err| return err;
            },
            .int_lit, .float_lit => |text| {
                self.put(" ") catch |err| return err;
                self.put(text) catch |err| return err;
                self.end() catch |err| return err;
            },
            .char_lit => |cp| {
                self.put(" ") catch |err| return err;
                self.num(cp) catch |err| return err;
                self.end() catch |err| return err;
            },
            .string_lit => |v| {
                self.put(" ") catch |err| return err;
                self.q(v) catch |err| return err;
                self.end() catch |err| return err;
            },
            .istring => |parts| {
                self.end() catch |err| return err;
                for (parts) |p| {
                    if (p.expr) |e| {
                        self.begin(c, "hole ") catch |err| return err;
                        self.span(p.span) catch |err| return err;
                        if (p.spec.len > 0) {
                            self.put(" ") catch |err| return err;
                            self.q(p.spec) catch |err| return err;
                        }
                        self.end() catch |err| return err;
                        self.node(c + 1, "expr", e) catch |err| return err;
                    } else {
                        self.begin(c, "text ") catch |err| return err;
                        self.q(p.text) catch |err| return err;
                        self.put(" ") catch |err| return err;
                        self.span(p.span) catch |err| return err;
                        self.end() catch |err| return err;
                    }
                }
            },
            .bool_lit => |v| {
                self.put(if (v) " true" else " false") catch |err| return err;
                self.end() catch |err| return err;
            },
            .anon_init => |its| {
                self.end() catch |err| return err;
                self.items(c, its) catch |err| return err;
            },
            .typed_init => |x| {
                self.end() catch |err| return err;
                self.node(c, "type", x.ty) catch |err| return err;
                self.items(c, x.items) catch |err| return err;
            },
            .field => |x| {
                self.name_at(x.name, x.name_span) catch |err| return err;
                self.flag(x.opt, "opt") catch |err| return err;
                self.end() catch |err| return err;
                self.node(c, "base", x.base) catch |err| return err;
            },
            .index => |x| {
                self.end() catch |err| return err;
                self.node(c, "base", x.base) catch |err| return err;
                self.node(c, "index", x.index) catch |err| return err;
                self.nodes(c, "more", x.more) catch |err| return err;
            },
            .slice => |x| {
                self.end() catch |err| return err;
                self.node(c, "base", x.base) catch |err| return err;
                self.node(c, "lo", x.lo) catch |err| return err;
                self.opt(c, "hi", x.hi) catch |err| return err;
            },
            .deref, .unwrap, .unwrap_error, .distinct_type => |b| {
                self.end() catch |err| return err;
                self.node(c, "base", b) catch |err| return err;
            },
            .comptime_expr, .yield_expr, .await_expr => |v| {
                self.end() catch |err| return err;
                self.node(c, "value", v) catch |err| return err;
            },
            .catch_expr => |x| {
                self.put(" ") catch |err| return err;
                self.span(x.op_span) catch |err| return err;
                self.end() catch |err| return err;
                self.capture(c, "capture", x.capture) catch |err| return err;
                self.node(c, "lhs", x.lhs) catch |err| return err;
                self.node(c, "rhs", x.rhs) catch |err| return err;
            },
            .call => |x| {
                self.end() catch |err| return err;
                self.node(c, "callee", x.callee) catch |err| return err;
                self.nodes(c, "arg", x.args) catch |err| return err;
            },
            .builtin_call => |x| {
                self.put(" ") catch |err| return err;
                self.q(x.name) catch |err| return err;
                self.flag(x.has_keep, "keep") catch |err| return err;
                self.end() catch |err| return err;
                for (x.keep) |k| {
                    self.begin(c, "keep") catch |err| return err;
                    self.name_at(k.name, k.span) catch |err| return err;
                    self.end() catch |err| return err;
                }
                self.nodes(c, "arg", x.args) catch |err| return err;
            },
            .binary => |x| {
                self.put(" ") catch |err| return err;
                self.put(#tag_name(x.op)) catch |err| return err;
                self.put(" ") catch |err| return err;
                self.span(x.op_span) catch |err| return err;
                self.end() catch |err| return err;
                self.node(c, "lhs", x.lhs) catch |err| return err;
                self.node(c, "rhs", x.rhs) catch |err| return err;
            },
            .unary => |x| {
                self.put(" ") catch |err| return err;
                self.put(#tag_name(x.op)) catch |err| return err;
                self.end() catch |err| return err;
                self.node(c, "operand", x.operand) catch |err| return err;
            },
            .as_expr => |x| {
                self.end() catch |err| return err;
                self.node(c, "value", x.value) catch |err| return err;
                self.node(c, "type", x.ty) catch |err| return err;
            },
            .in_expr => |x| {
                self.put(if (x.negated) " not " else " ") catch |err| return err;
                self.span(x.op_span) catch |err| return err;
                self.end() catch |err| return err;
                self.node(c, "value", x.value) catch |err| return err;
                self.node(c, "set", x.set) catch |err| return err;
            },
            .lambda => |x| {
                self.end() catch |err| return err;
                for (x.params) |p| {
                    self.plain(c, "lparam", "") catch |err| return err;
                    self.capture(c + 1, "pattern", p.pattern) catch |err| return err;
                    self.opt(c + 1, "type", p.ty) catch |err| return err;
                }
                self.opt(c, "body", x.body) catch |err| return err;
            },
            .fn_type => |x| {
                self.flag(x.closure, "closure") catch |err| return err;
                self.end() catch |err| return err;
                self.nodes(c, "param", x.params) catch |err| return err;
                self.opt(c, "ret", x.ret) catch |err| return err;
            },
            .query => |x| {
                self.put(" ") catch |err| return err;
                self.put(#tag_name(x.into)) catch |err| return err;
                self.put(" ") catch |err| return err;
                self.span(x.select_span) catch |err| return err;
                self.put(" ") catch |err| return err;
                self.span(x.into_span) catch |err| return err;
                self.end() catch |err| return err;
                for (x.clauses) |qc| {
                    self.begin(c, "clause ") catch |err| return err;
                    self.put(#tag_name(qc.kind)) catch |err| return err;
                    self.name_at(qc.name, qc.name_span) catch |err| return err;
                    self.put(" ") catch |err| return err;
                    self.span(qc.span) catch |err| return err;
                    self.end() catch |err| return err;
                    self.opt(c + 1, "expr", qc.expr) catch |err| return err;
                    self.opt(c + 1, "key_l", qc.key_l) catch |err| return err;
                    self.opt(c + 1, "key_r", qc.key_r) catch |err| return err;
                    for (qc.keys) |k| {
                        self.plain(c + 1, "key", if (k.desc) "desc" else "") catch |err| return err;
                        self.node(c + 2, "expr", k.expr) catch |err| return err;
                    }
                }
                self.opt(c, "select", x.select) catch |err| return err;
                self.opt(c, "group_key", x.group_key) catch |err| return err;
                self.opt(c, "alloc", x.alloc) catch |err| return err;
            },
            .if_expr => |x| {
                self.end() catch |err| return err;
                self.capture(c, "capture", x.capture) catch |err| return err;
                self.capture(c, "else_capture", x.else_capture) catch |err| return err;
                self.node(c, "cond", x.cond) catch |err| return err;
                self.node(c, "then", x.then) catch |err| return err;
                self.opt(c, "else", x.otherwise) catch |err| return err;
            },
            .block => |x| {
                self.put(" ") catch |err| return err;
                self.q(x.label) catch |err| return err;
                self.end() catch |err| return err;
                self.nodes(c, "stmt", x.stmts) catch |err| return err;
            },
            .while_loop => |x| {
                self.put(" ") catch |err| return err;
                self.q(x.label) catch |err| return err;
                self.end() catch |err| return err;
                self.attrs(c, x.attrs) catch |err| return err;
                self.capture(c, "capture", x.capture) catch |err| return err;
                self.node(c, "cond", x.cond) catch |err| return err;
                self.opt(c, "cont", x.cont) catch |err| return err;
                self.node(c, "body", x.body) catch |err| return err;
            },
            .for_loop => |x| {
                self.put(" ") catch |err| return err;
                self.q(x.label) catch |err| return err;
                self.flag(x.comptime_source, "comptime") catch |err| return err;
                self.flag(x.is_await, "await") catch |err| return err;
                self.end() catch |err| return err;
                self.attrs(c, x.attrs) catch |err| return err;
                self.nodes(c, "operand", x.operands) catch |err| return err;
                for (x.captures) |*cp| (self.capture(c, "capture", cp) catch |err| return err);
                self.node(c, "body", x.body) catch |err| return err;
            },
            .range, .switch_range => |x| {
                if (x.math) {
                    self.put(if (x.open_left) " (" else " [") catch |err| return err;
                    self.put(if (x.inclusive) "..]" else "..)") catch |err| return err;
                } else if (n.data == .range and x.inclusive) (self.put(" inclusive") catch |err| return err);
                self.end() catch |err| return err;
                self.opt(c, "lo", x.lo) catch |err| return err;
                self.opt(c, "hi", x.hi) catch |err| return err;
            },
            .switch_expr => |x| {
                if (x.label.len > 0) {
                    self.put(" ") catch |err| return err;
                    self.q(x.label) catch |err| return err;
                }
                self.end() catch |err| return err;
                self.node(c, "operand", x.operand) catch |err| return err;
                for (x.prongs) |p| {
                    self.begin(c, "prong ") catch |err| return err;
                    self.span(p.span) catch |err| return err;
                    self.flag(p.is_else, "else") catch |err| return err;
                    self.end() catch |err| return err;
                    self.nodes(c + 1, "item", p.items) catch |err| return err;
                    for (p.captures) |*cp| (self.capture(c + 1, "capture", cp) catch |err| return err);
                    self.opt(c + 1, "guard", p.guard) catch |err| return err;
                    self.opt(c + 1, "body", p.body) catch |err| return err;
                }
            },
            .return_expr => |v| {
                self.end() catch |err| return err;
                self.opt(c, "value", v) catch |err| return err;
            },
            .break_expr => |x| {
                self.put(" ") catch |err| return err;
                self.q(x.label) catch |err| return err;
                self.end() catch |err| return err;
                self.opt(c, "value", x.value) catch |err| return err;
            },
            .continue_expr => |x| {
                self.put(" ") catch |err| return err;
                self.q(x.label) catch |err| return err;
                self.end() catch |err| return err;
                self.opt(c, "value", x.value) catch |err| return err;
            },
            .ptr_type => |x| {
                // 旗标之间一个空格，第一个前面也是一个（同 C++ 的 flags(…).substr(1) 再接在空格后面）
                self.flag(x.is_const, "const") catch |err| return err;
                self.flag(x.is_volatile, "volatile") catch |err| return err;
                self.flag(x.many, "many") catch |err| return err;
                self.flag(x.zero_end, "zero_end") catch |err| return err;
                self.end() catch |err| return err;
                self.node(c, "elem", x.elem) catch |err| return err;
            },
            .slice_type => |x| {
                self.flag(x.is_const, "const") catch |err| return err;
                self.flag(x.zero_end, "zero_end") catch |err| return err;
                self.end() catch |err| return err;
                self.node(c, "elem", x.elem) catch |err| return err;
            },
            .array_type => |x| {
                self.end() catch |err| return err;
                self.node(c, "len", x.len) catch |err| return err;
                self.node(c, "elem", x.elem) catch |err| return err;
            },
            .optional_type, .error_enum_type => |e| {
                self.end() catch |err| return err;
                self.node(c, "elem", e) catch |err| return err;
            },
            .container_type => |x| {
                self.put(switch (x.kind) {
                    .struct_ => " struct",
                    .enum_ => " enum",
                    .union_ => " union",
                }) catch |err| return err;
                self.flag(x.tag_enum, "tag_enum") catch |err| return err;
                self.flag(x.packed, "packed") catch |err| return err;
                self.end() catch |err| return err;
                self.opt(c, "tag", x.tag) catch |err| return err;
                self.fields(c, "field", x.fields) catch |err| return err;
                self.nodes(c, "decl", x.decls) catch |err| return err;
            },
            .interface_type => |x| {
                self.end() catch |err| return err;
                self.nodes(c, "method", x.methods) catch |err| return err;
                self.nodes(c, "use", x.uses) catch |err| return err;
                self.fields(c, "assoc", x.assoc) catch |err| return err;
            },
            .error_set_type => |names| {
                self.end() catch |err| return err;
                for (names) |ns| {
                    self.begin(c, "name") catch |err| return err;
                    self.name_at(ns.name, ns.span) catch |err| return err;
                    self.end() catch |err| return err;
                }
            },
            .error_union_type => |x| {
                self.end() catch |err| return err;
                self.node(c, "set", x.set) catch |err| return err;
                self.node(c, "payload", x.payload) catch |err| return err;
            },
            .var_decl => |x| {
                self.name_at(x.name, x.name_span) catch |err| return err;
                self.flag(x.is_const, "const") catch |err| return err;
                self.flag(x.is_pub, "pub") catch |err| return err;
                self.flag(x.is_threadlocal, "threadlocal") catch |err| return err;
                self.flag(x.is_extern, "extern") catch |err| return err;
                self.flag(x.is_ctor, "ctor") catch |err| return err;
                self.flag(x.is_test, "test") catch |err| return err;
                self.flag(x.is_comptime, "comptime") catch |err| return err;
                self.end() catch |err| return err;
                self.attrs(c, x.attrs) catch |err| return err;
                self.params(c, x.params) catch |err| return err;
                self.capture(c, "pattern", x.pattern) catch |err| return err;
                self.opt(c, "type", x.ty) catch |err| return err;
                self.opt(c, "value", x.value) catch |err| return err;
            },
            .fn_decl => |x| {
                self.name_at(x.name, x.name_span) catch |err| return err;
                self.flag(x.is_pub, "pub") catch |err| return err;
                self.flag(x.is_export, "export") catch |err| return err;
                self.flag(x.is_extern, "extern") catch |err| return err;
                self.flag(x.is_arrow, "arrow") catch |err| return err;
                self.flag(x.is_async, "async") catch |err| return err;
                self.flag(x.is_test, "test") catch |err| return err;
                self.flag(x.is_variadic, "variadic") catch |err| return err;
                self.end() catch |err| return err;
                self.attrs(c, x.attrs) catch |err| return err;
                self.params(c, x.params) catch |err| return err;
                self.opt(c, "ret", x.ret) catch |err| return err;
                for (x.where) |w| {
                    self.begin(c, "where ") catch |err| return err;
                    self.span(w.span) catch |err| return err;
                    self.end() catch |err| return err;
                    self.opt(c + 1, "subject", w.subject) catch |err| return err;
                    self.opt(c + 1, "iface", w.iface) catch |err| return err;
                }
                self.opt(c, "body", x.body) catch |err| return err;
            },
            .use_decl => |t| {
                self.end() catch |err| return err;
                self.node(c, "target", t) catch |err| return err;
            },
            .test_decl => |x| {
                self.name_at(x.name, x.name_span) catch |err| return err;
                self.flag(x.is_bench, "bench") catch |err| return err;
                self.end() catch |err| return err;
                self.attrs(c, x.attrs) catch |err| return err;
                for (x.fuzz) |p| {
                    self.capture(c, "fuzz", p.pattern) catch |err| return err;
                    self.opt(c + 1, "type", p.ty) catch |err| return err;
                }
                if (x.table) |t| (self.node(c, "table", t) catch |err| return err) else self.opt(c, "body", x.body) catch |err| return err;
            },
            .import_decl => |x| {
                self.put(" ") catch |err| return err;
                self.num(x.dots) catch |err| return err;
                self.put(" \"") catch |err| return err;
                for (x.path, 0..) |seg, i| {
                    if (i > 0) (self.put(".") catch |err| return err);
                    self.put(seg) catch |err| return err;
                }
                self.put("\" ") catch |err| return err;
                self.span(x.path_span) catch |err| return err;
                self.flag(x.is_pub, "pub") catch |err| return err;
                self.flag(x.is_auto, "auto") catch |err| return err;
                self.flag(x.glob, "glob") catch |err| return err;
                if (x.alias.len > 0) {
                    self.put(" as") catch |err| return err;
                    self.name_at(x.alias, x.alias_span) catch |err| return err;
                }
                self.end() catch |err| return err;
                for (x.items) |it| {
                    self.begin(c, "item") catch |err| return err;
                    self.name_at(it.name, it.span) catch |err| return err;
                    self.end() catch |err| return err;
                }
                self.attrs(c, x.attrs) catch |err| return err;
            },
            .defer_stmt => |x| {
                self.flag(x.on_error, "errdefer") catch |err| return err;
                self.end() catch |err| return err;
                self.capture(c, "capture", x.capture) catch |err| return err;
                self.node(c, "body", x.body) catch |err| return err;
            },
            .assign => |x| {
                self.put(" ") catch |err| return err;
                self.put(#tag_name(x.op)) catch |err| return err;
                self.end() catch |err| return err;
                self.node(c, "lhs", x.lhs) catch |err| return err;
                self.node(c, "rhs", x.rhs) catch |err| return err;
            },
            .unsupported => |what| {
                self.put(" ") catch |err| return err;
                self.q(what) catch |err| return err;
                self.end() catch |err| return err;
            },
            .null_lit, .undefined_lit, .unreachable_lit, .self_type, .error_node => self.end() catch |err| return err,
        }
    }
};

// 整个文件：一行一个声明（角色 decl）和它的子树，最后一行上下文关键字的位置；out 从 a 分配
pub fn dump(a: mem.Allocator, out: *List(u8), m: *const Module) mem.Error!void {
    var d = Dumper{ .a, .out };
    for (m.decls) |n| (d.node(0, "decl", n) catch |err| return err);
    d.put("keywords") catch |err| return err;
    for (m.keywords) |s| {
        d.put(" ") catch |err| return err;
        d.span(s) catch |err| return err;
    }
    d.end() catch |err| return err;
}

// 一个字符串当带引号的写（诊断的改法也用）
pub fn quote(a: mem.Allocator, out: *List(u8), s: []const u8) mem.Error!void {
    var d = Dumper{ .a, .out };
    d.q(s) catch |err| return err;
}

pub fn put_span(a: mem.Allocator, out: *List(u8), s: Span) mem.Error!void {
    var d = Dumper{ .a, .out };
    d.span(s) catch |err| return err;
}
