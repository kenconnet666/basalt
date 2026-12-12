// 语法树。节点放在一个 BumpPtrAllocator 里（一个文件一块，文件改了整块扔，docs/compiler.md 第 4 节），
// 用 LLVM 式的 classof / isa / dyn_cast，不用 RTTI。名字是指向源码的 StringRef；字符串字面量解完转义以后放在同一块内存里。
// 语句和表达式不分家（if / while / for / 块 / return 都是表达式），声明也是节点（局部的 const / var 能出现在块里）。
#pragma once

#include "syntax/token.h"

#include <llvm/ADT/ArrayRef.h>
#include <llvm/ADT/STLFunctionalExtras.h>
#include <llvm/Support/Allocator.h>
#include <llvm/Support/Casting.h>

#include <optional>
#include <string>

namespace bs {

enum class NK : u8 {
    // 表达式
    ident,
    int_lit,
    float_lit,
    char_lit,
    string_lit,
    istring,
    bool_lit,
    null_lit,
    undefined_lit,
    unreachable_lit,
    self_type,
    enum_lit,
    anon_init,
    typed_init,
    field,
    index,
    slice,
    deref,
    unwrap,
    unwrap_error,
    error_lit,  // error.name
    try_expr,
    catch_expr,
    call,
    builtin_call,
    binary,
    unary,
    as_expr,
    in_expr,
    distinct_type,
    lambda,
    fn_type,
    comptime_expr,
    query,
    if_expr,
    block,
    while_loop,
    for_loop,
    range,
    switch_expr,
    switch_range,
    return_expr,
    break_expr,
    continue_expr,
    yield_expr,
    await_expr,
    // 类型
    ptr_type,
    slice_type,
    array_type,
    optional_type,
    container_type,
    interface_type,   // interface { … }
    infer_type,       // $T
    error_set_type,   // error { a, b }
    error_union_type, // E!T、!T
    // 语句、声明
    var_decl,
    fn_decl,
    use_decl,  // 接口里的 use Other;
    test_decl,
    import_decl,
    defer_stmt,
    assign,
    // 认得但这一批还不做的写法（语义层报 S005）、出错的地方
    unsupported,
    error_node,
};

struct Node {
    NK kind;
    Span span;
    Node(NK k, Span s) : kind(k), span(s) {}
};

template <NK K> struct NodeOf : Node {
    explicit NodeOf(Span s) : Node(K, s) {}
    static bool classof(const Node *n) { return n->kind == K; }
};

struct Attr {
    StringRef name; // 不带 @
    Span span;
    llvm::ArrayRef<Node *> args;
};

// ---------------------------------------------------------------- 表达式

struct Ident : NodeOf<NK::ident> {
    StringRef name;
    Ident(Span s, StringRef n) : NodeOf(s), name(n) {}
};
struct IntLit : NodeOf<NK::int_lit> {
    StringRef text; // 原样（带 _ 和前缀），语义层按要落的类型解
    IntLit(Span s, StringRef t) : NodeOf(s), text(t) {}
};
struct FloatLit : NodeOf<NK::float_lit> {
    StringRef text;
    FloatLit(Span s, StringRef t) : NodeOf(s), text(t) {}
};
struct CharLit : NodeOf<NK::char_lit> {
    u32 codepoint;
    CharLit(Span s, u32 cp) : NodeOf(s), codepoint(cp) {}
};
struct StringLit : NodeOf<NK::string_lit> {
    StringRef value; // 解过转义的字节
    StringLit(Span s, StringRef v) : NodeOf(s), value(v) {}
};
struct IStringPart {
    StringRef text;      // 文字（解过转义）；expr 不为空时是洞
    Node *expr = nullptr;
    StringRef spec;      // {x:spec} 的格式
    Span span;
};
struct IString : NodeOf<NK::istring> {
    llvm::ArrayRef<IStringPart> parts;
    IString(Span s, llvm::ArrayRef<IStringPart> p) : NodeOf(s), parts(p) {}
};
struct BoolLit : NodeOf<NK::bool_lit> {
    bool value;
    BoolLit(Span s, bool v) : NodeOf(s), value(v) {}
};
struct NullLit : NodeOf<NK::null_lit> { using NodeOf::NodeOf; };
struct UndefinedLit : NodeOf<NK::undefined_lit> { using NodeOf::NodeOf; };
struct UnreachableLit : NodeOf<NK::unreachable_lit> { using NodeOf::NodeOf; };
struct SelfType : NodeOf<NK::self_type> { using NodeOf::NodeOf; };
struct EnumLit : NodeOf<NK::enum_lit> {
    StringRef name; // .name
    EnumLit(Span s, StringRef n) : NodeOf(s), name(n) {}
};
struct InitItem {
    StringRef name; // .name = value；按位置的元素是空的
    Span name_span;
    Node *value;
    bool spread = false; // ..x：没写的字段照 x 的（syntax.md 第 5.1 节）
};
struct AnonInit : NodeOf<NK::anon_init> {
    llvm::ArrayRef<InitItem> items;
    AnonInit(Span s, llvm::ArrayRef<InitItem> i) : NodeOf(s), items(i) {}
};
struct TypedInit : NodeOf<NK::typed_init> {
    Node *type;
    llvm::ArrayRef<InitItem> items;
    TypedInit(Span s, Node *t, llvm::ArrayRef<InitItem> i) : NodeOf(s), type(t), items(i) {}
};
struct Field : NodeOf<NK::field> {
    Node *base;
    StringRef name;
    Span name_span;
    bool opt = false; // a?.name：a 没有值时整条链就是 null
    Field(Span s, Node *b, StringRef n, Span ns) : NodeOf(s), base(b), name(n), name_span(ns) {}
};
struct Index : NodeOf<NK::index> {
    Node *base, *index;
    llvm::ArrayRef<Node *> more; // g[x, y] 里 x 后面的
    Index(Span s, Node *b, Node *i) : NodeOf(s), base(b), index(i) {}
};
struct SliceExpr : NodeOf<NK::slice> {
    Node *base, *lo, *hi; // hi 为空：到末尾
    SliceExpr(Span s, Node *b, Node *l, Node *h) : NodeOf(s), base(b), lo(l), hi(h) {}
};
struct Deref : NodeOf<NK::deref> {
    Node *base;
    Deref(Span s, Node *b) : NodeOf(s), base(b) {}
};
struct Call : NodeOf<NK::call> {
    Node *callee;
    llvm::ArrayRef<Node *> args;
    Node *trailing; // 尾随块（这一批不做）
    Call(Span s, Node *c, llvm::ArrayRef<Node *> a, Node *t) : NodeOf(s), callee(c), args(a), trailing(t) {}
};
struct BuiltinCall : NodeOf<NK::builtin_call> {
    StringRef name; // 不带 #
    llvm::ArrayRef<Node *> args;
    llvm::ArrayRef<StringRef> keep; // #fn_box(a, [x, y] |e| …) 的 [x, y]：按值拷进上下文的外层变量
    llvm::ArrayRef<Span> keep_spans;
    bool has_keep = false;
    BuiltinCall(Span s, StringRef n, llvm::ArrayRef<Node *> a) : NodeOf(s), name(n), args(a) {}
};
struct Binary : NodeOf<NK::binary> {
    Tok op;
    Span op_span;
    Node *lhs, *rhs;
    Binary(Span s, Tok o, Span os, Node *l, Node *r) : NodeOf(s), op(o), op_span(os), lhs(l), rhs(r) {}
};
struct Unary : NodeOf<NK::unary> {
    Tok op; // - -% ! ~ &
    Node *operand;
    Unary(Span s, Tok o, Node *e) : NodeOf(s), op(o), operand(e) {}
};
// Fn(A, B) R（函数 + 上下文）/ fn (A, B) R（只在 *fn 里：C 的函数指针）：syntax.md 第 13 节
struct FnTypeExpr : NodeOf<NK::fn_type> {
    llvm::ArrayRef<Node *> params;
    Node *ret = nullptr;
    bool closure = false; // Fn(…) R
    FnTypeExpr(Span s) : NodeOf(s) {}
};
struct Capture;
// |a, b: i32, .{ .x, .y }| 表达式 / { 语句 }：参数的类型从要它的地方推（也能写）
struct LambdaParam {
    const Capture *pattern;
    Node *type = nullptr;
};
struct Lambda : NodeOf<NK::lambda> {
    llvm::ArrayRef<LambdaParam> params;
    Node *body = nullptr; // Block：体是语句；别的：一个表达式（值就是它）
    Lambda(Span s) : NodeOf(s) {}
};
// distinct f32：和底下的类型一样表示、不和别的混的新类型（只在 const X = distinct T; 里）
struct DistinctExpr : NodeOf<NK::distinct_type> {
    Node *base;
    DistinctExpr(Span s, Node *b) : NodeOf(s), base(b) {}
};
struct AsExpr : NodeOf<NK::as_expr> {
    Node *value, *type;
    AsExpr(Span s, Node *v, Node *t) : NodeOf(s), value(v), type(t) {}
};
// x in xs（xs.contains(x)）、x in lo..hi（lo <= x and x < hi）：syntax.md 第 6 节
struct InExpr : NodeOf<NK::in_expr> {
    Node *value, *set; // set 是 Range 时是区间
    Span op_span;
    InExpr(Span s, Node *v, Node *st, Span op) : NodeOf(s), value(v), set(st), op_span(op) {}
};
struct Capture;
struct If : NodeOf<NK::if_expr> {
    Node *cond, *then, *otherwise; // otherwise 可以为空
    const Capture *capture = nullptr;      // if (opt) |v|
    const Capture *else_capture = nullptr; // else |e|（错误联合）
    If(Span s, Node *c, Node *t, Node *o) : NodeOf(s), cond(c), then(t), otherwise(o) {}
};
// error.name
struct ErrorLit : NodeOf<NK::error_lit> {
    StringRef name;
    ErrorLit(Span s, StringRef n) : NodeOf(s), name(n) {}
};
// comptime e：编译期算，结果是常量；value 是 Block 的是 comptime { … } 块（语句或者顶层的声明，syntax.md 第 16 节）
struct Comptime : NodeOf<NK::comptime_expr> {
    Node *value;
    Comptime(Span s, Node *v) : NodeOf(s), value(v) {}
};
// try e：e 是错误时原样往上交
struct Try : NodeOf<NK::try_expr> {
    Node *value;
    Try(Span s, Node *v) : NodeOf(s), value(v) {}
};
// e catch b / e catch |err| b
struct Catch : NodeOf<NK::catch_expr> {
    Node *lhs, *rhs;
    const Capture *capture = nullptr;
    Span op_span;
    Catch(Span s, Node *l, Node *r) : NodeOf(s), lhs(l), rhs(r) {}
};
// x.?：取可选的值（没有值时 debug 档停）
struct Unwrap : NodeOf<NK::unwrap> {
    Node *base;
    Unwrap(Span s, Node *b) : NodeOf(s), base(b) {}
};
// x.!：取 E!T 的值，出错就 panic（syntax.md 第 10 节）
struct UnwrapError : NodeOf<NK::unwrap_error> {
    Node *base;
    UnwrapError(Span s, Node *b) : NodeOf(s), base(b) {}
};
struct Block : NodeOf<NK::block> {
    llvm::ArrayRef<Node *> stmts;
    StringRef label;
    Block(Span s, llvm::ArrayRef<Node *> st, StringRef l) : NodeOf(s), stmts(st), label(l) {}
};
struct While : NodeOf<NK::while_loop> {
    Node *cond, *cont, *body; // cont：while (c) : (i += 1) 的"下一轮"
    StringRef label;
    const Capture *capture = nullptr; // while (opt) |v|：没有值就停
    llvm::ArrayRef<Attr> attrs;       // @unroll(4) / @vectorize(false) while (…)
    While(Span s, Node *c, Node *k, Node *b, StringRef l) : NodeOf(s), cond(c), cont(k), body(b), label(l) {}
};
struct Capture;
// 解构里的一个字段：.x（绑到同名的 x）、.x = name（改名）、.x = .{ … }（再套一层）
struct PatField {
    StringRef name;
    Span span;
    const Capture *sub = nullptr; // 为空：绑到同名的变量
};
// 捕获（也是模式）：|x|、|*x|、|_|、|.{ .x, .y = w, .z = .{ .a } }|
struct Capture {
    StringRef name; // _ 是不要
    Span span;
    bool by_ref = false;      // |*x|
    bool destructure = false; // |.{ … }|：按字段拆开
    bool positional = false;  // |.{ a, b }|：按位置拆开（元组，第三批）
    llvm::ArrayRef<PatField> fields;
};
// switch 的一个分支：值, 值, a...b => |捕获| where (守卫) 体；else 分支没有值
struct Prong {
    llvm::ArrayRef<Node *> items; // 常量、.名字、SwitchRange
    bool is_else = false;
    bool is_inline = false; // inline else / inline .a, .b：每个变体一份体（联合的载荷类型各不相同）
    llvm::ArrayRef<Capture> captures; // 联合的载荷（至多一个）
    Node *guard = nullptr;            // where (条件)
    Node *body = nullptr;
    Span span;
};
struct Switch : NodeOf<NK::switch_expr> {
    Node *operand;
    llvm::ArrayRef<Prong> prongs;
    StringRef label; // sw: switch (x) { … }：分支里 continue :sw 下一个值 再分派一次（syntax.md 第 7 节）
    Switch(Span s, Node *o, llvm::ArrayRef<Prong> p, StringRef l = {}) : NodeOf(s), operand(o), prongs(p), label(l) {}
};
// switch 分支里的闭区间 1...5
struct SwitchRange : NodeOf<NK::switch_range> {
    Node *lo, *hi;
    SwitchRange(Span s, Node *l, Node *h) : NodeOf(s), lo(l), hi(h) {}
};
// 查询写法（syntax.md 第 14 节）：from x in xs … select e [into list(a)]；子句按写的先后
struct OrderKey {
    Node *expr;
    bool desc = false;
};
struct QueryClause {
    enum class Kind : u8 { from, let, where, join, orderby, into } kind;
    StringRef name; // from / let / join 的变量；into 续接的新变量
    Span name_span;
    Node *expr = nullptr;  // from / join 的数据源、let 的值、where 的条件、into 前面 select 的值
    Node *key_l = nullptr; // join … on key_l equals key_r
    Node *key_r = nullptr;
    llvm::ArrayRef<OrderKey> keys; // orderby
    Span span;
};
struct Query : NodeOf<NK::query> {
    llvm::ArrayRef<QueryClause> clauses;
    Node *select = nullptr;    // 最后的 select（group 时是放进组里的值）
    Node *group_key = nullptr; // group e by k
    // into 什么：收进容器（list(a) / map(a) / set(a)），或者聚合（不分配，syntax.md 第 14.1 节）
    enum class Into : u8 { none, list, map, set, count, sum, min, max, first, last, any, all, avg } into = Into::none;
    Node *alloc = nullptr; // into list(a) / map(a) / set(a) 的分配器
    Span select_span, into_span;
    Query(Span s, llvm::ArrayRef<QueryClause> c) : NodeOf(s), clauses(c) {}
};
struct For : NodeOf<NK::for_loop> {
    llvm::ArrayRef<Node *> operands; // 切片、数组、区间（Range）
    llvm::ArrayRef<Capture> captures;
    Node *body;
    StringRef label;
    bool is_inline = false; // inline for：序列编译期就知道，每个元素把体查一遍、排开（syntax.md 第 16 节）
    bool is_await = false;  // for await (s) |x|：异步序列 co.Stream(T)，只在任务 / 流里
    llvm::ArrayRef<Attr> attrs; // @unroll(4) / @vectorize(false) for (…)
    For(Span s, llvm::ArrayRef<Node *> o, llvm::ArrayRef<Capture> c, Node *b, StringRef l)
        : NodeOf(s), operands(o), captures(c), body(b), label(l) {}
};
// test "名字" { … } / test "名字" for (cases) |c| { … }（build.md 第 3 节）：表测试的头照 for 循环的写法，table 的 body 就是测试的体
struct TestDecl : NodeOf<NK::test_decl> {
    StringRef name; // 解过转义的
    Span name_span;
    bool is_bench = false; // bench "名字" { … }：basalt bench 跑，没有表的写法
    const Capture *fuzz = nullptr; // fuzz "名字" |data| { … }：模糊测试块，data 是 []const u8（syntax.md 第 18 节）
    const For *table = nullptr;
    Node *body = nullptr;
    llvm::ArrayRef<Attr> attrs; // 只认 @allow
    TestDecl(Span s, StringRef n, Span ns) : NodeOf(s), name(n), name_span(ns) {}
};
struct Range : NodeOf<NK::range> {
    Node *lo, *hi; // hi 为空：不封顶（for 里和别的序列一起用）
    bool inclusive; // ..=
    Range(Span s, Node *l, Node *h, bool inc) : NodeOf(s), lo(l), hi(h), inclusive(inc) {}
};
struct Return : NodeOf<NK::return_expr> {
    Node *value;
    Return(Span s, Node *v) : NodeOf(s), value(v) {}
};
// yield x：生成器（async fn 返回 co.Gen(T)）给出一个值、挂起（syntax.md 第 19.1 节）
struct Yield : NodeOf<NK::yield_expr> {
    Node *value;
    Yield(Span s, Node *v) : NodeOf(s), value(v) {}
};
// await t：等任务做完、拿它的结果（只在返回 co.Task(T) 的 async fn 里）
struct Await : NodeOf<NK::await_expr> {
    Node *value;
    Await(Span s, Node *v) : NodeOf(s), value(v) {}
};
struct Break : NodeOf<NK::break_expr> {
    StringRef label;
    Node *value;
    Break(Span s, StringRef l, Node *v) : NodeOf(s), label(l), value(v) {}
};
struct Continue : NodeOf<NK::continue_expr> {
    StringRef label;
    Node *value = nullptr; // continue :sw 值：带标签的 switch 拿它再分派一次
    Continue(Span s, StringRef l, Node *v = nullptr) : NodeOf(s), label(l), value(v) {}
};

// ---------------------------------------------------------------- 类型

struct PtrTypeExpr : NodeOf<NK::ptr_type> {
    Node *elem;
    bool is_const, many; // many：[*]T
    bool zero_end = false; // [*:0]T
    PtrTypeExpr(Span s, Node *e, bool c, bool m) : NodeOf(s), elem(e), is_const(c), many(m) {}
};
struct SliceTypeExpr : NodeOf<NK::slice_type> {
    Node *elem;
    bool is_const;
    bool zero_end = false; // [:0]T
    SliceTypeExpr(Span s, Node *e, bool c) : NodeOf(s), elem(e), is_const(c) {}
};
struct ArrayTypeExpr : NodeOf<NK::array_type> {
    Node *len, *elem;
    ArrayTypeExpr(Span s, Node *l, Node *e) : NodeOf(s), len(l), elem(e) {}
};
// $T：从实参推出来的类型参数（只在泛型函数的参数类型里，第一次出现就是声明）
struct InferTypeExpr : NodeOf<NK::infer_type> {
    StringRef name; // 不带 $
    InferTypeExpr(Span s, StringRef n) : NodeOf(s), name(n) {}
};
struct OptionalTypeExpr : NodeOf<NK::optional_type> {
    Node *elem;
    OptionalTypeExpr(Span s, Node *e) : NodeOf(s), elem(e) {}
};
struct ErrorSetExpr : NodeOf<NK::error_set_type> {
    llvm::ArrayRef<StringRef> names;
    llvm::ArrayRef<Span> spans;
    ErrorSetExpr(Span s, llvm::ArrayRef<StringRef> n, llvm::ArrayRef<Span> sp) : NodeOf(s), names(n), spans(sp) {}
};
struct ErrorUnionTypeExpr : NodeOf<NK::error_union_type> {
    Node *set; // 为空：!T（任何错误）
    Node *payload;
    ErrorUnionTypeExpr(Span s, Node *e, Node *p) : NodeOf(s), set(e), payload(p) {}
};
struct VarDecl;
struct FnDecl;
// 结构体的字段（名字: 类型 = 默认值）、枚举的成员（名字 = 值）、联合的变体（名字: 载荷的类型，没有载荷的只有名字）
struct FieldDecl {
    StringRef name;
    Span span;
    Node *type = nullptr;
    Node *value = nullptr;
    llvm::ArrayRef<Attr> attrs;
};
enum class ContainerKind : u8 { struct_, enum_, union_ };
struct ContainerTypeExpr : NodeOf<NK::container_type> {
    ContainerKind ckind;
    Node *tag = nullptr;   // enum(u8) 的 u8、union(Color) 的 Color
    bool tag_enum = false; // union(enum)：标签是编译器造的枚举
    llvm::ArrayRef<FieldDecl> fields;
    llvm::ArrayRef<Node *> decls; // 方法、常量
    ContainerTypeExpr(Span s, ContainerKind k, llvm::ArrayRef<FieldDecl> f, llvm::ArrayRef<Node *> d) : NodeOf(s), ckind(k), fields(f), decls(d) {}
    const char *kind_name() const { return ckind == ContainerKind::struct_ ? "struct" : ckind == ContainerKind::enum_ ? "enum" : "union"; }
    bool packed = false; // packed struct(u8)：tag 是底下的整数
};
// interface { fn area(self: *const Self) f32; fn describe(…) void { … }; use Other; const Item: type; }（syntax.md 第 12.1 节）
struct InterfaceExpr : NodeOf<NK::interface_type> {
    llvm::ArrayRef<FnDecl *> methods; // 带体的是默认实现
    llvm::ArrayRef<Node *> uses;      // use Other; 带进它的方法
    llvm::ArrayRef<FieldDecl> assoc;  // 关联的类型和常量：const Item: type;
    InterfaceExpr(Span s) : NodeOf(s) {}
};
// use Other;（只在接口里；写在结构体里时检查报错）
struct UseDecl : NodeOf<NK::use_decl> {
    Node *target;
    UseDecl(Span s, Node *t) : NodeOf(s), target(t) {}
};

// ---------------------------------------------------------------- 语句、声明

struct Param {
    StringRef name;
    Span span;
    llvm::ArrayRef<Attr> attrs; // 参数上没有属性：写了检查报 S025
    Node *type = nullptr;
    Node *value = nullptr; // 默认值（调用处补，syntax.md 第 4 节）
    bool is_comptime = false;
    bool is_noalias = false;
};
struct VarDecl : NodeOf<NK::var_decl> {
    StringRef name;
    Span name_span;
    Node *type = nullptr, *value = nullptr; // 都可以为空（var x: T; 没有初值）
    bool is_const = false, is_pub = false, is_threadlocal = false, is_extern = false;
    llvm::ArrayRef<Attr> attrs;
    llvm::ArrayRef<Param> params;        // 类型构造器 const List(T: type) = struct { … }（syntax.md 第 12 节）的参数
    bool is_ctor = false;
    const Capture *pattern = nullptr;    // const .{ .x, .y } = p; / const .{ a, b } = pair;：解构（没有 name，syntax.md 第 3 节）
    bool is_test = false;                // test const x = …;：只在测试构建里有（build.md 第 3 节）
    bool is_comptime = false;            // comptime var / comptime const：只在编译期有（类型函数、comptime { … } 里就是普通的变量）
    VarDecl(Span s, StringRef n, Span ns) : NodeOf(s), name(n), name_span(ns) {}
};
// where T: Shape（syntax.md 第 12.1 节）：subject 是类型参数（或 I.Item），iface 是接口
struct WhereItem {
    Node *subject = nullptr;
    Node *iface = nullptr;
    Span span;
};
struct FnDecl : NodeOf<NK::fn_decl> {
    StringRef name;
    Span name_span;
    llvm::ArrayRef<Param> params;
    Node *ret = nullptr;  // 返回类型
    Node *body = nullptr; // 块；=> 写的是一个表达式；extern 的为空
    bool is_pub = false, is_export = false, is_extern = false, is_inline = false, is_arrow = false;
    bool is_async = false;    // async fn：协程（返回类型决定是哪种，syntax.md 第 19.1 节）
    bool is_test = false;     // test fn …：只在测试构建里有（build.md 第 3 节）
    bool is_variadic = false; // extern fn printf(fmt: [*]const u8, ...) i32
    llvm::ArrayRef<Attr> attrs;
    llvm::ArrayRef<WhereItem> where;
    FnDecl(Span s, StringRef n, Span ns) : NodeOf(s), name(n), name_span(ns) {}
};
// import 的写法（build.md 第 1 节）：import std.core.io; / import .geo; / import ..util.text; / import .geo.{Vec2, dot}; / import .geo.*; /
// import std.core.fmt as f; / pub import …（转出）/ auto import …（写在文件夹的 index.bsl 里：这个文件夹的自动导入）
struct ImportItem {
    StringRef name;
    Span span;
};
struct ImportDecl : NodeOf<NK::import_decl> {
    llvm::ArrayRef<StringRef> path; // import std.core.io; → { std, core, io }；import .geo; → { geo }
    Span path_span;
    unsigned dots = 0; // 0：包名开头（std.core.io）；1：这个文件所在的文件夹（.geo）；2：往上一层（..util）
    bool is_pub = false, is_auto = false;
    bool glob = false;                // import .geo.*;
    llvm::ArrayRef<ImportItem> items; // import .geo.{Vec2, dot};
    llvm::ArrayRef<Attr> attrs;       // 只认 @allow(.unused_import)
    StringRef alias;                  // import std.core.fmt as f;
    Span alias_span;
    ImportDecl(Span s) : NodeOf(s) {}
    // 没有 {…}、* 时绑的名字：别名，或者路径的最后一段
    StringRef bound_name() const { return !alias.empty() ? alias : path.empty() ? StringRef() : path.back(); }
};
struct Defer : NodeOf<NK::defer_stmt> {
    Node *body;
    bool on_error = false;            // errdefer：只在出错离开时跑
    const Capture *capture = nullptr; // errdefer |e|
    Defer(Span s, Node *b) : NodeOf(s), body(b) {}
};
struct Assign : NodeOf<NK::assign> {
    Tok op; // = += -= …
    Node *lhs, *rhs;
    Assign(Span s, Tok o, Node *l, Node *r) : NodeOf(s), op(o), lhs(l), rhs(r) {}
};
struct Unsupported : NodeOf<NK::unsupported> {
    const char *what; // 报错的整句话：是什么写法、改成怎么写（"'while … else' isn't part of basalt: …"）
    Unsupported(Span s, const char *w) : NodeOf(s), what(w) {}
};
struct ErrorNode : NodeOf<NK::error_node> { using NodeOf::NodeOf; };

// 一个文件
struct Module {
    const SourceFile *src = nullptr;
    llvm::ArrayRef<Node *> decls;
    llvm::ArrayRef<Span> keywords; // 当关键字用的上下文关键字（test、where、scope、take、from … select……）的位置：LSP 的语义着色
};

// 一个文件的语法树的内存
class AstArena {
public:
    template <class T, class... A> T *make(A &&...args) { return new (alloc_.Allocate<T>()) T(std::forward<A>(args)...); }
    template <class T> llvm::ArrayRef<T> copy(llvm::ArrayRef<T> items) {
        if (items.empty()) return {};
        T *p = alloc_.Allocate<T>(items.size());
        std::uninitialized_copy(items.begin(), items.end(), p);
        return {p, items.size()};
    }
    StringRef copy(StringRef s) {
        char *p = alloc_.Allocate<char>(s.size() + 1);
        memcpy(p, s.data(), s.size());
        p[s.size()] = 0;
        return {p, s.size()};
    }

private:
    llvm::BumpPtrAllocator alloc_;
};

Module parse(const SourceFile &src, const std::vector<Token> &tokens, AstArena &arena, Diags &diags);

// 遍历（ast.cpp）：n 的直接子节点按写的先后交给 f（空的跳过）；walk 是先序遍历整棵子树（含 n 自己）
void for_each_child(const Node *n, llvm::function_ref<void(const Node *)> f);
void walk(const Node *n, llvm::function_ref<void(const Node *)> f);

// 转储（ast.cpp，basalt dump ast、C 接口的 bs_parse）：一行一个节点“角色 种类 起-止 字段……”、子节点缩进两格，最后一行是上下文关键字的位置；
// 诊断一行一条“! 编号 起 止 说法”、改法跟在后面。用 basalt 写的语法（selfhost/syntax/parser.bsl）照同样的写法转储、逐行对照
std::string dump_ast(const Module &m);
std::string dump_diags(const Diags &diags);
std::string dump_quote(StringRef s); // 转储里带引号的字符串（" 和 \ 前面加 \，控制字符写成 \xNN）

// 格式化（format.cpp，basalt fmt、LSP 的 formatting）：只动空白，换行和注释照原样留；语法错的、
// 格式化完记号或注释对不上原文的（格式化器的错）返回 nullopt，绝不改坏代码
std::optional<std::string> format_source(const SourceFile &src);

} // namespace bs
