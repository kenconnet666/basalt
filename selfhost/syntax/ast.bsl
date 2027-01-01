//*
语法树（语法分析 parser.bsl 出它）：节点是一个带标签的联合，子节点是指针；整棵树、解过转义的字符串、数组都从一个 Arena 分配，
文件改了整块扔。名字是指向源码的切片。

节点的结构体里，字段按源码里写的先后排：遍历（children）、转储照字段的次序走，加了节点、字段它们不用改。

dump：一行一个节点“角色 种类 起-止 字段=值……”、子节点缩进两格，最后一行是上下文关键字的位置（basalt dump ast）。
*//

import std.core.mem;
import std.core.collections.{RawList};
import .lexer.{Tok};

pub const Span = struct {
    begin: u32 = 0,
    end: u32 = 0,

    // 从 self 的开头到 other 的结尾。other 在前面（少了东西、位置照前一个记号算的）时是空的一段，不倒着
    pub fn to(self: Span, other: Span) Span {
        return .{ .begin = self.begin, .end = #max(self.begin, other.end) };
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
    spec: []const u8 = "", // 格式；宽度、精度是算出来的（{s:<{w}}、{x:.{n}}）在这里写作 {}
    wide: ?*Node = null, // {s:<{w}} 的 w
    digits: ?*Node = null, // {x:.{n}} 的 n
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
    // 没用到不报 S103。编译器合成的：SQL 查询的范围变量当 lambda 的参数（用在 on、group 这些别的子句里）；
    // 没带改法的 C 式 for 的变量（“改名 _i”的改法套上去就不是数数的样子了）
    quiet: bool = false,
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

// 查询的一步（链式的写法拼出来的，front/sema/query_chain.bsl）：expr 是源、条件、分组的值，join 的条件是一个相等时两边的键在 key_l / key_r、别的条件整个在 key_l，group 的键在 key_l
pub const ClauseKind = enum { from, where, join, left_join, right_join, orderby, group };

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

pub const Query = struct {
    clauses: []QueryClause,
    select: ?*Node = null,
    select_span: Span = .{},
    params: []RangeParam = &.{}, // 链上各个 lambda 的参数（登记给 LSP）
};

// 查询链的 lambda 的一个参数。first：同名的第一次写在哪（跳到它，改名一起改）；clause：在 Query.clauses 的第几个子句里（select 的是 clauses.len）
pub const RangeParam = struct { name: []const u8, at: Span, first: Span, clause: usize };

// 结构体的字段、枚举的成员、联合的变体、接口的关联类型
pub const FieldDecl = struct {
    name: []const u8 = "",
    span: Span = .{},
    ty: ?*Node = null,
    attrs: []Attr = &.{},
    value: ?*Node = null,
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
    alias: []const u8 = "", // import .geo.{dot as geo_dot} 的 geo_dot：这个文件里叫这个名字
    alias_span: Span = .{},

    /// 这个文件里绑的名字
    pub fn bound(self: *const NameSpan) []const u8 {
        return if (self.alias.len != 0) self.alias else self.name;
    }

    /// 这一项到哪里为止（连着 as 别名）
    pub fn end(self: *const NameSpan) u32 {
        return if (self.alias.len != 0) self.alias_span.end else self.span.end;
    }
};

pub const TypedInit = struct { ty: *Node, items: []InitItem };
pub const FieldExpr = struct { base: *Node, name: []const u8, name_span: Span, opt: bool = false };
pub const IndexExpr = struct { base: *Node, index: *Node, more: []*Node = &.{} };
pub const SliceExpr = struct { base: *Node, lo: *Node, hi: ?*Node };
pub const Catch = struct { lhs: *Node, rhs: *Node, capture: ?*Capture, op_span: Span };
pub const Call = struct { callee: *Node, args: []*Node };
pub const BuiltinCall = struct { name: []const u8, args: []*Node, keep: ?*Keep = null };
pub const Keep = struct { names: []NameSpan }; // #fn_box 第二个实参前面的 [x, y]
pub const Binary = struct { op: Tok, op_span: Span, lhs: *Node, rhs: *Node };
pub const IsBind = struct { is: *Node, name: *Capture }; // x is T 名字：is 是 x is T 那个 Binary
pub const Unary = struct { op: Tok, operand: *Node };
pub const AsExpr = struct { value: *Node, ty: *Node };
pub const InExpr = struct { value: *Node, set: *Node, op_span: Span, negated: bool };
pub const Lambda = struct { params: []LambdaParam = &.{}, body: ?*Node = null };
pub const FnType = struct {
    params: []*Node,
    ret: ?*Node,
    closure: bool,
    variadic: bool = false, // *fn (i32, ...) i32：C 的变参函数的指针
    names: []Span = &.{}, // Fn(line: u32, text: []const u8) 里参数的名字（只给人看）：有一个写了就一个参数一项，没写的是空的
};
pub const If = struct { cond: *Node, then: *Node, otherwise: ?*Node, capture: ?*Capture, else_capture: ?*Capture };
pub const Block = struct { stmts: []*Node };
pub const While = struct {
    attrs: []Attr = &.{},
    label: []const u8,
    cond: *Node,
    capture: ?*Capture,
    cont: ?*Node,
    body: *Node
};
pub const For = struct {
    attrs: []Attr = &.{},
    label: []const u8,
    captures: []Capture,
    comptime_source: bool = false,
    operands: []*Node,
    body: *Node
};
// 老式裸区间的左端一律包含。数学区间由左右括号分别决定，省略端点只允许开括号。
pub const Range = struct { lo: ?*Node, hi: ?*Node, inclusive: bool, open_left: bool = false };
pub const Switch = struct { operand: *Node, prongs: []Prong, label: []const u8 = "" }; // 带标签的：分支里 continue :sw 值 再分派一次
pub const Continue = struct { label: []const u8, value: ?*Node = null }; // continue :sw 值（带标签的 switch）
pub const PtrType = struct {
    elem: *Node,
    is_const: bool,
    many: bool,
    zero_end: bool = false,
    is_volatile: bool = false
}; // *volatile T：syntax.md 第 19.3 节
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
    attrs: []Attr = &.{},
    name: []const u8,
    name_span: Span,
    params: []Param = &.{}, // 类型构造器的参数
    ty: ?*Node = null,
    value: ?*Node = null,
    is_const: bool = false,
    is_pub: bool = false,
    is_threadlocal: bool = false,
    is_extern: bool = false,
    is_ctor: bool = false,
    pattern: ?*Capture = null, // 解构
    is_test: bool = false,
    is_comptime: bool = false,
};

pub const FnDecl = struct {
    attrs: []Attr = &.{},
    name: []const u8,
    name_span: Span,
    params: []Param = &.{},
    where: []WhereItem = &.{},
    ret: ?*Node = null,
    body: ?*Node = null,
    is_pub: bool = false,
    is_export: bool = false,
    is_extern: bool = false,
    is_test: bool = false,
    is_variadic: bool = false,
    is_comptime: bool = false, // comptime fn：体是编译期的代码，调它总在编译期算，不生成
};

// 类型 type_name（显示的名字，Outer.Inner、List(i32) 这种只看最里面那一段）里的函数能不能写成 x.f(…)：
// 第一个参数叫 self，或者类型是这个类型、指着它的指针（c: *Cx）。只看写法，和检查时按类型认的一致
pub fn receives(d: *const FnDecl, type_name: []const u8) bool {
    if (d.params.len == 0) return false;
    if (d.params[0].name == "self") return true;
    var t = d.params[0].ty ?? return false;
    while (t.data == .ptr_type and !t.data.ptr_type.many) t = t.data.ptr_type.elem;
    if (t.data == .call) t = t.data.call.callee;
    const name = switch (t.data) { .ident => |n| n, .field => |f| f.name, else => return false };
    var own = type_name;
    if (own.index_of("(")) |i| own = own[0..i];
    if (own.last_index_of(".")) |i| own = own[i + 1 ..];
    return name == "Self" or name == own;
}

pub const TestDecl = struct {
    attrs: []Attr = &.{},
    name: []const u8, // 解过转义的
    name_span: Span,
    is_bench: bool = false,
    is_fuzz: bool = false,
    fuzz: []LambdaParam = &.{}, // 模糊测试块的输入：|data|（字节），或者带类型的 |n: u16, s: []const u8|
    table: ?*Node = null, // 表测试的 for（它的体就是测试的体）
    body: ?*Node = null,
};

pub const Import = struct {
    attrs: []Attr = &.{},
    path: [][]const u8,
    path_span: Span = .{},
    dots: u32 = 0,
    is_pub: bool = false,
    is_auto: bool = false,
    glob: bool = false,
    items: []NameSpan = &.{},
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
    is_bind: IsBind,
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
    container_type: *Container, // 大的几种放在外面：每个节点都按最大的那种占地方（2026-12-26 从 80 字节降到 56）
    interface_type: *Interface,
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

pub const Defer = struct { body: *Node, on_error: bool = false, capture: ?*Capture = null }; // errdefer |e| …：是哪个错误

pub const Node = struct {
    span: Span,
    data: Data,
};

// 解析时见到的隐式依赖随语法树缓存。注释、字符串和同名的普通标识符都不引入模块。
pub const ModuleNeeds = struct {
    half_float: bool = false, // 类型或表达式中的 f16，按目标引入转换函数
    math_ops: bool = false,
    contains: bool = false,
    slices: bool = false, // @derive(.eq / .hash) 的结构体有切片的字段
    hash: bool = false, // #hash 或 @derive(.hash)
    fuzz_input: bool = false, // fuzz 块
    test_assertions: bool = false, // test、bench、fuzz 块或 test fn 里的断言
    test_snapshots: bool = false, // 检查快照调用要解析 std.diag.runner.expect_snapshot
    panic_text: bool = false, // #panic($"… {v}")：文字要运行时写
    assertions: bool = false, // 普通函数里的 #expect / #expect_error 或断言入口的外部声明
};

// 一个文件
pub const Module = struct {
    decls: []*Node,
    needs: ModuleNeeds = .{},
    keywords: []Span, // 当关键字用的上下文关键字的位置（LSP 的语义着色）
    // 语法上坏掉的语句 / 声明（从它的开头到解析接上的地方）：里面没解析对，检查器在这些范围里不再报（多半是连带的）
    broken: []Span = &.{},
    // 每个 .名字（枚举字面量、属性的实参 @inline(.always)）的名字的位置：LSP 兜底当枚举成员着色——类型算不出来、
    // 走不到的那支里没登记的也有颜色
    members: []Span = &.{},
    keeps_param: bool = false, // 有个参数标了 @keeps：检查器才沿着调用找局部变量的地址（dangling.bsl）
    init_names: []Span = &.{}, // 字面量里 .名字 = 值 的名字的位置：LSP 兜底当字段着色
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
        var x = old.*;
        const y = new.*;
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

/// 一个节点的直接子节点按写的先后放进 out（捕获、名字不算节点；表测试的体是表的 for 的体）
pub fn children(a: mem.Allocator, n: *const Node, out: *RawList(*Node)) void {
    switch (n.data) {
        .null_lit, .undefined_lit, .unreachable_lit, .self_type, .error_node => {},
        .test_decl => |t| {
            gather([]Attr, a, &t.attrs, out);
            gather([]LambdaParam, a, &t.fuzz, out);
            gather(?*Node, a, if (t.table != null) &t.table else &t.body, out);
        },
        else => |*x| gather(#TypeOf(x.*), a, x, out),
    }
}

fn gather(T: type, a: mem.Allocator, x: *const T, out: *RawList(*Node)) void {
    if (T == *Node) {
        out.push(a, x.*);
    } else if (T == Capture) {
        return; // 解构里只有名字
    } else if (#type_kind(T) == .pointer) {
        gather(#elem(T), a, x.*, out);
    } else if (#type_kind(T) == .optional) {
        if (x.*) |v| gather(#elem(T), a, &v, out);
    } else if (#type_kind(T) == .slice) {
        if (#type_kind(#elem(T)) == .struct_ or #type_kind(#elem(T)) == .pointer) {
            for *e in x.* { gather(#elem(T), a, e, out); }
        }
    } else if (#type_kind(T) == .struct_) {
        for f in #fields(T) { gather(f.type, a, &#field(x.*, f.name), out); }
    }
}

/// 先序遍历整棵子树（含 n 自己），一个个放进 out
pub fn walk(a: mem.Allocator, n: *Node, out: *RawList(*Node)) void {
    visit(a, n, |x| => out.push(a, x));
}

/// 先序遍历整棵子树（含 n 自己），每个交给 f：只看一遍的不用攒一张表
pub fn visit(a: mem.Allocator, n: *Node, f: Fn(*Node) void) void {
    var stack: RawList(*Node) = .{};
    defer stack.deinit(a);
    var kids: RawList(*Node) = .{};
    defer kids.deinit(a);
    stack.push(a, n);
    while (stack.items.len > 0) {
        const x = stack.items[^1];
        stack.items = stack.items[0..^1];
        f(x);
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

// 一行一个节点或者一条记录（属性、参数、分支……）：缩进、角色（在上一层的哪个字段里）、自己的字段；空的、假的不写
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

    fn begin(self: *Dumper, d: u32, role: []const u8) void {
        for _ in [0 .. d * 2) { self.out.push(self.a, ' '); }
        self.put(role);
    }

    fn end(self: *Dumper) void {
        self.out.push(self.a, '\n');
    }

    fn node(self: *Dumper, d: u32, role: []const u8, n: *const Node) void {
        self.begin(d, role);
        self.put(" ");
        self.put(#tag_name(n.data));
        self.put(" ");
        self.span(n.span);
        switch (n.data) {
            .null_lit, .undefined_lit, .unreachable_lit, .self_type, .error_node => self.end(),
            else => |*x| self.rest(#TypeOf(x.*), d, x),
        }
    }

    // 开了头的一行：写完自己的字段，下面的每个子节点、记录各一行
    fn rest(self: *Dumper, T: type, d: u32, x: *const T) void {
        self.own(T, "", x);
        self.end();
        self.below(T, d + 1, "value", x);
    }

    // 写在这一行上的：文字、数、开关、位置
    fn own(self: *Dumper, T: type, name: []const u8, x: *const T) void {
        if (T == Span) {
            if (x.begin == 0 and x.end == 0) return;
            self.label(name);
            self.span(x.*);
        } else if (T == bool) {
            if (name.len == 0) {
                self.put(if (x.*) " true" else " false");
            } else if (x.*) {
                self.put(" ");
                self.put(name);
            }
        } else if (T == u32) {
            if (x.* == 0 and name.len != 0) return;
            self.label(name);
            self.num(x.*);
        } else if (T == []const u8) {
            if (x.*.len == 0 and name.len != 0) return;
            self.label(name);
            self.q(x.*);
        } else if (T == [][]const u8) {
            for part in x.* {
                self.label(name);
                self.q(part);
            }
        } else if (#type_kind(T) == .enum_) {
            self.label(name);
            self.put(#tag_name(x.*));
        } else if (#type_kind(T) == .struct_) {
            for f in #fields(T) { self.own(f.type, f.name, &#field(x.*, f.name)); }
        } else if (#type_kind(T) == .pointer and T != *Node) {
            if (name.len == 0) self.own(#elem(T), "", x.*); // 按指针放的内容（*FnDecl）；字段里的（*Capture）自己占一行
        }
    }

    fn label(self: *Dumper, name: []const u8) void {
        self.put(" ");
        if (name.len == 0) return;
        self.put(name);
        self.put("=");
    }

    // 写在下面的：子节点、一条条记录
    fn below(self: *Dumper, T: type, d: u32, role: []const u8, x: *const T) void {
        if (T == *Node) {
            self.node(d, role, x.*);
        } else if (T == *Capture) {
            self.begin(d, role);
            self.rest(Capture, d, x.*);
        } else if (#type_kind(T) == .pointer) {
            self.below(#elem(T), d, role, x.*);
        } else if (#type_kind(T) == .optional) {
            if (x.*) |v| self.below(#elem(T), d, role, &v);
        } else if (#type_kind(T) == .slice) {
            if (#type_kind(#elem(T)) == .pointer) {
                for *e in x.* { self.below(#elem(T), d, role, e); }
            } else if (#type_kind(#elem(T)) == .struct_) {
                for *e in x.* {
                    self.begin(d, role);
                    self.rest(#elem(T), d, e);
                }
            }
        } else if (#type_kind(T) == .struct_) {
            for f in #fields(T) { self.below(f.type, d, f.name, &#field(x.*, f.name)); }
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
