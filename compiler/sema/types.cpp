#include "sema/types.h"

#include "test.h"

namespace bs {

TypeTable::TypeTable() = default;

IntType *TypeTable::int_t(u16 bits, bool is_signed, bool is_size) {
    auto &slot = ints_[{bits, is_signed, is_size}];
    if (!slot) slot = std::make_unique<IntType>(bits, is_signed, is_size);
    return slot.get();
}

PointerType *TypeTable::pointer(Type *elem, bool is_const, bool many) {
    auto &slot = pointers_[{elem, is_const, many}];
    if (!slot) slot = std::make_unique<PointerType>(elem, is_const, many);
    return slot.get();
}

SliceType *TypeTable::slice(Type *elem, bool is_const) {
    auto &slot = slices_[{elem, is_const}];
    if (!slot) slot = std::make_unique<SliceType>(elem, is_const);
    return slot.get();
}

ArrayType *TypeTable::array(Type *elem, u64 len) {
    auto &slot = arrays_[{elem, len}];
    if (!slot) slot = std::make_unique<ArrayType>(elem, len);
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

ClosureType *TypeTable::closure(FnType *sig) {
    auto &slot = closures_[sig];
    if (!slot) slot = std::make_unique<ClosureType>(sig);
    return slot.get();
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

Type *TypeTable::distinct(Type *base, std::string name, std::string display) {
    std::unique_ptr<Type> t;
    if (auto *i = llvm::dyn_cast<IntType>(base)) t = std::make_unique<IntType>(*i);
    else if (auto *f = llvm::dyn_cast<FloatType>(base)) t = std::make_unique<FloatType>(*f);
    else if (auto *p = llvm::dyn_cast<PointerType>(base)) t = std::make_unique<PointerType>(*p);
    else t = std::make_unique<Type>(*base); // bool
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
    if (name == "f32") return float_t(32);
    if (name == "f64") return float_t(64);
    if (name == "usize") return int_t(64, false, true);
    if (name == "isize") return int_t(64, true, true);
    // u1 … u64、i2 … i64 任意位宽，另有 u128 / i128
    if (name.size() >= 2 && (name[0] == 'u' || name[0] == 'i')) {
        unsigned bits = 0;
        if (name.drop_front().getAsInteger(10, bits) || name[1] == '0') return nullptr;
        bool is_signed = name[0] == 'i';
        if (bits == 128 || (bits >= (is_signed ? 2u : 1u) && bits <= 64)) return int_t((u16)bits, is_signed);
    }
    return nullptr;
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
    case TK::int_: {
        auto *i = llvm::cast<IntType>(t);
        if (i->is_size) return i->is_signed ? "isize" : "usize";
        return (i->is_signed ? "i" : "u") + std::to_string(i->bits);
    }
    case TK::float_: return "f" + std::to_string(llvm::cast<FloatType>(t)->bits);
    case TK::pointer: {
        auto *p = llvm::cast<PointerType>(t);
        return std::string(p->many ? "[*]" : "*") + (p->is_const ? "const " : "") + type_name(p->elem);
    }
    case TK::slice: {
        auto *s = llvm::cast<SliceType>(t);
        return std::string("[]") + (s->is_const ? "const " : "") + type_name(s->elem);
    }
    case TK::array: {
        auto *a = llvm::cast<ArrayType>(t);
        return "[" + std::to_string(a->len) + "]" + type_name(a->elem);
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
        return std::string(p->many ? "[*]" : "*") + (p->is_const ? "const " : "") + type_key(p->elem);
    }
    case TK::slice: return std::string("[]") + (llvm::cast<SliceType>(t)->is_const ? "const " : "") + type_key(llvm::cast<SliceType>(t)->elem);
    case TK::array: return "[" + std::to_string(llvm::cast<ArrayType>(t)->len) + "]" + type_key(llvm::cast<ArrayType>(t)->elem);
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
    CHECK(t.builtin("u65") == nullptr);
    CHECK(t.slice(t.u8_t(), true) == t.slice(t.builtin("u8"), true));
    CHECK(type_name(t.slice(t.u8_t(), true)) == "[]const u8");
    CHECK(type_name(t.pointer(t.array(t.builtin("i32"), 4), false)) == "*[4]i32");
    CHECK(is_string(t.slice(t.u8_t(), false)));
}

} // namespace bs
