//*
语法树（语法分析 parser.bsl 出它）：节点是一个带标签的联合，子节点是指针；整棵树、解过转义的字符串、数组都从一个 Arena 分配，
文件改了整块扔。名字是指向源码的切片。

dump：一行一个节点“角色 种类 起-止 字段……”、子节点缩进两格，最后一行是上下文关键字的位置（basalt dump ast）。
*//

import std.core.mem;
import std.core.collections.{RawList};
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
    quiet: bool = false, // 编译器合成的（SQL 查询的范围变量当 lambda 的参数）：这个 lambda 里没用到不报 S103（用在 on、group 这些别的子句里）
};

pub const LambdaParam = struct {
    pattern: *Capture,
    ty: ?*Node = null,
};

// switch 的一个分支：值, 值, in [a..b] => |捕获| where (守卫) 体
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

pub const ClauseKind = enum { from, let, where, join, left_join, right_join, orderby, into, group }; // group：group 值 by 键 into g（继续查询的分组：expr 是值、key_l 是键、name 是 g）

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

// 一个名字和它的位置（import 的 {a, b}、#fn_box 的 [x, y]）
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
pub const Block = struct { stmts: []*Node };
pub const While = struct { cond: *Node, cont: ?*Node, body: *Node, label: []const u8, capture: ?*Capture, attrs: []Attr = &.{} };
pub const For = struct { operands: []*Node, captures: []Capture, body: *Node, label: []const u8, comptime_source: bool = false, attrs: []Attr = &.{} };
// 老式裸区间的左端一律包含。数学区间由左右括号分别决定，省略端点只允许开括号。
pub const Range = struct { lo: ?*Node, hi: ?*Node, inclusive: bool, open_left: bool = false };
pub const Switch = struct { operand: *Node, prongs: []Prong, label: []const u8 = "" }; // 带标签的：分支里 continue :sw 值 再分派一次
pub const Continue = struct { label: []const u8, value: ?*Node = null }; // continue :sw 值（带标签的 switch）
pub const PtrType = struct { elem: *Node, is_const: bool, many: bool, zero_end: bool = false, is_volatile: bool = false }; // *volatile T：syntax.md 第 19.3 节
pub const SliceType = struct { elem: *Node, is_const: bool, zero_end: bool = false };
pub const ArrayType = struct { len: *Node, elem: *Node };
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

// 节点的种类和内容：转储用标签的名字（#tag_name）
pub const Data = union(enum) {
    ident: []const u8,
    int_lit: []const u8, // 原样（带 _ 和前缀）
    float_lit: []const u8,
    char_lit: u32,
    string_lit: []const u8, // 解过转义的字节
    istring: []IStringPart,
    bool_lit: bool,
    null_lit,
    defer_stmt: Defer,
    try_expr: *Node, // try x：出错就把错误交给调用方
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
    unwrap_error: *Node, // x.!：取 !T 的值，出错就 panic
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
    break_expr: []const u8, // 可选的循环或 switch 标签
    continue_expr: Continue,
    ptr_type: PtrType,
    slice_type: SliceType,
    array_type: ArrayType,
    optional_type: *Node,
    container_type: Container,
    interface_type: Interface,
    infer_type: []const u8,
    error_union_type: *Node, // !T
    var_decl: *VarDecl,
    fn_decl: *FnDecl,
    use_decl: *Node,
    test_decl: *TestDecl,
    import_decl: *Import,
    assign: Assign,
    unsupported: []const u8, // 报错的整句话（语义层报 S005）
    error_node,
};

pub const Defer = struct { body: *Node, on_error: bool = false };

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
    fuzz_input: bool = false, // fuzz 块
    test_assertions: bool = false, // test、bench、fuzz 块或 test fn 里的断言
    test_snapshots: bool = false, // 检查快照调用要解析 std.diag.runner.expect_snapshot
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

/// 整棵子树拷一份（名字、字面量的文字共用原来的）。解析出来的树是只读的：LSP 的几份分析、常驻进程的几次请求、
/// 泛型函数的几个实例共用同一棵，要改写的先拷，不在原来的节点上改
pub fn clone(a: mem.Allocator, n: *const Node) *Node {
    const p = mem.create(a, Node);
    p.* = copied(Node, a, n.*);
    return p;
}

