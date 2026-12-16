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
    is_inline: bool = false, // inline else / inline .a, .b：每个变体一份体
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
pub const Call = struct { callee: *Node, args: []*Node, trailing: ?*Node };
pub const BuiltinCall = struct { name: []const u8, args: []*Node, keep: []NameSpan = &.{}, has_keep: bool = false };
pub const Binary = struct { op: Tok, op_span: Span, lhs: *Node, rhs: *Node };
pub const Unary = struct { op: Tok, operand: *Node };
pub const AsExpr = struct { value: *Node, ty: *Node };
pub const InExpr = struct { value: *Node, set: *Node, op_span: Span, negated: bool };
pub const Lambda = struct { params: []LambdaParam = &.{}, body: ?*Node = null };
pub const FnType = struct { params: []*Node, ret: ?*Node, closure: bool, receiver: bool = false }; // receiver：Fn(self: *T) R
pub const If = struct { cond: *Node, then: *Node, otherwise: ?*Node, capture: ?*Capture, else_capture: ?*Capture };
pub const Block = struct { stmts: []*Node, label: []const u8 };
pub const While = struct { cond: *Node, cont: ?*Node, body: *Node, label: []const u8, capture: ?*Capture, attrs: []Attr = &.{} };
pub const For = struct { operands: []*Node, captures: []Capture, body: *Node, label: []const u8, is_inline: bool = false, is_await: bool = false, attrs: []Attr = &.{} };
pub const Range = struct { lo: *Node, hi: ?*Node, inclusive: bool };
pub const Switch = struct { operand: *Node, prongs: []Prong, label: []const u8 = "" }; // 带标签的：分支里 continue :sw 值 再分派一次
pub const Continue = struct { label: []const u8, value: ?*Node = null }; // continue :sw 值（带标签的 switch）
pub const Pair = struct { lo: *Node, hi: *Node };
pub const Break = struct { label: []const u8, value: ?*Node };
pub const PtrType = struct { elem: *Node, is_const: bool, many: bool, zero_end: bool = false, is_volatile: bool = false }; // *volatile T：syntax.md 第 19.3 节
pub const SliceType = struct { elem: *Node, is_const: bool, zero_end: bool = false };
pub const ArrayType = struct { len: *Node, elem: *Node };
pub const ErrorUnion = struct { set: ?*Node, payload: *Node };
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
    is_inline: bool = false,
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
    try_expr: *Node,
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
    switch_range: Pair,
    return_expr: ?*Node,
    break_expr: Break,
    continue_expr: Continue,
    yield_expr: *Node,
    await_expr: *Node,
    ptr_type: PtrType,
    slice_type: SliceType,
    array_type: ArrayType,
    optional_type: *Node,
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
        .continue_expr => |x| try add(a, out, x.value),
        .istring => |parts| for (parts) |p| try add(a, out, p.expr),
        .anon_init => |its| for (its) |it| try add(a, out, it.value),
        .typed_init => |x| {
            try out.push(a, x.ty);
            for (x.items) |it| try add(a, out, it.value);
        },
        .field => |x| try out.push(a, x.base),
        .index => |x| {
            try out.push(a, x.base);
            try out.push(a, x.index);
            try out.append_slice(a, x.more);
        },
        .slice => |x| {
            try out.push(a, x.base);
            try out.push(a, x.lo);
            try add(a, out, x.hi);
        },
        .deref, .unwrap, .unwrap_error, .try_expr, .distinct_type, .comptime_expr, .yield_expr, .await_expr, .optional_type, .use_decl => |b| try out.push(a, b),
        .catch_expr => |x| {
            try out.push(a, x.lhs);
            try out.push(a, x.rhs);
        },
        .call => |x| {
            try out.push(a, x.callee);
            try out.append_slice(a, x.args);
            try add(a, out, x.trailing);
        },
        .builtin_call => |x| try out.append_slice(a, x.args),
        .binary => |x| {
            try out.push(a, x.lhs);
            try out.push(a, x.rhs);
        },
        .unary => |x| try out.push(a, x.operand),
        .as_expr => |x| {
            try out.push(a, x.value);
            try out.push(a, x.ty);
        },
        .in_expr => |x| {
            try out.push(a, x.value);
            try out.push(a, x.set);
        },
        .lambda => |x| {
            for (x.params) |p| try add(a, out, p.ty);
            try add(a, out, x.body);
        },
        .fn_type => |x| {
            try out.append_slice(a, x.params);
            try add(a, out, x.ret);
        },
        .query => |q| {
            for (q.clauses) |c| {
                try add(a, out, c.expr);
                try add(a, out, c.key_l);
                try add(a, out, c.key_r);
                for (c.keys) |k| try out.push(a, k.expr);
            }
            try add(a, out, q.select);
            try add(a, out, q.group_key);
            try add(a, out, q.alloc);
        },
        .if_expr => |x| {
            try out.push(a, x.cond);
            try out.push(a, x.then);
            try add(a, out, x.otherwise);
        },
        .block => |x| try out.append_slice(a, x.stmts),
        .while_loop => |x| {
            try attr_args(a, out, x.attrs);
            try out.push(a, x.cond);
            try add(a, out, x.cont);
            try out.push(a, x.body);
        },
        .for_loop => |x| {
            try attr_args(a, out, x.attrs);
            try out.append_slice(a, x.operands);
            try out.push(a, x.body);
        },
        .range => |x| {
            try out.push(a, x.lo);
            try add(a, out, x.hi);
        },
        .switch_expr => |x| {
            try out.push(a, x.operand);
            for (x.prongs) |p| {
                try out.append_slice(a, p.items);
                try add(a, out, p.guard);
                try add(a, out, p.body);
            }
        },
        .switch_range => |x| {
            try out.push(a, x.lo);
            try out.push(a, x.hi);
        },
        .return_expr => |v| try add(a, out, v),
        .break_expr => |x| try add(a, out, x.value),
        .ptr_type => |x| try out.push(a, x.elem),
        .slice_type => |x| try out.push(a, x.elem),
        .array_type => |x| {
            try out.push(a, x.len);
            try out.push(a, x.elem);
        },
        .container_type => |x| {
            try add(a, out, x.tag);
            try field_children(a, out, x.fields);
            try out.append_slice(a, x.decls);
        },
        .interface_type => |x| {
            try out.append_slice(a, x.methods);
            try out.append_slice(a, x.uses);
            try field_children(a, out, x.assoc);
        },
        .error_union_type => |x| {
            try add(a, out, x.set);
            try out.push(a, x.payload);
        },
        .var_decl => |v| {
            try attr_args(a, out, v.attrs);
            try param_children(a, out, v.params);
            try add(a, out, v.ty);
            try add(a, out, v.value);
        },
        .fn_decl => |f| {
            try attr_args(a, out, f.attrs);
            try param_children(a, out, f.params);
            for (f.where) |w| {
                try add(a, out, w.subject);
                try add(a, out, w.iface);
            }
            try add(a, out, f.ret);
            try add(a, out, f.body);
        },
        .test_decl => |t| {
            for (t.fuzz) |p| try add(a, out, p.ty);
            try add(a, out, t.table orelse t.body);
        },
        .defer_stmt => |x| try out.push(a, x.body),
        .assign => |x| {
            try out.push(a, x.lhs);
            try out.push(a, x.rhs);
        },
    }
}

