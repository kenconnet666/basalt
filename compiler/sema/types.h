// 类型。结构上一样的类型只有一个对象（TypeTable 里驻留），比较就是比指针；结构体按声明各是各的。
#pragma once

#include "syntax/ast.h"

#include <llvm/ADT/APInt.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/StringMap.h>

#include <algorithm>
#include <map>
#include <tuple>

namespace bs {

namespace hir {
struct Function;
struct Expr;
} // namespace hir

enum class TK : u8 {
    void_,
    noreturn,
    bool_,
    int_,
    float_,
    pointer,
    slice,
    array,
    struct_,
    enum_,
    union_,   // 带标签的联合
    optional, // ?T
    error_set,   // error { a, b }；值是全程序的错误编号
    error_union, // E!T
    function,
    interface_,  // 接口：约束里只是一个名字；当值是胖指针（上下文, 函数表）
    closure,     // Fn(A) R：（函数, 上下文），调的时候上下文排在实参前面
    vector,      // #Vector(N, T) / #Matrix(R, C, T)：IR 里的 <N x T>（矩阵按列主序放）
    meta,        // type：值是类型（只在编译期有，类型函数、反射用）
    anyval,      // #StructField 的 .default：什么类型的值都行（只在编译期有）
    untyped_int,   // 还没落地的整数字面量（和它算出来的常量）
    untyped_float, // 还没落地的浮点字面量
    error,         // 出过错的地方：和什么都兼容，不接着报
};

// distinct 类型（syntax.md 第 2 节）：和底下的类型一样表示、另一个类型对象（比较是比指针，所以不和别的混）
struct DistinctName {
    std::string name, display; // geo.Meters / Meters
};

struct Type {
    TK kind;
    const DistinctName *distinct = nullptr;
    explicit Type(TK k) : kind(k) {}
    bool is_int() const { return kind == TK::int_; }
    bool is_float() const { return kind == TK::float_; }
    bool is_numeric() const { return kind == TK::int_ || kind == TK::float_ || kind == TK::untyped_int || kind == TK::untyped_float; }
    bool is_untyped() const { return kind == TK::untyped_int || kind == TK::untyped_float; }
};

// 整数最宽多少位：LLVM 的上限 2^23（llvm::IntegerType::MAX_INT_BITS，同 clang 的 _BitInt）。用户 2026-12-12 定：
// 只做 LLVM 支持的、不做模拟，多宽都直接是 LLVM 的 iN，宽了的代价（展开的代码、逐位的除法）由用的人自己权衡
constexpr unsigned kMaxIntBits = 1u << 23;

struct IntType : Type {
    u32 bits;
    bool is_signed;
    bool is_size; // usize / isize（显示用；表示和同宽的 u64 / i64 一样）
    IntType(u32 b, bool s, bool z) : Type(TK::int_), bits(b), is_signed(s), is_size(z) {}
    static bool classof(const Type *t) { return t->kind == TK::int_; }
};
struct FloatType : Type {
    u16 bits;
    explicit FloatType(u16 b) : Type(TK::float_), bits(b) {}
    static bool classof(const Type *t) { return t->kind == TK::float_; }
};
struct PointerType : Type {
    Type *elem;
    bool is_const, many; // many：[*]T
    bool zero_end;       // [*:0]T：后面跟着 0（C 的字符串；只认 0）
    PointerType(Type *e, bool c, bool m, bool z) : Type(TK::pointer), elem(e), is_const(c), many(m), zero_end(z) {}
    static bool classof(const Type *t) { return t->kind == TK::pointer; }
};
struct VectorType : Type {
    Type *elem;
    u32 len;  // 分量的个数（矩阵是 rows * cols）
    u32 rows; // 0：#Vector；> 0：#Matrix(rows, len / rows, T)
    VectorType(Type *e, u32 n, u32 r) : Type(TK::vector), elem(e), len(n), rows(r) {}
    bool is_matrix() const { return rows != 0; }
    u32 cols() const { return rows ? len / rows : 0; }
    static bool classof(const Type *t) { return t->kind == TK::vector; }
};
// 向量 / 矩阵的分量类型，别的就是它自己：算术、比较、转换按分量的类型做（LLVM 的指令对向量逐个分量做）
inline Type *scalar_of(Type *t) {
    auto *v = llvm::dyn_cast<VectorType>(t);
    return v ? v->elem : t;
}
inline const Type *scalar_of(const Type *t) {
    auto *v = llvm::dyn_cast<VectorType>(t);
    return v ? v->elem : t;
}
// 元素就在值里的（数组、向量）：下标取出来的位置跟着底下的值走（底下是变量才能改、取地址）
inline bool elems_inline(const Type *t) { return t->kind == TK::array || t->kind == TK::vector; }
struct SliceType : Type {
    Type *elem;
    bool is_const;
    bool zero_end; // [:0]T：ptr[len] 是 0（长度不算它）
    SliceType(Type *e, bool c, bool z) : Type(TK::slice), elem(e), is_const(c), zero_end(z) {}
    static bool classof(const Type *t) { return t->kind == TK::slice; }
};
struct ArrayType : Type {
    Type *elem;
    u64 len;
    ArrayType(Type *e, u64 n) : Type(TK::array), elem(e), len(n) {}
    static bool classof(const Type *t) { return t->kind == TK::array; }
};
// ?T：elem 是指针时就是可以为空的指针；是标量时成对传（值, 有没有）；别的是内存里的 { T, 有没有 }（compiler.md 第 4 节）
struct OptionalType : Type {
    Type *elem;
    explicit OptionalType(Type *e) : Type(TK::optional), elem(e) {}
    static bool classof(const Type *t) { return t->kind == TK::optional; }
    bool is_pointer() const { return elem->kind == TK::pointer; }
};
// 错误集：名字的集合；any 是"任何错误"（!T 不写错误集时）。值是 u16，编号全程序按名字排、从 1 起（syntax.md 第 10 节）
struct ErrorSetType : Type {
    std::vector<std::string> names; // 排好序
    bool any = false;
    std::string display;
    ErrorSetType() : Type(TK::error_set) {}
    static bool classof(const Type *t) { return t->kind == TK::error_set; }
    bool has(StringRef n) const { return any || std::binary_search(names.begin(), names.end(), n.str()); }
    // 这个集合的错误都在 other 里
    bool subset_of(const ErrorSetType *other) const {
        if (other->any) return true;
        if (any) return false;
        for (const std::string &n : names)
            if (!other->has(n)) return false;
        return true;
    }
};
// E!T：payload 是 void 时就是错误编号（0 是没错）；标量的成对传（值, 错误）；别的是内存里的 { T, u16 }
struct ErrorUnionType : Type {
    ErrorSetType *set;
    Type *payload;
    ErrorUnionType(ErrorSetType *s, Type *p) : Type(TK::error_union), set(s), payload(p) {}
    static bool classof(const Type *t) { return t->kind == TK::error_union; }
};
// Fn(A, B) R（syntax.md 第 13 节）：值是（函数指针, 上下文指针）；sig 是写出来的签名（不含上下文）
struct FnType;
struct ClosureType : Type {
    FnType *sig;
    explicit ClosureType(FnType *s) : Type(TK::closure), sig(s) {}
    static bool classof(const Type *t) { return t->kind == TK::closure; }
};
struct FnType : Type {
    std::vector<Type *> params;
    Type *ret;
    FnType(std::vector<Type *> p, Type *r) : Type(TK::function), params(std::move(p)), ret(r) {}
    static bool classof(const Type *t) { return t->kind == TK::function; }
};

// 接口（syntax.md 第 12.1 节）：方法按声明的先后排（use 带进来的在前），下标就是函数表的槽；
// 签名留着语法树（里面的 Self 在查满不满足、调用时换成具体的类型）
struct InterfaceMethod {
    std::string name;
    const FnDecl *decl;
    unsigned owner_unit = 0; // 声明它的模块（签名里的名字在那里查）
};
struct InterfaceType : Type {
    std::string name, display;
    Span span;
    std::vector<InterfaceMethod> methods;
    std::vector<std::string> assoc; // 关联的类型和常量：满足它的类型要有同名的 pub const
    bool resolving = false, resolved = false;
    InterfaceType() : Type(TK::interface_) {}
    static bool classof(const Type *t) { return t->kind == TK::interface_; }
    int method_index(StringRef n) const {
        for (size_t i = 0; i < methods.size(); i++)
            if (methods[i].name == n) return (int)i;
        return -1;
    }
};

struct StructField {
    std::string name;
    Type *type = nullptr;
    hir::Expr *default_value = nullptr; // 常量；为空是没有默认值
    Span span;
    const std::string *deprecated = nullptr; // @deprecated("…")：用到时警告 S105
    u32 align = 0; // @align(n)：至少按 n 对齐（0 是按类型自己的）
};

// 按声明各是各的类型（结构体、枚举、联合）：有名字、有方法、先建对象再解析（能指回自己）
struct NamedType : Type {
    std::string name;    // 符号里的名字：geo.Vec2
    std::string display; // 报错里的名字：Vec2
    std::string alias;   // 泛型的实例在定义它的模块里起的名字（sync.RwLock = RwLockOf(true)）：导出给 C 时叫它（bs_RwLock）
    const ContainerTypeExpr *decl = nullptr;
    Span span;      // 整个 struct { … }（调试信息的行、编译器造的方法的位置）
    Span name_span; // 名字写在哪（const Vec2 = struct … 的 Vec2；LSP 的声明。没名字的（多个返回值的 Result）是空的）
    llvm::StringMap<hir::Function *> methods; // 方法和不带 self 的函数
    llvm::StringMap<llvm::SmallVector<hir::Function *, 1>> ops; // operator+ …：同一个运算符按参数的类型能写几份
    enum class State : u8 { unresolved, resolving, resolved } state = State::unresolved;
    explicit NamedType(TK k) : Type(k) {}
    static bool classof(const Type *t) { return t->kind == TK::struct_ || t->kind == TK::enum_ || t->kind == TK::union_; }
};

struct StructType : NamedType {
    std::vector<StructField> fields;
    // 声明的；编译器造的（结构一样就是同一个类型，不属于哪个模块）：位置元组（字段名 0、1……）、没写类型的结构体字面量
    enum class Shape : u8 { declared, tuple, anon } shape = Shape::declared;
    IntType *backing = nullptr;  // packed struct(u8)：按位排，整个就是这个整数（syntax.md 第 5 节）
    std::vector<u16> bit_offset; // packed struct：每个字段从第几位起
    bool byte_packed = false;    // @layout(.packed)：按字节紧排、没有填充
    u8 gpu = 0;                  // @layout(.std430) 1 / @layout(.std140) 2 / @layout(.scalar) 3：按 GPU 缓冲的规则排（gpu_layout）
    u32 align = 0;               // 类型上的 @align(n)：整个至少按 n 对齐（大小跟着补齐）
    StructType() : NamedType(TK::struct_) {}
    bool is_tuple() const { return shape == Shape::tuple; }
    bool structural() const { return shape != Shape::declared; }
    static bool classof(const Type *t) { return t->kind == TK::struct_; }
    int field_index(StringRef n) const {
        for (size_t i = 0; i < fields.size(); i++)
            if (fields[i].name == n) return (int)i;
        return -1;
    }
};

struct EnumMember {
    std::string name;
    llvm::APInt value; // 标签类型的位宽
    Span span;
    const std::string *deprecated = nullptr;
};
// enum(u8) { red, green = 5, blue }：值就是标签类型的整数
struct EnumType : NamedType {
    IntType *tag = nullptr;
    std::vector<EnumMember> members;
    bool flags = false; // @flags：每个成员是一位，值是这些位的组合（syntax.md 第 7.1 节）
    EnumType() : NamedType(TK::enum_) {}
    static bool classof(const Type *t) { return t->kind == TK::enum_; }
    int member_index(StringRef n) const {
        for (size_t i = 0; i < members.size(); i++)
            if (members[i].name == n) return (int)i;
        return -1;
    }
};

struct UnionVariant {
    std::string name;
    Type *payload = nullptr; // 没有载荷的是 void
    Span span;
};
// union(enum) { circle: f32, none }：标签是一个枚举（union(enum) 时是编译器造的，成员和变体一一对应）
struct UnionType : NamedType {
    EnumType *tag = nullptr;
    std::vector<UnionVariant> variants; // 和 tag->members 同一个顺序
    UnionType() : NamedType(TK::union_) {}
    static bool classof(const Type *t) { return t->kind == TK::union_; }
    int variant_index(StringRef n) const {
        for (size_t i = 0; i < variants.size(); i++)
            if (variants[i].name == n) return (int)i;
        return -1;
    }
};

class TypeTable {
public:
    TypeTable();
    Type *void_t() { return &void_; }
    Type *noreturn_t() { return &noreturn_; }
    Type *bool_t() { return &bool_; }
    Type *untyped_int() { return &untyped_int_; }
    Type *untyped_float() { return &untyped_float_; }
    Type *error() { return &error_; }
    Type *meta_t() { return &meta_; }
    Type *anyval_t() { return &anyval_; }
    // 反射的记录（syntax.md 第 16 节）：#StructField .{ .name, .type, .default }、#EnumField .{ .name, .value }
    StructType *struct_field_t();
    StructType *enum_field_t();
    // import builtin 里的类型：Src .{ .file, .line, .func }（#src() 的结果）、Os、Mode
    StructType *src_t();
    EnumType *os_t();
    EnumType *type_kind_t(); // #TypeKind（#type_kind(T) 的结果）
    EnumType *mode_t();
    EnumType *sanitize_t(); // builtin.Sanitize（顺序同 bs::Sanitizer）
    IntType *int_t(u32 bits, bool is_signed, bool is_size = false);
    IntType *usize() { return int_t(64, false, true); }
    IntType *u8_t() { return int_t(8, false); }
    FloatType *float_t(u16 bits) { return bits == 32 ? &f32_ : &f64_; }
    PointerType *pointer(Type *elem, bool is_const, bool many = false, bool zero_end = false);
    SliceType *slice(Type *elem, bool is_const, bool zero_end = false);
    ArrayType *array(Type *elem, u64 len);
    VectorType *vector(Type *elem, u32 len, u32 rows = 0); // rows > 0 是矩阵
    OptionalType *optional(Type *elem);
    ErrorSetType *new_error_set(std::vector<std::string> names, std::string display); // 声明的错误集（按声明各是各的）
    ErrorSetType *error_literal(StringRef name);                                     // error.x 的类型：只有 x
    ErrorSetType *any_error() { return &any_error_; }
    ErrorUnionType *error_union(ErrorSetType *set, Type *payload);
    FnType *function(const std::vector<Type *> &params, Type *ret);
    ClosureType *closure(FnType *sig);
    StructType *new_struct();
    StructType *anyopaque(); // C 的 void * 指着的东西
    // inline fn 的尾随块参数里写 $X、只在那里出现的（Fn($X) void）：每次贴的时候按实参定，实例里先绑这个占位的类型
    StructType *per_paste();
    // 编译器造的结构体（syntax.md 第 5.3 节）：元素 / 字段的类型一样就是同一个对象
    StructType *tuple(const std::vector<Type *> &elems);
    StructType *anon_struct(const std::vector<std::string> &names, const std::vector<Type *> &types);
    EnumType *new_enum();
    UnionType *new_union();
    InterfaceType *new_interface();
    // const Meters = distinct f32;：底下的类型的一份拷贝（数、bool、指针），每次都是新的类型
    Type *distinct(Type *base, std::string name, std::string display);
    // void / bool / i32 / usize / []const u8 这样的名字；不是基本类型返回 nullptr
    Type *builtin(StringRef name);

private:
    Type void_{TK::void_}, noreturn_{TK::noreturn}, bool_{TK::bool_}, untyped_int_{TK::untyped_int}, untyped_float_{TK::untyped_float},
        error_{TK::error}, meta_{TK::meta}, anyval_{TK::anyval};
    StructType *struct_field_ = nullptr, *enum_field_ = nullptr, *src_ = nullptr;
    EnumType *os_ = nullptr, *mode_ = nullptr, *sanitize_ = nullptr;
    StructType *anyopaque_ = nullptr;
    StructType *per_paste_ = nullptr;
    EnumType *type_kind_ = nullptr;
    EnumType *builtin_enum(const char *name, std::initializer_list<const char *> members);
    FloatType f32_{32}, f64_{64};
    std::map<std::tuple<u32, bool, bool>, std::unique_ptr<IntType>> ints_;
    std::map<std::tuple<Type *, bool, bool, bool>, std::unique_ptr<PointerType>> pointers_;
    std::map<std::tuple<Type *, bool, bool>, std::unique_ptr<SliceType>> slices_;
    std::map<std::pair<Type *, u64>, std::unique_ptr<ArrayType>> arrays_;
    std::map<std::tuple<Type *, u32, u32>, std::unique_ptr<VectorType>> vectors_;
    std::map<Type *, std::unique_ptr<OptionalType>> optionals_;
    std::vector<std::unique_ptr<ErrorSetType>> error_sets_;
    llvm::StringMap<ErrorSetType *> error_literals_;
    std::map<std::pair<ErrorSetType *, Type *>, std::unique_ptr<ErrorUnionType>> error_unions_;
    ErrorSetType any_error_ = [] {
        ErrorSetType t;
        t.any = true;
        t.display = "anyerror";
        return t;
    }();
    std::map<std::vector<Type *>, std::unique_ptr<FnType>> functions_; // 最后一项是返回类型
    std::map<FnType *, std::unique_ptr<ClosureType>> closures_;
    std::vector<std::unique_ptr<StructType>> structs_;
    std::map<std::vector<Type *>, StructType *> tuples_;
    std::map<std::pair<std::vector<std::string>, std::vector<Type *>>, StructType *> anon_structs_;
    std::vector<std::unique_ptr<EnumType>> enums_;
    std::vector<std::unique_ptr<UnionType>> unions_;
    std::vector<std::unique_ptr<InterfaceType>> interfaces_;
    // distinct 的拷贝是 IntType / FloatType / PointerType / Type：按它真正的类型删（Type 没有虚析构，同 LLVM 的 Value::deleteValue；
    // 以前按 Type 删是错的大小，编译器自己带 ASan 跑用例时报 new-delete-type-mismatch）
    struct DeleteByKind {
        void operator()(Type *t) const;
    };
    std::vector<std::unique_ptr<Type, DeleteByKind>> distincts_;
    std::vector<std::unique_ptr<DistinctName>> distinct_names_;
};

std::string type_name(const Type *t);
// 类型里有没有 <error>（报过错的地方推出来的；具名类型不往里看）
bool has_error(const Type *t);
// 符号里用的名字：不会撞（结构体按它的符号名）；泛型实例、元组、重载的符号名用
std::string type_key(const Type *t);
// 表示用的整数类型：整数就是它自己，枚举是它的标签类型；别的是 nullptr
inline IntType *int_repr(const Type *t) {
    if (auto *e = llvm::dyn_cast<EnumType>(t)) return e->tag;
    return llvm::dyn_cast<IntType>(const_cast<Type *>(t));
}
bool is_string(const Type *t); // []const u8 或 []u8
// 检查时的布局（编译期求值里的 #size_of 用）：照生成时的 LLVM 类型和 x86-64 的 DataLayout 算，和生成的一致
u64 type_size(const Type *t);
u64 type_align(const Type *t);
u64 field_offset(const StructType *s, size_t index); // #offset_of
// GPU 缓冲的布局（@layout(.std430) / .std140，syntax.md 第 5 节，同 GLSL）：字段的偏移、整个的大小和对齐
struct GpuLayout {
    std::vector<u64> offsets;
    u64 size = 0, align = 1;
};
GpuLayout gpu_layout(const StructType *s);
// 一个类型在 GPU 缓冲里的大小和基准对齐（rule：1 std430、2 std140）
struct GpuSlot {
    u64 size = 0, align = 1;
};
GpuSlot gpu_slot(const Type *t, u8 rule);
u64 field_align(const StructType *s, size_t index);  // 字段实际的对齐（类型的和 @align 取大的；@layout(.packed) 是 1）
// 只在编译期有的（类型、反射的记录、里面放着它们的）：不能留到运行时
bool comptime_only(const Type *t);

} // namespace bs