fn copied(T: type, a: mem.Allocator, v: T) T {
    if (#type_kind(T) == .pointer) {
        const p = mem.create(a, #elem(T));
        p.* = copied(#elem(T), a, v.*);
        return p;
    } else if (#type_kind(T) == .slice) {
        if (#elem(T) == u8) {
            return v;
        } else {
            const xs = mem.alloc(a, #elem(T), v.len);
            for x, i in v, [0..) { xs[i] = copied(#elem(T), a, x); }
            return xs;
        }
    } else if (#type_kind(T) == .optional) {
        return if (v) |x| copied(#elem(T), a, x) else null;
    } else if (#type_kind(T) == .struct_) {
        var out = v;
        for f in #fields(T) { #field(out, f.name) = copied(f.type, a, #field(v, f.name)); }
        return out;
    } else if (#type_kind(T) == .union_) {
        for f in #fields(T) {
            if (#tag_name(v) == f.name) {
                if (comptime f.type == void) {
                    return v;
                } else {
                    return #union_init(T, f.name, copied(f.type, a, #field(v, f.name)));
                }
            }
        }
        return v;
    } else {
        return v;
    }
}

/// 把 old 这棵换成 new 的内容，两边长得一样的地方节点留在原来的地址（别处按地址指着它们：增量检查，front/sema/update.bsl）；
/// 长得不一样的地方（种类、个数不同）换成 new 的节点
pub fn overwrite(old: *Node, new: *const Node) void {
    replace_with(Node, old, new);
}

fn replace_with(T: type, old: *T, new: *const T) void {
    if (#type_kind(T) == .pointer) {
        replace_with(#elem(T), old.*, new.*);
    } else if (#type_kind(T) == .slice) {
        if (#elem(T) == u8) {
            old.* = new.*;
        } else {
            if (old.*.len != new.*.len) {
                old.* = new.*;
                return;
            }
            for *x, i in old.*, [0..) { replace_with(#elem(T), x, &new.*[i]); }
        }
    } else if (#type_kind(T) == .optional) {
        if (old.* == null or new.* == null) {
            old.* = new.*;
            return;
        }
        var x = old.*.!;
        const y = new.*.!;
        replace_with(#elem(T), &x, &y);
        old.* = x;
    } else if (#type_kind(T) == .struct_) {
        for f in #fields(T) { replace_with(f.type, &#field(old.*, f.name), &#field(new.*, f.name)); }
    } else if (#type_kind(T) == .union_) {
        if (#tag_name(old.*) != #tag_name(new.*)) {
            old.* = new.*;
            return;
        }
        for f in #fields(T) {
            if (#tag_name(new.*) == f.name) {
                if (comptime f.type == void) {
                    return;
                } else {
                    replace_with(f.type, &#field(old.*, f.name), &#field(new.*, f.name));
                    return;
                }
            }
        }
    } else {
        old.* = new.*;
    }
}

// 一个节点的直接子节点按写的先后放进 out（捕获、名字不算节点；表测试的体是表的 for 的体）
pub fn children(a: mem.Allocator, n: *const Node, out: *RawList(*Node)) void {
    switch (n.data) {
        .ident, .int_lit, .float_lit, .char_lit, .string_lit, .bool_lit, .null_lit, .undefined_lit, .unreachable_lit, .self_type,
        .enum_lit, .error_lit, .infer_type, .import_decl, .unsupported, .break_expr, .error_node => {},
        .continue_expr => |x| (add(a, out, x.value)),
        .istring => |parts| for p in parts { (add(a, out, p.expr)); },
        .anon_init => |its| for it in its { (add(a, out, it.value)); },
        .typed_init => |x| {
            out.push(a, x.ty);
            for it in x.items { (add(a, out, it.value)); }
        },
        .field => |x| (out.push(a, x.base)),
        .index => |x| {
            out.push(a, x.base);
            out.push(a, x.index);
            out.append_slice(a, x.more);
        },
        .slice => |x| {
            out.push(a, x.base);
            out.push(a, x.lo);
            add(a, out, x.hi);
        },
        .deref, .unwrap_error, .distinct_type, .comptime_expr, .try_expr, .optional_type, .error_union_type, .use_decl => |b| (out.push(a, b)),
        .defer_stmt => |x| (out.push(a, x.body)),
        .catch_expr => |x| {
            out.push(a, x.lhs);
            out.push(a, x.rhs);
        },
        .call => |x| {
            out.push(a, x.callee);
            out.append_slice(a, x.args);
        },
        .builtin_call => |x| (out.append_slice(a, x.args)),
        .binary => |x| {
            out.push(a, x.lhs);
            out.push(a, x.rhs);
        },
        .unary => |x| (out.push(a, x.operand)),
        .as_expr => |x| {
            out.push(a, x.value);
            out.push(a, x.ty);
        },
        .in_expr => |x| {
            out.push(a, x.value);
            out.push(a, x.set);
        },
        .lambda => |x| {
            for p in x.params { (add(a, out, p.ty)); }
            add(a, out, x.body);
        },
        .fn_type => |x| {
            out.append_slice(a, x.params);
            add(a, out, x.ret);
        },
        .query => |q| {
            for c in q.clauses {
                add(a, out, c.expr);
                add(a, out, c.key_l);
                add(a, out, c.key_r);
                for k in c.keys { (out.push(a, k.expr)); }
            }
            add(a, out, q.select);
            add(a, out, q.group_key);
            add(a, out, q.alloc);
        },
        .if_expr => |x| {
            out.push(a, x.cond);
            out.push(a, x.then);
            add(a, out, x.otherwise);
        },
        .block => |x| (out.append_slice(a, x.stmts)),
        .while_loop => |x| {
            attr_args(a, out, x.attrs);
            out.push(a, x.cond);
            add(a, out, x.cont);
            out.push(a, x.body);
        },
        .for_loop => |x| {
            attr_args(a, out, x.attrs);
            out.append_slice(a, x.operands);
            out.push(a, x.body);
        },
        .range, .switch_range => |x| {
            add(a, out, x.lo);
            add(a, out, x.hi);
        },
        .switch_expr => |x| {
            out.push(a, x.operand);
            for p in x.prongs {
                out.append_slice(a, p.items);
                add(a, out, p.guard);
                add(a, out, p.body);
            }
        },
        .return_expr => |v| (add(a, out, v)),
        .ptr_type => |x| (out.push(a, x.elem)),
        .slice_type => |x| (out.push(a, x.elem)),
        .array_type => |x| {
            out.push(a, x.len);
            out.push(a, x.elem);
        },
        .container_type => |x| {
            add(a, out, x.tag);
            field_children(a, out, x.fields);
            out.append_slice(a, x.decls);
        },
        .interface_type => |x| {
            out.append_slice(a, x.methods);
            out.append_slice(a, x.uses);
            field_children(a, out, x.assoc);
        },
        .var_decl => |v| {
            attr_args(a, out, v.attrs);
            param_children(a, out, v.params);
            add(a, out, v.ty);
            add(a, out, v.value);
        },
        .fn_decl => |f| {
            attr_args(a, out, f.attrs);
            param_children(a, out, f.params);
            for w in f.where {
                add(a, out, w.subject);
                add(a, out, w.iface);
            }
            add(a, out, f.ret);
            add(a, out, f.body);
        },
        .test_decl => |t| {
            for p in t.fuzz { (add(a, out, p.ty)); }
            add(a, out, t.table ?? t.body);
        },
        .assign => |x| {
            out.push(a, x.lhs);
            out.push(a, x.rhs);
        },
    }
}

fn add(a: mem.Allocator, out: *RawList(*Node), n: ?*Node) void {
    if (n != null) (out.push(a, n));
}

fn attr_args(a: mem.Allocator, out: *RawList(*Node), list: []Attr) void {
    for at in list { (out.append_slice(a, at.args)); }
}

fn param_children(a: mem.Allocator, out: *RawList(*Node), list: []Param) void {
    for p in list {
        attr_args(a, out, p.attrs);
        add(a, out, p.ty);
        add(a, out, p.value);
    }
}

fn field_children(a: mem.Allocator, out: *RawList(*Node), list: []FieldDecl) void {
    for f in list {
        attr_args(a, out, f.attrs);
        add(a, out, f.ty);
        add(a, out, f.value);
    }
}

// 先序遍历整棵子树（含 n 自己），一个个放进 out
pub fn walk(a: mem.Allocator, n: *Node, out: *RawList(*Node)) void {
    var stack: RawList(*Node) = .{};
    defer stack.deinit(a);
    var kids: RawList(*Node) = .{};
    defer kids.deinit(a);
    stack.push(a, n);
    while (stack.items.len > 0) {
        const x = stack.items[^1];
        stack.items = stack.items[0..^1];
        out.push(a, x);
        kids.clear();
        children(a, x, &kids);
        var i = kids.items.len;
        while (i > 0) {
            i -= 1;
            stack.push(a, kids.items[i]); // 倒着压，先出来的是第一个
        }
    }
}

// ---------------------------------------------------------------- 转储

// 一行一个节点：缩进、角色、内容
const Dumper = struct {
    a: mem.Allocator,
    out: *RawList(u8),

    fn put(self: *Dumper, s: []const u8) void {
        self.out.append_slice(self.a, s);
    }

    fn num(self: *Dumper, v: u32) void {
        var buf: [16]u8 = undefined;
        var n: usize = 0;
        var x = v;
        while (true) {
            buf[15 - n] = #trunc(u8, '0' + x % 10);
            n += 1;
            x /= 10;
            if (x == 0) break;
        }
        self.put(buf[16 - n ..]);
    }

    fn span(self: *Dumper, s: Span) void {
        self.num(s.begin);
        self.put("-");
        self.num(s.end);
    }

    // 带引号：" 和 \ 前面加 \，控制字符写成 \xNN
    fn q(self: *Dumper, s: []const u8) void {
        const hex = "0123456789abcdef";
        self.put("\"");
        for c in s {
            if (c == '"' or c == '\\') {
                self.out.push(self.a, '\\');
                self.out.push(self.a, c);
            } else if (c < 0x20 or c == 0x7f) {
                self.put("\\x");
                self.out.push(self.a, hex[c >> 4]);
                self.out.push(self.a, hex[c & 15]);
            } else {
                self.out.push(self.a, c);
            }
        }
        self.put("\"");
    }

    // 一行的开头：缩进和角色（内容由调用方接着写，最后 end）
    fn begin(self: *Dumper, d: u32, role: []const u8) void {
        for _ in [0 .. d * 2) { (self.out.push(self.a, ' ')); }
        self.put(role);
    }

    fn end(self: *Dumper) void {
        self.out.push(self.a, '\n');
    }

    // “ 名字 起-止”（前面带空格）
    fn name_at(self: *Dumper, name: []const u8, s: Span) void {
        self.put(" ");
        self.q(name);
        self.put(" ");
        self.span(s);
    }

    fn flag(self: *Dumper, on: bool, name: []const u8) void {
        if (!on) return;
        self.put(" ");
        self.put(name);
    }

    fn attrs(self: *Dumper, d: u32, list: []Attr) void {
        for at in list {
            self.begin(d, "attr");
            self.name_at(at.name, at.span);
            self.end();
            for x in at.args { (self.node(d + 1, "arg", x)); }
        }
    }

    fn capture(self: *Dumper, d: u32, role: []const u8, c: ?*const Capture) void {
        const cp = c ?? return;
        self.begin(d, role);
        self.name_at(cp.name, cp.span);
        self.flag(cp.by_ref, "ref");
        self.flag(cp.destructure, "destructure");
        self.flag(cp.positional, "positional");
        self.end();
        for f in cp.fields {
            self.begin(d + 1, "patfield");
            self.name_at(f.name, f.span);
            self.end();
            self.capture(d + 2, "sub", f.sub);
        }
    }

    fn params(self: *Dumper, d: u32, list: []Param) void {
        for p in list {
            self.begin(d, "param");
            self.name_at(p.name, p.span);
            self.flag(p.is_comptime, "comptime");
            self.flag(p.is_noalias, "noalias");
            self.end();
            self.attrs(d + 1, p.attrs);
            self.opt(d + 1, "type", p.ty);
            self.opt(d + 1, "value", p.value);
        }
    }

    fn fields(self: *Dumper, d: u32, role: []const u8, list: []FieldDecl) void {
        for f in list {
            self.begin(d, role);
            self.name_at(f.name, f.span);
            self.end();
            self.attrs(d + 1, f.attrs);
            self.opt(d + 1, "type", f.ty);
            self.opt(d + 1, "value", f.value);
        }
    }

    fn items(self: *Dumper, d: u32, list: []InitItem) void {
        for it in list {
            self.begin(d, "item");
            self.name_at(it.name, it.name_span);
            self.flag(it.spread, "spread");
            self.end();
            self.opt(d + 1, "value", it.value);
        }
    }

    fn nodes(self: *Dumper, d: u32, role: []const u8, list: []*Node) void {
        for n in list { (self.node(d, role, n)); }
    }

    fn opt(self: *Dumper, d: u32, role: []const u8, n: ?*Node) void {
        if (n != null) (self.node(d, role, n));
    }

    // 一行只有角色和一段文字（lparam、key、where……）
    fn plain(self: *Dumper, d: u32, role: []const u8, text: []const u8) void {
        self.begin(d, role);
        if (text.len > 0) {
            self.put(" ");
            self.put(text);
        }
        self.end();
    }

    fn node(self: *Dumper, d: u32, role: []const u8, n: *const Node) void {
        self.begin(d, role);
        self.put(" ");
        self.put(#tag_name(n.data));
        self.put(" ");
        self.span(n.span);
        const c = d + 1;
        switch (n.data) {
            .ident, .enum_lit, .error_lit, .infer_type => |name| {
                self.put(" ");
                self.q(name);
                self.end();
            },
            .int_lit, .float_lit => |text| {
                self.put(" ");
                self.put(text);
                self.end();
            },
            .char_lit => |cp| {
                self.put(" ");
                self.num(cp);
                self.end();
            },
            .string_lit => |v| {
                self.put(" ");
                self.q(v);
                self.end();
            },
            .istring => |parts| {
                self.end();
                for p in parts {
                    if (p.expr) |e| {
                        self.begin(c, "hole ");
                        self.span(p.span);
                        if (p.spec.len > 0) {
                            self.put(" ");
                            self.q(p.spec);
                        }
                        self.end();
                        self.node(c + 1, "expr", e);
                    } else {
                        self.begin(c, "text ");
                        self.q(p.text);
                        self.put(" ");
                        self.span(p.span);
                        self.end();
                    }
                }
            },
            .bool_lit => |v| {
                self.put(if (v) " true" else " false");
                self.end();
            },
            .anon_init => |its| {
                self.end();
                self.items(c, its);
            },
            .typed_init => |x| {
                self.end();
                self.node(c, "type", x.ty);
                self.items(c, x.items);
            },
            .field => |x| {
                self.name_at(x.name, x.name_span);
                self.flag(x.opt, "opt");
                self.end();
                self.node(c, "base", x.base);
            },
            .index => |x| {
                self.end();
                self.node(c, "base", x.base);
                self.node(c, "index", x.index);
                self.nodes(c, "more", x.more);
            },
            .slice => |x| {
                self.end();
                self.node(c, "base", x.base);
                self.node(c, "lo", x.lo);
                self.opt(c, "hi", x.hi);
            },
            .deref, .unwrap_error, .distinct_type => |b| {
                self.end();
                self.node(c, "base", b);
            },
            .comptime_expr, .try_expr => |v| {
                self.end();
                self.node(c, "value", v);
            },
            .defer_stmt => |x| {
                if (x.on_error) (self.put(" errdefer"));
                self.end();
                self.node(c, "body", x.body);
            },
            .catch_expr => |x| {
                self.put(" ");
                self.span(x.op_span);
                self.end();
                self.capture(c, "capture", x.capture);
                self.node(c, "lhs", x.lhs);
                self.node(c, "rhs", x.rhs);
            },
            .call => |x| {
                self.end();
                self.node(c, "callee", x.callee);
                self.nodes(c, "arg", x.args);
            },
            .builtin_call => |x| {
                self.put(" ");
                self.q(x.name);
                self.flag(x.has_keep, "keep");
                self.end();
                for k in x.keep {
                    self.begin(c, "keep");
                    self.name_at(k.name, k.span);
                    self.end();
                }
                self.nodes(c, "arg", x.args);
            },
            .binary => |x| {
                self.put(" ");
                self.put(#tag_name(x.op));
                self.put(" ");
                self.span(x.op_span);
                self.end();
                self.node(c, "lhs", x.lhs);
                self.node(c, "rhs", x.rhs);
            },
            .unary => |x| {
                self.put(" ");
                self.put(#tag_name(x.op));
                self.end();
                self.node(c, "operand", x.operand);
            },
            .as_expr => |x| {
                self.end();
                self.node(c, "value", x.value);
                self.node(c, "type", x.ty);
            },
            .in_expr => |x| {
                self.put(if (x.negated) " not " else " ");
                self.span(x.op_span);
                self.end();
                self.node(c, "value", x.value);
                self.node(c, "set", x.set);
            },
            .lambda => |x| {
                self.end();
                for p in x.params {
                    self.plain(c, "lparam", "");
                    self.capture(c + 1, "pattern", p.pattern);
                    self.opt(c + 1, "type", p.ty);
                }
                self.opt(c, "body", x.body);
            },
            .fn_type => |x| {
                self.flag(x.closure, "closure");
                self.end();
                self.nodes(c, "param", x.params);
                self.opt(c, "ret", x.ret);
            },
            .query => |x| {
                self.put(" ");
                self.put(#tag_name(x.into));
                self.put(" ");
                self.span(x.select_span);
                self.put(" ");
                self.span(x.into_span);
                self.end();
                for qc in x.clauses {
                    self.begin(c, "clause ");
                    self.put(#tag_name(qc.kind));
                    self.name_at(qc.name, qc.name_span);
                    self.put(" ");
                    self.span(qc.span);
                    self.end();
                    self.opt(c + 1, "expr", qc.expr);
                    self.opt(c + 1, "key_l", qc.key_l);
                    self.opt(c + 1, "key_r", qc.key_r);
                    for k in qc.keys {
                        self.plain(c + 1, "key", if (k.desc) "desc" else "");
                        self.node(c + 2, "expr", k.expr);
                    }
                }
                self.opt(c, "select", x.select);
                self.opt(c, "group_key", x.group_key);
                self.opt(c, "alloc", x.alloc);
            },
            .if_expr => |x| {
                self.end();
                self.capture(c, "capture", x.capture);
                self.capture(c, "else_capture", x.else_capture);
                self.node(c, "cond", x.cond);
                self.node(c, "then", x.then);
                self.opt(c, "else", x.otherwise);
            },
            .block => |x| {
                self.end();
                self.nodes(c, "stmt", x.stmts);
            },
            .while_loop => |x| {
                self.put(" ");
                self.q(x.label);
                self.end();
                self.attrs(c, x.attrs);
                self.capture(c, "capture", x.capture);
                self.node(c, "cond", x.cond);
                self.opt(c, "cont", x.cont);
                self.node(c, "body", x.body);
            },
            .for_loop => |x| {
                self.put(" ");
                self.q(x.label);
                self.flag(x.comptime_source, "comptime");
                self.end();
                self.attrs(c, x.attrs);
                self.nodes(c, "operand", x.operands);
                for *cp in x.captures { (self.capture(c, "capture", cp)); }
                self.node(c, "body", x.body);
            },
            .range, .switch_range => |x| {
                self.put(if (x.open_left) " (" else " [");
                self.put(if (x.inclusive) "..]" else "..)");
                self.end();
                self.opt(c, "lo", x.lo);
                self.opt(c, "hi", x.hi);
            },
            .switch_expr => |x| {
                if (x.label.len > 0) {
                    self.put(" ");
                    self.q(x.label);
                }
                self.end();
                self.node(c, "operand", x.operand);
                for p in x.prongs {
                    self.begin(c, "prong ");
                    self.span(p.span);
                    self.flag(p.is_else, "else");
                    self.end();
                    self.nodes(c + 1, "item", p.items);
                    for *cp in p.captures { (self.capture(c + 1, "capture", cp)); }
                    self.opt(c + 1, "guard", p.guard);
                    self.opt(c + 1, "body", p.body);
                }
            },
            .return_expr => |v| {
                self.end();
                self.opt(c, "value", v);
            },
            .break_expr => |label| {
                self.put(" ");
                self.q(label);
                self.end();
            },
            .continue_expr => |x| {
                self.put(" ");
                self.q(x.label);
                self.end();
                self.opt(c, "value", x.value);
            },
            .ptr_type => |x| {
                // 旗标之间一个空格，第一个前面也是一个
                self.flag(x.is_const, "const");
                self.flag(x.is_volatile, "volatile");
                self.flag(x.many, "many");
                self.flag(x.zero_end, "zero_end");
                self.end();
                self.node(c, "elem", x.elem);
            },
            .slice_type => |x| {
                self.flag(x.is_const, "const");
                self.flag(x.zero_end, "zero_end");
                self.end();
                self.node(c, "elem", x.elem);
            },
            .array_type => |x| {
                self.end();
                self.node(c, "len", x.len);
                self.node(c, "elem", x.elem);
            },
            .optional_type, .error_union_type => |e| {
                self.end();
                self.node(c, "elem", e);
            },
            .container_type => |x| {
                self.put(switch (x.kind) {
                    .struct_ => " struct",
                    .enum_ => " enum",
                    .union_ => " union",
                });
                self.flag(x.tag_enum, "tag_enum");
                self.flag(x.packed, "packed");
                self.end();
                self.opt(c, "tag", x.tag);
                self.fields(c, "field", x.fields);
                self.nodes(c, "decl", x.decls);
            },
            .interface_type => |x| {
                self.end();
                self.nodes(c, "method", x.methods);
                self.nodes(c, "use", x.uses);
                self.fields(c, "assoc", x.assoc);
            },
            .var_decl => |x| {
                self.name_at(x.name, x.name_span);
                self.flag(x.is_const, "const");
                self.flag(x.is_pub, "pub");
                self.flag(x.is_threadlocal, "threadlocal");
                self.flag(x.is_extern, "extern");
                self.flag(x.is_ctor, "ctor");
                self.flag(x.is_test, "test");
                self.flag(x.is_comptime, "comptime");
                self.end();
                self.attrs(c, x.attrs);
                self.params(c, x.params);
                self.capture(c, "pattern", x.pattern);
                self.opt(c, "type", x.ty);
                self.opt(c, "value", x.value);
            },
            .fn_decl => |x| {
                self.name_at(x.name, x.name_span);
                self.flag(x.is_pub, "pub");
                self.flag(x.is_export, "export");
                self.flag(x.is_extern, "extern");
                self.flag(x.is_test, "test");
                self.flag(x.is_variadic, "variadic");
                self.end();
                self.attrs(c, x.attrs);
                self.params(c, x.params);
                self.opt(c, "ret", x.ret);
                for w in x.where {
                    self.begin(c, "where ");
                    self.span(w.span);
                    self.end();
                    self.opt(c + 1, "subject", w.subject);
                    self.opt(c + 1, "iface", w.iface);
                }
                self.opt(c, "body", x.body);
            },
            .use_decl => |t| {
                self.end();
                self.node(c, "target", t);
            },
            .test_decl => |x| {
                self.name_at(x.name, x.name_span);
                self.flag(x.is_bench, "bench");
                self.end();
                self.attrs(c, x.attrs);
                for p in x.fuzz {
                    self.capture(c, "fuzz", p.pattern);
                    self.opt(c + 1, "type", p.ty);
                }
                if (x.table) |t| (self.node(c, "table", t)) else self.opt(c, "body", x.body);
            },
            .import_decl => |x| {
                self.put(" ");
                self.num(x.dots);
                self.put(" \"");
                for seg, i in x.path, [0..) {
                    if (i > 0) (self.put("."));
                    self.put(seg);
                }
                self.put("\" ");
                self.span(x.path_span);
                self.flag(x.is_pub, "pub");
                self.flag(x.is_auto, "auto");
                self.flag(x.glob, "glob");
                if (x.alias.len > 0) {
                    self.put(" as");
                    self.name_at(x.alias, x.alias_span);
                }
                self.end();
                for it in x.items {
                    self.begin(c, "item");
                    self.name_at(it.name, it.span);
                    self.end();
                }
                self.attrs(c, x.attrs);
            },
            .assign => |x| {
                self.put(" ");
                self.put(#tag_name(x.op));
                self.end();
                self.node(c, "lhs", x.lhs);
                self.node(c, "rhs", x.rhs);
            },
            .unsupported => |what| {
                self.put(" ");
                self.q(what);
                self.end();
            },
            .null_lit, .undefined_lit, .unreachable_lit, .self_type, .error_node => self.end(),
        }
    }
};

// 整个文件：一行一个声明（角色 decl）和它的子树，最后一行上下文关键字的位置；out 从 a 分配
pub fn dump(a: mem.Allocator, out: *RawList(u8), m: *const Module) void {
    var d = Dumper{ .a, .out };
    for n in m.decls { (d.node(0, "decl", n)); }
    d.put("keywords");
    for s in m.keywords {
        d.put(" ");
        d.span(s);
    }
    d.end();
}

// 一个字符串当带引号的写（诊断的改法也用）
pub fn quote(a: mem.Allocator, out: *RawList(u8), s: []const u8) void {
    var d = Dumper{ .a, .out };
    d.q(s);
}

pub fn put_span(a: mem.Allocator, out: *RawList(u8), s: Span) void {
    var d = Dumper{ .a, .out };
    d.span(s);
}
