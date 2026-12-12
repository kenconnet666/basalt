#include "sema/types.h"

#include "test.h"

namespace bs {

TypeTable::TypeTable() = default;

IntType *TypeTable::int_t(u32 bits, bool is_signed, bool is_size) {
    auto &slot = ints_[{bits, is_signed, is_size}];
    if (!slot) slot = std::make_unique<IntType>(bits, is_signed, is_size);
    return slot.get();
}

PointerType *TypeTable::pointer(Type *elem, bool is_const, bool many, bool zero_end) {
    zero_end = zero_end && many; // 只有 [*]T 能带结束符
    auto &slot = pointers_[{elem, is_const, many, zero_end}];
    if (!slot) slot = std::make_unique<PointerType>(elem, is_const, many, zero_end);
    return slot.get();
}

SliceType *TypeTable::slice(Type *elem, bool is_const, bool zero_end) {
    auto &slot = slices_[{elem, is_const, zero_end}];
    if (!slot) slot = std::make_unique<SliceType>(elem, is_const, zero_end);
    return slot.get();
}

ArrayType *TypeTable::array(Type *elem, u64 len) {
    auto &slot = arrays_[{elem, len}];
    if (!slot) slot = std::make_unique<ArrayType>(elem, len);
    return slot.get();
}

VectorType *TypeTable::vector(Type *elem, u32 len, u32 rows) {
    auto &slot = vectors_[{elem, len, rows}];
    if (!slot) slot = std::make_unique<VectorType>(elem, len, rows);
    return slot.get();
}

OptionalType *TypeTable::optional(Type *elem) {
    auto &slot = optionals_[elem];
    if (!slot) slot = std::make_unique<OptionalType>(elem);
    return slot.get();
}

ErrorSetType *TypeTable::new_error_set(std::vector<std::string> names, std::string display) {
    auto t = std::make_unique<ErrorSetType>();
    std::sort(names.begin(), names.end());
    names.erase(std::unique(names.begin(), names.end()), names.end());
    t->names = std::move(names);
    t->display = std::move(display);
    error_sets_.push_back(std::move(t));
    return error_sets_.back().get();
}

ErrorSetType *TypeTable::error_literal(StringRef name) {
    ErrorSetType *&slot = error_literals_[name];
    if (!slot) slot = new_error_set({name.str()}, "error." + name.str());
    return slot;
}

ErrorUnionType *TypeTable::error_union(ErrorSetType *set, Type *payload) {
    auto &slot = error_unions_[{set, payload}];
    if (!slot) slot = std::make_unique<ErrorUnionType>(set, payload);
    return slot.get();
}

FnType *TypeTable::function(const std::vector<Type *> &params, Type *ret) {
    std::vector<Type *> key = params;
    key.push_back(ret);
    auto &slot = functions_[key];
    if (!slot) slot = std::make_unique<FnType>(params, ret);
    return slot.get();
}

StructType *TypeTable::struct_field_t() {
    if (struct_field_) return struct_field_;
    struct_field_ = new_struct();
    struct_field_->name = struct_field_->display = "#StructField";
    struct_field_->state = NamedType::State::resolved;
    struct_field_->fields = {{"name", slice(u8_t(), true), nullptr, {}, nullptr}, {"type", meta_t(), nullptr, {}, nullptr}, {"default", anyval_t(), nullptr, {}, nullptr}};
    return struct_field_;
}

StructType *TypeTable::enum_field_t() {
    if (enum_field_) return enum_field_;
    enum_field_ = new_struct();
    enum_field_->name = enum_field_->display = "#EnumField";
    enum_field_->state = NamedType::State::resolved;
    enum_field_->fields = {{"name", slice(u8_t(), true), nullptr, {}, nullptr}, {"value", int_t(64, true), nullptr, {}, nullptr}};
    return enum_field_;
}

StructType *TypeTable::src_t() {
    if (src_) return src_;
    src_ = new_struct();
    src_->name = src_->display = "builtin.Src";
    src_->state = NamedType::State::resolved;
    src_->fields = {{"file", slice(u8_t(), true), nullptr, {}, nullptr}, {"line", int_t(32, false), nullptr, {}, nullptr}, {"func", slice(u8_t(), true), nullptr, {}, nullptr}};
    return src_;
}

EnumType *TypeTable::builtin_enum(const char *name, std::initializer_list<const char *> members) {
    EnumType *e = new_enum();
    e->name = e->display = name;
    e->tag = int_t(8, false);
    for (const char *m : members) e->members.push_back({m, llvm::APInt(8, e->members.size()), {}, nullptr});
    e->state = NamedType::State::resolved;
    return e;
}

// 只列了做了的两个平台（别的平台留接口，用户 2026-12-07 定）
EnumType *TypeTable::os_t() { return os_ ? os_ : (os_ = builtin_enum("builtin.Os", {"windows", "linux"})); }
EnumType *TypeTable::mode_t() { return mode_ ? mode_ : (mode_ = builtin_enum("builtin.Mode", {"debug", "release"})); }
// 顺序和 bs::Sanitizer 一样
EnumType *TypeTable::sanitize_t() { return sanitize_ ? sanitize_ : (sanitize_ = builtin_enum("builtin.Sanitize", {"none", "address", "thread"})); }
// #type_kind(T) 的结果：和关键字同名的后面加 _（.struct_、.enum_、.union_、.interface_）
EnumType *TypeTable::type_kind_t() {
    if (!type_kind_)
        type_kind_ = builtin_enum("#TypeKind", {"void", "noreturn", "bool", "int", "float", "pointer", "slice", "array", "struct_", "enum_", "union_", "optional",
                                                "error_set", "error_union", "function", "interface_", "closure", "type"});
    return type_kind_;
}

ClosureType *TypeTable::closure(FnType *sig) {
    auto &slot = closures_[sig];
    if (!slot) slot = std::make_unique<ClosureType>(sig);
    return slot.get();
}

// 不知道是什么的一块内存（C 的 void * 指着的，syntax.md 第 17.2 节）：没有字段的结构体，只经指针用、用 as 转成别的指针
StructType *TypeTable::anyopaque() {
    if (anyopaque_) return anyopaque_;
    anyopaque_ = new_struct();
    anyopaque_->name = anyopaque_->display = "anyopaque";
    anyopaque_->state = NamedType::State::resolved;
    return anyopaque_;
}

StructType *TypeTable::per_paste() {
    if (per_paste_) return per_paste_;
    per_paste_ = new_struct();
    per_paste_->name = per_paste_->display = "(decided by each call of the block)";
    per_paste_->state = NamedType::State::resolved;
    return per_paste_;
}

StructType *TypeTable::new_struct() {
    structs_.push_back(std::make_unique<StructType>());
    return structs_.back().get();
}

StructType *TypeTable::tuple(const std::vector<Type *> &elems) {
    StructType *&slot = tuples_[elems];
    if (slot) return slot;
    slot = new_struct();
    slot->shape = StructType::Shape::tuple;
    slot->state = NamedType::State::resolved;
    std::string key, shown;
    for (size_t i = 0; i < elems.size(); i++) {
        slot->fields.push_back({std::to_string(i), elems[i], nullptr, {}});
        key += (i ? "," : "") + type_key(elems[i]);
        shown += (i ? ", " : "") + type_name(elems[i]);
    }
    slot->name = "tuple(" + key + ")";
    slot->display = elems.empty() ? ".{}" : ".{ " + shown + " }";
    return slot;
}

StructType *TypeTable::anon_struct(const std::vector<std::string> &names, const std::vector<Type *> &types) {
    StructType *&slot = anon_structs_[{names, types}];
    if (slot) return slot;
    slot = new_struct();
    slot->shape = StructType::Shape::anon;
    slot->state = NamedType::State::resolved;
    std::string key, shown;
    for (size_t i = 0; i < names.size(); i++) {
        slot->fields.push_back({names[i], types[i], nullptr, {}});
        key += (i ? "," : "") + names[i] + ":" + type_key(types[i]);
        shown += (i ? ", ." : ".") + names[i] + ": " + type_name(types[i]);
    }
    slot->name = "struct(" + key + ")";
    slot->display = names.empty() ? ".{}" : ".{ " + shown + " }";
    return slot;
}

EnumType *TypeTable::new_enum() {
    enums_.push_back(std::make_unique<EnumType>());
    return enums_.back().get();
}

UnionType *TypeTable::new_union() {
    unions_.push_back(std::make_unique<UnionType>());
    return unions_.back().get();
}

InterfaceType *TypeTable::new_interface() {
    interfaces_.push_back(std::make_unique<InterfaceType>());
    return interfaces_.back().get();
}

void TypeTable::DeleteByKind::operator()(Type *t) const {
    if (auto *i = llvm::dyn_cast<IntType>(t)) delete i;
    else if (auto *f = llvm::dyn_cast<FloatType>(t)) delete f;
    else if (auto *p = llvm::dyn_cast<PointerType>(t)) delete p;
    else delete t;
}

Type *TypeTable::distinct(Type *base, std::string name, std::string display) {
    std::unique_ptr<Type, DeleteByKind> t;
    if (auto *i = llvm::dyn_cast<IntType>(base)) t.reset(new IntType(*i));
    else if (auto *f = llvm::dyn_cast<FloatType>(base)) t.reset(new FloatType(*f));
    else if (auto *p = llvm::dyn_cast<PointerType>(base)) t.reset(new PointerType(*p));
    else t.reset(new Type(*base)); // bool
    distinct_names_.push_back(std::make_unique<DistinctName>(DistinctName{std::move(name), std::move(display)}));
    t->distinct = distinct_names_.back().get();
    distincts_.push_back(std::move(t));
    return distincts_.back().get();
}

Type *TypeTable::builtin(StringRef name) {
    if (name == "void") return void_t();
    if (name == "noreturn") return noreturn_t();
    if (name == "bool") return bool_t();
    if (name == "anyerror") return any_error();
    if (name == "type") return meta_t(); // 类型函数的返回类型、const T: type = …
    if (name == "anyopaque") return anyopaque(); // C 的 void * 指着的东西：?*anyopaque
    if (name == "f32") return float_t(32);
    if (name == "f64") return float_t(64);
    if (name == "usize") return int_t(64, false, true);
    if (name == "isize") return int_t(64, true, true);
    // u1 … u8388608、i2 … i8388608 任意位宽（LLVM 的上限，见 kMaxIntBits）
    if (name.size() >= 2 && (name[0] == 'u' || name[0] == 'i')) {
        unsigned bits = 0;
        if (name.drop_front().getAsInteger(10, bits) || name[1] == '0') return nullptr;
        bool is_signed = name[0] == 'i';
        if (bits >= (is_signed ? 2u : 1u) && bits <= kMaxIntBits) return int_t(bits, is_signed);
    }
    return nullptr;
}

bool has_error(const Type *t) {
    if (!t) return false;
    switch (t->kind) {
    case TK::error: return true;
    case TK::pointer: return has_error(llvm::cast<PointerType>(t)->elem);
    case TK::vector: return has_error(llvm::cast<VectorType>(t)->elem);
    case TK::slice: return has_error(llvm::cast<SliceType>(t)->elem);
    case TK::array: return has_error(llvm::cast<ArrayType>(t)->elem);
    case TK::optional: return has_error(llvm::cast<OptionalType>(t)->elem);
    case TK::error_union: return has_error(llvm::cast<ErrorUnionType>(t)->payload);
    case TK::closure: return has_error(llvm::cast<ClosureType>(t)->sig);
    case TK::function: {
        auto *f = llvm::cast<FnType>(t);
        return has_error(f->ret) || llvm::any_of(f->params, [](const Type *p) { return has_error(p); });
    }
    case TK::struct_: { // 元组、没写类型的结构体字面量：按字段的类型
        auto *s = llvm::cast<StructType>(t);
        return s->structural() && llvm::any_of(s->fields, [](const StructField &f) { return has_error(f.type); });
    }
    default: return false;
    }
}

std::string type_name(const Type *t) {
    if (t->distinct) return t->distinct->display;
    switch (t->kind) {
    case TK::void_: return "void";
    case TK::noreturn: return "noreturn";
    case TK::bool_: return "bool";
    case TK::untyped_int: return "integer literal";
    case TK::untyped_float: return "float literal";
    case TK::error: return "<error>";
    case TK::meta: return "type";
    case TK::anyval: return "anyval";
    case TK::int_: {
        auto *i = llvm::cast<IntType>(t);
        if (i->is_size) return i->is_signed ? "isize" : "usize";
        return (i->is_signed ? "i" : "u") + std::to_string(i->bits);
    }
    case TK::float_: return "f" + std::to_string(llvm::cast<FloatType>(t)->bits);
    case TK::pointer: {
        auto *p = llvm::cast<PointerType>(t);
        return std::string(p->zero_end ? "[*:0]" : p->many ? "[*]" : "*") + (p->is_const ? "const " : "") + type_name(p->elem);
    }
    case TK::slice: {
        auto *s = llvm::cast<SliceType>(t);
        return std::string(s->zero_end ? "[:0]" : "[]") + (s->is_const ? "const " : "") + type_name(s->elem);
    }
    case TK::array: {
        auto *a = llvm::cast<ArrayType>(t);
        return "[" + std::to_string(a->len) + "]" + type_name(a->elem);
    }
    case TK::vector: {
        auto *v = llvm::cast<VectorType>(t);
        if (v->is_matrix()) return "#Matrix(" + std::to_string(v->rows) + ", " + std::to_string(v->cols()) + ", " + type_name(v->elem) + ")";
        return "#Vector(" + std::to_string(v->len) + ", " + type_name(v->elem) + ")";
    }
    case TK::struct_: case TK::enum_: case TK::union_: return llvm::cast<NamedType>(t)->display;
    case TK::interface_: return llvm::cast<InterfaceType>(t)->display;
    case TK::optional: return "?" + type_name(llvm::cast<OptionalType>(t)->elem);
    case TK::error_set: return llvm::cast<ErrorSetType>(t)->display;
    case TK::error_union: {
        auto *u = llvm::cast<ErrorUnionType>(t);
        return (u->set->any ? "" : type_name(u->set)) + "!" + type_name(u->payload);
    }
    case TK::function: {
        auto *f = llvm::cast<FnType>(t);
        std::string s = "fn (";
        for (size_t i = 0; i < f->params.size(); i++) s += (i ? ", " : "") + type_name(f->params[i]);
        return s + ") " + type_name(f->ret);
    }
    case TK::closure: {
        auto *f = llvm::cast<ClosureType>(t)->sig;
        std::string s = "Fn(";
        for (size_t i = 0; i < f->params.size(); i++) s += (i ? ", " : "") + type_name(f->params[i]);
        return s + ") " + type_name(f->ret);
    }
    }
    return "?";
}

std::string type_key(const Type *t) {
    if (t->distinct) return t->distinct->name;
    if (auto *nt = llvm::dyn_cast<NamedType>(t)) return nt->name;
    switch (t->kind) {
    case TK::pointer: {
        auto *p = llvm::cast<PointerType>(t);
        return std::string(p->zero_end ? "[*:0]" : p->many ? "[*]" : "*") + (p->is_const ? "const " : "") + type_key(p->elem);
    }
    case TK::slice: {
        auto *s = llvm::cast<SliceType>(t);
        return std::string(s->zero_end ? "[:0]" : "[]") + (s->is_const ? "const " : "") + type_key(s->elem);
    }
    case TK::array: return "[" + std::to_string(llvm::cast<ArrayType>(t)->len) + "]" + type_key(llvm::cast<ArrayType>(t)->elem);
    case TK::vector: {
        auto *v = llvm::cast<VectorType>(t);
        if (v->is_matrix()) return "#Matrix(" + std::to_string(v->rows) + "," + std::to_string(v->cols()) + "," + type_key(v->elem) + ")";
        return "#Vector(" + std::to_string(v->len) + "," + type_key(v->elem) + ")";
    }
    case TK::optional: return "?" + type_key(llvm::cast<OptionalType>(t)->elem);
    case TK::interface_: return llvm::cast<InterfaceType>(t)->name;
    case TK::function: case TK::closure: {
        auto *f = t->kind == TK::closure ? llvm::cast<ClosureType>(t)->sig : llvm::cast<FnType>(t);
        std::string s = t->kind == TK::closure ? "Fn(" : "fn(";
        for (size_t i = 0; i < f->params.size(); i++) s += (i ? "," : "") + type_key(f->params[i]);
        return s + ")" + type_key(f->ret);
    }
    default: return type_name(t);
    }
}

// 整数在内存里：扩到整字节（iN，N 是 8 的倍数），LLVM 按不小于它的 2 的幂对齐（最多 16），大小取到对齐的倍数
static u64 int_align(u64 bits) {
    u64 bytes = (bits + 7) / 8, a = 1;
    while (a < bytes && a < 16) a *= 2;
    return a;
}
static u64 round_up(u64 v, u64 a) { return a ? (v + a - 1) / a * a : v; }

u64 type_size(const Type *t) {
    using namespace llvm;
    switch (t->kind) {
    case TK::void_: case TK::noreturn: case TK::error: case TK::untyped_int: case TK::untyped_float: case TK::function: case TK::meta: case TK::anyval: return 0;
    case TK::interface_: return 16;
    case TK::bool_: return 1;
    case TK::int_: return round_up((cast<IntType>(t)->bits + 7) / 8, int_align(cast<IntType>(t)->bits));
    case TK::float_: return cast<FloatType>(t)->bits / 8;
    case TK::pointer: return 8;
    case TK::slice: case TK::closure: return 16;
    case TK::array: return type_size(cast<ArrayType>(t)->elem) * cast<ArrayType>(t)->len;
    case TK::vector: { // 向量同 LLVM（<3 x float> 占 16）；矩阵同 clang 的 matrix_type：内存里就是按列主序的数组
        auto *v = cast<VectorType>(t);
        u64 raw = type_size(v->elem) * v->len;
        return v->is_matrix() ? raw : round_up(raw, type_align(t));
    }
    case TK::enum_: return type_size(cast<EnumType>(t)->tag);
    case TK::error_set: return 2;
    case TK::struct_: {
        auto *s = cast<StructType>(t);
        if (s->backing) return type_size(s->backing);
        if (s->gpu) return gpu_layout(s).size;
        u64 off = 0;
        for (size_t i = 0; i < s->fields.size(); i++) off = round_up(off, field_align(s, i)) + type_size(s->fields[i].type);
        return round_up(off, type_align(t));
    }
    case TK::union_: {
        auto *u = cast<UnionType>(t);
        u64 payload = 0, pa = 1;
        for (const UnionVariant &v : u->variants) payload = std::max(payload, type_size(v.payload)), pa = std::max(pa, type_align(v.payload));
        u64 tag = type_size(u->tag), al = std::max(type_align(u->tag), pa);
        return round_up(round_up(tag, pa) + payload, al);
    }
    case TK::optional: {
        auto *o = cast<OptionalType>(t);
        if (o->is_pointer()) return 8;
        return round_up(type_size(o->elem) + 1, type_align(o->elem)); // { T, i8 }
    }
    case TK::error_union: {
        auto *e = cast<ErrorUnionType>(t);
        if (e->payload->kind == TK::void_) return 2;
        u64 a = std::max<u64>(type_align(e->payload), 2);
        return round_up(round_up(type_size(e->payload), 2) + 2, a);
    }
    }
    return 0;
}

u64 field_align(const StructType *s, size_t index) {
    if (s->byte_packed) return 1;
    if (s->gpu) return gpu_slot(s->fields[index].type, s->gpu).align;
    return std::max<u64>(type_align(s->fields[index].type), s->fields[index].align);
}

// GLSL 的 std430 / std140（OpenGL 4.6 规范第 7.6.2.2 节，Vulkan 照用）：标量按自己的大小对齐；两个分量的向量按 2 倍、三个和四个分量的按 4 倍；
// 矩阵是一列一列的向量（列按列向量的规则对齐）；数组的步长是元素的大小按元素的对齐取整；结构体按成员里最大的对齐。
// std140 另外把数组的步长、数组和结构体的对齐都取整到 16。
// 标量块布局（rule 3，VK_EXT_scalar_block_layout，Vulkan 1.2 起是核心特性）：向量、矩阵都只按分量对齐，紧排（vec3 是 12 字节、对齐 4）
GpuSlot gpu_slot(const Type *t, u8 rule) {
    using namespace llvm;
    auto up16 = [&](u64 v) { return rule == 2 ? round_up(v, 16) : v; };
    if (auto *v = dyn_cast<VectorType>(t)) {
        u64 s = type_size(v->elem);
        auto vec = [&](u64 n) { return GpuSlot{n * s, rule == 3 ? s : (n == 1 ? 1 : n == 2 ? 2 : 4) * s}; };
        if (!v->is_matrix()) return vec(v->len);
        GpuSlot col = vec(v->rows);
        u64 stride = up16(round_up(col.size, col.align));
        return {stride * v->cols(), up16(col.align)};
    }
    if (auto *a = dyn_cast<ArrayType>(t)) {
        GpuSlot e = gpu_slot(a->elem, rule);
        u64 stride = up16(round_up(e.size, e.align));
        return {stride * a->len, up16(e.align)};
    }
    if (auto *s = dyn_cast<StructType>(t); s && s->gpu) {
        GpuLayout l = gpu_layout(s);
        return {l.size, l.align};
    }
    return {type_size(t), type_align(t)};
}

GpuLayout gpu_layout(const StructType *s) {
    GpuLayout l;
    u64 off = 0;
    for (const StructField &f : s->fields) {
        GpuSlot g = gpu_slot(f.type, s->gpu);
        off = round_up(off, g.align);
        l.offsets.push_back(off);
        off += g.size;
        l.align = std::max(l.align, g.align);
    }
    if (s->gpu == 2) l.align = round_up(l.align, 16);
    l.size = round_up(off, l.align);
    return l;
}

u64 field_offset(const StructType *s, size_t index) {
    if (s->gpu) return gpu_layout(s).offsets[index];
    u64 off = 0;
    for (size_t i = 0; i < s->fields.size(); i++) {
        off = round_up(off, field_align(s, i));
        if (i == index) return off;
        off += type_size(s->fields[i].type);
    }
    return off;
}

bool comptime_only(const Type *t) {
    using namespace llvm;
    switch (t->kind) {
    case TK::meta: case TK::anyval: return true;
    case TK::array: return comptime_only(cast<ArrayType>(t)->elem);
    case TK::slice: return comptime_only(cast<SliceType>(t)->elem);
    case TK::pointer: return comptime_only(cast<PointerType>(t)->elem);
    case TK::optional: return comptime_only(cast<OptionalType>(t)->elem);
    case TK::struct_:
        for (const StructField &f : cast<StructType>(t)->fields)
            if (f.type->kind == TK::meta || f.type->kind == TK::anyval) return true;
        return false;
    default: return false;
    }
}

u64 type_align(const Type *t) {
    using namespace llvm;
    switch (t->kind) {
    case TK::bool_: return 1;
    case TK::int_: return int_align(cast<IntType>(t)->bits);
    case TK::float_: return cast<FloatType>(t)->bits / 8;
    case TK::pointer: case TK::slice: case TK::closure: case TK::interface_: return 8;
    case TK::array: return type_align(cast<ArrayType>(t)->elem);
    case TK::vector: { // 向量同 LLVM：对齐是大小往上取 2 的幂；矩阵按分量对齐（同 clang 的 matrix_type，放进结构体里和 C / GLSL 的布局一样）
        auto *v = cast<VectorType>(t);
        if (v->is_matrix()) return type_align(v->elem);
        u64 raw = type_size(v->elem) * v->len, a = 1;
        while (a < raw) a *= 2;
        return a;
    }
    case TK::enum_: return type_align(cast<EnumType>(t)->tag);
    case TK::error_set: return 2;
    case TK::struct_: {
        auto *s = cast<StructType>(t);
        if (s->backing) return type_align(s->backing);
        if (s->byte_packed) return 1;
        if (s->gpu) return gpu_layout(s).align;
        u64 al = std::max<u64>(1, s->align);
        for (size_t i = 0; i < s->fields.size(); i++) al = std::max(al, field_align(s, i));
        return al;
    }
    case TK::union_: {
        auto *u = cast<UnionType>(t);
        u64 al = type_align(u->tag);
        for (const UnionVariant &v : u->variants) al = std::max(al, type_align(v.payload));
        return al;
    }
    case TK::optional: {
        auto *o = cast<OptionalType>(t);
        return o->is_pointer() ? 8 : type_align(o->elem);
    }
    case TK::error_union: {
        auto *e = cast<ErrorUnionType>(t);
        return e->payload->kind == TK::void_ ? 2 : std::max<u64>(type_align(e->payload), 2);
    }
    default: return 1;
    }
}

bool is_string(const Type *t) {
    auto *s = llvm::dyn_cast<SliceType>(t);
    if (!s) return false;
    auto *e = llvm::dyn_cast<IntType>(s->elem);
    return e && e->bits == 8 && !e->is_signed;
}

TEST("类型：结构一样的类型是同一个对象，名字照 basalt 的写法") {
    TypeTable t;
    CHECK(t.builtin("u8") == t.u8_t());
    CHECK(t.builtin("u3") == t.int_t(3, false));
    CHECK(t.builtin("i1") == nullptr);
    CHECK(t.builtin("u65") == t.int_t(65, false));
    CHECK(t.builtin("u8388608") == t.int_t(8388608, false));
    CHECK(t.builtin("u8388609") == nullptr);
    CHECK(t.slice(t.u8_t(), true) == t.slice(t.builtin("u8"), true));
    CHECK(type_name(t.slice(t.u8_t(), true)) == "[]const u8");
    CHECK(type_name(t.pointer(t.array(t.builtin("i32"), 4), false)) == "*[4]i32");
    CHECK(is_string(t.slice(t.u8_t(), false)));
}

} // namespace bs