fn add(a: mem.Allocator, out: *List(*Node), n: ?*Node) mem.Error!void {
    if (n) |x| try out.push(a, x);
}

fn attr_args(a: mem.Allocator, out: *List(*Node), list: []Attr) mem.Error!void {
    for (list) |at| try out.append_slice(a, at.args);
}

fn param_children(a: mem.Allocator, out: *List(*Node), list: []Param) mem.Error!void {
    for (list) |p| {
        try attr_args(a, out, p.attrs);
        try add(a, out, p.ty);
        try add(a, out, p.value);
    }
}

fn field_children(a: mem.Allocator, out: *List(*Node), list: []FieldDecl) mem.Error!void {
    for (list) |f| {
        try attr_args(a, out, f.attrs);
        try add(a, out, f.ty);
        try add(a, out, f.value);
    }
}

// 先序遍历整棵子树（含 n 自己），一个个放进 out（同 C++ 的 walk 的先后）
pub fn walk(a: mem.Allocator, n: *Node, out: *List(*Node)) mem.Error!void {
    var stack: List(*Node) = .{};
    defer stack.deinit(a);
    var kids: List(*Node) = .{};
    defer kids.deinit(a);
    try stack.push(a, n);
    while (stack.items.len > 0) {
        const x = stack.items[^1];
        stack.items = stack.items[0..^1];
        try out.push(a, x);
        kids.clear();
        try children(a, x, &kids);
        var i = kids.items.len;
        while (i > 0) {
            i -= 1;
            try stack.push(a, kids.items[i]); // 倒着压，先出来的是第一个
        }
    }
}

