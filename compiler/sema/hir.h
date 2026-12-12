// 检查过的中间表示（HIR）：语义层的产物、生成 IR 的输入。每个表达式带类型，名字都已经解析到 Local / Global / Function；
// 隐式的转换、自动取地址、自动解引用都写成显式的节点；for 已经拆成 while + 隐藏的下标变量（syntax.md 第 11 节等价的 C 那样）。
// 和写法基本一一对应（调试信息、报错位置都在节点的 span 上），不做优化。
#pragma once

#include "sema/types.h"

#include <llvm/ADT/APInt.h>

#include <functional>

namespace bs {
// --sanitize=address / thread（第八批）：生成时加消毒器的 pass、链它的运行时；builtin.sanitize 让 std 按它换做法（mem.Gpa 直接走系统分配）
enum class Sanitizer : u8 { none, address, thread };
} // namespace bs

namespace bs::hir {

struct Stmt;
struct Block;

struct Local {
    std::string name;
    Type *type;
    Span span;
    bool is_mut = false;   // var
    bool is_param = false;
    bool hidden = false;   // 编译器自己加的（for 的下标、长度）：不进调试信息
    // 检查时记的（警告用）：用到过（S103）；整个交出去过或者调过 deinit（S106）
    bool used = false, released = false;
    bool copied = false, reassigned = false; // 整个当值用过（按值当实参、赋给别的、返回）、整个重新赋过值：S110 / S111 只在没整个交出去时建议挪 defer
    const Local *points_to = nullptr; // 初值 / 最后一次赋值指着哪个局部变量的存储（const p = &x;）：S031 跟着它走
    unsigned param_index = 0;
    unsigned align = 0; // @align(64)；0 是类型自己的
};

struct Global {
    std::string symbol; // geo.counter
    std::string name;
    Type *type;
    Expr *init = nullptr; // 常量；为空是全 0
    bool is_mut = false;
    bool is_threadlocal = false;
    bool used_outside = false; // 别的模块用到了：外部链接
    unsigned module = 0;       // Program::modules 的下标：定义在哪个模块（哪个目标文件）里
    Span span;                 // 名字写在哪（调试信息的行、LSP 跳到声明）
    // 属性（syntax.md 第 4.1 节）：@export("name") 的符号就是 name、外部链接
    bool is_export = false;
    bool is_extern = false; // extern var：C 里定义的，这里只声明
    unsigned align = 0; // @align(64)；0 是类型自己的
    std::string section;
};

struct Function {
    std::string symbol;  // geo.Vec2.len2
    std::string display; // Vec2.len2（调试器、调用栈里显示的也是 symbol）
    FnType *type = nullptr;
    std::vector<Local *> params;
    Block *body = nullptr; // extern 的为空
    Type *yields = nullptr; // 生成器（async fn 返回 co.Gen(T)）：yield 出的 T；返回值里只放协程的句柄
    Type *output = nullptr;           // 任务（async fn 返回 co.Task(T)）：体里 return 的 T
    StructType *promise = nullptr;    // 任务的 promise：字段 0 是结果、字段 1 是等它的协程
    bool is_coro() const { return yields || promise; }
    bool is_extern = false, is_export = false, is_main = false;
    bool used_outside = false; // 别的模块调了：外部链接（没有的是 internal，优化器能内联、删掉）
    unsigned module = 0;       // Program::modules 的下标
    Span span;
    const FnDecl *decl = nullptr;
    NamedType *owner = nullptr; // 方法所在的类型（结构体、枚举、联合）
    // 属性（syntax.md 第 4.1 节）
    enum class Inline : u8 { auto_, always, never } inline_ = Inline::auto_;
    bool cold = false, hot = false, fast_math = false;
    bool releases = false;      // @releases：调它就算放掉了接收者（thread 的 join / detach；deinit 本来就算），S106 不再报
    // 放进 mem.Allocator 函数表的 alloc / free：生成时函数本身标 allockind 这组（llvm.md 第 6 节）
    enum class AllocKind : u8 { none, alloc, free } alloc_kind = AllocKind::none;
    bool comptime_only = false; // 类型函数：只在检查时解释着跑，不生成
    bool sig_pending = false;   // 泛型类型实例的方法：还没用到，签名没定、不在 P.functions 里（Checker::method_of 用到时定）
    bool has_errors = false;    // 查函数体时报过错（编译期不跑它，免得连带再报）
    bool ct_called = false; // 编译期求值时跑过（S031：只在编译期跑、运行时走不到的不报）
    bool body_pending = false;  // 依赖包里的函数跑的时候还没人用到：生成时跳过（按需检查，sema/check/reach.cpp）；编译期求值调到时体先查了，这个照旧留着
    // lambda 抓到的外层变量：上下文（params[0]）的第 j 个字段是 captured[j] 的地址（#fn_box 的是值）；调试信息按原名记
    std::vector<Local *> captured;
    bool captured_by_value = false;
    // extern / export：按 C 的调用约定传参（检查完由 cinterop/abi.cpp 让 clang 算）；variadic：extern fn f(a: T, ...)
    const struct CPlan *c_plan = nullptr;
    bool variadic = false;
    std::string section, target_features; // @section(".x")、@target("avx512f")（已经是 +avx512f 的样子）
    // @target(.{ "avx512f", "avx2" })：多版本（同 GCC 的 target_clones，syntax.md 第 6.2 节）。分派的函数本身没有体：versions 是每组特性
    // 一个版本、最后一个是默认的（各自查体，#lanes 按各自的宽度），version_checks 是对应的 #cpu_supports 名字（默认的没有）；
    // 生成的分派第一次调时按先后挑一个记下，之后直接跳过去
    std::vector<Function *> versions;
    std::vector<std::vector<std::string>> version_checks;
    Function *version_of = nullptr; // 多版本里的一个：属于哪个分派
};

// ---------------------------------------------------------------- 表达式

enum class EK : u8 {
    int_const,
    float_const,
    bool_const,
    str_const,
    undef,
    local,
    global,
    field,
    index,
    slice,
    len,
    deref,
    addr_of,
    call,
    binary,
    unary,
    compare,
    logical,
    cast,
    struct_init,
    array_init,
    if_expr,
    tag_of,
    payload,
    union_init,
    stmt_expr,
    opt_wrap,
    opt_none,
    opt_has,
    opt_value,
    error_const,
    err_wrap_ok,
    err_wrap_err,
    err_is_err,
    err_code,
    err_value,
    current_error,
    expect,
    size_of,
    make_iface,
    iface_call,
    hash,
    make_closure,
    fn_ref,
    call_value,
    error_name,
    type_value,
    make_type,
    enum_name,
    intrinsic,
    const_slice,
    await_,
};

struct Expr {
    EK kind;
    Type *type;
    Span span;
    Expr(EK k, Type *t, Span s) : kind(k), type(t), span(s) {}
};
template <EK K> struct ExprOf : Expr {
    ExprOf(Type *t, Span s) : Expr(K, t, s) {}
    static bool classof(const Expr *e) { return e->kind == K; }
};

// 没落地的整数常量按这么宽的有符号数算（自己定的：u128 的最大值、常量表达式的中间结果都放得下；自举的检查器用 i512 算）。
// 比 2^511 大的常量要先落地再算（~(0 as u512)、(1 as u1024) << 1000）。落到类型上时查装不装得下
constexpr unsigned kConstBits = 512;

struct IntConst : ExprOf<EK::int_const> {
    llvm::APInt value; // 有类型时按类型的位宽；没落地的按 kConstBits 位有符号
    IntConst(Type *t, Span s, llvm::APInt v) : ExprOf(t, s), value(std::move(v)) {}
};
struct FloatConst : ExprOf<EK::float_const> {
    double value;
    FloatConst(Type *t, Span s, double v) : ExprOf(t, s), value(v) {}
};
struct BoolConst : ExprOf<EK::bool_const> {
    bool value;
    BoolConst(Type *t, Span s, bool v) : ExprOf(t, s), value(v) {}
};
struct StrConst : ExprOf<EK::str_const> {
    std::string value;
    StrConst(Type *t, Span s, std::string v) : ExprOf(t, s), value(std::move(v)) {}
};
struct Undef : ExprOf<EK::undef> { using ExprOf::ExprOf; };
struct LocalRef : ExprOf<EK::local> {
    Local *local;
    LocalRef(Span s, Local *l) : ExprOf(l->type, s), local(l) {}
};
struct GlobalRef : ExprOf<EK::global> {
    Global *global;
    GlobalRef(Span s, Global *g) : ExprOf(g->type, s), global(g) {}
};
struct FieldRef : ExprOf<EK::field> {
    Expr *base; // 结构体的值或位置（经指针的已经插了 Deref）
    unsigned index;
    FieldRef(Type *t, Span s, Expr *b, unsigned i) : ExprOf(t, s), base(b), index(i) {}
};
struct IndexRef : ExprOf<EK::index> {
    Expr *base; // 数组（值或位置）、切片、[*]T
    Expr *index; // usize
    bool checked; // debug 档查越界（for 拆出来的下标不查）
    IndexRef(Type *t, Span s, Expr *b, Expr *i, bool c) : ExprOf(t, s), base(b), index(i), checked(c) {}
};
struct SliceOf : ExprOf<EK::slice> {
    Expr *base; // 数组的位置、切片、指向数组的指针
    Expr *lo, *hi; // usize；hi 为空：到长度
    SliceOf(Type *t, Span s, Expr *b, Expr *l, Expr *h) : ExprOf(t, s), base(b), lo(l), hi(h) {}
};
struct Len : ExprOf<EK::len> {
    Expr *base; // 切片或数组
    Len(Type *t, Span s, Expr *b) : ExprOf(t, s), base(b) {}
};
struct Deref : ExprOf<EK::deref> {
    Expr *ptr;
    Deref(Type *t, Span s, Expr *p) : ExprOf(t, s), ptr(p) {}
};
struct AddrOf : ExprOf<EK::addr_of> {
    Expr *place;
    AddrOf(Type *t, Span s, Expr *p) : ExprOf(t, s), place(p) {}
};
struct Call : ExprOf<EK::call> {
    Function *callee;
    std::vector<Expr *> args;
    bool tail = false; // return #tail f(x)：保证尾调用（musttail；检查时查过签名一样、没有要跑的 defer）
    Call(Type *t, Span s, Function *f, std::vector<Expr *> a) : ExprOf(t, s), callee(f), args(std::move(a)) {}
};

// add_sat …：饱和运算 +| -| *| <<|（装不下时取这个类型的最大 / 最小值，syntax.md 第 2.2 节）
enum class BinOp : u8 { add, sub, mul, div, rem, add_wrap, sub_wrap, mul_wrap, band, bor, bxor, shl, shr, add_sat, sub_sat, mul_sat, shl_sat };
struct Binary : ExprOf<EK::binary> {
    BinOp op;
    Expr *lhs, *rhs;
    Binary(Type *t, Span s, BinOp o, Expr *l, Expr *r) : ExprOf(t, s), op(o), lhs(l), rhs(r) {}
};
enum class UnOp : u8 { neg, neg_wrap, not_, bnot };
struct Unary : ExprOf<EK::unary> {
    UnOp op;
    Expr *operand;
    Unary(Type *t, Span s, UnOp o, Expr *e) : ExprOf(t, s), op(o), operand(e) {}
};
enum class CmpOp : u8 { eq, ne, lt, le, gt, ge };
struct Compare : ExprOf<EK::compare> {
    CmpOp op;
    Expr *lhs, *rhs; // 两边类型一样
    Compare(Type *t, Span s, CmpOp o, Expr *l, Expr *r) : ExprOf(t, s), op(o), lhs(l), rhs(r) {}
};
struct Logical : ExprOf<EK::logical> {
    bool is_and;
    Expr *lhs, *rhs;
    Logical(Type *t, Span s, bool a, Expr *l, Expr *r) : ExprOf(t, s), is_and(a), lhs(l), rhs(r) {}
};
enum class CastKind : u8 {
    int_resize,        // 整数之间：加宽（隐式）或 as；checked 时 debug 档查装不装得下
    int_to_float,
    float_to_int,      // 饱和、NaN 变 0（llvm.fptosi.sat）
    float_resize,
    bool_to_int,
    array_ptr_to_slice, // *[N]T → []T
    slice_to_const,     // []T → []const T、*T → *const T：表示一样
    slice_ptr,          // s.ptr：切片的指针（[*]T）
    closure_ctx,        // Fn 的上下文指针（#fn_free 用）
    ptr_cast,
    int_to_enum,        // 整数 as 枚举：checked 时 debug 档查是不是一个成员的值（枚举 as 整数就是 int_resize）
    error_set,          // 错误集 → 更大的错误集、E1!T → E2!T：表示一样
    reinterpret,        // packed struct 和它底下的整数之间、分量一样的向量和矩阵之间：表示一样
    array_vector,       // [N]T 和 #Vector(N, T) / #Matrix 互转：按内存里的样子读写
};
struct Cast : ExprOf<EK::cast> {
    CastKind cast;
    Expr *value;
    bool checked;
    Cast(Type *t, Span s, CastKind c, Expr *v, bool ch) : ExprOf(t, s), cast(c), value(v), checked(ch) {}
};
struct StructInit : ExprOf<EK::struct_init> {
    std::vector<Expr *> fields; // 按声明的顺序，默认值已经补上
    StructInit(Type *t, Span s, std::vector<Expr *> f) : ExprOf(t, s), fields(std::move(f)) {}
};
struct ArrayInit : ExprOf<EK::array_init> {
    std::vector<Expr *> elems;
    ArrayInit(Type *t, Span s, std::vector<Expr *> e) : ExprOf(t, s), elems(std::move(e)) {}
};
struct IfExpr : ExprOf<EK::if_expr> {
    Expr *cond, *then, *otherwise;
    IfExpr(Type *t, Span s, Expr *c, Expr *th, Expr *o) : ExprOf(t, s), cond(c), then(th), otherwise(o) {}
};
// 联合当前的标签（类型是标签枚举）
struct TagOf : ExprOf<EK::tag_of> {
    Expr *base; // 联合的值或位置
    TagOf(Type *t, Span s, Expr *b) : ExprOf(t, s), base(b) {}
};
// 联合一个变体的载荷（位置）；checked：debug 档先查标签是不是它（switch 的捕获已经按标签分了，不查）
struct PayloadRef : ExprOf<EK::payload> {
    Expr *base;
    unsigned variant;
    bool checked;
    PayloadRef(Type *t, Span s, Expr *b, unsigned v, bool c) : ExprOf(t, s), base(b), variant(v), checked(c) {}
};
// 造联合的值：标签 + 载荷（没有载荷的变体为空）
struct UnionInit : ExprOf<EK::union_init> {
    unsigned variant;
    Expr *payload;
    UnionInit(Type *t, Span s, unsigned v, Expr *p) : ExprOf(t, s), variant(v), payload(p) {}
};
// 可选（syntax.md 第 9 节）：T → ?T、null、有没有值、取值（checked：.? 在 debug 档查；已经判过有值的不查）
struct OptWrap : ExprOf<EK::opt_wrap> {
    Expr *value;
    OptWrap(Type *t, Span s, Expr *v) : ExprOf(t, s), value(v) {}
};
struct OptNone : ExprOf<EK::opt_none> { using ExprOf::ExprOf; };
struct OptHas : ExprOf<EK::opt_has> {
    Expr *opt;
    OptHas(Type *t, Span s, Expr *o) : ExprOf(t, s), opt(o) {}
};
struct OptValue : ExprOf<EK::opt_value> {
    Expr *opt; // 结构体、切片这类的可选时 opt 是位置，取值也是位置
    bool checked;
    OptValue(Type *t, Span s, Expr *o, bool c) : ExprOf(t, s), opt(o), checked(c) {}
};
// 错误（syntax.md 第 10 节）：error.x（编号生成时查 Program::error_code）、T → E!T、E → E!T、是不是错误、错误编号、值；
// current_error：errdefer |e| 里的 e（这次离开时的错误，生成时每个出口各是各的）
struct ErrorConst : ExprOf<EK::error_const> {
    std::string name;
    ErrorConst(Type *t, Span s, std::string n) : ExprOf(t, s), name(std::move(n)) {}
};
struct ErrWrapOk : ExprOf<EK::err_wrap_ok> {
    Expr *value; // E!void 时为空
    ErrWrapOk(Type *t, Span s, Expr *v) : ExprOf(t, s), value(v) {}
};
struct ErrWrapErr : ExprOf<EK::err_wrap_err> {
    Expr *code; // 错误集的值
    ErrWrapErr(Type *t, Span s, Expr *c) : ExprOf(t, s), code(c) {}
};
struct ErrIsErr : ExprOf<EK::err_is_err> {
    Expr *eu;
    ErrIsErr(Type *t, Span s, Expr *e) : ExprOf(t, s), eu(e) {}
};
struct ErrCode : ExprOf<EK::err_code> {
    Expr *eu;
    ErrCode(Type *t, Span s, Expr *e) : ExprOf(t, s), eu(e) {}
};
struct ErrValue : ExprOf<EK::err_value> {
    Expr *eu; // 放在内存里的 E!T 时是位置，取值也是位置
    ErrValue(Type *t, Span s, Expr *e) : ExprOf(t, s), eu(e) {}
};
struct CurrentError : ExprOf<EK::current_error> { using ExprOf::ExprOf; };
// #expect(cond) / #expect_error(error.x, e)（测试，build.md 第 3 节）：值是 error{expect_failed}!void，不成立时运行时打出原文和两边的值。
// cond 是一个比较时 lhs / rhs 是两边（已经存进隐藏变量、各算一次），kind 选运行时打值的函数；
// error_union 是 #expect_error：lhs 是拿到的错误（没出错是 0），rhs 是要的
enum class ExpectKind : u8 { plain, i64, u64, f64, bool_, str, error, ptr, error_union };
struct Expect : ExprOf<EK::expect> {
    Expr *ok; // bool
    ExpectKind kind = ExpectKind::plain;
    Expr *lhs = nullptr, *rhs = nullptr;
    CmpOp op = CmpOp::eq;
    std::string text; // 原文
    Expect(Type *t, Span s, Expr *o, std::string x) : ExprOf(t, s), ok(o), text(std::move(x)) {}
};
// &x as Shape：接口值（上下文指针, 函数表）；slots 是函数表的每一项（类型自己的方法，没有的用默认实现按这个类型展开的那份），
// table 是函数表的名字（接口.for(类型)，全程序一份）
struct MakeIface : ExprOf<EK::make_iface> {
    Expr *ptr;
    std::string table;
    std::vector<Function *> slots;
    MakeIface(Type *t, Span s, Expr *p, std::string tb, std::vector<Function *> sl) : ExprOf(t, s), ptr(p), table(std::move(tb)), slots(std::move(sl)) {}
};
// s.name()：经函数表调。sig 的第一个参数是上下文（指针），args 不含它
struct IfaceCall : ExprOf<EK::iface_call> {
    Expr *iface;
    unsigned slot;
    FnType *sig;
    std::vector<Expr *> args;
    IfaceCall(Type *t, Span s, Expr *i, unsigned sl, FnType *g, std::vector<Expr *> a) : ExprOf(t, s), iface(i), slot(sl), sig(g), args(std::move(a)) {}
};
// #size_of(T) / #align_of(T)：生成时照 DataLayout 填成 usize 常量
struct SizeOf : ExprOf<EK::size_of> {
    Type *of;
    bool align;
    SizeOf(Type *t, Span s, Type *o, bool a) : ExprOf(t, s), of(o), align(a) {}
};
// lambda / 具名函数当 Fn 的值：（函数, 上下文）；ctx 为空是没有上下文（空指针）
struct MakeClosure : ExprOf<EK::make_closure> {
    Function *fn;
    Expr *ctx;
    MakeClosure(Type *t, Span s, Function *f, Expr *c) : ExprOf(t, s), fn(f), ctx(c) {}
};
// 类型当值（类型是 type，只在编译期有：类型函数、反射、f.type == i32）
struct TypeValue : ExprOf<EK::type_value> {
    Type *of;
    TypeValue(Type *t, Span s, Type *o) : ExprOf(t, s), of(o) {}
};
// #Struct / #Union / #Enum（只在类型函数里，编译期求值时造）：list 是 #StructField / #EnumField 的切片或指向数组的指针；
// 造出来的类型名字是类型函数的实例名（name 是符号里的，display 是显示的）
enum class MakeKind : u8 { struct_, union_, enum_ };
struct MakeType : ExprOf<EK::make_type> {
    MakeKind make;
    Expr *list;
    std::string name, display;
    MakeType(Type *t, Span s, MakeKind k, Expr *l, std::string n, std::string d) : ExprOf(t, s), make(k), list(l), name(std::move(n)), display(std::move(d)) {}
};
// 要生成特别的 IR 的内建（syntax.md 第 11 节的表）：参数都查好了、落到了该有的类型上
enum class Intr : u8 {
    checked_add, checked_sub, checked_mul, // ?T：llvm.{s,u}{add,sub,mul}.with.overflow
    ctz, clz, pop_count,                   // u32：llvm.cttz / ctlz（0 时是位宽）/ ctpop
    min, max, abs,                         // 整数 llvm.smin / umin / abs；浮点 llvm.minimumnum / maximumnum / fabs
    sqrt, floor, ceil, trunc, round, fma,  // 浮点：llvm.sqrt / floor / ceil / trunc / round（远离 0）/ fma（一次舍入）
    // 浮点的初等函数：llvm.sin / cos / tan / asin / acos / atan / atan2 / exp / exp2 / log / log2 / log10 / pow（底下是 libm；向量逐个分量）
    sin, cos, tan, asin, acos, atan, atan2, exp, exp2, log, log2, log10, pow,
    // x86：运行时这台机器有没有某个特性（{StrConst 名字}；同 clang 的 __builtin_cpu_supports，读 compiler-rt / libgcc 填的 __cpu_model）、
    // MXCSR 的读写（llvm.x86.sse.stmxcsr / ldmxcsr；std.core.simd 的 flush_denormals 用）
    cpu_supports, read_mxcsr, write_mxcsr,
    black_box, // 值原样给回，优化器看不见它（同 Rust 的 black_box：存进一格、交给空的内联汇编、再读回来）
    // 原子（第六批）：第一个实参是 *T；内存序、运算是 u8 的 IntConst（atomic_order / atomic_op 的值）
    atomic_load, atomic_store, atomic_rmw, // {p, 序}、{p, v, 序}、{p, 运算, v, 序}；load / rmw 给旧值
    cmpxchg,                               // {p, 期望, 新, 成功的序, 失败的序, weak}：?T，成功是 null、失败是当前的值
    fence, spin_hint,                      // fence {序}；spin_hint 是 x86 的 pause
    bit_reverse, byte_swap, rotl, rotr,    // llvm.bitreverse / bswap / fshl / fshr
    deposit_bits, extract_bits,            // {x, mask}：llvm.pdep / pext（u32 / u64；x86-64-v3 上是 BMI2 的指令）
    clmul,                                 // {a, b}：无进位乘的低位（llvm.clmul；u128 的函数带上 +pclmul，选成 pclmulqdq）
    // x86 的 AES-NI（{state, key} / {key} / {key, rcon}，都是 <2 x i64>；用到的函数自动带上 +aes）
    aes_round, aes_last_round, aes_inv_round, aes_inv_last_round, aes_inv_mix, aes_keygen_assist,
    bitmask,                               // {bool 向量}：每个分量一位的整数（bitcast <N x i1> → iN，x86 上是 movemsk）
    expect,                                // llvm.expect；第三个参数是概率时 expect.with.probability
    int_from_ptr, ptr_from_int, bit_cast,  // 指针和整数互转、按位重新解释（大小一样，检查过）
    assume, trap, breakpoint,              // llvm.assume（debug 档查）/ trap / debugtrap
    assume_aligned,                        // #assume_aligned(p, n)：llvm.assume 的 align 绑定（debug 档查地址）
    is_constant, return_address, frame_address,
    panic,                                 // #panic(msg)：noreturn
    panic_error,                           // x.! 出错时：参数是错误名，打错误返回追踪再停；noreturn
    compile_error,                         // comptime { … } 里的 #compile_error(msg)：编译期跑到才报（S029），不生成
    eval_quota,                            // #eval_quota(n)：编译期求值的步数上限提到至少 n（u64 的 IntConst），不生成
    bounds,                                // {i, n}：debug 档查 i < n，值就是 i（矩阵 m[r, c] 的行、列各查各的）
    prefetch,                              // {p, 写不写, 局部性}：llvm.prefetch（后两个是 u8 的 IntConst）
    // 协程的句柄（给 std.core.co 用的底层内建）：{h}；coro_promise 的结果是 *T（promise 的类型看结果的类型）
    coro_resume, coro_done, coro_destroy, coro_promise,
    // 向量 / 矩阵（第六批，check/vectors.cpp）：结果的类型就是 Intrinsic 的类型
    splat,                                 // {x}：广播到每个分量
    vec_load, vec_store,                   // {切片或 [*]T, 对齐}、{切片或 [*]T, v, 对齐}：对齐是 u8 的 IntConst（0 按分量、 1 按向量）
    masked_load, masked_store,             // {内存, mask, 补的值}、{内存, v, mask}：mask 是的分量才读写（llvm.masked.load / store）
    gather, scatter,                       // {内存, 下标向量, mask, 补的值}、{内存, 下标向量, v, mask}：按下标散着读写（llvm.masked.gather / scatter）
    shuffle,                               // {a, mask} / {a, b, mask}：mask 是 u32 常量的 ArrayInit
    select,                                // {mask, a, b}
    reduce_add, reduce_mul, reduce_min, reduce_max, reduce_and, reduce_or, reduce_xor, // {v}：结果是分量的类型
    transpose,                             // {m}
    mat_mul,                               // {a, b}：矩阵 × 矩阵 / 向量，向量 × 矩阵（形状看两边的类型）
};
// await t（在任务 / 流里）：对称转移去跑 t、t 做完时转回来，取 t 的 promise 的第 0 个字段（结果）、放掉 t 的帧；类型是结果的类型。
// resume_only（for await 展开出来的）：只是转去跑流、它 yield 或者做完时转回来，不取结果、不放帧（类型是 void）。
// suspend（await 一个 awaiter 展开出来的挂起点）：task 是指向 awaiter 的指针，存下恢复点后调 suspend(它, 自己的句柄)，
// 返回 true 才挂起（类型是 void，取值的 await_resume 在展开的后面）
struct Await : ExprOf<EK::await_> {
    Expr *task;          // co.Task(T) / co.Stream(T) 的值（第一个字段是句柄）；挂起点是指向 awaiter 的指针
    StructType *promise; // 它的 promise 的类型（挂起点是空）
    bool resume_only = false;
    Function *suspend = nullptr; // 挂起点：awaiter 的 await_suspend
    Await(Type *t, Span s, Expr *k, StructType *p) : ExprOf(t, s), task(k), promise(p) {}
};
struct Intrinsic : ExprOf<EK::intrinsic> {
    Intr op;
    std::vector<Expr *> args;
    Intrinsic(Type *t, Span s, Intr o, std::vector<Expr *> a) : ExprOf(t, s), op(o), args(std::move(a)) {}
};
// 编译期算出来的切片（字符串以外的，比如 []const Param）：元素做成常量数组（生成时是一个私有的常量全局）、切片指着它
struct ConstSlice : ExprOf<EK::const_slice> {
    Expr *array; // ArrayInit（常量）
    ConstSlice(Type *t, Span s, Expr *a) : ExprOf(t, s), array(a) {}
};
// 枚举的成员名（插值字符串里打枚举）
struct EnumName : ExprOf<EK::enum_name> {
    Expr *value;
    EnumName(Type *t, Span s, Expr *v) : ExprOf(t, s), value(v) {}
};
// #error_name(e)：错误的名字（按编号查这个模块里的名字表）
struct ErrorName : ExprOf<EK::error_name> {
    Expr *code;
    ErrorName(Type *t, Span s, Expr *c) : ExprOf(t, s), code(c) {}
};
// 函数当 *fn 的值：函数的地址
struct FnRef : ExprOf<EK::fn_ref> {
    Function *fn;
    FnRef(Type *t, Span s, Function *f) : ExprOf(t, s), fn(f) {}
};
// 调一个值：Fn（上下文排在实参前面）或者 *fn；lowered 是被调的函数真正的签名（Fn 的多一个上下文参数）
struct CallValue : ExprOf<EK::call_value> {
    Expr *callee;
    FnType *lowered;
    bool closure;
    bool tail = false; // return #tail p(x)：经 *fn 的保证尾调用
    std::vector<Expr *> args;
    CallValue(Type *t, Span s, Expr *c, FnType *l, bool cl, std::vector<Expr *> a) : ExprOf(t, s), callee(c), lowered(l), closure(cl), args(std::move(a)) {}
};
// #hash、@derive(.hash)（syntax.md 第 5.2 节）：u64。定长的值生成在 IR 里（emit_ir 的 hash：乘法折叠，128 位的积高低两半异或），
// 种子是运行时的 bs_hash_seed
enum class HashKind : u8 {
    u64,   // 整数、bool、枚举、指针、错误：mix64(x ^ 种子, 常数)
    f64,   // 浮点：按位当 u64（-0.0 先换成 0.0，和 0.0 一样）
    bytes, // []const u8：运行时的 bs_hash_bytes（rapidhash）
    mix,   // 两个哈希混起来：mix64(a ^ b, 另一个常数)
};
struct Hash : ExprOf<EK::hash> {
    HashKind kind;
    Expr *a, *b; // b 只在 mix 时有
    Hash(Type *t, Span s, HashKind k, Expr *x, Expr *y) : ExprOf(t, s), kind(k), a(x), b(y) {}
};
// 先跑一段语句再取值：switch 当值时结果放进隐藏的局部变量，值就是它；return / break / continue 当表达式时值是 noreturn 的 Undef
struct StmtExpr : ExprOf<EK::stmt_expr> {
    Block *body;
    Expr *value;
    StmtExpr(Type *t, Span s, Block *b, Expr *v) : ExprOf(t, s), body(b), value(v) {}
};

// ---------------------------------------------------------------- 语句

enum class SK : u8 { expr, var, assign, compound_assign, block, if_, while_, break_, continue_, return_, defer, unreachable, same_len, switch_, err_trace, yield };

struct Stmt {
    SK kind;
    Span span;
    Stmt(SK k, Span s) : kind(k), span(s) {}
};
template <SK K> struct StmtOf : Stmt {
    explicit StmtOf(Span s) : Stmt(K, s) {}
    static bool classof(const Stmt *s) { return s->kind == K; }
};

struct ExprStmt : StmtOf<SK::expr> {
    Expr *expr;
    ExprStmt(Span s, Expr *e) : StmtOf(s), expr(e) {}
};
struct VarStmt : StmtOf<SK::var> {
    Local *local;
    Expr *init; // 为空：undefined（debug 档填 0xAA）
    VarStmt(Span s, Local *l, Expr *i) : StmtOf(s), local(l), init(i) {}
};
struct AssignStmt : StmtOf<SK::assign> {
    Expr *lhs, *rhs;
    AssignStmt(Span s, Expr *l, Expr *r) : StmtOf(s), lhs(l), rhs(r) {}
};
// a op= b：左边的位置只算一次
struct CompoundAssign : StmtOf<SK::compound_assign> {
    BinOp op;
    Expr *lhs, *rhs;
    CompoundAssign(Span s, BinOp o, Expr *l, Expr *r) : StmtOf(s), op(o), lhs(l), rhs(r) {}
};
struct Block : StmtOf<SK::block> {
    std::vector<Stmt *> stmts;
    // 调试信息：贴进来的 inline fn（inlined 是它，call_site 是调用处）记成内联（inlinedAt）；
    // back_to_caller 是它的体里贴回来的尾随块 / lambda（调用方的代码，回到调用方的作用域）
    Function *inlined = nullptr;
    Span call_site{};
    bool back_to_caller = false;
    explicit Block(Span s) : StmtOf(s) {}
};
struct IfStmt : StmtOf<SK::if_> {
    Expr *cond;
    Stmt *then, *otherwise; // otherwise 可以为空
    IfStmt(Span s, Expr *c, Stmt *t, Stmt *o) : StmtOf(s), cond(c), then(t), otherwise(o) {}
};
// while (cond) : (cont) body；带标签的块也是一个只转一圈的 While（cond 为空 + once）
struct WhileStmt : StmtOf<SK::while_> {
    Expr *cond = nullptr; // 为空：一直转（或者 once）
    Stmt *cont = nullptr; // continue 先跳到这里
    Stmt *body = nullptr;
    bool once = false;    // 带标签的块：体走完就出来
    // 循环的属性（llvm.loop 元数据）：unroll 0 不管、-1 整个展开、n 展开 n 次（1 是不展开）；vectorize -1 不管、0 不要、1 要（宽度 vector_width，0 是自己挑）
    int unroll = 0, vectorize = -1;
    unsigned vector_width = 0;
    bool independent = false; // @vectorize(.independent)：各轮互不依赖（llvm.loop.parallel_accesses，循环里的读写都标上同一个访问组）
    int float_mode = 0;       // @float_mode 写在循环上：1 fast、2 strict（0 照函数的）
    explicit WhileStmt(Span s) : StmtOf(s) {}
};
// 返回的是不是错误：决定 errdefer 跑不跑（不知道的生成时按返回值里的错误编号判）
enum class ErrPath : u8 { unknown, ok, err };
struct BreakStmt : StmtOf<SK::break_> {
    WhileStmt *target;
    // 贴进来的 inline fn 里的 return / try 变成跳出：是不是出错的路（errdefer 要跑），code 是错误编号（unknown 时按它判）
    ErrPath path;
    Expr *code = nullptr;
    BreakStmt(Span s, WhileStmt *t) : StmtOf(s), target(t), path(ErrPath::ok) {}
};
struct ContinueStmt : StmtOf<SK::continue_> {
    WhileStmt *target;
    ContinueStmt(Span s, WhileStmt *t) : StmtOf(s), target(t) {}
};
struct ReturnStmt : StmtOf<SK::return_> {
    Expr *value;
    ErrPath path = ErrPath::ok;
    ReturnStmt(Span s, Expr *v, ErrPath p = ErrPath::ok) : StmtOf(s), value(v), path(p) {}
};
// 生成器的 yield x：值写进 promise、挂起（被销毁时跑这里登记着的 defer）
struct YieldStmt : StmtOf<SK::yield> {
    Expr *value;
    YieldStmt(Span s, Expr *v) : StmtOf(s), value(v) {}
};
struct DeferStmt : StmtOf<SK::defer> {
    Stmt *body;
    bool on_error = false;     // errdefer：只在出错离开时跑
    DeferStmt(Span s, Stmt *b, bool err = false) : StmtOf(s), body(b), on_error(err) {}
};
// 错误返回追踪（第 10.2 节，debug 档）：return error.x 从头记（begin），try 往上交时接着记
struct ErrTraceStmt : StmtOf<SK::err_trace> {
    bool begin;
    ErrTraceStmt(Span s, bool b) : StmtOf(s), begin(b) {}
};
struct UnreachableStmt : StmtOf<SK::unreachable> { using StmtOf::StmtOf; };
// switch：按整数（枚举、联合的标签）分支。没有 else 时覆盖了全部的值（检查过），默认分支是 unreachable（debug 档 panic）
struct SwitchCase {
    std::vector<llvm::APInt> values;                         // 各个值（被 switch 的类型的位宽）
    std::vector<std::string> errors;                         // 在错误上 switch：错误的名字（编号生成时查）
    std::vector<std::pair<llvm::APInt, llvm::APInt>> ranges; // 闭区间 a...b
    Stmt *body = nullptr;
};
struct SwitchStmt : StmtOf<SK::switch_> {
    Expr *subject;               // 整数、枚举的值；联合的是 TagOf
    std::vector<SwitchCase> cases;
    Stmt *otherwise = nullptr;   // else 分支
    SwitchStmt(Span s, Expr *x) : StmtOf(s), subject(x) {}
};
// for (xs, ys) |x, y|：几个序列要一样长（syntax.md 第 11 节）。debug 档查，不一样就 panic；release 档不生成什么（不一样长是非法行为）
struct SameLenStmt : StmtOf<SK::same_len> {
    Expr *a, *b; // usize，没有副作用
    SameLenStmt(Span s, Expr *x, Expr *y) : StmtOf(s), a(x), b(y) {}
};

// 一个模块（一个 .bsl 文件）：生成时一个模块一个 LLVM 模块、一个目标文件
struct ModuleInfo {
    std::string prefix; // 符号名前缀：hello、hello.geo
    u32 file = 0;       // Sources 里的编号
};

// test / bench 块（只在测试构建里有）：生成的 main 按这张表跑（运行时的 BsTest）
struct Test {
    std::string name;
    Function *fn;
    u32 cases = 0;         // 表测试的组数（fn 多一个 usize 参数：第几组）；0 是普通的
    bool table = false;
    bool is_bench = false;
    bool is_fuzz = false; // fuzz "…" |data|：fn 收 []const u8；basalt test 拿语料里的每个文件跑一遍，basalt fuzz 交给 libFuzzer
    bool slow = false;    // @slow：默认不跑，basalt test --slow 才跑（长的、压测的、看时间的，不进 CI，build.md 第 3 节）
    bool serial = false;  // @serial：不和别的测试同时跑（改全局的状态：环境变量、当前目录、固定的端口），等并行的跑完一个个跑
    Span span;
    std::string corpus; // 模糊测试块的语料文件夹（包/fuzz/<名字>/，驱动检查完填）
};

// 按 C 的调用约定传的一个参数 / 返回值（cinterop/abi.cpp 照 clang 的 ABIArgInfo 记的，spikes/cimport.h 验证过）。和 LLVMContext 无关：
// 类型写成 IR 的文字（"i64"、"{ double, double }"、"<2 x float>"），生成时各自解析
struct CArg {
    enum class Kind : u8 { direct, extend, indirect, ignore } kind = Kind::ignore;
    std::string coerce;           // direct / extend：按什么类型传
    bool flatten = false;         // direct 且 coerce 是结构体：拆成几个参数
    bool byval = false;           // indirect：SysV 上按值压栈；Win64 上传调用方拷贝的地址
    bool sext = false, zext = false;
    unsigned align = 0; // indirect 的对齐
};
struct CPlan {
    CArg ret;
    std::vector<CArg> args; // 固定的参数；变参部分按 C 的默认提升（检查时做好）直接传
};

// 整个程序：读进来的所有模块（modules[0] 是入口；包里的、依赖的包、std、C 头文件翻成的）和它们的函数、全局变量、测试
struct Program {
    std::vector<ModuleInfo> modules;
    // *fn（C 的函数指针）用到的签名：取地址、经它调用都按 C 的调用约定（检查时登记签名，cinterop/abi.cpp 算出传法）
    std::map<const FnType *, const CPlan *> c_fn_plans;
    // 错误的编号：程序里出现过的错误名字排好序从 1 起（检查完定）；error_names[编号] 是名字，[0] 空着
    std::vector<std::string> error_names = {""};
    llvm::StringMap<u16> error_codes;
    u16 error_code(StringRef name) const { return error_codes.lookup(name); }
    std::vector<Function *> functions;
    std::vector<Global *> globals;
    std::vector<StructType *> structs;
    Function *main = nullptr;
    std::vector<Test> tests; // 入口模块的在前，各模块里按声明的先后
    // @vectorize(.require) 的循环（写 for / while 的地方）：release 档优化完，没有“向量化了”的备注就报 S032（build/driver.cpp）
    std::vector<Span> vectorize_required;
    // 协程的帧：std.core.co 的 frame_alloc(size) / frame_free(p, size)（mem.Gpa 的线程堆）；第一次碰到协程时检查里找到
    Function *frame_alloc = nullptr, *frame_free = nullptr;