// ---------------------------------------------------------------- 转储

// 一行一个节点：缩进、角色、内容；字段的先后、写法同 C++ 的 Dumper（compiler/syntax/ast.cpp）
const Dumper = struct {
    a: mem.Allocator,
    out: *List(u8),

    fn put(self: *Dumper, s: []const u8) mem.Error!void {
        try self.out.append_slice(self.a, s);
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
        try self.put(buf[16 - n ..]);
    }

    fn span(self: *Dumper, s: Span) mem.Error!void {
        try self.num(s.begin);
        try self.put("-");
        try self.num(s.end);
    }

    // 带引号：" 和 \ 前面加 \，控制字符写成 \xNN
    fn q(self: *Dumper, s: []const u8) mem.Error!void {
        const hex = "0123456789abcdef";
        try self.put("\"");
        for (s) |c| {
            if (c == '"' or c == '\\') {
                try self.out.push(self.a, '\\');
                try self.out.push(self.a, c);
            } else if (c < 0x20 or c == 0x7f) {
                try self.put("\\x");
                try self.out.push(self.a, hex[c >> 4]);
                try self.out.push(self.a, hex[c & 15]);
            } else {
                try self.out.push(self.a, c);
            }
        }
        try self.put("\"");
    }

    // 一行的开头：缩进和角色（内容由调用方接着写，最后 end）
    fn begin(self: *Dumper, d: u32, role: []const u8) mem.Error!void {
        for (0 .. d * 2) |_| try self.out.push(self.a, ' ');
        try self.put(role);
    }

    fn end(self: *Dumper) mem.Error!void {
        try self.out.push(self.a, '\n');
    }

    // “ 名字 起-止”（前面带空格）
    fn name_at(self: *Dumper, name: []const u8, s: Span) mem.Error!void {
        try self.put(" ");
        try self.q(name);
        try self.put(" ");
        try self.span(s);
    }

    fn flag(self: *Dumper, on: bool, name: []const u8) mem.Error!void {
        if (!on) return;
        try self.put(" ");
        try self.put(name);
    }

    fn attrs(self: *Dumper, d: u32, list: []Attr) mem.Error!void {
        for (list) |at| {
            try self.begin(d, "attr");
            try self.name_at(at.name, at.span);
            try self.end();
            for (at.args) |x| try self.node(d + 1, "arg", x);
        }
    }

    fn capture(self: *Dumper, d: u32, role: []const u8, c: ?*const Capture) mem.Error!void {
        const cp = c orelse return;
        try self.begin(d, role);
        try self.name_at(cp.name, cp.span);
        try self.flag(cp.by_ref, "ref");
        try self.flag(cp.destructure, "destructure");
        try self.flag(cp.positional, "positional");
        try self.end();
        for (cp.fields) |f| {
            try self.begin(d + 1, "patfield");
            try self.name_at(f.name, f.span);
            try self.end();
            try self.capture(d + 2, "sub", f.sub);
        }
    }

    fn params(self: *Dumper, d: u32, list: []Param) mem.Error!void {
        for (list) |p| {
            try self.begin(d, "param");
            try self.name_at(p.name, p.span);
            try self.flag(p.is_comptime, "comptime");
            try self.flag(p.is_noalias, "noalias");
            try self.end();
            try self.attrs(d + 1, p.attrs);
            try self.opt(d + 1, "type", p.ty);
            try self.opt(d + 1, "value", p.value);
        }
    }

    fn fields(self: *Dumper, d: u32, role: []const u8, list: []FieldDecl) mem.Error!void {
        for (list) |f| {
            try self.begin(d, role);
            try self.name_at(f.name, f.span);
            try self.end();
            try self.attrs(d + 1, f.attrs);
            try self.opt(d + 1, "type", f.ty);
            try self.opt(d + 1, "value", f.value);
        }
    }

    fn items(self: *Dumper, d: u32, list: []InitItem) mem.Error!void {
        for (list) |it| {
            try self.begin(d, "item");
            try self.name_at(it.name, it.name_span);
            try self.flag(it.spread, "spread");
            try self.end();
            try self.opt(d + 1, "value", it.value);
        }
    }

    fn nodes(self: *Dumper, d: u32, role: []const u8, list: []*Node) mem.Error!void {
        for (list) |n| try self.node(d, role, n);
    }

    fn opt(self: *Dumper, d: u32, role: []const u8, n: ?*Node) mem.Error!void {
        if (n) |x| try self.node(d, role, x);
    }

    // 一行只有角色和一段文字（lparam、key、where……）
    fn plain(self: *Dumper, d: u32, role: []const u8, text: []const u8) mem.Error!void {
        try self.begin(d, role);
        if (text.len > 0) {
            try self.put(" ");
            try self.put(text);
        }
        try self.end();
    }

    fn node(self: *Dumper, d: u32, role: []const u8, n: *const Node) mem.Error!void {
        try self.begin(d, role);
        try self.put(" ");
        try self.put(#tag_name(n.data));
        try self.put(" ");
        try self.span(n.span);
        const c = d + 1;
        switch (n.data) {
            .ident, .enum_lit, .error_lit, .infer_type => |name| {
                try self.put(" ");
                try self.q(name);
                try self.end();
            },
            .int_lit, .float_lit => |text| {
                try self.put(" ");
                try self.put(text);
                try self.end();
            },
            .char_lit => |cp| {
                try self.put(" ");
                try self.num(cp);
                try self.end();
            },
            .string_lit => |v| {
                try self.put(" ");
                try self.q(v);
                try self.end();
            },
            .istring => |parts| {
                try self.end();
                for (parts) |p| {
                    if (p.expr) |e| {
                        try self.begin(c, "hole ");
                        try self.span(p.span);
                        if (p.spec.len > 0) {
                            try self.put(" ");
                            try self.q(p.spec);
                        }
                        try self.end();
                        try self.node(c + 1, "expr", e);
                    } else {
                        try self.begin(c, "text ");
                        try self.q(p.text);
                        try self.put(" ");
                        try self.span(p.span);
                        try self.end();
                    }
                }
            },
            .bool_lit => |v| {
                try self.put(if (v) " true" else " false");
                try self.end();
            },
            .anon_init => |its| {
                try self.end();
                try self.items(c, its);
            },
            .typed_init => |x| {
                try self.end();
                try self.node(c, "type", x.ty);
                try self.items(c, x.items);
            },
            .field => |x| {
                try self.name_at(x.name, x.name_span);
                try self.flag(x.opt, "opt");
                try self.end();
                try self.node(c, "base", x.base);
            },
            .index => |x| {
                try self.end();
                try self.node(c, "base", x.base);
                try self.node(c, "index", x.index);
                try self.nodes(c, "more", x.more);
            },
            .slice => |x| {
                try self.end();
                try self.node(c, "base", x.base);
                try self.node(c, "lo", x.lo);
                try self.opt(c, "hi", x.hi);
            },
            .deref, .unwrap, .unwrap_error, .distinct_type => |b| {
                try self.end();
                try self.node(c, "base", b);
            },
            .try_expr, .comptime_expr, .yield_expr, .await_expr => |v| {
                try self.end();
                try self.node(c, "value", v);
            },
            .catch_expr => |x| {
                try self.put(" ");
                try self.span(x.op_span);
                try self.end();
                try self.capture(c, "capture", x.capture);
                try self.node(c, "lhs", x.lhs);
                try self.node(c, "rhs", x.rhs);
            },
            .call => |x| {
                try self.end();
                try self.node(c, "callee", x.callee);
                try self.nodes(c, "arg", x.args);
                try self.opt(c, "trailing", x.trailing);
            },
            .builtin_call => |x| {
                try self.put(" ");
                try self.q(x.name);
                try self.flag(x.has_keep, "keep");
                try self.end();
                for (x.keep) |k| {
                    try self.begin(c, "keep");
                    try self.name_at(k.name, k.span);
                    try self.end();
                }
                try self.nodes(c, "arg", x.args);
            },
            .binary => |x| {
                try self.put(" ");
                try self.put(#tag_name(x.op));
                try self.put(" ");
                try self.span(x.op_span);
                try self.end();
                try self.node(c, "lhs", x.lhs);
                try self.node(c, "rhs", x.rhs);
            },
            .unary => |x| {
                try self.put(" ");
                try self.put(#tag_name(x.op));
                try self.end();
                try self.node(c, "operand", x.operand);
            },
            .as_expr => |x| {
                try self.end();
                try self.node(c, "value", x.value);
                try self.node(c, "type", x.ty);
            },
            .in_expr => |x| {
                try self.put(if (x.negated) " not " else " ");
                try self.span(x.op_span);
                try self.end();
                try self.node(c, "value", x.value);
                try self.node(c, "set", x.set);
            },
            .lambda => |x| {
                try self.end();
                for (x.params) |p| {
                    try self.plain(c, "lparam", "");
                    try self.capture(c + 1, "pattern", p.pattern);
                    try self.opt(c + 1, "type", p.ty);
                }
                try self.opt(c, "body", x.body);
            },
            .fn_type => |x| {
                try self.flag(x.closure, "closure");
                try self.end();
                try self.nodes(c, "param", x.params);
                try self.opt(c, "ret", x.ret);
            },
            .query => |x| {
                try self.put(" ");
                try self.put(#tag_name(x.into));
                try self.put(" ");
                try self.span(x.select_span);
                try self.put(" ");
                try self.span(x.into_span);
                try self.end();
                for (x.clauses) |qc| {
                    try self.begin(c, "clause ");
                    try self.put(#tag_name(qc.kind));
                    try self.name_at(qc.name, qc.name_span);
                    try self.put(" ");
                    try self.span(qc.span);
                    try self.end();
                    try self.opt(c + 1, "expr", qc.expr);
                    try self.opt(c + 1, "key_l", qc.key_l);
                    try self.opt(c + 1, "key_r", qc.key_r);
                    for (qc.keys) |k| {
                        try self.plain(c + 1, "key", if (k.desc) "desc" else "");
                        try self.node(c + 2, "expr", k.expr);
                    }
                }
                try self.opt(c, "select", x.select);
                try self.opt(c, "group_key", x.group_key);
                try self.opt(c, "alloc", x.alloc);
            },
            .if_expr => |x| {
                try self.end();
                try self.capture(c, "capture", x.capture);
                try self.capture(c, "else_capture", x.else_capture);
                try self.node(c, "cond", x.cond);
                try self.node(c, "then", x.then);
                try self.opt(c, "else", x.otherwise);
            },
            .block => |x| {
                try self.put(" ");
                try self.q(x.label);
                try self.end();
                try self.nodes(c, "stmt", x.stmts);
            },
            .while_loop => |x| {
                try self.put(" ");
                try self.q(x.label);
                try self.end();
                try self.attrs(c, x.attrs);
                try self.capture(c, "capture", x.capture);
                try self.node(c, "cond", x.cond);
                try self.opt(c, "cont", x.cont);
                try self.node(c, "body", x.body);
            },
            .for_loop => |x| {
                try self.put(" ");
                try self.q(x.label);
                try self.flag(x.is_inline, "inline");
                try self.flag(x.is_await, "await");
                try self.end();
                try self.attrs(c, x.attrs);
                try self.nodes(c, "operand", x.operands);
                for (x.captures) |*cp| try self.capture(c, "capture", cp);
                try self.node(c, "body", x.body);
            },
            .range => |x| {
                if (x.inclusive) try self.put(" inclusive");
                try self.end();
                try self.node(c, "lo", x.lo);
                try self.opt(c, "hi", x.hi);
            },
            .switch_expr => |x| {
                if (x.label.len > 0) {
                    try self.put(" ");
                    try self.q(x.label);
                }
                try self.end();
                try self.node(c, "operand", x.operand);
                for (x.prongs) |p| {
                    try self.begin(c, "prong ");
                    try self.span(p.span);
                    try self.flag(p.is_inline, "inline");
                    try self.flag(p.is_else, "else");
                    try self.end();
                    try self.nodes(c + 1, "item", p.items);
                    for (p.captures) |*cp| try self.capture(c + 1, "capture", cp);
                    try self.opt(c + 1, "guard", p.guard);
                    try self.opt(c + 1, "body", p.body);
                }
            },
            .switch_range => |x| {
                try self.end();
                try self.node(c, "lo", x.lo);
                try self.node(c, "hi", x.hi);
            },
            .return_expr => |v| {
                try self.end();
                try self.opt(c, "value", v);
            },
            .break_expr => |x| {
                try self.put(" ");
                try self.q(x.label);
                try self.end();
                try self.opt(c, "value", x.value);
            },
            .continue_expr => |x| {
                try self.put(" ");
                try self.q(x.label);
                try self.end();
                try self.opt(c, "value", x.value);
            },
            .ptr_type => |x| {
                // 旗标之间一个空格，第一个前面也是一个（同 C++ 的 flags(…).substr(1) 再接在空格后面）
                try self.flag(x.is_const, "const");
                try self.flag(x.is_volatile, "volatile");
                try self.flag(x.many, "many");
                try self.flag(x.zero_end, "zero_end");
                try self.end();
                try self.node(c, "elem", x.elem);
            },
            .slice_type => |x| {
                try self.flag(x.is_const, "const");
                try self.flag(x.zero_end, "zero_end");
                try self.end();
                try self.node(c, "elem", x.elem);
            },
            .array_type => |x| {
                try self.end();
                try self.node(c, "len", x.len);
                try self.node(c, "elem", x.elem);
            },
            .optional_type => |e| {
                try self.end();
                try self.node(c, "elem", e);
            },
            .container_type => |x| {
                try self.put(switch (x.kind) {
                    .struct_ => " struct",
                    .enum_ => " enum",
                    .union_ => " union",
                });
                try self.flag(x.tag_enum, "tag_enum");
                try self.flag(x.packed, "packed");
                try self.end();
                try self.opt(c, "tag", x.tag);
                try self.fields(c, "field", x.fields);
                try self.nodes(c, "decl", x.decls);
            },
            .interface_type => |x| {
                try self.end();
                try self.nodes(c, "method", x.methods);
                try self.nodes(c, "use", x.uses);
                try self.fields(c, "assoc", x.assoc);
            },
            .error_set_type => |names| {
                try self.end();
                for (names) |ns| {
                    try self.begin(c, "name");
                    try self.name_at(ns.name, ns.span);
                    try self.end();
                }
            },
            .error_union_type => |x| {
                try self.end();
                try self.opt(c, "set", x.set);
                try self.node(c, "payload", x.payload);
            },
            .var_decl => |x| {
                try self.name_at(x.name, x.name_span);
                try self.flag(x.is_const, "const");
                try self.flag(x.is_pub, "pub");
                try self.flag(x.is_threadlocal, "threadlocal");
                try self.flag(x.is_extern, "extern");
                try self.flag(x.is_ctor, "ctor");
                try self.flag(x.is_test, "test");
                try self.flag(x.is_comptime, "comptime");
                try self.end();
                try self.attrs(c, x.attrs);
                try self.params(c, x.params);
                try self.capture(c, "pattern", x.pattern);
                try self.opt(c, "type", x.ty);
                try self.opt(c, "value", x.value);
            },
            .fn_decl => |x| {
                try self.name_at(x.name, x.name_span);
                try self.flag(x.is_pub, "pub");
                try self.flag(x.is_export, "export");
                try self.flag(x.is_extern, "extern");
                try self.flag(x.is_inline, "inline");
                try self.flag(x.is_arrow, "arrow");
                try self.flag(x.is_async, "async");
                try self.flag(x.is_test, "test");
                try self.flag(x.is_variadic, "variadic");
                try self.end();
                try self.attrs(c, x.attrs);
                try self.params(c, x.params);
                try self.opt(c, "ret", x.ret);
                for (x.where) |w| {
                    try self.begin(c, "where ");
                    try self.span(w.span);
                    try self.end();
                    try self.opt(c + 1, "subject", w.subject);
                    try self.opt(c + 1, "iface", w.iface);
                }
                try self.opt(c, "body", x.body);
            },
            .use_decl => |t| {
                try self.end();
                try self.node(c, "target", t);
            },
            .test_decl => |x| {
                try self.name_at(x.name, x.name_span);
                try self.flag(x.is_bench, "bench");
                try self.end();
                try self.attrs(c, x.attrs);
                for (x.fuzz) |p| {
                    try self.capture(c, "fuzz", p.pattern);
                    try self.opt(c + 1, "type", p.ty);
                }
                if (x.table) |t| try self.node(c, "table", t) else try self.opt(c, "body", x.body);
            },
            .import_decl => |x| {
                try self.put(" ");
                try self.num(x.dots);
                try self.put(" \"");
                for (x.path, 0..) |seg, i| {
                    if (i > 0) try self.put(".");
                    try self.put(seg);
                }
                try self.put("\" ");
                try self.span(x.path_span);
                try self.flag(x.is_pub, "pub");
                try self.flag(x.is_auto, "auto");
                try self.flag(x.glob, "glob");
                if (x.alias.len > 0) {
                    try self.put(" as");
                    try self.name_at(x.alias, x.alias_span);
                }
                try self.end();
                for (x.items) |it| {
                    try self.begin(c, "item");
                    try self.name_at(it.name, it.span);
                    try self.end();
                }
                try self.attrs(c, x.attrs);
            },
            .defer_stmt => |x| {
                try self.flag(x.on_error, "errdefer");
                try self.end();
                try self.capture(c, "capture", x.capture);
                try self.node(c, "body", x.body);
            },
            .assign => |x| {
                try self.put(" ");
                try self.put(#tag_name(x.op));
                try self.end();
                try self.node(c, "lhs", x.lhs);
                try self.node(c, "rhs", x.rhs);
            },
            .unsupported => |what| {
                try self.put(" ");
                try self.q(what);
                try self.end();
            },
            .null_lit, .undefined_lit, .unreachable_lit, .self_type, .error_node => try self.end(),
        }
    }
};

// 整个文件：一行一个声明（角色 decl）和它的子树，最后一行上下文关键字的位置；out 从 a 分配
pub fn dump(a: mem.Allocator, out: *List(u8), m: *const Module) mem.Error!void {
    var d = Dumper{ .a, .out };
    for (m.decls) |n| try d.node(0, "decl", n);
    try d.put("keywords");
    for (m.keywords) |s| {
        try d.put(" ");
        try d.span(s);
    }
    try d.end();
}

// 一个字符串当带引号的写（诊断的改法也用）
pub fn quote(a: mem.Allocator, out: *List(u8), s: []const u8) mem.Error!void {
    var d = Dumper{ .a, .out };
    try d.q(s);
}

pub fn put_span(a: mem.Allocator, out: *List(u8), s: Span) mem.Error!void {
    var d = Dumper{ .a, .out };
    try d.span(s);
}