    // 节点都在 alloc 里；带 std::vector / std::string / APInt 的要跑析构，登记一下
    template <class T, class... A> T *make(A &&...args) {
        T *p = new (alloc.Allocate<T>()) T(std::forward<A>(args)...);
        if constexpr (!std::is_trivially_destructible_v<T>) dtors.push_back([p] { p->~T(); });
        return p;
    }
    llvm::BumpPtrAllocator alloc;
    std::vector<std::function<void()>> dtors;
    ~Program() {
        for (auto &d : dtors) d();
    }
};

// 表达式的直接子表达式（空的不给）；StmtExpr 的语句块不算（要的调用方自己看 body），给的是它的值。
// 分析要“表达式里任何地方有没有 X”时用它，不用一种种表达式自己列（漏了就是错的：x + (y orelse break) 里的 break）
template <class F> void for_each_child(const Expr *e, F f) {
    auto one = [&](const Expr *c) {
        if (c) f(c);
    };
    auto all = [&](const std::vector<Expr *> &v) {
        for (const Expr *c : v) one(c);
    };
    switch (e->kind) {
    case EK::field: one(static_cast<const FieldRef *>(e)->base); break;
    case EK::index: one(static_cast<const IndexRef *>(e)->base), one(static_cast<const IndexRef *>(e)->index); break;
    case EK::slice: one(static_cast<const SliceOf *>(e)->base), one(static_cast<const SliceOf *>(e)->lo), one(static_cast<const SliceOf *>(e)->hi); break;
    case EK::len: one(static_cast<const Len *>(e)->base); break;
    case EK::deref: one(static_cast<const Deref *>(e)->ptr); break;
    case EK::addr_of: one(static_cast<const AddrOf *>(e)->place); break;
    case EK::call: all(static_cast<const Call *>(e)->args); break;
    case EK::binary: one(static_cast<const Binary *>(e)->lhs), one(static_cast<const Binary *>(e)->rhs); break;
    case EK::unary: one(static_cast<const Unary *>(e)->operand); break;
    case EK::compare: one(static_cast<const Compare *>(e)->lhs), one(static_cast<const Compare *>(e)->rhs); break;
    case EK::logical: one(static_cast<const Logical *>(e)->lhs), one(static_cast<const Logical *>(e)->rhs); break;
    case EK::cast: one(static_cast<const Cast *>(e)->value); break;
    case EK::struct_init: all(static_cast<const StructInit *>(e)->fields); break;
    case EK::array_init: all(static_cast<const ArrayInit *>(e)->elems); break;
    case EK::if_expr: one(static_cast<const IfExpr *>(e)->cond), one(static_cast<const IfExpr *>(e)->then), one(static_cast<const IfExpr *>(e)->otherwise); break;
    case EK::tag_of: one(static_cast<const TagOf *>(e)->base); break;
    case EK::payload: one(static_cast<const PayloadRef *>(e)->base); break;
    case EK::union_init: one(static_cast<const UnionInit *>(e)->payload); break;
    case EK::stmt_expr: one(static_cast<const StmtExpr *>(e)->value); break;
    case EK::opt_wrap: one(static_cast<const OptWrap *>(e)->value); break;
    case EK::opt_has: one(static_cast<const OptHas *>(e)->opt); break;
    case EK::opt_value: one(static_cast<const OptValue *>(e)->opt); break;
    case EK::err_wrap_ok: one(static_cast<const ErrWrapOk *>(e)->value); break;
    case EK::err_wrap_err: one(static_cast<const ErrWrapErr *>(e)->code); break;
    case EK::err_is_err: one(static_cast<const ErrIsErr *>(e)->eu); break;
    case EK::err_code: one(static_cast<const ErrCode *>(e)->eu); break;
    case EK::err_value: one(static_cast<const ErrValue *>(e)->eu); break;
    case EK::expect: one(static_cast<const Expect *>(e)->ok), one(static_cast<const Expect *>(e)->lhs), one(static_cast<const Expect *>(e)->rhs); break;
    case EK::make_iface: one(static_cast<const MakeIface *>(e)->ptr); break;
    case EK::iface_call: one(static_cast<const IfaceCall *>(e)->iface), all(static_cast<const IfaceCall *>(e)->args); break;
    case EK::hash: one(static_cast<const Hash *>(e)->a), one(static_cast<const Hash *>(e)->b); break;
    case EK::make_closure: one(static_cast<const MakeClosure *>(e)->ctx); break;
    case EK::call_value: one(static_cast<const CallValue *>(e)->callee), all(static_cast<const CallValue *>(e)->args); break;
    case EK::error_name: one(static_cast<const ErrorName *>(e)->code); break;
    case EK::enum_name: one(static_cast<const EnumName *>(e)->value); break;
    case EK::make_type: one(static_cast<const MakeType *>(e)->list); break;
    case EK::intrinsic: all(static_cast<const Intrinsic *>(e)->args); break;
    case EK::const_slice: one(static_cast<const ConstSlice *>(e)->array); break;
    case EK::await_: one(static_cast<const Await *>(e)->task); break;
    default: break; // 常量、变量、函数、类型这些没有子表达式
    }
}

} // namespace bs::hir
