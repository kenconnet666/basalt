// HIR → LLVM IR。照 clang -O0 的样子生成（局部变量都在入口块的栈槽里，SROA / mem2reg 收拾），规矩见 docs/llvm.md 第 7 节：
// alloca 都在入口块、不造聚合类型的值（结构体、数组按地址处理，切片是两个标量）、bool 和不整字节的整数在内存里扩成整字节、
// 序言不带调试位置；debug 档的检查（溢出、下标、切片、as 装不下、移位）是内联的分支，失败的那路调运行时的 panic（cold、noreturn）。
// basalt 之间的调用约定（compiler.md 第 4 节）：标量（含枚举、?*T）直接传；成对的（切片、标量的 ?T）拆成两个参数；
// 结构体、数组、联合、内存里的 ?T 传调用方拷贝的地址（readonly noalias captures(none)）；
// 返回值：标量直接返回，成对的返回两个值的结构体，放在内存里的写进调用方给的 sret。
// 联合是 { 标签, 载荷 }（union_type）；switch 是 LLVM 的 switch，穷尽过的默认分支是 unreachable（debug 档先 panic）。
#include "codegen/codegen.h"

#include <llvm/ADT/StringMap.h>
#include <llvm/Analysis/VectorUtils.h>
#include <llvm/AsmParser/Parser.h>
#include <llvm/IR/DIBuilder.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/InlineAsm.h>
#include <llvm/IR/Intrinsics.h>
#include <llvm/IR/IntrinsicsX86.h>
#include <llvm/TargetParser/X86TargetParser.h>
#include <llvm/IR/MDBuilder.h>
#include <llvm/ProfileData/InstrProf.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MD5.h>
#include <llvm/Support/ModRef.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/SourceMgr.h>
#include <llvm/Transforms/Utils/ModuleUtils.h>

#include <map>

namespace bs {

namespace {

using llvm::cast;
using llvm::dyn_cast;
using llvm::isa;
namespace I = llvm::Intrinsic;

// 值的类别：标量（一个 IR 值）、成对（两个：切片的指针 + 长度、标量 ?T 的值 + 有没有）、放在内存里的（结构体、数组、联合……）
enum class Cat : u8 { none, scalar, pair, aggregate };

// 一个值：标量是 a；成对的是 a、b；放在内存里的是 a = 地址
struct Val {
    llvm::Value *a = nullptr;
    llvm::Value *b = nullptr;
};

struct FnInfo {
    llvm::Function *fn = nullptr;
    bool sret = false;
    bool c = false;              // extern 的 C 函数：按 C 的调用约定（CLower）
    std::vector<unsigned> first; // 每个参数占的第一个 IR 参数
};

// hir::CPlan 在这个 LLVMContext 里排出的函数类型和 ABI 属性（同 spikes/cimport.h 的 lay_out）
struct CLower {
    llvm::FunctionType *fty = nullptr;
    llvm::AttributeList attrs;
    bool sret = false;
    llvm::Type *ret = nullptr;          // direct / extend 的返回值按什么类型
    std::vector<llvm::Type *> coerce;   // 每个参数的 coerce 类型（indirect / ignore 的为空）
    std::vector<unsigned> first, count; // 每个参数占的第一个 IR 参数、几个
};

class Emitter {
public:
    Emitter(const hir::Program &p, const Sources &sources, llvm::Module &m, const CodegenOptions &o, unsigned module)
        : P(p), sources_(sources), m_(m), ctx_(m.getContext()), b_(ctx_), dl_(m.getDataLayout()), o_(o), di_(m), k_(module) {}

    // Windows（CodeView）上：参数存在栈上的一格里、大小不是 1 / 2 / 4 / 8 字节时，调试信息里记成普通的局部变量。
    // 照 x64 MSVC 的调用约定这样的参数是按引用传的，照着它写的调试器（CLion 带的 LLDB 9、VS）看到“参数”就当那一格里放的是指针，
    // 多解一层引用、读出乱的值（切片的 ptr 读成了数组的内容，沙箱 CLion 里看到的）；basalt 之间调用是拆开按值传的，那一格里就是值本身。
    // 记成局部变量照样在变量窗口里、值对（新的 LLDB 本来就对）；真按指针传进来的（slot 就是参数本身）LLVM 记成引用类型，不用管
    bool codeview_by_ref_param(llvm::Value *slot) const {
#ifdef _WIN32
        auto *a = llvm::dyn_cast<llvm::AllocaInst>(slot);
        if (!a) return false;
        uint64_t size = dl_.getTypeAllocSize(a->getAllocatedType());
        return size != 1 && size != 2 && size != 4 && size != 8;
#else
        (void)slot;
        return false;
#endif
    }

    // 只定义模块 k_ 的函数和全局变量；用到的别的模块的在用到时声明成外部的（declare / global）
    void run() {
        if (o_.debug_info) {
            cu_ = di_.createCompileUnit(llvm::dwarf::DW_LANG_C11, file(P.modules[k_].file), "basalt", o_.release, "", 0);
#ifdef _WIN32
            m_.addModuleFlag(llvm::Module::Warning, "CodeView", 1);
#else
            m_.addModuleFlag(llvm::Module::Warning, "Dwarf Version", 5);
#endif
            m_.addModuleFlag(llvm::Module::Warning, "Debug Info Version", llvm::DEBUG_METADATA_VERSION);
        }
        m_.setUwtable(llvm::UWTableKind::Async);
        for (hir::Global *g : P.globals)
            if (g->module == k_) global(g);
        for (hir::Function *f : P.functions)
            if (f->module == k_ && f->body && !f->comptime_only && !f->body_pending) { // body_pending 还在：只在编译期求值时查过、跑的时候没人用
                define(f);
                if (f->is_export && f->c_plan) c_thunk(f, *f->c_plan, f->symbol, llvm::GlobalValue::ExternalLinkage);
            } else if (f->module == k_ && !f->versions.empty()) {
                dispatch(f);
            }
        if (o_.entry != Entry::program) {
            if (k_ == 0) test_main();
        } else if (P.main && P.main->module == k_) {
            main_wrapper();
        }
        emit_coverage_map(m_, cov_fns_, [&](u32 file) { return sources_.get(file).path; });
        if (k_ == 0 && o_.debug_info && !o_.release) debug_tables();
        if (o_.debug_info) di_.finalize();
        // 指令集标在每个函数上（同 clang 的 -march）：ThinLTO 的后端在 lld 里，它的 TargetMachine 是默认的 CPU，靠这个属性出 AVX2
        for (llvm::Function &f : m_)
            if (!f.isDeclaration() && !f.hasFnAttribute("target-cpu")) f.addFnAttr("target-cpu", target_cpu());
    }

private:
    // ------------------------------------------------------------ 类型

    Cat cat(const Type *t) const {
        switch (t->kind) {
        case TK::void_: case TK::noreturn: case TK::error: return Cat::none;
        case TK::slice: case TK::interface_: case TK::closure: return Cat::pair; // 接口值：（上下文, 函数表）；Fn：（函数, 上下文）
        case TK::optional: {
            auto *o = cast<OptionalType>(t);
            if (o->is_pointer()) return Cat::scalar; // 可以为空的指针
            return cat(o->elem) == Cat::scalar ? Cat::pair : Cat::aggregate;
        }
        case TK::error_union: {
            auto *u = cast<ErrorUnionType>(t);
            if (u->payload->kind == TK::void_) return Cat::scalar; // !void 就是错误编号
            return cat(u->payload) == Cat::scalar ? Cat::pair : Cat::aggregate;
        }
        case TK::struct_: return cast<StructType>(t)->backing ? Cat::scalar : Cat::aggregate; // packed struct：就是它底下的整数
        case TK::array: case TK::union_: return Cat::aggregate;
        default: return Cat::scalar;
        }
    }

    // 成对的值的一半：内存里的类型、值的类型（bool 在内存里是 i8、不整字节的整数扩到整字节）
    struct Part {
        llvm::Type *mem, *val;
        bool sext, is_bool;
    };
    Part part_of(const Type *t) {
        IntType *it = int_repr(t);
        return {mem_type(t), value_type(t), it && it->is_signed, t->kind == TK::bool_};
    }
    // 切片是（指针, 长度），标量的 ?T 是（值, 有没有），标量的 E!T 是（值, 错误编号）
    std::pair<Part, Part> pair_parts(const Type *t) {
        if (t->kind == TK::slice) return {{ptr_t(), ptr_t(), false, false}, {usize_t(), usize_t(), false, false}};
        if (t->kind == TK::interface_ || t->kind == TK::closure) return {{ptr_t(), ptr_t(), false, false}, {ptr_t(), ptr_t(), false, false}};
        if (auto *u = dyn_cast<ErrorUnionType>(t)) return {part_of(u->payload), {b_.getInt16Ty(), b_.getInt16Ty(), false, false}};
        return {part_of(cast<OptionalType>(t)->elem), {b_.getInt8Ty(), b_.getInt1Ty(), false, true}};
    }
    // 放在内存里的 E!T：{ T, 错误编号 }（成对的也是这个样子）
    llvm::StructType *eu_mem_t(const ErrorUnionType *u) { return llvm::StructType::get(ctx_, {mem_type(u->payload), b_.getInt16Ty()}); }
    llvm::StructType *pair_mem_t(const Type *t) {
        auto [a, b] = pair_parts(t);
        return llvm::StructType::get(ctx_, {a.mem, b.mem});
    }
    // 成对的值作为返回值：两个值放寄存器返回
    llvm::StructType *pair_val_t(const Type *t) {
        auto [a, b] = pair_parts(t);
        return llvm::StructType::get(ctx_, {a.val, b.val});
    }
    llvm::Value *load_part(llvm::Value *addr, const Part &p) {
        // 矩阵：内存里是 [N x T]、值是 <N x T>，布局一样，直接按向量读（?Mat4 这样的可选、错误联合里的）
        if (p.mem->isArrayTy() && p.val->isVectorTy()) return b_.CreateAlignedLoad(p.val, addr, dl_.getABITypeAlign(p.mem));
        auto *l = b_.CreateAlignedLoad(p.mem, addr, dl_.getABITypeAlign(p.mem));
        if (p.mem == p.val) return l;
        if (p.is_bool) l->setMetadata(llvm::LLVMContext::MD_range, llvm::MDBuilder(ctx_).createRange(llvm::APInt(8, 0), llvm::APInt(8, 2)));
        return b_.CreateTrunc(l, p.val);
    }
    void store_part(llvm::Value *addr, const Part &p, llvm::Value *x) {
        if (p.mem->isArrayTy() && x->getType()->isVectorTy()) { // 矩阵：按向量写进数组的地方（布局一样）
            b_.CreateAlignedStore(x, addr, dl_.getABITypeAlign(p.mem));
            return;
        }
        if (x->getType() != p.mem) x = p.sext ? b_.CreateSExt(x, p.mem) : b_.CreateZExt(x, p.mem);
        b_.CreateAlignedStore(x, addr, dl_.getABITypeAlign(p.mem));
    }
    // 放在内存里的 ?T 的类型：{ T, 有没有 }（成对的也是这个样子）
    llvm::StructType *opt_mem_t(const OptionalType *o) { return llvm::StructType::get(ctx_, {mem_type(o->elem), b_.getInt8Ty()}); }

    llvm::Type *ptr_t() { return b_.getPtrTy(); }
    llvm::Type *usize_t() { return b_.getInt64Ty(); }
    // 和 like 一样的形状：like 是向量时分量换成 scalar，不是就是 scalar（向量的检查、转换用）
    static llvm::Type *same_shape(llvm::Type *like, llvm::Type *scalar) {
        if (auto *v = dyn_cast<llvm::FixedVectorType>(like)) return llvm::FixedVectorType::get(scalar, v->getNumElements());
        return scalar;
    }
    llvm::StructType *slice_t() {
        if (!slice_ty_) slice_ty_ = llvm::StructType::get(ctx_, {ptr_t(), usize_t()});
        return slice_ty_;
    }

    // 值的类型（标量）：iN、i1、float、ptr
    llvm::Type *value_type(const Type *t) {
        switch (t->kind) {
        case TK::bool_: return b_.getInt1Ty();
        case TK::int_: case TK::enum_: return b_.getIntNTy(int_repr(t)->bits);
        case TK::float_: return cast<FloatType>(t)->bits == 32 ? b_.getFloatTy() : b_.getDoubleTy();
        case TK::pointer: return ptr_t();
        case TK::optional: if (cast<OptionalType>(t)->is_pointer()) return ptr_t(); return mem_type(t);
        case TK::struct_: if (IntType *bt = cast<StructType>(t)->backing) return value_type(bt); return mem_type(t);
        case TK::vector: return llvm::FixedVectorType::get(value_type(cast<VectorType>(t)->elem), cast<VectorType>(t)->len); // 矩阵也是 <R*C x T>
        default: return mem_type(t);
        }
    }

    // 内存里的类型：bool 是 i8，u3 这种扩成整字节（同 clang 的 _BitInt）
    llvm::Type *mem_type(const Type *t) {
        switch (t->kind) {
        case TK::bool_: return b_.getInt8Ty();
        case TK::int_: case TK::enum_: {
            unsigned bits = int_repr(t)->bits;
            return b_.getIntNTy((bits + 7) / 8 * 8);
        }
        case TK::float_: case TK::pointer: return value_type(t);
        case TK::slice: return slice_t();
        case TK::interface_: case TK::closure: return pair_mem_t(t);
        case TK::array: {
            auto *a = cast<ArrayType>(t);
            return llvm::ArrayType::get(mem_type(a->elem), a->len);
        }
        case TK::vector: { // 向量是 <N x T>（bool 在内存里是 <N x i8>）；矩阵在内存里是按列主序的数组（同 clang 的 matrix_type）
            auto *v = cast<VectorType>(t);
            if (v->is_matrix()) return llvm::ArrayType::get(mem_type(v->elem), v->len);
            return llvm::FixedVectorType::get(mem_type(v->elem), v->len);
        }
        case TK::struct_: if (IntType *bt = cast<StructType>(t)->backing) return mem_type(bt); return struct_type(cast<StructType>(t));
        case TK::union_: return union_type(cast<UnionType>(t));
        case TK::optional: {
            auto *o = cast<OptionalType>(t);
            if (o->is_pointer()) return ptr_t();
            return opt_mem_t(o);
        }
        case TK::error_set: return b_.getInt16Ty();
        case TK::error_union: {
            auto *u = cast<ErrorUnionType>(t);
            if (u->payload->kind == TK::void_) return b_.getInt16Ty();
            return eu_mem_t(u);
        }
        default: return b_.getInt8Ty();
        }
    }

    // 联合：{ 标签, 载荷 }。载荷放对齐要求最高的那个变体的类型（一样高的取大的），再补到最大的载荷那么大（同 clang 放 C 的 union）；
    // 读写载荷都是在第 1 个字段的地址上按变体自己的类型读写
    llvm::StructType *union_type(const UnionType *ut) {
        auto it = unions_.find(ut);
        if (it != unions_.end()) return it->second;
        llvm::StructType *s = llvm::StructType::create(ctx_, ut->name);
        unions_[ut] = s;
        llvm::Type *best = nullptr;
        uint64_t max_size = 0;
        for (const UnionVariant &v : ut->variants) {
            if (v.payload->kind == TK::void_ || v.payload->kind == TK::error) continue;
            llvm::Type *pt = mem_type(v.payload);
            uint64_t sz = dl_.getTypeAllocSize(pt);
            max_size = std::max(max_size, sz);
            if (!best || dl_.getABITypeAlign(pt) > dl_.getABITypeAlign(best) ||
                (dl_.getABITypeAlign(pt) == dl_.getABITypeAlign(best) && sz > dl_.getTypeAllocSize(best)))
                best = pt;
        }
        std::vector<llvm::Type *> body = {mem_type(ut->tag)};
        if (best) {
            body.push_back(best);
            if (uint64_t extra = max_size - dl_.getTypeAllocSize(best)) body.push_back(llvm::ArrayType::get(b_.getInt8Ty(), extra));
        }
        s->setBody(body);
        return s;
    }

    static bool contains_union(const Type *t) {
        if (isa<UnionType>(t)) return true;
        if (auto *a = dyn_cast<ArrayType>(t)) return contains_union(a->elem);
        if (auto *o = dyn_cast<OptionalType>(t)) return contains_union(o->elem);
        if (auto *s = dyn_cast<StructType>(t))
            for (const StructField &f : s->fields)
                if (contains_union(f.type)) return true;
        return false;
    }

    // @align：在要对齐的字段前面（类型上的写在最前面）放一个零长的 [0 x <n x i8>]——大小是 0、对齐是 n（LLVM 默认按大小对齐向量），
    // LLVM 自己的布局（字段的偏移、整体的对齐和大小、放进 ?T / 数组 / 联合里）就和 types.cpp 算的一样；字段在 IR 里的下标跟着挪（field_slot）
    llvm::StructType *struct_type(const StructType *st) {
        auto it = structs_.find(st);
        if (it != structs_.end()) return it->second;
        llvm::StructType *s = llvm::StructType::create(ctx_, st->name);
        structs_[st] = s;
        auto aligner = [&](u32 n) { return llvm::ArrayType::get(llvm::FixedVectorType::get(b_.getInt8Ty(), n), 0); };
        std::vector<llvm::Type *> fields;
        std::vector<unsigned> slots;
        if (st->gpu) { // @layout(.std430 / .std140)：在算好的偏移上放字段，前面补字节；三个分量的向量按 [3 x T] 放（只占 12 字节，后面的字段能接上）
            GpuLayout lay = gpu_layout(st);
            if (lay.align > 1) fields.push_back(aligner((u32)lay.align));
            u64 at = 0;
            for (size_t i = 0; i < st->fields.size(); i++) {
                if (lay.offsets[i] > at) fields.push_back(llvm::ArrayType::get(b_.getInt8Ty(), lay.offsets[i] - at));
                slots.push_back((unsigned)fields.size());
                fields.push_back(gpu_storage(st->fields[i].type, st->gpu));
                at = lay.offsets[i] + dl_.getTypeAllocSize(fields.back());
            }
            if (lay.size > at) fields.push_back(llvm::ArrayType::get(b_.getInt8Ty(), lay.size - at));
            slots_[st] = std::move(slots);
            s->setBody(fields);
            return s;
        }
        if (st->align > 1) fields.push_back(aligner(st->align));
        for (const StructField &f : st->fields) {
            if (f.align > 1) fields.push_back(aligner(f.align));
            slots.push_back((unsigned)fields.size());
            // void 的字段不占地方（按编译档选成 void 的字段：std.core.sync 的锁 release 档里的持有者）
            fields.push_back(f.type->kind == TK::void_ ? llvm::StructType::get(ctx_) : mem_type(f.type));
        }
        if (fields.size() != st->fields.size()) slots_[st] = std::move(slots);
        s->setBody(fields, st->byte_packed); // @layout(.packed)：按字节紧排（对齐是 1）
        return s;
    }
    // GPU 布局的结构体里字段的存放类型：三个分量的向量是 [3 x T]（<3 x T> 按 16 字节占地方）；按 <3 x T> 读写只碰 12 字节。
    // 标量块布局（rule 3）里向量、矩阵只按分量对齐：都按分量的数组放（<4 x float> 的 16 字节对齐会让 LLVM 在前面补空）
    llvm::Type *gpu_storage(const Type *t, u8 rule) {
        if (auto *v = dyn_cast<VectorType>(t)) {
            if (rule == 3) return llvm::ArrayType::get(mem_type(v->elem), dl_.getTypeStoreSize(mem_type(t)) / dl_.getTypeStoreSize(mem_type(v->elem)));
            if (!v->is_matrix() && v->len == 3) return llvm::ArrayType::get(mem_type(v->elem), 3);
        }
        return mem_type(t);
    }
    // 第 i 个字段在 IR 的结构体里是第几个元素（有 @align 的前面多了对齐用的元素）
    unsigned field_slot(const StructType *st, size_t i) {
        struct_type(st);
        auto it = slots_.find(st);
        return it == slots_.end() ? (unsigned)i : it->second[i];
    }

    uint64_t size_of(const Type *t) { return dl_.getTypeAllocSize(mem_type(t)); }
    llvm::Align align_of(const Type *t) { return dl_.getABITypeAlign(mem_type(t)); }

    // ------------------------------------------------------------ 调试信息

    llvm::DIFile *file(u32 id) {
        auto it = files_.find(id);
        if (it != files_.end()) return it->second;
        std::string path = id ? sources_.get(id).path : "<builtin>";
        llvm::SmallString<256> dir;
        llvm::sys::fs::current_path(dir);
        llvm::DIFile *f = di_.createFile(path, dir);
        files_[id] = f;
        return f;
    }

    unsigned line(Span s) const { return s.file ? sources_.get(s.file).line_of(s.begin) : 0; }
    unsigned col(Span s) const { return s.file ? sources_.get(s.file).col_of(s.begin) : 0; }

    // 位置不在这一层（函数本身或者贴进来的 inline fn）的文件里时，是调用方的代码（实参、fmt.Interp 的洞）：
    // 记在内联栈里同一个文件的那一层，不然调用栈里出事的是内联的 print、不是写这行的函数（同一个文件的分不出来，记在当前层）
    void at(Span s) {
        if (!o_.debug_info || !scope_ || !s.file) return;
        llvm::DIScope *sc = scope_;
        llvm::DILocation *ia = inlined_at_;
        if (s.file != ctx_file_)
            for (auto it = inline_stack_.rbegin(); it != inline_stack_.rend(); ++it)
                if (it->file == s.file) {
                    sc = it->scope;
                    ia = it->inlined_at;
                    break;
                }
        b_.SetCurrentDebugLocation(llvm::DILocation::get(ctx_, line(s), col(s), scope_for(sc, s.file), ia));
    }

    // 位置所在的文件和作用域的不一样时（内联进来的代码里的实参、贴回来的块）套一层 DILexicalBlockFile：
    // 不然行号记在作用域的文件上，是错的
    llvm::DIScope *scope_for(u32 file_id) { return scope_for(scope_, file_id); }
    llvm::DIScope *scope_for(llvm::DIScope *sc, u32 file_id) {
        llvm::DIFile *f = file(file_id);
        if (sc->getFile() == f) return sc;
        auto *local = dyn_cast<llvm::DILocalScope>(sc);
        if (!local) return sc;
        llvm::DILexicalBlockFile *&bf = file_scopes_[{sc, file_id}];
        if (!bf) bf = di_.createLexicalBlockFile(local, f);
        return bf;
    }

    // 贴进来的 inline fn 在调试信息里的函数（不对应哪个生成的函数，只给内联的位置当作用域）
    llvm::DISubprogram *inline_subprogram(const hir::Function *fn) {
        llvm::DISubprogram *&sp = inline_sps_[fn];
        if (sp) return sp;
        llvm::DIFile *df = file(fn->span.file);
        auto *sty = di_.createSubroutineType(di_.getOrCreateTypeArray({}));
        sp = di_.createFunction(df, fn->display, "", df, line(fn->span), sty, line(fn->span), llvm::DINode::FlagPrototyped,
                                llvm::DISubprogram::SPFlagDefinition | llvm::DISubprogram::SPFlagLocalToUnit);
        return sp;
    }

    llvm::DIType *di_type(const Type *t) {
        auto it = di_types_.find(t);
        if (it != di_types_.end()) return it->second;
        llvm::DIType *d = nullptr;
        switch (t->kind) {
        case TK::bool_: d = di_.createBasicType("bool", 8, llvm::dwarf::DW_ATE_boolean); break;
        case TK::int_: {
            auto *i = cast<IntType>(t);
            d = di_.createBasicType(type_name(t), mem_type(t)->getIntegerBitWidth(), i->is_signed ? llvm::dwarf::DW_ATE_signed : llvm::dwarf::DW_ATE_unsigned);
            break;
        }
        case TK::error_set: {
            // 枚举类型：成员是 error.名字 = 全程序的编号（anyerror 列出程序里所有的错误），调试器不用格式化器就显示名字；
            // E!T 的 err 也是它。E!void 还是编号（没出错的 0 不是哪个错误，交给格式化器）
            auto *es = cast<ErrorSetType>(t);
            std::vector<llvm::Metadata *> els;
            auto add = [&](StringRef n) {
                if (u16 c = P.error_code(n)) els.push_back(di_.createEnumerator(("error." + n).str(), llvm::APSInt(llvm::APInt(16, c), true)));
            };
            if (es->any)
                for (size_t i = 1; i < P.error_names.size(); i++) add(P.error_names[i]);
            else
                for (const std::string &n : es->names) add(n);
            llvm::DIFile *f = file(0);
            d = di_.createEnumerationType(f, type_name(t), f, 0, 16, 16, di_.getOrCreateArray(els), di_.createBasicType("u16", 16, llvm::dwarf::DW_ATE_unsigned));
            break;
        }
        case TK::error_union: {
            auto *u = cast<ErrorUnionType>(t);
            if (u->payload->kind == TK::void_) {
                d = di_.createBasicType(type_name(t), 16, llvm::dwarf::DW_ATE_unsigned);
                break;
            }
            llvm::DIFile *f = file(0);
            const llvm::StructLayout *lay = dl_.getStructLayout(eu_mem_t(u));
            llvm::Metadata *els[] = {
                di_.createMemberType(f, "value", f, 0, size_of(u->payload) * 8, align_of(u->payload).value() * 8, 0, llvm::DINode::FlagZero, di_type(u->payload)),
                di_.createMemberType(f, "err", f, 0, 16, 16, lay->getElementOffsetInBits(1), llvm::DINode::FlagZero, di_type(u->set))};
            d = di_.createStructType(f, type_name(t), f, 0, size_of(t) * 8, align_of(t).value() * 8, llvm::DINode::FlagZero, nullptr, di_.getOrCreateArray(els));
            break;
        }
        case TK::optional: {
            auto *ot = cast<OptionalType>(t);
            if (ot->is_pointer()) {
                // 调试器按类型名认不出可以为空的指针（CodeView 的指针类型不带名字；lldb 也不按名字给指针类型挂格式化器，
                // 空的显示 0x0）：两个平台都包一层叫 ?*T 的结构体、里面一个 ptr（同样 8 字节），格式化器按名字认；
                // lldb 的表达式里要写 p.ptr（自己定的：显示比表达式常用）
                llvm::DIType *pt = di_.createPointerType(di_type(cast<PointerType>(ot->elem)->elem), 64);
                llvm::DIFile *f = file(0);
                llvm::Metadata *els[] = {di_.createMemberType(f, "ptr", f, 0, 64, 64, 0, llvm::DINode::FlagZero, pt)};
                d = di_.createStructType(f, type_name(t), f, 0, 64, 64, llvm::DINode::FlagZero, nullptr, di_.getOrCreateArray(els));
                break;
            }
            llvm::DIFile *f = file(0);
            const llvm::StructLayout *lay = dl_.getStructLayout(opt_mem_t(ot));
            llvm::Metadata *els[] = {
                di_.createMemberType(f, "value", f, 0, size_of(ot->elem) * 8, align_of(ot->elem).value() * 8, 0, llvm::DINode::FlagZero, di_type(ot->elem)),
                di_.createMemberType(f, "has", f, 0, 8, 8, lay->getElementOffsetInBits(1), llvm::DINode::FlagZero, di_.createBasicType("bool", 8, llvm::dwarf::DW_ATE_boolean))};
            d = di_.createStructType(f, type_name(t), f, 0, size_of(t) * 8, align_of(t).value() * 8, llvm::DINode::FlagZero, nullptr, di_.getOrCreateArray(els));
            break;
        }
        case TK::enum_: {
            auto *et = cast<EnumType>(t);
            llvm::DIFile *f = file(et->span.file);
            std::vector<llvm::Metadata *> els;
            for (const EnumMember &m : et->members) els.push_back(di_.createEnumerator(m.name, llvm::APSInt(m.value, !et->tag->is_signed)));
            d = di_.createEnumerationType(f, et->name, f, line(et->span), size_of(t) * 8, align_of(t).value() * 8, di_.getOrCreateArray(els), di_type(et->tag));
            break;
        }
        case TK::union_: {
            // { tag: 标签枚举, payload: 各个变体的 union }（CodeView 没有 DWARF 的 variant part，两个平台都用普通的 union）
            auto *ut = cast<UnionType>(t);
            llvm::DIFile *f = file(ut->span.file);
            llvm::DICompositeType *fwd = di_.createReplaceableCompositeType(llvm::dwarf::DW_TAG_structure_type, ut->name, f, f, line(ut->span));
            di_types_[t] = fwd;
            llvm::StructType *lt = union_type(ut);
            const llvm::StructLayout *lay = dl_.getStructLayout(lt);
            std::vector<llvm::Metadata *> vars;
            uint64_t payload_bits = 0, payload_align = 8;
            for (const UnionVariant &v : ut->variants) {
                if (v.payload->kind == TK::void_ || v.payload->kind == TK::error) continue;
                payload_bits = std::max(payload_bits, size_of(v.payload) * 8);
                payload_align = std::max<uint64_t>(payload_align, align_of(v.payload).value() * 8);
                vars.push_back(di_.createMemberType(f, v.name, file(v.span.file), line(v.span), size_of(v.payload) * 8, align_of(v.payload).value() * 8, 0,
                                                    llvm::DINode::FlagZero, di_type(v.payload)));
            }
            std::vector<llvm::Metadata *> els = {di_.createMemberType(f, "tag", f, line(ut->span), size_of(ut->tag) * 8, align_of(ut->tag).value() * 8, 0,
                                                                      llvm::DINode::FlagZero, di_type(ut->tag))};
            if (!vars.empty()) {
                llvm::DICompositeType *pu = di_.createUnionType(f, ut->name + ".payload", f, line(ut->span), payload_bits, (uint32_t)payload_align,
                                                                 llvm::DINode::FlagZero, di_.getOrCreateArray(vars));
                els.push_back(di_.createMemberType(f, "payload", f, line(ut->span), payload_bits, (uint32_t)payload_align, lay->getElementOffsetInBits(1),
                                                   llvm::DINode::FlagZero, pu));
            }
            d = di_.createStructType(f, ut->name, f, line(ut->span), size_of(t) * 8, align_of(t).value() * 8, llvm::DINode::FlagZero, nullptr,
                                     di_.getOrCreateArray(els));
            di_.replaceTemporary(llvm::TempDIType(fwd), d);
            break;
        }
        case TK::float_: d = di_.createBasicType(type_name(t), cast<FloatType>(t)->bits, llvm::dwarf::DW_ATE_float); break;
        case TK::pointer: d = di_.createPointerType(di_type(cast<PointerType>(t)->elem), 64, 0, std::nullopt, type_name(t)); break;
        case TK::interface_: case TK::closure: {
            llvm::DIFile *f = file(0);
            llvm::DIType *p = di_.createPointerType(nullptr, 64);
            bool iface = t->kind == TK::interface_;
            llvm::Metadata *els[] = {di_.createMemberType(f, iface ? "ctx" : "fn", f, 0, 64, 64, 0, llvm::DINode::FlagZero, p),
                                     di_.createMemberType(f, iface ? "vtable" : "ctx", f, 0, 64, 64, 64, llvm::DINode::FlagZero, p)};
            d = di_.createStructType(f, type_name(t), f, 0, 128, 64, llvm::DINode::FlagZero, nullptr, di_.getOrCreateArray(els));
            break;
        }
        case TK::slice: {
            auto *s = cast<SliceType>(t);
            llvm::DIFile *f = file(0);
            llvm::DIType *p = di_.createPointerType(di_type(s->elem), 64);
            llvm::Metadata *els[] = {di_.createMemberType(f, "ptr", f, 0, 64, 64, 0, llvm::DINode::FlagZero, p),
                                     di_.createMemberType(f, "len", f, 0, 64, 64, 64, llvm::DINode::FlagZero, usize_di())};
            d = di_.createStructType(f, type_name(t), f, 0, 128, 64, llvm::DINode::FlagZero, nullptr, di_.getOrCreateArray(els));
            break;
        }
        case TK::array: {
            auto *a = cast<ArrayType>(t);
            llvm::Metadata *sub[] = {di_.getOrCreateSubrange(0, (int64_t)a->len)};
            d = di_.createArrayType(size_of(t) * 8, align_of(t).value() * 8, di_type(a->elem), di_.getOrCreateArray(sub));
            break;
        }
        case TK::vector: {
            auto *v = cast<VectorType>(t);
            if (v->is_matrix()) { // 按列：调试器里是 [C][R] 的数组（m[c][r] 是第 r 行第 c 列）
                llvm::Metadata *sub[] = {di_.getOrCreateSubrange(0, (int64_t)v->cols()), di_.getOrCreateSubrange(0, (int64_t)v->rows)};
                d = di_.createArrayType(size_of(t) * 8, align_of(t).value() * 8, di_type(v->elem), di_.getOrCreateArray(sub));
            } else {
                llvm::Metadata *sub[] = {di_.getOrCreateSubrange(0, (int64_t)v->len)};
                d = di_.createVectorType(size_of(t) * 8, (uint32_t)(align_of(t).value() * 8), di_type(v->elem), di_.getOrCreateArray(sub));
            }
            break;
        }
        case TK::struct_: {
            auto *st = cast<StructType>(t);
            llvm::DIFile *f = file(st->span.file);
            if (st->backing) { // packed struct：位域（同 C 的位域记录，调试器里按字段看）
                std::vector<llvm::Metadata *> els;
                for (size_t i = 0; i < st->fields.size(); i++) {
                    const StructField &fd = st->fields[i];
                    uint64_t n = fd.type->kind == TK::bool_ ? 1 : isa<IntType>(fd.type) ? cast<IntType>(fd.type)->bits : size_of(fd.type) * 8;
                    if (auto *et = dyn_cast<EnumType>(fd.type)) n = et->tag->bits;
                    if (auto *ps = dyn_cast<StructType>(fd.type); ps && ps->backing) n = ps->backing->bits;
                    els.push_back(di_.createBitFieldMemberType(f, fd.name, file(fd.span.file), line(fd.span), n, st->bit_offset[i], 0, llvm::DINode::FlagZero, di_type(fd.type)));
                }
                d = di_.createStructType(f, st->name, f, line(st->span), size_of(t) * 8, align_of(t).value() * 8, llvm::DINode::FlagZero, nullptr,
                                         di_.getOrCreateArray(els));
                break;
            }
            // 先放一个占位（字段可能经指针指回自己），字段排好再换掉
            llvm::DICompositeType *fwd = di_.createReplaceableCompositeType(llvm::dwarf::DW_TAG_structure_type, st->name, f, f, line(st->span));
            di_types_[t] = fwd;
            const llvm::StructLayout *lay = dl_.getStructLayout(struct_type(st));
            std::vector<llvm::Metadata *> els;
            for (size_t i = 0; i < st->fields.size(); i++) {
                const StructField &fd = st->fields[i];
                els.push_back(di_.createMemberType(f, fd.name, file(fd.span.file), line(fd.span), size_of(fd.type) * 8, align_of(fd.type).value() * 8,
                                                   lay->getElementOffsetInBits(field_slot(st, i)), llvm::DINode::FlagZero, di_type(fd.type)));
            }
            d = di_.createStructType(f, st->name, f, line(st->span), size_of(t) * 8, align_of(t).value() * 8, llvm::DINode::FlagZero, nullptr,
                                     di_.getOrCreateArray(els));
            di_.replaceTemporary(llvm::TempDIType(fwd), d);
            break;
        }
        default: d = di_.createUnspecifiedType(type_name(t)); break;
        }
        di_types_[t] = d;
        return d;
    }
    llvm::DIType *usize_di() {
        if (!usize_di_) usize_di_ = di_.createBasicType("usize", 64, llvm::dwarf::DW_ATE_unsigned);
        return usize_di_;
    }

    // ------------------------------------------------------------ 全局变量、常量

    llvm::GlobalVariable *global(hir::Global *g) {
        auto it = globals_.find(g);
        if (it != globals_.end()) return it->second;
        llvm::Type *t = mem_type(g->type);
        if (g->module != k_ || g->is_extern) {
            // 别的模块的、C 里定义的：只声明
            auto *gv = new llvm::GlobalVariable(m_, t, !g->is_mut, llvm::GlobalValue::ExternalLinkage, nullptr, g->symbol);
            gv->setAlignment(std::max(align_of(g->type), llvm::Align(std::max(1u, g->align))));
            if (g->is_threadlocal) gv->setThreadLocal(true);
            globals_[g] = gv;
            return gv;
        }
        llvm::Constant *init = g->init ? laid_out(g->init, g->type) : llvm::Constant::getNullValue(t);
        auto linkage = g->used_outside || o_.hot ? llvm::GlobalValue::ExternalLinkage : llvm::GlobalValue::InternalLinkage;
        auto *gv = new llvm::GlobalVariable(m_, init->getType(), !g->is_mut, linkage, init, g->symbol); // 含联合的初值是 packed 的结构体，布局一样
        gv->setAlignment(std::max(align_of(g->type), llvm::Align(std::max(1u, g->align)))); // @align(64)
        if (!g->section.empty()) gv->setSection(g->section);
        if (g->is_threadlocal) gv->setThreadLocal(true);
        if (o_.debug_info) {
            auto *ge = di_.createGlobalVariableExpression(cu_, g->symbol, g->symbol, file(g->span.file), line(g->span), di_type(g->type),
                                                          !g->used_outside);
            gv->addDebugInfo(ge);
        }
        globals_[g] = gv;
        return gv;
    }

    // 含联合的常量：变体的载荷类型各不一样，没法用联合的 LLVM 类型造常量，就按 DataLayout 的偏移拼成 packed 的结构体
    // （大小和每个字节的位置都和类型一样；全局变量的对齐另外设）
    llvm::Constant *laid_out(const hir::Expr *e, const Type *t) {
        if (!contains_union(t) || isa<hir::Undef>(e)) return constant(e, t);
        std::vector<llvm::Constant *> parts;
        uint64_t at = 0;
        auto put = [&](uint64_t off, llvm::Constant *c) {
            if (off > at) parts.push_back(llvm::ConstantAggregateZero::get(llvm::ArrayType::get(b_.getInt8Ty(), off - at)));
            parts.push_back(c);
            at = off + dl_.getTypeStoreSize(c->getType());
        };
        if (auto *ut = dyn_cast<UnionType>(t)) {
            auto *ui = cast<hir::UnionInit>(e);
            put(0, mem_int(ut->tag, ut->tag->members[ui->variant].value));
            if (ui->payload) put(dl_.getStructLayout(union_type(ut))->getElementOffset(1), laid_out(ui->payload, ut->variants[ui->variant].payload));
        } else if (auto *ot = dyn_cast<OptionalType>(t)) {
            const llvm::StructLayout *lay = dl_.getStructLayout(opt_mem_t(ot));
            if (auto *w = dyn_cast<hir::OptWrap>(e)) {
                put(0, laid_out(w->value, ot->elem));
                put(lay->getElementOffset(1), b_.getInt8(1));
            }
        } else if (auto *st = dyn_cast<StructType>(t)) {
            auto *si = cast<hir::StructInit>(e);
            const llvm::StructLayout *lay = dl_.getStructLayout(struct_type(st));
            for (size_t i = 0; i < si->fields.size(); i++) put(lay->getElementOffset(field_slot(st, i)), laid_out(si->fields[i], st->fields[i].type));
        } else {
            auto *at_ = cast<ArrayType>(t);
            auto *ai = cast<hir::ArrayInit>(e);
            for (size_t i = 0; i < ai->elems.size(); i++) put(i * size_of(at_->elem), laid_out(ai->elems[i], at_->elem));
        }
        if (size_of(t) > at) parts.push_back(llvm::ConstantAggregateZero::get(llvm::ArrayType::get(b_.getInt8Ty(), size_of(t) - at)));
        return llvm::ConstantStruct::getAnon(ctx_, parts, true);
    }

    // 常量的整数表示：整数、枚举的标签、packed struct 底下的整数
    static IntType *const_repr(const Type *t) {
        if (auto *s = dyn_cast<StructType>(t); s && s->backing) return s->backing;
        return int_repr(t);
    }
    // 整数 / 枚举的常量在内存里的样子（扩到整字节）
    llvm::Constant *mem_int(const Type *t, llvm::APInt v) {
        IntType *it = const_repr(t);
        unsigned mem = mem_type(t)->getIntegerBitWidth();
        v = v.zextOrTrunc(it->bits);
        return b_.getInt(it->is_signed ? v.sext(mem) : v.zext(mem));
    }

    // 编译期算出来的切片的元素：一个私有的常量全局（同一个节点只生成一份）
    llvm::Constant *const_array(const hir::ConstSlice *cs) {
        auto [it, fresh] = const_arrays_.try_emplace(cs, nullptr);
        if (!fresh) return it->second;
        const Type *at = cs->array->type;
        auto *g = new llvm::GlobalVariable(m_, mem_type(at), true, llvm::GlobalValue::PrivateLinkage, constant(cs->array, at), "slice");
        g->setAlignment(align_of(at));
        g->setUnnamedAddr(llvm::GlobalValue::UnnamedAddr::Global);
        return it->second = g;
    }

    // 编译期常量 → 内存里的样子（全局变量的初值；含联合的走 laid_out）
    llvm::Constant *constant(const hir::Expr *e, const Type *t) {
        switch (e->kind) {
        case hir::EK::int_const: return mem_int(t, cast<hir::IntConst>(e)->value);
        case hir::EK::union_init: return laid_out(e, t);
        case hir::EK::opt_none: return llvm::Constant::getNullValue(mem_type(t));
        case hir::EK::error_const: return b_.getInt16(P.error_code(cast<hir::ErrorConst>(e)->name));
        case hir::EK::opt_wrap: {
            auto *ot = cast<OptionalType>(t);
            llvm::Constant *inner = constant(cast<hir::OptWrap>(e)->value, ot->elem);
            if (ot->is_pointer()) return inner;
            return llvm::ConstantStruct::get(opt_mem_t(ot), {inner, b_.getInt8(1)});
        }
        case hir::EK::float_const: return llvm::ConstantFP::get(mem_type(t), cast<hir::FloatConst>(e)->value);
        case hir::EK::bool_const: return b_.getInt8(cast<hir::BoolConst>(e)->value);
        case hir::EK::str_const: {
            const std::string &s = cast<hir::StrConst>(e)->value;
            return llvm::ConstantStruct::get(slice_t(), {string_global(s), b_.getInt64(s.size())});
        }
        case hir::EK::const_slice: {
            auto *cs = cast<hir::ConstSlice>(e);
            return llvm::ConstantStruct::get(slice_t(), {const_array(cs), b_.getInt64(cast<ArrayType>(cs->array->type)->len)});
        }
        case hir::EK::undef: return llvm::Constant::getNullValue(mem_type(t));
        case hir::EK::fn_ref: { // 全局的 *fn：函数（或者按 C 约定的转接函数）的地址
            auto *r = cast<hir::FnRef>(e);
            auto *pt = dyn_cast<PointerType>(r->type);
            if (auto *o = dyn_cast<OptionalType>(r->type)) pt = dyn_cast<PointerType>(o->elem);
            if (pt && isa<FnType>(pt->elem)) return llvm::cast<llvm::Constant>(c_fn_ptr(r->fn, cast<FnType>(pt->elem)));
            return declare(r->fn).fn;
        }
        case hir::EK::cast: {
            auto *c = cast<hir::Cast>(e);
            if (auto *s = dyn_cast<hir::StrConst>(c->value); s && c->cast == hir::CastKind::slice_ptr) return string_global(s->value); // "…" 当 [*:0]const u8：字面量的地址
            return constant(c->value, t);
        }
        case hir::EK::struct_init: {
            auto *si = cast<hir::StructInit>(e);
            auto *st = cast<StructType>(t);
            std::vector<llvm::Constant *> fields;
            llvm::StructType *lt = struct_type(st);
            std::vector<llvm::Constant *> elems(lt->getNumElements(), nullptr);
            for (size_t i = 0; i < si->fields.size(); i++) {
                unsigned slot = field_slot(st, i);
                llvm::Constant *c = constant(si->fields[i], st->fields[i].type);
                if (auto *at = dyn_cast<llvm::ArrayType>(lt->getElementType(slot)); at && isa<llvm::FixedVectorType>(c->getType())) {
                    std::vector<llvm::Constant *> lanes; // GPU 布局里按 [3 x T] 放的向量
                    for (unsigned k = 0; k < at->getNumElements(); k++) lanes.push_back(c->getAggregateElement(k));
                    c = llvm::ConstantArray::get(at, lanes);
                }
                elems[slot] = c;
            }
            for (unsigned j = 0; j < elems.size(); j++)
                if (!elems[j]) elems[j] = llvm::Constant::getNullValue(lt->getElementType(j)); // @align 的对齐元素、GPU 布局补的字节
            return llvm::ConstantStruct::get(lt, elems);
        }
        case hir::EK::array_init: {
            auto *ai = cast<hir::ArrayInit>(e);
            const Type *et = isa<VectorType>(t) ? cast<VectorType>(t)->elem : cast<ArrayType>(t)->elem;
            std::vector<llvm::Constant *> elems;
            for (auto *x : ai->elems) elems.push_back(constant(x, et));
            if (isa<llvm::FixedVectorType>(mem_type(t))) return llvm::ConstantVector::get(elems); // 向量（矩阵在内存里是数组）
            return llvm::ConstantArray::get(cast<llvm::ArrayType>(mem_type(t)), elems);
        }
        default: return llvm::Constant::getNullValue(mem_type(t));
        }
    }

    llvm::Constant *string_global(const std::string &s) {
        auto it = strings_.find(s);
        if (it != strings_.end()) return it->second;
        auto *gv = b_.CreateGlobalString(s, ".str", 0, &m_); // 末尾带 0：给 C 也能用
        gv->setUnnamedAddr(llvm::GlobalValue::UnnamedAddr::Global);
        strings_[s] = gv;
        return gv;
    }

    // ------------------------------------------------------------ 函数

    // basalt 之间的调用约定（compiler.md 第 4 节）：标量直接传、成对的拆成两个、结构体等传地址、返回大的走 sret
    llvm::FunctionType *lower_fn(const FnType *ft, bool &sret, std::vector<unsigned> *first) {
        std::vector<llvm::Type *> params;
        llvm::Type *ret = b_.getVoidTy();
        Type *rt = ft->ret;
        sret = false;
        switch (cat(rt)) {
        case Cat::scalar: ret = value_type(rt); break;
        case Cat::pair: ret = pair_val_t(rt); break; // 两个值放寄存器返回（{ ptr, i64 }、{ T, i1 }）
        case Cat::aggregate: sret = true; params.push_back(ptr_t()); break;
        case Cat::none: break;
        }
        for (Type *pt : ft->params) {
            if (first) first->push_back((unsigned)params.size());
            switch (cat(pt)) {
            case Cat::scalar: params.push_back(value_type(pt)); break;
            case Cat::pair: {
                auto [pa, pb] = pair_parts(pt);
                params.push_back(pa.val), params.push_back(pb.val);
                break;
            }
            case Cat::aggregate: params.push_back(ptr_t()); break;
            case Cat::none: break;
            }
        }
        return llvm::FunctionType::get(ret, params, false);
    }

    // mem.Allocator 函数表里的 alloc / free 标 allockind 这组（llvm.md 第 6 节）：没用上的分配连同释放整个删掉、从 allocsize 推出能读几个字节。
    // 标在函数上、不标在经函数表的间接调用上：LLVM 23 的 InstCombine 碰到间接调用的分配结果和 null 比（orelse 都这样）会解引用空的被调函数
    // （isAllocSiteRemovable 里的 getLibFunc(*getCalledFunction())）；函数表是常量时调用被换成直接调，属性从被调函数上读到。
    // 参数：alloc(self, size, align)、free(self, p, size, align)；resize 是原地改、不返回新指针，不标
    void alloc_attrs(llvm::Function *fn, hir::Function::AllocKind kind, const std::vector<unsigned> &first) {
        using K = llvm::AllocFnKind;
        if (kind == hir::Function::AllocKind::alloc) {
            fn->addFnAttr(llvm::Attribute::getWithAllocKind(ctx_, K::Alloc | K::Uninitialized | K::Aligned));
            fn->addFnAttr(llvm::Attribute::getWithAllocSizeArgs(ctx_, first[1], std::nullopt));
            fn->addParamAttr(first[2], llvm::Attribute::AllocAlign);
        } else {
            fn->addFnAttr(llvm::Attribute::getWithAllocKind(ctx_, K::Free));
            fn->addParamAttr(first[1], llvm::Attribute::AllocatedPointer);
        }
        fn->addFnAttr("alloc-family", "bs.Allocator");
    }

    FnInfo &declare(hir::Function *f) {
        FnInfo &info = fns_[f];
        if (info.fn) return info;
        Type *rt = f->type->ret;
        if (f->is_extern && f->c_plan) { // C 的函数：照 clang 算的传法声明
            const CLower &L = c_lower(*f->c_plan, f->type, f->variadic);
            info.fn = llvm::Function::Create(L.fty, llvm::GlobalValue::ExternalLinkage, f->symbol, m_);
            info.fn->setAttributes(L.attrs);
            fn_attrs(info.fn);
            if (rt->kind == TK::noreturn) info.fn->addFnAttr(llvm::Attribute::NoReturn);
            info.c = true;
            return info;
        }
        auto *fty = lower_fn(f->type, info.sret, &info.first);
        // export 的函数：体按 basalt 之间的约定叫 名字.impl，导出的名字给按 C 约定的转接函数（c_thunk）
        std::string name = f->is_export && f->c_plan ? f->symbol + ".impl" : f->symbol;
        auto *fn = llvm::Function::Create(fty, external(f) ? llvm::GlobalValue::ExternalLinkage : llvm::GlobalValue::InternalLinkage, name, m_);
        fn_attrs(fn);
        if (rt->kind == TK::noreturn) fn->addFnAttr(llvm::Attribute::NoReturn);
        // 属性（syntax.md 第 4.1 节）
        if (f->inline_ == hir::Function::Inline::always) fn->addFnAttr(llvm::Attribute::AlwaysInline);
        if (f->inline_ == hir::Function::Inline::never) fn->addFnAttr(llvm::Attribute::NoInline);
        if (f->cold) fn->addFnAttr(llvm::Attribute::Cold);
        if (f->hot) fn->addFnAttr(llvm::Attribute::Hot);
        if (!f->section.empty()) fn->setSection(f->section);
        if (!f->target_features.empty()) fn->addFnAttr("target-features", f->target_features);
        if (f->alloc_kind != hir::Function::AllocKind::none) alloc_attrs(fn, f->alloc_kind, info.first);
        if (info.sret) {
            llvm::AttrBuilder ab(ctx_);
            ab.addStructRetAttr(mem_type(rt));
            ab.addAttribute(llvm::Attribute::NoAlias);
            ab.addAlignmentAttr(align_of(rt));
            fn->addParamAttrs(0, ab);
        }
        for (size_t i = 0; i < f->type->params.size(); i++) {
            Type *pt = f->type->params[i];
            unsigned k = info.first[i];
            llvm::AttrBuilder ab(ctx_);
            switch (cat(pt)) {
            case Cat::scalar:
                ab.addAttribute(llvm::Attribute::NoUndef);
                if (auto *p = dyn_cast<PointerType>(pt); p && !p->many && cat(p->elem) != Cat::none) {
                    ab.addAttribute(llvm::Attribute::NonNull);
                    ab.addDereferenceableAttr(size_of(p->elem));
                    ab.addAlignmentAttr(align_of(p->elem));
                }
                if (pt->kind == TK::bool_) ab.addAttribute(llvm::Attribute::ZExt);
                fn->addParamAttrs(k, ab);
                break;
            case Cat::pair: {
                // 没有值的 ?T 里的值是 0（不是 undef），所以两半都能标 noundef
                auto [pa, pb] = pair_parts(pt);
                fn->addParamAttr(k, llvm::Attribute::NoUndef);
                fn->addParamAttr(k + 1, llvm::Attribute::NoUndef);
                if (pa.is_bool) fn->addParamAttr(k, llvm::Attribute::ZExt);
                if (pb.is_bool) fn->addParamAttr(k + 1, llvm::Attribute::ZExt);
                break;
            }
            case Cat::aggregate:
                // 参数不能改：调用方拷一份传地址
                ab.addAttribute(llvm::Attribute::NoUndef);
                ab.addAttribute(llvm::Attribute::NoAlias);
                ab.addAttribute(llvm::Attribute::ReadOnly);
                ab.addCapturesAttr(llvm::CaptureInfo::none());
                ab.addAttribute(llvm::Attribute::NonNull);
                ab.addDereferenceableAttr(size_of(pt));
                ab.addAlignmentAttr(align_of(pt));
                fn->addParamAttrs(k, ab);
                break;
            case Cat::none: break;
            }
        }
        info.fn = fn;
        return info;
    }

    // 外部链接：C 的（extern / export）、别的模块的（这里只声明）、别的模块调到的；其余是 internal（优化器能内联、删掉）
    bool external(const hir::Function *f) const { return f->is_extern || f->is_export || f->module != k_ || f->used_outside; }

    // @target(.{ … }) 的分派（syntax.md 第 6.2 节）：第一次调时按写的先后挑第一个这台机器支持的版本（#cpu_supports，都不支持用默认的）、
    // 存进 <符号>.impl，之后直接跳过去；参数原样转（musttail，签名和各版本一样）。两个线程同时第一次调各挑各的，挑出来的是同一个
    void dispatch(hir::Function *f) {
        llvm::Function *fn = declare(f).fn;
        llvm::Type *p = ptr_t();
        auto *slot = new llvm::GlobalVariable(m_, p, false, llvm::GlobalValue::InternalLinkage, llvm::ConstantPointerNull::get(llvm::PointerType::get(ctx_, 0)),
                                              f->symbol + ".impl");
        auto *entry = llvm::BasicBlock::Create(ctx_, "entry", fn);
        auto *pick = llvm::BasicBlock::Create(ctx_, "pick", fn);
        auto *go = llvm::BasicBlock::Create(ctx_, "go", fn);
        b_.SetInsertPoint(entry);
        b_.SetCurrentDebugLocation(llvm::DebugLoc());
        llvm::LoadInst *cur = b_.CreateAlignedLoad(p, slot, llvm::Align(8));
        cur->setAtomic(llvm::AtomicOrdering::Monotonic);
        b_.CreateCondBr(b_.CreateIsNull(cur), pick, go);
        b_.SetInsertPoint(pick);
        llvm::Value *chosen = declare(f->versions.back()).fn; // 默认的
        for (size_t i = f->versions.size() - 1; i-- > 0;) { // 从后往前套：写在前面的先查
            llvm::Value *ok = nullptr;
            for (const std::string &x : f->version_checks[i]) {
                llvm::Value *c = cpu_supports(x);
                ok = ok ? b_.CreateAnd(ok, c) : c;
            }
            chosen = b_.CreateSelect(ok, declare(f->versions[i]).fn, chosen);
        }
        llvm::StoreInst *st = b_.CreateAlignedStore(chosen, slot, llvm::Align(8));
        st->setAtomic(llvm::AtomicOrdering::Monotonic);
        b_.CreateBr(go);
        b_.SetInsertPoint(go);
        llvm::PHINode *target = b_.CreatePHI(p, 2);
        target->addIncoming(cur, entry);
        target->addIncoming(chosen, pick);
        std::vector<llvm::Value *> args;
        for (llvm::Argument &a : fn->args()) args.push_back(&a);
        llvm::CallInst *call = b_.CreateCall(fn->getFunctionType(), target, args);
        call->setCallingConv(fn->getCallingConv());
        call->setTailCallKind(llvm::CallInst::TCK_MustTail);
        if (fn->getReturnType()->isVoidTy()) b_.CreateRetVoid();
        else b_.CreateRet(call);
    }

    void define(hir::Function *f) {
        FnInfo &info = declare(f);
        fn_ = info.fn;
        cur_ = f;
        if (o_.hot) { // 热重载的补丁位：入口前 16 字节（绝对跳转）、入口 2 字节（短跳转到前面），运行时的 bs_hot_jump 改
            fn_->addFnAttr("patchable-function-prefix", "16");
            fn_->addFnAttr("patchable-function-entry", "2");
            fn_->addFnAttr("basalt-hot"); // 优化完留下来的变成外部可见的（optimize_module）
        }
        auto *entry = llvm::BasicBlock::Create(ctx_, "entry", fn_);
        b_.SetInsertPoint(entry);
        b_.SetCurrentDebugLocation(llvm::DebugLoc()); // 序言不带位置（同 clang；daemon.md 第 2.2 节踩过）
        alloca_point_ = b_.CreateAlloca(b_.getInt8Ty(), nullptr, "alloca.point"); // 栈槽都插在它前面，最后删掉
        scope_ = nullptr;
        inlined_at_ = nullptr;
        inline_stack_.clear();
        ctx_file_ = f->span.file;
        llvm::DISubprogram *sp = nullptr;
        if (o_.debug_info) {
            std::vector<llvm::Metadata *> sig;
            sig.push_back(cat(f->type->ret) == Cat::none ? nullptr : di_type(f->type->ret));
            for (Type *pt : f->type->params) sig.push_back(di_type(pt));
            auto *sty = di_.createSubroutineType(di_.getOrCreateTypeArray(sig));
            llvm::DIFile *df = file(f->span.file);
            auto flags = llvm::DISubprogram::SPFlagDefinition;
            if (!external(f)) flags |= llvm::DISubprogram::SPFlagLocalToUnit;
            sp = di_.createFunction(df, f->symbol, "", df, line(f->span), sty, line(f->span), llvm::DINode::FlagPrototyped, flags);
            fn_->setSubprogram(sp);
            scope_ = sp;
        }
        sret_ = info.sret ? fn_->getArg(0) : nullptr;
        if (f->is_coro()) coro_begin(f); // 生成器 / 任务：coro.id / 分配帧 / coro.begin，句柄写进返回值（参数存进栈槽在这之后）
        // 参数：标量、切片存进栈槽（调试器能看、和局部变量一样处理）；结构体、数组直接用调用方给的地址
        for (size_t i = 0; i < f->params.size(); i++) {
            hir::Local *p = f->params[i];
            unsigned k = info.first[i];
            llvm::Value *slot = nullptr;
            switch (cat(p->type)) {
            case Cat::scalar:
                slot = new_slot(p->type, p->name);
                store(slot, p->type, {fn_->getArg(k)});
                break;
            case Cat::pair:
                slot = new_slot(p->type, p->name);
                store(slot, p->type, {fn_->getArg(k), fn_->getArg(k + 1)});
                break;
            case Cat::aggregate:
                if (f->is_coro()) { // 协程：调用方给的地址只在这次调用里有效，拷进自己的栈槽（CoroSplit 挪进帧）
                    slot = new_slot(p->type, p->name);
                    store(slot, p->type, {fn_->getArg(k)});
                } else {
                    slot = fn_->getArg(k);
                }
                break;
            case Cat::none: break;
            }
            if (!slot) continue;
            fn_->getArg(k)->setName(p->name);
            locals_[p] = slot;
            if (o_.debug_info && p->name != "_") {
                llvm::DILocalVariable *var;
                if (codeview_by_ref_param(slot)) // 见 codeview_by_ref_param
                    var = di_.createAutoVariable(sp, p->name, file(p->span.file), line(p->span), di_type(p->type), true);
                else
                    var = di_.createParameterVariable(sp, p->name, (unsigned)i + 1, file(p->span.file), line(p->span), di_type(p->type), true);
                di_.insertDeclare(slot, var, di_.createExpression(), llvm::DILocation::get(ctx_, line(p->span), col(p->span), sp), b_.GetInsertBlock());
            }
        }
        if (o_.debug_info && !f->captured.empty()) captured_vars(f, sp);
        scopes_.clear();
        loops_.clear();
        if (f->is_coro()) coro_suspend(false); // 调用不跑体：先挂起，第一次 next() / await / run 才开始
        b_.setFastMathFlags(f->fast_math ? llvm::FastMathFlags::getFast() : llvm::FastMathFlags()); // @float_mode(.fast)
        cov_begin(f);
        cov_count(f->body, f->body->span);
        block(f->body);
        b_.setFastMathFlags(llvm::FastMathFlags());
        if (!terminated()) {
            if (f->is_coro()) coro_final(); // 体走完：最后一次挂起（done 了）
            else if (cat(f->type->ret) == Cat::none && f->type->ret->kind != TK::noreturn) b_.CreateRetVoid();
            else b_.CreateUnreachable();
        }
        cov_end();
        coro_.reset();
        alloca_point_->eraseFromParent();
        alloca_point_ = nullptr;
        if (o_.debug_info) di_.finalizeSubprogram(sp);
        locals_.clear();
        fn_ = nullptr;
        cur_ = nullptr;
    }

    // ------------------------------------------------------------ 生成器（async fn 返回 co.Gen(T)，syntax.md 第 19.1 节）
    // LLVM 的协程 pass、switch 降级（llvm.md 第 2 节，照 spikes/coro.cpp 验证过的样子）：帧的内存从 std.core.co 的 frame_alloc / frame_free 来；
    // promise 是放 yield 出的值的栈槽，消费方经 #coro_promise 读

    void coro_begin(const hir::Function *f) {
        fn_->addFnAttr(llvm::Attribute::PresplitCoroutine);
        CoroState c;
        llvm::Value *null = llvm::ConstantPointerNull::get(llvm::PointerType::getUnqual(ctx_));
        c.task = f->promise;
        c.promise = new_slot(f->promise ? (Type *)f->promise : f->yields, "promise"); // 任务、流：Promise 结构体；生成器：yield 的值
        llvm::BasicBlock *entry = b_.GetInsertBlock(), *alloc = new_block("coro.alloc"), *start = new_block("coro.begin");
        c.cleanup = new_block("coro.cleanup");
        c.ret = new_block("coro.ret");
        c.id = b_.CreateIntrinsic(I::coro_id, {}, {b_.getInt32(16), c.promise, null, null}); // 分配器给的对齐（16，同 clang）
        b_.CreateCondBr(b_.CreateIntrinsic(I::coro_alloc, {}, {c.id}), alloc, start);
        b_.SetInsertPoint(alloc);
        llvm::Value *size = b_.CreateIntrinsic(I::coro_size, {usize_t()}, llvm::ArrayRef<llvm::Value *>());
        llvm::Value *mem = b_.CreateCall(declare(P.frame_alloc).fn, {size});
        b_.CreateBr(start);
        b_.SetInsertPoint(start);
        llvm::PHINode *phi = b_.CreatePHI(ptr_t(), 2);
        phi->addIncoming(null, entry);
        phi->addIncoming(mem, alloc);
        c.hdl = b_.CreateIntrinsic(I::coro_begin, {}, {c.id, phi});
        auto *gt = cast<StructType>(f->type->ret); // co.Gen(T) / co.Task(T)：第一个字段放句柄（检查时查过），经 sret 返回
        if (sret_) b_.CreateStore(c.hdl, b_.CreateStructGEP(struct_type(gt), sret_, field_slot(gt, 0)));
        if (c.task) b_.CreateStore(null, b_.CreateStructGEP(struct_type(c.task), c.promise, field_slot(c.task, 1))); // 还没人等它
        {
            llvm::IRBuilderBase::InsertPointGuard guard(b_);
            llvm::BasicBlock *do_free = new_block("coro.free"), *dead = new_block("coro.dead");
            b_.SetInsertPoint(c.cleanup);
            llvm::Value *fm = b_.CreateIntrinsic(I::coro_free, {}, {c.id, c.hdl});
            b_.CreateCondBr(b_.CreateIsNotNull(fm), do_free, dead);
            b_.SetInsertPoint(do_free);
            // 带着大小还（同 clang 的 operator delete(p, size)；coro.size 在拆出来的每个函数里都换成帧的大小）
            b_.CreateCall(declare(P.frame_free).fn, {fm, b_.CreateIntrinsic(I::coro_size, {usize_t()}, llvm::ArrayRef<llvm::Value *>())});
            b_.CreateBr(dead);
            b_.SetInsertPoint(dead);
            b_.CreateIntrinsic(I::coro_dead, {}, {c.hdl}); // 帧还回去了（同 clang）
            b_.CreateBr(c.ret);
            b_.SetInsertPoint(c.ret);
            b_.CreateIntrinsic(I::coro_end, {}, {null, b_.getFalse(), llvm::ConstantTokenNone::get(ctx_)});
            if (sret_) b_.CreateRetVoid();
            else b_.CreateRet(c.hdl);
        }
        coro_ = c;
    }

    // 让出：coro.suspend 的结果 0 → 接着跑，1 → 被销毁（先跑这里登记着的 defer / scope 的释放，再还帧），别的 → 挂起（回调用方）。
    // 恢复那路标成热的（1 : 1000 : 1，llvm.md 第 2 节踩过：不标的话让出点后面都算冷代码）。
    // 最后一次（final）：体里的 defer 已经跑过，被销毁时直接还帧；再恢复是错的（co.Gen 先问 done）
    // wrapper 不为空时是对称转移：挂起以后调 wrapper(awaiter, 自己)，再尾调它返回的那个协程的 resume（一个接一个不会越调越深）。
    // may_skip：wrapper 是 awaiter 的 await_suspend(awaiter, 自己) bool（coro.await.suspend.bool，同 clang），返回 false 就不挂起、直接接着跑
    void coro_suspend(bool final, llvm::Function *wrapper = nullptr, llvm::Value *awaiter = nullptr, bool may_skip = false) {
        CoroState &c = *coro_;
        llvm::Value *save = b_.CreateIntrinsic(I::coro_save, {}, {llvm::ConstantPointerNull::get(llvm::PointerType::getUnqual(ctx_))});
        llvm::BasicBlock *resume = final ? c.cleanup : new_block("coro.resume");
        if (wrapper && may_skip) {
            llvm::Value *go = b_.CreateIntrinsic(I::coro_await_suspend_bool, {}, {awaiter, c.hdl, wrapper});
            llvm::BasicBlock *real = new_block("coro.suspend");
            b_.CreateCondBr(go, real, resume);
            b_.SetInsertPoint(real);
        } else if (wrapper) {
            b_.CreateIntrinsic(I::coro_await_suspend_handle, {}, {awaiter, c.hdl, wrapper});
        }
        llvm::Value *s = b_.CreateIntrinsic(I::coro_suspend, {}, {save, b_.getInt1(final)});
        llvm::BasicBlock *destroy = final ? c.cleanup : new_block("coro.destroy");
        llvm::SwitchInst *sw = b_.CreateSwitch(s, c.ret, 2);
        sw->addCase(b_.getInt8(0), resume);
        sw->addCase(b_.getInt8(1), destroy);
        sw->setMetadata(llvm::LLVMContext::MD_prof, llvm::MDBuilder(ctx_).createBranchWeights({1, 1000, 1}));
        if (final) return;
        b_.SetInsertPoint(destroy);
        run_defers(0);
        if (!terminated()) b_.CreateBr(c.cleanup);
        b_.SetInsertPoint(resume);
    }

    // 最后一次挂起：任务转去跑等它的协程（没人等就回到 resume 它的人），生成器直接挂起。
    // LLVM 要整个协程只有一个 final 的让出点：各处的 return 和走到末尾都跳到同一个块（第一次用到时造）
    void coro_final() {
        CoroState &c = *coro_;
        if (!c.final_bb) {
            llvm::IRBuilderBase::InsertPointGuard guard(b_);
            c.final_bb = new_block("coro.final");
            b_.SetInsertPoint(c.final_bb);
            if (c.task) coro_suspend(true, coro_wrapper(c.task, true), c.promise);
            else coro_suspend(true);
        }
        b_.CreateBr(c.final_bb);
    }

    // 对称转移用的两个小函数（每种 promise 一对，内联掉）：
    //   await(子任务, 自己)：把自己记进子任务的 promise（做完转回来），返回子任务（马上转去跑它）
    //   final(_, 自己)：返回等自己的协程，没有就返回 noop 协程
    llvm::Function *coro_wrapper(const StructType *pt, bool final) {
        llvm::Function *&slot = final ? final_wrappers_[pt] : await_wrappers_[pt];
        if (slot) return slot;
        auto *fty = llvm::FunctionType::get(ptr_t(), {ptr_t(), ptr_t()}, false);
        slot = llvm::Function::Create(fty, llvm::Function::InternalLinkage, std::string(final ? "co.final." : "co.await.") + pt->name, m_);
        slot->addFnAttr(llvm::Attribute::AlwaysInline);
        slot->addFnAttr(llvm::Attribute::NoUnwind);
        llvm::IRBuilderBase::InsertPointGuard guard(b_);
        b_.SetCurrentDebugLocation(llvm::DebugLoc());
        b_.SetInsertPoint(llvm::BasicBlock::Create(ctx_, "entry", slot));
        llvm::StructType *lt = struct_type(pt);
        auto promise_of = [&](llvm::Value *h) { return b_.CreateIntrinsic(I::coro_promise, {}, {h, b_.getInt32((uint32_t)align_of(pt).value()), b_.getFalse()}); };
        if (!final) {
            llvm::Value *child = slot->getArg(0), *self = slot->getArg(1);
            b_.CreateStore(self, b_.CreateStructGEP(lt, promise_of(child), field_slot(pt, 1)));
            b_.CreateRet(child);
        } else {
            llvm::Value *waiter = b_.CreateLoad(ptr_t(), b_.CreateStructGEP(lt, promise_of(slot->getArg(1)), field_slot(pt, 1)));
            llvm::Value *noop = b_.CreateIntrinsic(I::coro_noop, llvm::ArrayRef<llvm::Type *>(), llvm::ArrayRef<llvm::Value *>());
            b_.CreateRet(b_.CreateSelect(b_.CreateIsNotNull(waiter), waiter, noop));
        }
        return slot;
    }

    // await t：对称转移去跑 t，t 做完时转回来；取结果、放掉 t 的帧（awaiter 的挂起点见下面第一支）。紧跟着调用就 await 的（await f(x)），
    // 调用处标 coro_elide_safe：t 的帧放进自己的帧（llvm.md 第 2 节验证过：每次 0 个分配）
    Val await_task(hir::Await *aw) {
        if (aw->suspend) { // await 一个 awaiter 的挂起点：await_suspend 的 IR 签名就是 i1 (ptr, ptr)，直接当 wrapper
            llvm::Value *self = value(aw->task).a;
            at(aw->span);
            coro_suspend(false, declare(aw->suspend).fn, self, true);
            return {};
        }
        last_call_ = nullptr;
        Val t = emit(aw->task);
        if (auto *c = dyn_cast<hir::Call>(aw->task); c && c->callee->is_coro() && last_call_) last_call_->addFnAttr(llvm::Attribute::CoroElideSafe);
        auto *tt = cast<StructType>(aw->task->type);
        llvm::Value *child = b_.CreateLoad(ptr_t(), b_.CreateStructGEP(struct_type(tt), t.a, field_slot(tt, 0)));
        at(aw->span);
        coro_suspend(false, coro_wrapper(aw->promise, false), child);
        if (aw->resume_only) return {}; // for await：流 yield 了或者做完了，接下来的由展开的代码看
        llvm::Value *p = b_.CreateIntrinsic(I::coro_promise, {}, {child, b_.getInt32((uint32_t)align_of(aw->promise).value()), b_.getFalse()});
        llvm::Value *res = b_.CreateStructGEP(struct_type(aw->promise), p, field_slot(aw->promise, 0));
        Val r;
        switch (cat(aw->type)) {
        case Cat::aggregate: { // 放掉帧之前拷出来
            llvm::Value *slot = new_slot(aw->type, "await");
            store(slot, aw->type, {res});
            r = {slot};
            break;
        }
        case Cat::none: break;
        default: r = load(res, aw->type); break;
        }
        b_.CreateIntrinsic(I::coro_destroy, {}, {child});
        return r;
    }

    // C 的 main：初始化运行时，调 basalt 的 main
    void main_wrapper() {
        auto *fty = llvm::FunctionType::get(b_.getInt32Ty(), {b_.getInt32Ty(), ptr_t()}, false);
        auto *fn = llvm::Function::Create(fty, llvm::GlobalValue::ExternalLinkage, "main", m_);
        fn_attrs(fn);
        b_.SetInsertPoint(llvm::BasicBlock::Create(ctx_, "entry", fn));
        b_.SetCurrentDebugLocation(llvm::DebugLoc());
        b_.CreateCall(rt("bs_rt_init", b_.getVoidTy(), {b_.getInt32Ty(), ptr_t()}), {fn->getArg(0), fn->getArg(1)});
        llvm::CallInst *r = b_.CreateCall(fns_[P.main].fn);
        if (!isa<ErrorUnionType>(P.main->type->ret)) {
            b_.CreateRet(b_.getInt32(0));
            return;
        }
        // main 返回了错误：打出错误名和错误返回追踪，退出码 1（运行时的 bs_report_error）
        llvm::BasicBlock *bad = llvm::BasicBlock::Create(ctx_, "error", fn), *ok = llvm::BasicBlock::Create(ctx_, "ok", fn);
        b_.CreateCondBr(b_.CreateICmpNE(r, b_.getInt16(0)), bad, ok);
        b_.SetInsertPoint(ok);
        b_.CreateRet(b_.getInt32(0));
        b_.SetInsertPoint(bad);
        llvm::Function *report = rt("bs_report_error", b_.getInt32Ty(), {b_.getInt16Ty(), ptr_t()});
        report->addParamAttr(0, llvm::Attribute::ZExt);
        llvm::CallInst *c = b_.CreateCall(report, {r, error_names()});
        c->addParamAttr(0, llvm::Attribute::ZExt);
        b_.CreateRet(c);
    }

    // 测试构建的 C main（build.md 第 3 节）：测试表（运行时的 BsTest：名字、函数、文件、行、表测试的函数、组数、
    // 模糊测试块的函数、语料文件夹、@slow / @serial 的位）交给 bs_test_main（std.core.diag.runner 里 basalt 写的运行器：筛选、
    // 几个线程并行跑、按先后打结果）/ bs_bench_main（运行时里）
    void test_main() {
        if (o_.entry == Entry::fuzz) return fuzz_main();
        bool bench = o_.entry == Entry::benches;
        llvm::Type *p = ptr_t(), *i32 = b_.getInt32Ty();
        auto *row_t = llvm::StructType::get(ctx_, {p, p, p, i32, p, i32, p, p, i32});
        llvm::Constant *null = llvm::ConstantPointerNull::get(llvm::PointerType::get(ctx_, 0));
        std::vector<llvm::Constant *> rows;
        for (const hir::Test &t : P.tests) {
            if (t.is_bench != bench) continue;
            llvm::Constant *fn = declare(t.fn).fn;
            bool plain = !t.table && !t.is_fuzz;
            rows.push_back(llvm::ConstantStruct::get(row_t, {string_global(t.name), plain ? fn : null, file_name(t.span), b_.getInt32(line(t.span)),
                                                             t.table ? fn : null, b_.getInt32(t.cases), t.is_fuzz ? fn : null,
                                                             t.is_fuzz ? string_global(t.corpus) : null, b_.getInt32((t.slow ? 1u : 0u) | (t.serial ? 2u : 0u))}));
        }
        auto *at = llvm::ArrayType::get(row_t, rows.size());
        auto *table = new llvm::GlobalVariable(m_, at, true, llvm::GlobalValue::InternalLinkage, llvm::ConstantArray::get(at, rows), "bs.tests");
        auto *fty = llvm::FunctionType::get(i32, {i32, p}, false);
        auto *fn = llvm::Function::Create(fty, llvm::GlobalValue::ExternalLinkage, "main", m_);
        fn_attrs(fn);
        b_.SetInsertPoint(llvm::BasicBlock::Create(ctx_, "entry", fn));
        b_.SetCurrentDebugLocation(llvm::DebugLoc());
        b_.CreateCall(rt("bs_rt_init", b_.getVoidTy(), {i32, p}), {fn->getArg(0), fn->getArg(1)});
        llvm::Function *run = rt(bench ? "bs_bench_main" : "bs_test_main", i32, {p, i32, i32, p, p});
        b_.CreateRet(b_.CreateCall(run, {table, b_.getInt32((u32)rows.size()), fn->getArg(0), fn->getArg(1), error_names()}));
    }

    // basalt fuzz：没有 main（libFuzzer 自己带），生成它要的两个函数——
    //   int LLVMFuzzerInitialize(int *argc, char ***argv)：运行时初始化
    //   int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)：调这个模糊测试块（返回了错误、漏了内存在运行时里按崩溃算）
    void fuzz_main() {
        const hir::Test &t = P.tests[o_.fuzz_target];
        llvm::Type *p = ptr_t(), *i32 = b_.getInt32Ty();
        auto *init = llvm::Function::Create(llvm::FunctionType::get(i32, {p, p}, false), llvm::GlobalValue::ExternalLinkage, "LLVMFuzzerInitialize", m_);
        fn_attrs(init);
        b_.SetInsertPoint(llvm::BasicBlock::Create(ctx_, "entry", init));
        b_.SetCurrentDebugLocation(llvm::DebugLoc());
        b_.CreateRet(b_.CreateCall(rt("bs_fuzz_init", i32, {p, p}), {init->getArg(0), init->getArg(1)}));
        auto *one = llvm::Function::Create(llvm::FunctionType::get(i32, {p, usize_t()}, false), llvm::GlobalValue::ExternalLinkage, "LLVMFuzzerTestOneInput", m_);
        fn_attrs(one);
        b_.SetInsertPoint(llvm::BasicBlock::Create(ctx_, "entry", one));
        llvm::Function *run = rt("bs_fuzz_one", i32, {p, p, usize_t(), p});
        b_.CreateRet(b_.CreateCall(run, {declare(t.fn).fn, one->getArg(0), one->getArg(1), error_names()}));
    }

    // #error_name 用的名字表：按编号排的 { 指针, 长度 }；一个模块一份
    llvm::GlobalVariable *error_slices() {
        if (llvm::GlobalVariable *g = m_.getNamedGlobal("bs.error_slices")) return g;
        std::vector<llvm::Constant *> rows;
        for (const std::string &n : P.error_names) rows.push_back(llvm::ConstantStruct::get(slice_t(), {string_global(n), b_.getInt64(n.size())}));
        auto *at = llvm::ArrayType::get(slice_t(), rows.size());
        return new llvm::GlobalVariable(m_, at, true, llvm::GlobalValue::InternalLinkage, llvm::ConstantArray::get(at, rows), "bs.error_slices");
    }

    // 错误名字表：按编号排的 C 字符串（[0] 空着），给运行时打错误名；一个模块一份
    llvm::Constant *error_names() {
        if (llvm::GlobalVariable *g = m_.getNamedGlobal("bs.error_names")) return g;
        std::vector<llvm::Constant *> names;
        for (const std::string &n : P.error_names) names.push_back(string_global(n));
        auto *at = llvm::ArrayType::get(ptr_t(), names.size());
        auto *gv = new llvm::GlobalVariable(m_, at, true, llvm::GlobalValue::InternalLinkage, llvm::ConstantArray::get(at, names), "bs.error_names");
        return gv;
    }

    // 调试器用的（basalt debug 的格式化器 runtime/basalt_lldb.py 按名字找）：错误名字表的地址，错误联合里的编号显示成 error.名字；
    // debug 档、入口模块一份，没人引用也留着
    void debug_tables() {
        auto *gv = new llvm::GlobalVariable(m_, ptr_t(), true, llvm::GlobalValue::ExternalLinkage, error_names(), "bs_debug_error_names");
        llvm::appendToUsed(m_, {gv});
    }

    // 每个函数都有的属性：没有异常（nounwind）；带展开表（uwtable，同 clang：panic 的栈回溯、调试器靠它走栈；
    // Windows 上没有它 .pdata 里没有这个函数，栈走到这里就断了）；debug 档留帧指针（同 clang -O0）
    void fn_attrs(llvm::Function *fn) {
        fn->addFnAttr(llvm::Attribute::NoUnwind);
        fn->setUWTableKind(llvm::UWTableKind::Async);
        if (!o_.release) fn->addFnAttr("frame-pointer", "all");
        // --sanitize=address / thread：消毒器的 pass 只插标了它的函数
        if (o_.sanitize == Sanitizer::address) fn->addFnAttr(llvm::Attribute::SanitizeAddress);
        if (o_.sanitize == Sanitizer::thread) fn->addFnAttr(llvm::Attribute::SanitizeThread);
    }

    llvm::Function *rt(StringRef name, llvm::Type *ret, llvm::ArrayRef<llvm::Type *> params, bool noreturn = false) {
        llvm::Function *f = m_.getFunction(name);
        if (f) return f;
        f = llvm::Function::Create(llvm::FunctionType::get(ret, params, false), llvm::GlobalValue::ExternalLinkage, name, m_);
        f->addFnAttr(llvm::Attribute::NoUnwind);
        if (noreturn) {
            f->addFnAttr(llvm::Attribute::NoReturn);
            f->addFnAttr(llvm::Attribute::Cold);
        }
        return f;
    }

    // lambda 抓到的外层变量在调试器里按原名看：每个一个放它地址的栈槽（上下文的字段是地址就拿出来，#fn_box 的字段就是值就取字段的地址），
    // 变量记成“在这个地址指着的地方”（DWARF 是 DW_OP_deref，CodeView 是引用，见下）。不直接在上下文参数上写 deref + 偏移 + deref：CodeView 对栈上的变量只认一层 deref 或一个偏移
    // （CodeViewDebug::collectVariableInfoFromMFTable）；看到的是外层变量本身，改了外层也变
    void captured_vars(const hir::Function *f, llvm::DISubprogram *sp) {
        if (f->params.empty() || !sp) return;
        hir::Local *cp = f->params[0];
        auto *pt = dyn_cast<PointerType>(cp->type);
        auto *ct = pt ? dyn_cast<StructType>(pt->elem) : nullptr;
        llvm::Value *cslot = locals_.lookup(cp);
        if (!ct || !cslot) return;
        llvm::Value *ctx = b_.CreateLoad(ptr_t(), cslot);
        llvm::StructType *lt = struct_type(ct);
        for (size_t j = 0; j < f->captured.size() && j < ct->fields.size(); j++) {
            hir::Local *l = f->captured[j];
            llvm::Value *field = b_.CreateStructGEP(lt, ctx, field_slot(ct, j));
            llvm::Value *addr = f->captured_by_value ? field : b_.CreateLoad(ptr_t(), field);
            llvm::Value *slot = new_slot(cp->type, l->name + ".ref");
            b_.CreateStore(addr, slot);
#ifdef _WIN32
            // CodeView：记成引用（T&）放在那一格上。DW_OP_deref 在 CodeView 里是 S_DEFRANGE_REGISTER_REL_INDIR，
            // 老的调试器（CLion 带的 LLDB 9）不认、把地址当成值显示；引用谁都认，调试器自己顺着看到值
            auto *var = di_.createAutoVariable(sp, l->name, file(l->span.file), line(l->span),
                                               di_.createReferenceType(llvm::dwarf::DW_TAG_reference_type, di_type(l->type), 64), true);
            llvm::DIExpression *expr = di_.createExpression();
#else
            auto *var = di_.createAutoVariable(sp, l->name, file(l->span.file), line(l->span), di_type(l->type), true);
            llvm::DIExpression *expr = di_.createExpression(llvm::ArrayRef<uint64_t>{llvm::dwarf::DW_OP_deref});
#endif
            di_.insertDeclare(slot, var, expr, llvm::DILocation::get(ctx_, line(f->span), col(f->span), sp), b_.GetInsertBlock());
        }
    }

    // ------------------------------------------------------------ 栈槽、读写

    llvm::Value *new_slot(const Type *t, StringRef name = "") {
        llvm::IRBuilderBase::InsertPointGuard guard(b_);
        b_.SetInsertPoint(alloca_point_);
        b_.SetCurrentDebugLocation(llvm::DebugLoc()); // 栈槽不带位置（SetInsertPoint 会拿插入点那条指令的位置）
        auto *a = b_.CreateAlloca(mem_type(t), nullptr, name);
        a->setAlignment(align_of(t));
        return a;
    }

    // 一个位置上读写用的对齐：@layout(.packed) 的字段（和它里面的元素）按 1 字节，别的照类型
    // 在 addr 上按 t 读写的对齐：类型自己的，地址实际的对齐更小时取它（low_align_）
    llvm::Align align_at(llvm::Value *addr, const Type *t) {
        auto it = low_align_.find(addr);
        return it == low_align_.end() ? align_of(t) : std::min(it->second, align_of(t));
    }
    // 结构体 base 的第 i 个字段的地址；字段实际的对齐比它的类型小时记下（@layout(.packed) 的是 1，GPU 布局按算好的：
    // .scalar 里的 Vec4 只按 4 字节对齐，按 16 字节读写会用要求对齐的指令），base 本身没对齐的也传下去
    llvm::Value *field_addr(const StructType *st, llvm::Value *base, size_t i) {
        llvm::Value *p = b_.CreateStructGEP(struct_type(st), base, field_slot(st, i));
        std::optional<llvm::Align> low;
        if (st->byte_packed) low = llvm::Align(1);
        else if (st->gpu && llvm::Align(field_align(st, i)) < align_of(st->fields[i].type)) low = llvm::Align(field_align(st, i));
        if (auto it = low_align_.find(base); it != low_align_.end()) low = low ? std::min(*low, it->second) : it->second;
        if (low) low_align_[p] = *low;
        return p;
    }

    // 向量按 <N x 内存里的分量> 读写（矩阵在内存里是数组，也按向量整个读写）；bool、不整字节的整数再截 / 扩成值的类型
    llvm::Type *access_type(const Type *t) {
        if (auto *v = dyn_cast<VectorType>(t)) return llvm::FixedVectorType::get(mem_type(v->elem), v->len);
        return mem_type(t);
    }
    llvm::Value *load_vector(llvm::Value *addr, const VectorType *t, llvm::Align al) {
        llvm::Value *l = b_.CreateAlignedLoad(access_type(t), addr, al);
        llvm::Type *vt = value_type(t);
        return l->getType() == vt ? l : b_.CreateTrunc(l, vt);
    }
    // 矩阵带步长的读写：一列 rows 个连着、列和列隔 stride 个分量。经一块按列主序连着放的临时内存逐列拷（SROA 会把它折掉）；
    // debug 档查 stride ≥ rows、切片够长（最后一列的末尾），_aligned 的查每一列的起点按列对齐
    Val strided(hir::Intrinsic *x, const VectorType *vt, const std::vector<Val> &v, llvm::Value *stride, bool load, bool aligned) {
        llvm::Value *p = v[0].a;
        u64 rows = vt->rows, cols = vt->cols(), es = size_of(vt->elem);
        if (checks()) {
            require(b_.CreateICmpUGE(stride, b_.getInt64(rows)), [&] { panic("#load / #store: the stride is shorter than a column", x->span); });
            if (isa<SliceType>(x->args[0]->type)) {
                llvm::Value *need = b_.CreateAdd(b_.CreateMul(stride, b_.getInt64(cols - 1)), b_.getInt64(rows));
                require(b_.CreateICmpUGE(v[0].b, need), [&] { panic(load ? "#load: the slice is shorter than the strided matrix" : "#store: the slice is shorter than the strided matrix", x->span); });
            }
        }
        llvm::Align col_al = aligned ? llvm::Align(llvm::PowerOf2Ceil(es * rows)) : align_of(vt->elem);
        llvm::Type *et = mem_type(vt->elem);
        llvm::Value *tmp = new_slot(vt, "strided");
        if (!load) store_vector(tmp, vt, v[1].a, align_of(vt));
        for (u64 j = 0; j < cols; j++) {
            llvm::Value *col = b_.CreateInBoundsGEP(et, p, b_.CreateMul(stride, b_.getInt64(j)));
            llvm::Value *packed = b_.CreateConstInBoundsGEP1_64(et, tmp, j * rows);
            if (aligned && checks()) {
                llvm::Value *low = b_.CreateAnd(b_.CreatePtrToInt(col, usize_t()), col_al.value() - 1);
                require(b_.CreateICmpEQ(low, b_.getInt64(0)), [&] { panic("a column's address isn't aligned (#load_aligned / #store_aligned with a stride)", x->span); });
            }
            if (load) b_.CreateMemCpy(packed, align_of(vt->elem), col, col_al, rows * es);
            else b_.CreateMemCpy(col, col_al, packed, align_of(vt->elem), rows * es);
        }
        if (load) return {load_vector(tmp, vt, align_of(vt))};
        return {};
    }

    // #cpu_supports：同 clang 的 EmitX86CpuSupports——compiler-rt / libgcc 启动时填好 __cpu_model.__cpu_features[0] 和 __cpu_features2[0..2]，
    // 按 X86::getCpuSupportsMask 的位一组组比（要的位都在才是 true）
    llvm::Value *cpu_supports(StringRef feature) {
        std::array<uint32_t, 4> mask = llvm::X86::getCpuSupportsMask({feature});
        llvm::Value *ok = b_.getTrue();
        auto check = [&](llvm::Type *ty, llvm::GlobalVariable *g, llvm::ArrayRef<llvm::Value *> idx, uint32_t m) {
            llvm::Value *f = b_.CreateAlignedLoad(b_.getInt32Ty(), b_.CreateInBoundsGEP(ty, g, idx), llvm::Align(4));
            ok = b_.CreateAnd(ok, b_.CreateICmpEQ(b_.CreateAnd(f, b_.getInt32(m)), b_.getInt32(m)));
        };
        auto global = [&](llvm::Type *ty, StringRef name) {
            auto *g = cast<llvm::GlobalVariable>(m_.getOrInsertGlobal(name, ty));
            g->setDSOLocal(true);
            return g;
        };
        if (mask[0]) {
            llvm::Type *i32 = b_.getInt32Ty();
            auto *st = llvm::StructType::get(ctx_, {i32, i32, i32, llvm::ArrayType::get(i32, 1)}); // vendor、type、subtype、features[1]
            check(st, global(st, "__cpu_model"), {b_.getInt32(0), b_.getInt32(3), b_.getInt32(0)}, mask[0]);
        }
        auto *at = llvm::ArrayType::get(b_.getInt32Ty(), 3);
        for (int i = 1; i < 4; i++)
            if (mask[i]) check(at, global(at, "__cpu_features2"), {b_.getInt32(0), b_.getInt32(i - 1)}, mask[i]);
        return ok;
    }

    void store_vector(llvm::Value *addr, const VectorType *t, llvm::Value *x, llvm::Align al) {
        llvm::Type *mt = access_type(t);
        if (x->getType() != mt) {
            IntType *it = int_repr(t->elem);
            x = it && it->is_signed ? b_.CreateSExt(x, mt) : b_.CreateZExt(x, mt);
        }
        b_.CreateAlignedStore(x, addr, al);
    }

    Val load(llvm::Value *addr, const Type *t) {
        switch (cat(t)) {
        case Cat::scalar: {
            if (auto *v = dyn_cast<VectorType>(t)) return {load_vector(addr, v, align_at(addr, t))};
            llvm::Type *mt = mem_type(t), *vt = value_type(t);
            auto *l = b_.CreateAlignedLoad(mt, addr, align_at(addr, t));
            if (mt == vt) return {l};
            if (t->kind == TK::bool_) {
                l->setMetadata(llvm::LLVMContext::MD_range, llvm::MDBuilder(ctx_).createRange(llvm::APInt(8, 0), llvm::APInt(8, 2)));
                return {b_.CreateTrunc(l, vt)};
            }
            return {b_.CreateTrunc(l, vt)};
        }
        case Cat::pair: {
            auto [pa, pb] = pair_parts(t);
            llvm::StructType *st = pair_mem_t(t);
            return {load_part(b_.CreateStructGEP(st, addr, 0), pa), load_part(b_.CreateStructGEP(st, addr, 1), pb)};
        }
        case Cat::aggregate: return {addr};
        case Cat::none: return {};
        }
        return {};
    }

    void store(llvm::Value *addr, const Type *t, Val v) {
        switch (cat(t)) {
        case Cat::scalar: {
            if (auto *vt = dyn_cast<VectorType>(t)) {
                store_vector(addr, vt, v.a, align_at(addr, t));
                break;
            }
            llvm::Type *mt = mem_type(t);
            llvm::Value *x = v.a;
            if (x->getType() != mt) {
                IntType *it = int_repr(t);
                x = it && it->is_signed ? b_.CreateSExt(x, mt) : b_.CreateZExt(x, mt);
            }
            b_.CreateAlignedStore(x, addr, align_at(addr, t));
            break;
        }
        case Cat::pair: {
            auto [pa, pb] = pair_parts(t);
            llvm::StructType *st = pair_mem_t(t);
            store_part(b_.CreateStructGEP(st, addr, 0), pa, v.a);
            store_part(b_.CreateStructGEP(st, addr, 1), pb, v.b);
            break;
        }
        case Cat::aggregate:
            if (v.a != addr) b_.CreateMemCpy(addr, align_at(addr, t), v.a, align_at(v.a, t), size_of(t));
            break;
        case Cat::none: break;
        }
    }

    bool terminated() const { return b_.GetInsertBlock()->hasTerminator(); }

    // 走不到的代码（return / break 后面）：开一个没有前驱的块接着生成，LLVM 会删掉
    void dead_block() { b_.SetInsertPoint(llvm::BasicBlock::Create(ctx_, "dead", fn_)); }

    llvm::BasicBlock *new_block(const char *name) { return llvm::BasicBlock::Create(ctx_, name, fn_); }

    // ------------------------------------------------------------ C 的调用约定（syntax.md 第 17 节；传法是 cinterop/abi.cpp 让 clang 算的）

    llvm::Type *ir_type(const std::string &text) {
        llvm::SMDiagnostic err;
        llvm::Type *t = llvm::parseType(text, err, m_);
        if (!t) llvm::report_fatal_error(llvm::Twine("bad C ABI type '") + text + "' (a compiler bug)");
        return t;
    }

    // 一个传法（和它的 basalt 签名）在这个模块里排出来的函数类型和属性
    const CLower &c_lower(const hir::CPlan &p, const FnType *ft, bool variadic) {
        auto [it, fresh] = c_lowered_.try_emplace(&p);
        CLower &L = it->second;
        if (!fresh) return L;
        using K = hir::CArg::Kind;
        std::vector<llvm::Type *> params;
        llvm::Type *ret = b_.getVoidTy();
        if (p.ret.kind == K::direct || p.ret.kind == K::extend) ret = L.ret = ir_type(p.ret.coerce);
        L.sret = p.ret.kind == K::indirect;
        if (L.sret) params.push_back(ptr_t());
        for (const hir::CArg &a : p.args) {
            L.first.push_back((unsigned)params.size());
            llvm::Type *ct = a.kind == K::direct || a.kind == K::extend ? ir_type(a.coerce) : nullptr;
            L.coerce.push_back(ct);
            if (ct && a.flatten)
                for (llvm::Type *e : cast<llvm::StructType>(ct)->elements()) params.push_back(e);
            else if (ct) params.push_back(ct);
            else if (a.kind == K::indirect) params.push_back(ptr_t());
            L.count.push_back((unsigned)params.size() - L.first.back());
        }
        L.fty = llvm::FunctionType::get(ret, params, variadic);
        llvm::AttributeList al;
        if (p.ret.sext) al = al.addRetAttribute(ctx_, llvm::Attribute::SExt);
        if (p.ret.zext) al = al.addRetAttribute(ctx_, llvm::Attribute::ZExt);
        if (L.sret) {
            llvm::AttrBuilder ab(ctx_);
            ab.addStructRetAttr(mem_type(ft->ret));
            ab.addAttribute(llvm::Attribute::NoAlias);
            ab.addAlignmentAttr(llvm::Align(std::max(1u, p.ret.align)));
            al = al.addParamAttributes(ctx_, 0, ab);
        }
        for (size_t i = 0; i < p.args.size(); i++) {
            const hir::CArg &a = p.args[i];
            if (a.sext) al = al.addParamAttribute(ctx_, L.first[i], llvm::Attribute::SExt);
            if (a.zext) al = al.addParamAttribute(ctx_, L.first[i], llvm::Attribute::ZExt);
            if (a.kind == K::indirect && a.byval) {
                llvm::AttrBuilder ab(ctx_);
                ab.addByValAttr(mem_type(ft->params[i]));
                ab.addAlignmentAttr(llvm::Align(std::max(1u, a.align)));
                al = al.addParamAttributes(ctx_, L.first[i], ab);
            }
        }
        L.attrs = al;
        return L;
    }

    // 内存里的值（addr，类型 t）按 coerce 的样子取出来（同 clang 的 CreateCoercedLoad）：coerce 比它大时经一块临时内存；结构体拆开时一个一个取
    void c_load(llvm::Type *ct, bool flatten, llvm::Value *addr, const Type *t, std::vector<llvm::Value *> &out) {
        uint64_t mem = size_of(t), cs = dl_.getTypeAllocSize(ct);
        llvm::Align al = std::min(align_of(t), dl_.getABITypeAlign(ct));
        if (cs > mem) {
            llvm::Value *tmp = c_temp(ct);
            b_.CreateMemCpy(tmp, dl_.getABITypeAlign(ct), addr, align_of(t), mem);
            addr = tmp;
            al = dl_.getABITypeAlign(ct);
        }
        if (flatten) {
            auto *st = cast<llvm::StructType>(ct);
            const llvm::StructLayout *lay = dl_.getStructLayout(st);
            for (unsigned j = 0; j < st->getNumElements(); j++)
                out.push_back(b_.CreateAlignedLoad(st->getElementType(j), b_.CreateStructGEP(st, addr, j), llvm::commonAlignment(al, lay->getElementOffset(j))));
        } else {
            out.push_back(b_.CreateAlignedLoad(ct, addr, al));
        }
    }
    // 反过来：按 coerce 传进来 / 返回来的值放进内存（addr，类型 t）
    void c_store(llvm::Type *ct, bool flatten, llvm::ArrayRef<llvm::Value *> vals, llvm::Value *addr, const Type *t) {
        uint64_t mem = size_of(t), cs = dl_.getTypeAllocSize(ct);
        bool via = cs > mem;
        llvm::Value *dst = via ? c_temp(ct) : addr;
        llvm::Align al = via ? dl_.getABITypeAlign(ct) : std::min(align_of(t), dl_.getABITypeAlign(ct));
        if (flatten) {
            auto *st = cast<llvm::StructType>(ct);
            const llvm::StructLayout *lay = dl_.getStructLayout(st);
            for (unsigned j = 0; j < vals.size(); j++)
                b_.CreateAlignedStore(vals[j], b_.CreateStructGEP(st, dst, j), llvm::commonAlignment(al, lay->getElementOffset(j)));
        } else {
            b_.CreateAlignedStore(vals[0], dst, al);
        }
        if (via) b_.CreateMemCpy(addr, align_of(t), dst, dl_.getABITypeAlign(ct), mem);
    }
    llvm::Value *c_temp(llvm::Type *ct) {
        llvm::IRBuilderBase::InsertPointGuard guard(b_);
        b_.SetInsertPoint(alloca_point_);
        b_.SetCurrentDebugLocation(llvm::DebugLoc());
        auto *a = b_.CreateAlloca(ct, nullptr, "coerce");
        a->setAlignment(dl_.getABITypeAlign(ct));
        return a;
    }

    // 调 C 的函数：每个实参先放进一块内存，再按传法取出来（SROA 会消掉这层）；变参的部分检查时提升好了，直接传
    Val c_call(const hir::CPlan &p, const FnType *ft, bool variadic, llvm::Value *callee, llvm::ArrayRef<hir::Expr *> call_args, Type *ret_type, Span span,
               llvm::Value *dst) {
        const CLower &L = c_lower(p, ft, variadic);
        using K = hir::CArg::Kind;
        std::vector<llvm::Value *> args(L.fty->getNumParams(), nullptr);
        llvm::Value *sret = nullptr;
        if (L.sret) args[0] = sret = dst && cat(ret_type) == Cat::aggregate ? dst : new_slot(ret_type, "ret");
        for (size_t i = 0; i < call_args.size(); i++) {
            hir::Expr *a = call_args[i];
            if (i >= p.args.size()) {
                args.push_back(value(a).a);
                continue;
            }
            const hir::CArg &ca = p.args[i];
            if (cat(a->type) == Cat::none) {
                emit(a);
                continue;
            }
            llvm::Value *tmp = new_slot(a->type, "carg");
            emit_into(a, tmp);
            if (ca.kind == K::direct || ca.kind == K::extend) {
                std::vector<llvm::Value *> vals;
                c_load(L.coerce[i], ca.flatten, tmp, a->type, vals);
                for (unsigned j = 0; j < vals.size(); j++) args[L.first[i] + j] = vals[j];
            } else if (ca.kind == K::indirect) {
                args[L.first[i]] = tmp; // 已经是一份拷贝：Win64 上被调的可以改它，SysV 的 byval 由后端再压栈
            }
        }
        at(span);
        llvm::CallInst *call = b_.CreateCall(L.fty, callee, args);
        call->setAttributes(L.attrs);
        last_call_ = call;
        if (ret_type->kind == TK::noreturn) {
            b_.CreateUnreachable();
            dead_block();
            return {};
        }
        if (cat(ret_type) == Cat::none) return {};
        llvm::Value *res = sret;
        if (p.ret.kind == K::direct || p.ret.kind == K::extend) {
            res = dst && cat(ret_type) == Cat::aggregate ? dst : new_slot(ret_type, "cret");
            c_store(L.ret, false, {call}, res, ret_type);
        }
        if (!res) return {};
        if (cat(ret_type) == Cat::aggregate) {
            if (dst && dst != res) store(dst, ret_type, {res});
            return {res};
        }
        return load(res, ret_type);
    }

    // *fn 取一个 basalt 函数的地址：给出按 C 约定的转接函数（每个模块一份，internal）；C 的函数就是它自己
    llvm::Value *c_fn_ptr(hir::Function *f, const FnType *ft) {
        if (f->is_extern) return declare(f).fn;
        auto pit = P.c_fn_plans.find(ft);
        if (pit == P.c_fn_plans.end() || !pit->second) return declare(f).fn; // 签名 C 里写不出来：照 basalt 之间的约定
        // 两边的原型一样、又没有要扩展的小整数（C 的约定给 bool / 8、16 位的整数标 zeroext / signext）、也没有按地址 / 按值压栈传的：
        // 不用转接，直接给函数本身（经 *fn 的 #tail 一路尾调用下去要这样，转接函数里的那次调用不是尾调用）。
        // 只比原型不够：SysV 按值压栈的结构体（byval）在 IR 里也是 ptr，和 basalt 传地址的原型一样，传法却不同
        llvm::Function *impl = declare(f).fn;
        auto indirect = [](const hir::CArg &a) { return a.kind == hir::CArg::Kind::indirect || a.flatten; };
        bool plain = !indirect(pit->second->ret) && llvm::none_of(pit->second->args, indirect);
        if (plain && c_lower(*pit->second, ft, false).fty == impl->getFunctionType() && !small_ints(impl->getFunctionType())) return impl;
        llvm::Function *&t = cfn_thunks_[f];
        if (!t) t = c_thunk(f, *pit->second, f->symbol + ".cfn", llvm::GlobalValue::InternalLinkage);
        return t;
    }

    static bool small_ints(llvm::FunctionType *t) {
        auto small = [](llvm::Type *x) { return x->isIntegerTy() && x->getIntegerBitWidth() < 32; };
        if (small(t->getReturnType())) return true;
        for (llvm::Type *p : t->params())
            if (small(p)) return true;
        return false;
    }

    // 按 C 的约定收参数，转成 basalt 之间的约定调 f（只是转接，内联以后就没了）：export 的函数给 C 调的入口、*fn 拿到的地址。
    // 可能在生成别的函数中间造：插入点、调试位置、正在生成的函数都换回去
    llvm::Function *c_thunk(hir::Function *f, const hir::CPlan &p, const std::string &name, llvm::GlobalValue::LinkageTypes linkage) {
        const CLower &L = c_lower(p, f->type, false);
        using K = hir::CArg::Kind;
        FnInfo &impl = declare(f);
        auto *cf = llvm::Function::Create(L.fty, linkage, name, m_);
        cf->setAttributes(L.attrs);
        fn_attrs(cf);
        llvm::IRBuilderBase::InsertPointGuard guard(b_);
        llvm::Function *outer_fn = fn_;
        llvm::Instruction *outer_point = alloca_point_;
        fn_ = cf;
        b_.SetInsertPoint(llvm::BasicBlock::Create(ctx_, "entry", cf));
        b_.SetCurrentDebugLocation(llvm::DebugLoc());
        alloca_point_ = b_.CreateAlloca(b_.getInt8Ty(), nullptr, "alloca.point");
        Type *rt = f->type->ret;
        std::vector<llvm::Value *> args;
        llvm::Value *ret_slot = nullptr;
        if (impl.sret) {
            ret_slot = L.sret ? cf->getArg(0) : new_slot(rt, "ret");
            args.push_back(ret_slot);
        }
        for (size_t i = 0; i < f->type->params.size(); i++) {
            Type *pt = f->type->params[i];
            const hir::CArg &ca = p.args[i];
            llvm::Value *slot = nullptr;
            if (ca.kind == K::indirect) {
                slot = cf->getArg(L.first[i]);
            } else {
                slot = new_slot(pt, "cparam");
                if (ca.kind != K::ignore) {
                    std::vector<llvm::Value *> vals;
                    for (unsigned j = 0; j < L.count[i]; j++) vals.push_back(cf->getArg(L.first[i] + j));
                    c_store(L.coerce[i], ca.flatten, vals, slot, pt);
                }
            }
            switch (cat(pt)) {
            case Cat::scalar: args.push_back(load(slot, pt).a); break;
            case Cat::pair: {
                Val v = load(slot, pt);
                args.push_back(v.a);
                args.push_back(v.b);
                break;
            }
            case Cat::aggregate: args.push_back(slot); break;
            case Cat::none: break;
            }
        }
        llvm::CallInst *call = b_.CreateCall(impl.fn->getFunctionType(), impl.fn, args);
        call->setAttributes(impl.fn->getAttributes());
        if (rt->kind == TK::noreturn) {
            b_.CreateUnreachable();
        } else if (cat(rt) == Cat::none || p.ret.kind == K::ignore) {
            b_.CreateRetVoid();
        } else {
            if (!ret_slot) { // 结果是标量 / 成对的：先放进内存
                ret_slot = L.sret ? cf->getArg(0) : new_slot(rt, "ret");
                store(ret_slot, rt, cat(rt) == Cat::pair ? Val{b_.CreateExtractValue(call, 0), b_.CreateExtractValue(call, 1)} : Val{call});
            }
            if (L.sret) {
                if (ret_slot != cf->getArg(0)) store(cf->getArg(0), rt, {ret_slot});
                b_.CreateRetVoid();
            } else {
                std::vector<llvm::Value *> vals;
                c_load(L.ret, false, ret_slot, rt, vals);
                b_.CreateRet(vals[0]);
            }
        }
        alloca_point_->eraseFromParent();
        alloca_point_ = outer_point;
        fn_ = outer_fn;
        return cf;
    }

    // ------------------------------------------------------------ 检查（debug 档）和 panic

    llvm::Constant *file_name(Span s) { return string_global(s.file ? sources_.get(s.file).path : "?"); }

    // cond 成立就继续；不成立的那路（冷的）调 fail 生成的 panic。向量的检查（溢出、除以 0……）是每个分量都要成立
    template <class F> void require(llvm::Value *ok, F fail) {
        if (ok->getType()->isVectorTy()) ok = b_.CreateAndReduce(ok);
        llvm::BasicBlock *pass = new_block("check.ok"), *bad = new_block("check.fail");
        b_.CreateCondBr(ok, pass, bad, llvm::MDBuilder(ctx_).createLikelyBranchWeights());
        b_.SetInsertPoint(bad);
        fail();
        b_.CreateUnreachable();
        b_.SetInsertPoint(pass);
    }

    void panic(const char *msg, Span s) {
        llvm::Function *f = rt("bs_panic", b_.getVoidTy(), {ptr_t(), ptr_t(), b_.getInt32Ty()}, true);
        b_.CreateCall(f, {string_global(msg), file_name(s), b_.getInt32(line(s))});
    }

    bool checks() const { return !o_.release; }

    // ------------------------------------------------------------ 覆盖率（--coverage，第八批；映射和报告在 coverage.cpp）
    // 一段代码一个计数：函数入口、if / switch / 条件表达式的每一支、and / or 的右边、循环体和 continue 的那段、贴进来的代码、
    // defer 的体，还有跳出（return / break / continue / yield / unreachable）以后块里剩下的语句。都是真的计数，不用映射里的
    // 表达式（自己定的：多几次加法，换来跟着生成走、不用另算控制流；clang 用表达式省计数）。只插用户自己的包里的文件；
    // 贴进来的 inline fn 的代码在插计数的文件里时也记（区域记在它的文件里，只被贴、没被调的 inline fn 不至于全报没跑到），std 的不记

    void cov_begin(const hir::Function *f) {
        if (!o_.coverage || !f->body || !o_.coverage->count(f->span.file) || f->body->span.file != f->span.file) return;
        cov_.emplace();
        cov_->rec.name = fn_->getName().str();
        cov_->rec.file = f->span.file;
        cov_->name = llvm::createPGOFuncNameVar(*fn_, cov_->rec.name);
    }
    // 这里开始一段代码，区域是 [from 的开头, to 的末尾)。key 认它：同一段生成几次的（defer 的体每个出口抄一份）用同一个计数。
    // 走不到的（跳出以后的）只记区域不插计数：报告里是 0
    void cov_count(const void *key, Span from, Span to) {
        if (!cov_ || !from.file || to.file != from.file || !o_.coverage->count(from.file)) return;
        auto [it, fresh] = cov_->ids.try_emplace(key, cov_->rec.counters);
        if (fresh) {
            const SourceFile &sf = sources_.get(from.file);
            cov_->rec.counters++;
            cov_->rec.regions.push_back(
                CoverageRegion{it->second, from.file, (u32)sf.line_of(from.begin), (u32)sf.col_of(from.begin), (u32)sf.line_of(to.end), (u32)sf.col_of(to.end)});
        }
        if (terminated()) return;
        // 计数的个数、函数的哈希函数生成完才知道：先写 0，cov_end 填
        cov_->incs.push_back(cast<llvm::CallInst>(b_.CreateIntrinsic(I::instrprof_increment, {}, {cov_->name, b_.getInt64(0), b_.getInt32(0), b_.getInt32(it->second)})));
    }
    void cov_count(const void *key, Span s) { cov_count(key, s, s); }
    // 条件跳转：开了覆盖率时真、假两条边各放一个小块插计数，映射里记分支区域（按分支的覆盖率）。
    // 返回两条边最后跳出的块（汇合处的 phi 按它们记来处）
    std::pair<llvm::BasicBlock *, llvm::BasicBlock *> cond_br(llvm::Value *c, llvm::BasicBlock *t, llvm::BasicBlock *f, const hir::Expr *cond) {
        Span s = cond ? cond->span : Span{};
        if (!cov_ || !s.file || !o_.coverage->count(s.file)) {
            b_.CreateCondBr(c, t, f);
            llvm::BasicBlock *bb = b_.GetInsertBlock();
            return {bb, bb};
        }
        const SourceFile &sf = sources_.get(s.file);
        u32 tc = cov_->rec.counters++, fc = cov_->rec.counters++;
        CoverageRegion r{tc, s.file, (u32)sf.line_of(s.begin), (u32)sf.col_of(s.begin), (u32)sf.line_of(s.end), (u32)sf.col_of(s.end)};
        r.false_counter = fc;
        cov_->rec.regions.push_back(r);
        llvm::BasicBlock *bt = new_block("cov.true"), *bf = new_block("cov.false");
        b_.CreateCondBr(c, bt, bf);
        for (auto [bb, id, to] : {std::tuple{bt, tc, t}, std::tuple{bf, fc, f}}) {
            b_.SetInsertPoint(bb);
            cov_->incs.push_back(cast<llvm::CallInst>(b_.CreateIntrinsic(I::instrprof_increment, {}, {cov_->name, b_.getInt64(0), b_.getInt32(0), b_.getInt32(id)})));
            b_.CreateBr(to);
        }
        return {bt, bf};
    }
    void cov_exit() {
        if (cov_) cov_->exits++;
    }
    void cov_end() {
        if (!cov_) return;
        CoverageFunction &r = cov_->rec;
        std::string shape; // 哈希按区域算：改了代码对不上旧的计数（0 留给没生成的函数）
        for (const CoverageRegion &g : r.regions)
            shape += std::to_string(g.counter) + '@' + std::to_string(g.file) + ':' + std::to_string(g.line1) + '.' + std::to_string(g.col1) + '-' + std::to_string(g.line2) + '.' + std::to_string(g.col2) + ';';
        r.hash = llvm::MD5Hash(shape) | 1;
        for (llvm::CallInst *c : cov_->incs) {
            c->setArgOperand(1, b_.getInt64(r.hash));
            c->setArgOperand(2, b_.getInt32(r.counters));
        }
        if (!r.regions.empty()) cov_fns_.push_back(std::move(r));
        cov_.reset();
    }

    // ------------------------------------------------------------ 语句

    void block(hir::Block *blk) {
        llvm::DIScope *outer = scope_;
        llvm::DILocation *outer_at = inlined_at_;
        u32 outer_file = ctx_file_;
        bool pushed = false, popped = false;
        InlineCtx saved{};
        if (o_.debug_info && scope_) {
            if (blk->inlined) { // 贴进来的 inline fn：作用域换成它的函数，位置带 inlinedAt（调用处）
                inline_stack_.push_back({scope_, inlined_at_, ctx_file_});
                pushed = true;
                inlined_at_ = llvm::DILocation::get(ctx_, line(blk->call_site), col(blk->call_site), scope_for(blk->call_site.file), inlined_at_);
                scope_ = inline_subprogram(blk->inlined);
                ctx_file_ = blk->inlined->span.file;
            } else if (blk->back_to_caller && !inline_stack_.empty()) { // 体里贴回来的尾随块：回到调用方
                saved = inline_stack_.back();
                inline_stack_.pop_back();
                popped = true;
                scope_ = saved.scope;
                inlined_at_ = saved.inlined_at;
                ctx_file_ = saved.file;
            }
            if (!blk->inlined && blk->span.file && blk != cur_->body)
                scope_ = di_.createLexicalBlock(cast<llvm::DIScope>(scope_), file(blk->span.file), line(blk->span), col(blk->span));
        }
        // 贴回来的尾随块跑的次数和外面不一样（在 inline fn 的循环里）；贴进来的 inline fn 本身不算（它的 span 是调用处，体由只转一圈的循环体计）
        if (blk->back_to_caller) cov_count(blk, blk->span);
        scopes_.emplace_back();
        for (size_t i = 0; i < blk->stmts.size(); i++) {
            // return / break / continue 以后剩下的语句走不到（没有 goto）：不生成（同 clang 跳过 return 后面没有标号的代码）。
            // 生成的话 -O0 不删，里面调的函数还是链接的依赖：`if (builtin.os == .windows) return …;` 后面的 Linux 调用会在 Windows 上链接不过。
            // 覆盖率不受影响：跳出以后的区域在下面登记过、计数永远是 0
            if (terminated()) break;
            unsigned exits = cov_ ? cov_->exits : 0;
            stmt(blk->stmts[i]);
            // 这条语句里有跳出：后面剩下的语句另一个计数（跳出以后走不到的是 0）。区域从这条语句的末尾开始（同 clang 的间隙区域）：
            // 一行跑了几次按这行上各区域的最大值算，从下一条的开头算的话那行还套在外面的区域里，走不到也算跑过
            if (cov_ && cov_->exits != exits && i + 1 < blk->stmts.size()) {
                Span done = blk->stmts[i]->span;
                cov_count(&blk->stmts[i + 1], Span{done.file, done.end, done.end}, blk->span);
            }
        }
        if (!terminated()) run_defers(scopes_.size() - 1);
        scopes_.pop_back();
        if (pushed) inline_stack_.pop_back();
        if (popped) inline_stack_.push_back(saved);
        scope_ = outer;
        inlined_at_ = outer_at;
        ctx_file_ = outer_file;
    }

    // 倒序跑 [from, 末尾) 这几层作用域登记的 defer（每个出口各抄一份，syntax.md 第 10 节）。
    // errdefer 只在出错的出口跑：path 是 ok 的不跑、err 的跑、unknown 的按 code（返回值里的错误编号）不是 0 时跑；
    // errdefer |e| 的 e 就是 code
    void run_defers(size_t from, hir::ErrPath path = hir::ErrPath::ok, llvm::Value *code = nullptr) {
        for (size_t i = scopes_.size(); i-- > from;) {
            std::vector<hir::DeferStmt *> defers = scopes_[i]; // 拷一份：跑 defer 的体时作用域栈会变
            for (auto it = defers.rbegin(); it != defers.rend(); ++it) {
                hir::DeferStmt *d = *it;
                if (d->on_error && path == hir::ErrPath::ok) continue;
                if (terminated()) dead_block();
                llvm::Value *outer_err = cur_err_;
                cur_err_ = code;
                if (d->on_error && path == hir::ErrPath::unknown) {
                    llvm::BasicBlock *run = new_block("errdefer"), *after = new_block("errdefer.end");
                    b_.CreateCondBr(b_.CreateICmpNE(code, b_.getInt16(0)), run, after);
                    b_.SetInsertPoint(run);
                    cov_count(d->body, d->body->span); // 每个出口抄一份，用同一个计数
                    stmt(d->body);
                    if (!terminated()) b_.CreateBr(after);
                    b_.SetInsertPoint(after);
                } else {
                    cov_count(d->body, d->body->span);
                    stmt(d->body);
                }
                cur_err_ = outer_err;
            }
        }
    }

    void stmt(hir::Stmt *s) {
        at(s->span);
        switch (s->kind) {
        case hir::SK::expr: emit(cast<hir::ExprStmt>(s)->expr); break;
        case hir::SK::var: {
            auto *v = cast<hir::VarStmt>(s);
            hir::Local *l = v->local;
            llvm::Value *slot = new_slot(l->type, l->name);
            if (l->align) cast<llvm::AllocaInst>(slot)->setAlignment(std::max(align_of(l->type), llvm::Align(l->align))); // @align(64)
            locals_[l] = slot;
            if (o_.debug_info && !l->hidden && l->name != "_") {
                auto *var = di_.createAutoVariable(cast<llvm::DIScope>(scope_), l->name, file(l->span.file), line(l->span), di_type(l->type), true);
                di_.insertDeclare(slot, var, di_.createExpression(), llvm::DILocation::get(ctx_, line(l->span), col(l->span), scope_, inlined_at_), b_.GetInsertBlock());
            }
            if (v->init) emit_into(v->init, slot);
            else if (checks()) b_.CreateMemSet(slot, b_.getInt8(0xAA), size_of(l->type), align_of(l->type)); // undefined：debug 档填 0xAA
            break;
        }
        case hir::SK::assign: {
            auto *a = cast<hir::AssignStmt>(s);
            llvm::Value *dst = place(a->lhs);
            if (cat(a->lhs->type) == Cat::aggregate) {
                // 右边可能读左边（v = .{ .x = v.y, .y = v.x }）：先算进临时的，再拷过去
                llvm::Value *tmp = new_slot(a->lhs->type, "tmp");
                emit_into(a->rhs, tmp);
                store(dst, a->lhs->type, {tmp});
            } else {
                store(dst, a->lhs->type, emit(a->rhs));
            }
            break;
        }
        case hir::SK::compound_assign: {
            auto *a = cast<hir::CompoundAssign>(s);
            llvm::Value *dst = place(a->lhs);
            Val cur = load(dst, a->lhs->type);
            Val rhs = emit(a->rhs);
            at(s->span);
            store(dst, a->lhs->type, {binop(a->op, a->lhs->type, cur.a, rhs.a, a->rhs->type, s->span)});
            break;
        }
        case hir::SK::block: block(cast<hir::Block>(s)); break;
        case hir::SK::if_: {
            auto *i = cast<hir::IfStmt>(s);
            llvm::Value *c = emit(i->cond).a;
            llvm::BasicBlock *then = new_block("if.then"), *end = new_block("if.end");
            llvm::BasicBlock *els = i->otherwise ? new_block("if.else") : end;
            cond_br(c, then, els, i->cond);
            b_.SetInsertPoint(then);
            cov_count(i->then, i->then->span);
            stmt_scoped(i->then);
            if (!terminated()) b_.CreateBr(end);
            if (i->otherwise) {
                b_.SetInsertPoint(els);
                cov_count(i->otherwise, i->otherwise->span);
                stmt_scoped(i->otherwise);
                if (!terminated()) b_.CreateBr(end);
            }
            b_.SetInsertPoint(end);
            break;
        }
        case hir::SK::while_: {
            auto *w = cast<hir::WhileStmt>(s);
            // @float_mode 写在循环上：只管这个循环里的浮点运算（出来以后照函数的）
            llvm::FastMathFlags outer_fmf = b_.getFastMathFlags();
            if (w->float_mode) b_.setFastMathFlags(w->float_mode == 1 ? llvm::FastMathFlags::getFast() : llvm::FastMathFlags());
            // @vectorize(.independent)：循环里新生成的块里读写内存的指令都标上这个访问组（生成完再标）
            llvm::MDNode *group = w->independent ? llvm::MDNode::getDistinct(ctx_, {}) : nullptr;
            std::set<llvm::BasicBlock *> before;
            if (group)
                for (llvm::BasicBlock &bb : *b_.GetInsertBlock()->getParent()) before.insert(&bb);
            llvm::BasicBlock *cond = new_block(w->once ? "block" : "while.cond"), *body = new_block("while.body"),
                             *cont = w->cont ? new_block("while.cont") : cond, *end = new_block("while.end");
            b_.CreateBr(cond);
            b_.SetInsertPoint(cond);
            if (w->cond) {
                at(w->cond->span);
                cond_br(emit(w->cond).a, body, end, w->cond);
            } else {
                b_.CreateBr(body);
            }
            b_.SetInsertPoint(body);
            loops_.push_back({w, end, w->once ? end : cont, scopes_.size()});
            cov_count(w->body, w->body->span);
            stmt_scoped(w->body);
            llvm::MDNode *md = loop_md(w, group);
            if (!terminated()) {
                auto *br = b_.CreateBr(w->once ? end : cont);
                if (md && !w->cont && !w->once) br->setMetadata(llvm::LLVMContext::MD_loop, md); // 回到开头的那条边
            }
            if (w->cont) {
                b_.SetInsertPoint(cont);
                at(w->cont->span);
                cov_count(w->cont, w->cont->span);
                stmt_scoped(w->cont);
                if (!terminated()) {
                    auto *br = b_.CreateBr(cond);
                    if (md) br->setMetadata(llvm::LLVMContext::MD_loop, md);
                }
            }
            loops_.pop_back();
            if (group) // 这个循环生成的块（end 以外新加的）里读写内存的指令：标上访问组，llvm.loop.parallel_accesses 指着它
                for (llvm::BasicBlock &bb : *end->getParent())
                    if (&bb != end && !before.count(&bb))
                        for (llvm::Instruction &in : bb)
                            if (in.mayReadOrWriteMemory()) in.setMetadata(llvm::LLVMContext::MD_access_group, group);
            b_.setFastMathFlags(outer_fmf);
            b_.SetInsertPoint(end);
            break;
        }
        case hir::SK::break_: case hir::SK::continue_: {
            cov_exit();
            const hir::WhileStmt *target = s->kind == hir::SK::break_ ? cast<hir::BreakStmt>(s)->target : cast<hir::ContinueStmt>(s)->target;
            for (auto it = loops_.rbegin(); it != loops_.rend(); ++it) {
                if (it->loop != target) continue;
                if (auto *br = dyn_cast<hir::BreakStmt>(s); br && br->path != hir::ErrPath::ok) // 贴进来的 inline fn 出错跳出：errdefer 也跑
                    run_defers(it->depth, br->path, br->code ? value(br->code).a : nullptr);
                else
                    run_defers(it->depth);
                if (!terminated()) b_.CreateBr(s->kind == hir::SK::break_ ? it->brk : it->cont);
                break;
            }
            break;
        }
        case hir::SK::return_: {
            cov_exit();
            auto *r = cast<hir::ReturnStmt>(s);
            auto *tc = llvm::dyn_cast_or_null<hir::Call>(r->value);
            auto *tv = llvm::dyn_cast_or_null<hir::CallValue>(r->value);
            if ((tc && tc->tail) || (tv && tv->tail)) {
                // return #tail f(x) / p(x)：musttail，调用后面紧跟 ret 它的结果（原型一样、没有 defer 是检查时查过的）；
                // 成对的结果拆开的那几条（extractvalue）删掉：直接把调用的结果原样返回
                last_call_ = nullptr;
                emit(r->value);
                llvm::CallInst *ci = last_call_; // 原型对不上（检查时按类型查过）会被 IR 的校验当编译器的错报出来
                ci->setTailCallKind(llvm::CallInst::TCK_MustTail);
                llvm::BasicBlock *bb = ci->getParent();
                while (&bb->back() != ci) bb->back().eraseFromParent();
                b_.SetInsertPoint(bb);
                if (ci->getType()->isVoidTy()) b_.CreateRetVoid();
                else b_.CreateRet(ci);
                break;
            }
            // 返回值先算好，再跑 defer（defer 改了变量也不影响返回的值）。任务的结果写进 promise 的第 0 个字段
            const StructType *task = coro_ ? coro_->task : nullptr;
            llvm::Value *out = task ? b_.CreateStructGEP(struct_type(task), coro_->promise, field_slot(task, 0)) : sret_;
            Val v;
            if (r->value) {
                if (cat(r->value->type) == Cat::aggregate) emit_into(r->value, out);
                else v = emit(r->value);
                if (task && cat(r->value->type) != Cat::aggregate) store(out, r->value->type, v);
            }
            // 返回错误联合：错误编号给 errdefer 用（不知道是不是错误的按它判）
            llvm::Value *code = nullptr;
            if (auto *u = dyn_cast<ErrorUnionType>(task ? cur_->output : cur_->type->ret); u && r->path != hir::ErrPath::ok) {
                switch (cat(u)) {
                case Cat::scalar: code = v.a; break;
                case Cat::pair: code = v.b; break;
                default: code = b_.CreateAlignedLoad(b_.getInt16Ty(), b_.CreateStructGEP(eu_mem_t(u), out, 1), llvm::Align(2)); break;
                }
            }
            run_defers(0, r->path, code);
            if (terminated()) break;
            if (coro_) { // 协程的 return：最后一次挂起（任务转去跑等它的）
                at(s->span);
                coro_final();
                break;
            }
            at(s->span);
            Type *rt = cur_->type->ret;
            switch (cat(rt)) {
            case Cat::scalar: b_.CreateRet(v.a); break;
            case Cat::pair: {
                llvm::Value *agg = llvm::PoisonValue::get(pair_val_t(cur_->type->ret));
                agg = b_.CreateInsertValue(agg, v.a, 0);
                agg = b_.CreateInsertValue(agg, v.b, 1);
                b_.CreateRet(agg);
                break;
            }
            default: b_.CreateRetVoid(); break;
            }
            break;
        }
        case hir::SK::defer: scopes_.back().push_back(cast<hir::DeferStmt>(s)); break;
        case hir::SK::yield: { // 值写进 promise、挂起
            cov_exit(); // 后面的只在被恢复时跑
            auto *y = cast<hir::YieldStmt>(s);
            const StructType *task = coro_->task;
            // 流：写进 promise 的第 0 个字段，对称转移回等它的（和 final 一样的小函数）；生成器：写进 promise、回到 resume 它的
            llvm::Value *out = task ? b_.CreateStructGEP(struct_type(task), coro_->promise, field_slot(task, 0)) : coro_->promise;
            if (cat(y->value->type) == Cat::aggregate) emit_into(y->value, out);
            else store(out, y->value->type, emit(y->value));
            at(s->span);
            if (task) coro_suspend(false, coro_wrapper(task, true), coro_->promise);
            else coro_suspend(false);
            break;
        }
        case hir::SK::err_trace: {
            // 错误返回追踪（debug 档）：bs_err_trace(begin, 文件, 行, 函数名)
            if (!checks()) break;
            llvm::Function *f = rt("bs_err_trace", b_.getVoidTy(), {b_.getInt1Ty(), ptr_t(), b_.getInt32Ty(), ptr_t()});
            f->addParamAttr(0, llvm::Attribute::ZExt); // C 的 bool
            llvm::CallInst *call = b_.CreateCall(f, {b_.getInt1(cast<hir::ErrTraceStmt>(s)->begin), file_name(s->span), b_.getInt32(line(s->span)), string_global(cur_->display)});
            call->addParamAttr(0, llvm::Attribute::ZExt);
            break;
        }
        case hir::SK::unreachable:
            cov_exit();
            if (checks()) panic("reached unreachable code", s->span);
            b_.CreateUnreachable();
            break;
        case hir::SK::switch_: switch_stmt(cast<hir::SwitchStmt>(s)); break;
        case hir::SK::same_len: {
            if (!checks()) break;
            auto *c = cast<hir::SameLenStmt>(s);
            llvm::Value *a = emit(c->a).a, *b = emit(c->b).a;
            require(b_.CreateICmpEQ(a, b), [&] {
                llvm::Function *f = rt("bs_panic_same_len", b_.getVoidTy(), {usize_t(), usize_t(), ptr_t(), b_.getInt32Ty()}, true);
                b_.CreateCall(f, {a, b, file_name(s->span), b_.getInt32(line(s->span))});
            });
            break;
        }
        }
    }

    // switch：LLVM 的 switch 指令；区间小的展开成一个个值，大的在默认分支里按顺序比；
    // 没有 else 时穷尽过，默认分支是 unreachable（debug 档先 panic：枚举 / 联合里放了不是成员的值）
    void switch_stmt(hir::SwitchStmt *sw) {
        llvm::Value *key = value(sw->subject).a;
        at(sw->span);
        IntType *it = int_repr(sw->subject->type);
        bool sg = it && it->is_signed;
        llvm::BasicBlock *dflt = new_block("switch.default"), *end = new_block("switch.end");
        llvm::SwitchInst *inst = b_.CreateSwitch(key, dflt, (unsigned)sw->cases.size());
        std::vector<std::pair<llvm::BasicBlock *, const std::pair<llvm::APInt, llvm::APInt> *>> big;
        for (const hir::SwitchCase &c : sw->cases) {
            llvm::BasicBlock *bb = new_block("switch.case");
            for (const llvm::APInt &v : c.values) inst->addCase(b_.getInt(v), bb);
            for (const std::string &name : c.errors) inst->addCase(b_.getInt16(P.error_code(name)), bb);
            for (const auto &r : c.ranges) {
                llvm::APInt n = r.second - r.first;
                if (n.ult(64)) {
                    for (llvm::APInt v = r.first;; ++v) {
                        inst->addCase(b_.getInt(v), bb);
                        if (v == r.second) break;
                    }
                } else {
                    big.push_back({bb, &r});
                }
            }
            b_.SetInsertPoint(bb);
            cov_count(c.body, c.body->span);
            stmt_scoped(c.body);
            if (!terminated()) b_.CreateBr(end);
        }
        b_.SetInsertPoint(dflt);
        for (auto &[bb, r] : big) {
            llvm::Value *lo = sg ? b_.CreateICmpSGE(key, b_.getInt(r->first)) : b_.CreateICmpUGE(key, b_.getInt(r->first));
            llvm::Value *hi = sg ? b_.CreateICmpSLE(key, b_.getInt(r->second)) : b_.CreateICmpULE(key, b_.getInt(r->second));
            llvm::BasicBlock *next = new_block("switch.range");
            b_.CreateCondBr(b_.CreateAnd(lo, hi), bb, next);
            b_.SetInsertPoint(next);
        }
        if (sw->otherwise) {
            cov_count(sw->otherwise, sw->otherwise->span);
            stmt_scoped(sw->otherwise);
            if (!terminated()) b_.CreateBr(end);
        } else {
            if (checks()) panic("switch got a value it doesn't handle (an enum or union holding a value that isn't one of its members)", sw->span);
            b_.CreateUnreachable();
        }
        b_.SetInsertPoint(end);
    }

    // if / while 的体：自己一层作用域（体是一条语句时，它登记的 defer 在体结束时跑）
    void stmt_scoped(hir::Stmt *s) {
        if (isa<hir::Block>(s)) return stmt(s);
        scopes_.emplace_back();
        stmt(s);
        if (!terminated()) run_defers(scopes_.size() - 1);
        scopes_.pop_back();
    }

    // ------------------------------------------------------------ 表达式

    // 表达式的值（结构体 / 数组：如果本来就是一个位置，直接给位置的地址，别改它；不是的话算进临时的）
    Val emit(hir::Expr *e) {
        switch (cat(e->type)) {
        case Cat::aggregate: {
            if (is_place(e)) return {place(e)};
            llvm::Value *tmp = new_slot(e->type, "tmp");
            emit_into(e, tmp);
            return {tmp};
        }
        case Cat::none:
            if (auto *c = dyn_cast<hir::Call>(e)) call(c, nullptr);
            else if (!isa<hir::Undef>(e)) value(e);
            return {};
        default: return value(e);
        }
    }

    // 把 e 的值写进 dst（结构体、数组按字段写，不经临时）
    void emit_into(hir::Expr *e, llvm::Value *dst) {
        if (cat(e->type) != Cat::aggregate) {
            store(dst, e->type, emit(e));
            return;
        }
        switch (e->kind) {
        case hir::EK::struct_init: {
            auto *si = cast<hir::StructInit>(e);
            auto *st = cast<StructType>(e->type);
            for (size_t i = 0; i < si->fields.size(); i++) emit_into(si->fields[i], field_addr(st, dst, i));
            return;
        }
        case hir::EK::array_init: {
            auto *ai = cast<hir::ArrayInit>(e);
            llvm::Type *lt = mem_type(e->type);
            for (size_t i = 0; i < ai->elems.size(); i++) emit_into(ai->elems[i], b_.CreateConstInBoundsGEP2_64(lt, dst, 0, i));
            return;
        }
        case hir::EK::call: call(cast<hir::Call>(e), dst); return;
        case hir::EK::iface_call: iface_call(cast<hir::IfaceCall>(e), dst); return;
        case hir::EK::call_value: call_value(cast<hir::CallValue>(e), dst); return;
        case hir::EK::union_init: {
            auto *ui = cast<hir::UnionInit>(e);
            auto *ut = cast<UnionType>(e->type);
            llvm::StructType *lt = union_type(ut);
            b_.CreateAlignedStore(mem_int(ut->tag, ut->tag->members[ui->variant].value), b_.CreateStructGEP(lt, dst, 0), align_of(ut->tag));
            if (ui->payload) emit_into(ui->payload, b_.CreateStructGEP(lt, dst, 1));
            return;
        }
        case hir::EK::stmt_expr: {
            auto *se = cast<hir::StmtExpr>(e);
            stmt(se->body);
            if (terminated()) dead_block();
            emit_into(se->value, dst);
            return;
        }
        case hir::EK::opt_wrap: {
            // 放在内存里的 ?T：值写进第 0 个字段、有没有写 1
            auto *ot = cast<OptionalType>(e->type);
            llvm::StructType *lt = opt_mem_t(ot);
            emit_into(cast<hir::OptWrap>(e)->value, b_.CreateStructGEP(lt, dst, 0));
            b_.CreateStore(b_.getInt8(1), b_.CreateStructGEP(lt, dst, 1));
            return;
        }
        case hir::EK::opt_none: b_.CreateMemSet(dst, b_.getInt8(0), size_of(e->type), align_of(e->type)); return;
        case hir::EK::err_wrap_ok: {
            // 放在内存里的 E!T：值写进第 0 个字段、错误编号写 0
            llvm::StructType *lt = eu_mem_t(cast<ErrorUnionType>(e->type));
            emit_into(cast<hir::ErrWrapOk>(e)->value, b_.CreateStructGEP(lt, dst, 0));
            b_.CreateStore(b_.getInt16(0), b_.CreateStructGEP(lt, dst, 1));
            return;
        }
        case hir::EK::err_wrap_err: {
            llvm::StructType *lt = eu_mem_t(cast<ErrorUnionType>(e->type));
            llvm::Value *code = value(cast<hir::ErrWrapErr>(e)->code).a;
            b_.CreateMemSet(dst, b_.getInt8(0), size_of(e->type), align_of(e->type));
            b_.CreateStore(code, b_.CreateStructGEP(lt, dst, 1));
            return;
        }
        case hir::EK::if_expr: {
            auto *i = cast<hir::IfExpr>(e);
            llvm::BasicBlock *then = new_block("if.then"), *els = new_block("if.else"), *end = new_block("if.end");
            cond_br(value(i->cond).a, then, els, i->cond);
            b_.SetInsertPoint(then);
            cov_count(i->then, i->then->span);
            emit_into(i->then, dst);
            b_.CreateBr(end);
            b_.SetInsertPoint(els);
            cov_count(i->otherwise, i->otherwise->span);
            emit_into(i->otherwise, dst);
            b_.CreateBr(end);
            b_.SetInsertPoint(end);
            return;
        }
        case hir::EK::cast: // 放在内存里的值换个类型（E![]u8 → E![]const u8、E1!T → E2!T……）：表示一样，照写进去
            emit_into(cast<hir::Cast>(e)->value, dst);
            return;
        case hir::EK::undef: return; // 不写：内存里是什么就是什么
        case hir::EK::intrinsic: store(dst, e->type, intrinsic(cast<hir::Intrinsic>(e))); return; // 放在内存里的结果（#bit_cast 成结构体、#checked_add 的 ?i128）
        // 剩下的都是位置一类（变量、字段、下标、载荷、可选的值）：place() 自己会把不是位置的左边算进临时的
        default: store(dst, e->type, {place(e)}); return;
        }
    }

    static bool is_place(const hir::Expr *e) {
        switch (e->kind) {
        case hir::EK::local: case hir::EK::global: case hir::EK::deref: return true;
        case hir::EK::field: return is_place(cast<hir::FieldRef>(e)->base);
        case hir::EK::payload: return is_place(cast<hir::PayloadRef>(e)->base);
        case hir::EK::opt_value: {
            auto *ov = cast<hir::OptValue>(e);
            return !cast<OptionalType>(ov->opt->type)->is_pointer() && is_place(ov->opt);
        }
        case hir::EK::err_value: return is_place(cast<hir::ErrValue>(e)->eu);
        case hir::EK::index: {
            auto *i = cast<hir::IndexRef>(e);
            return !elems_inline(i->base->type) || is_place(i->base);
        }
        default: return false;
        }
    }

    // 循环属性的 llvm.loop 元数据（同 clang 的 #pragma clang loop）；没写属性是空。group：@vectorize(.independent) 的访问组
    llvm::MDNode *loop_md(const hir::WhileStmt *w, llvm::MDNode *group) {
        if (w->unroll == 0 && w->vectorize < 0) return nullptr;
        auto str = [&](const char *s) { return (llvm::Metadata *)llvm::MDString::get(ctx_, s); };
        auto num = [&](llvm::Constant *c) { return (llvm::Metadata *)llvm::ConstantAsMetadata::get(c); };
        llvm::SmallVector<llvm::Metadata *, 4> ops{nullptr}; // 第 0 个指回自己
        if (w->unroll == -1) ops.push_back(llvm::MDNode::get(ctx_, {str("llvm.loop.unroll.full")}));
        else if (w->unroll == 1) ops.push_back(llvm::MDNode::get(ctx_, {str("llvm.loop.unroll.disable")}));
        else if (w->unroll > 1) ops.push_back(llvm::MDNode::get(ctx_, {str("llvm.loop.unroll.count"), num(b_.getInt32(w->unroll))}));
        if (w->vectorize == 0) {
            ops.push_back(llvm::MDNode::get(ctx_, {str("llvm.loop.vectorize.width"), num(b_.getInt32(1))}));
            ops.push_back(llvm::MDNode::get(ctx_, {str("llvm.loop.interleave.count"), num(b_.getInt32(1))}));
        } else if (w->vectorize == 1) {
            ops.push_back(llvm::MDNode::get(ctx_, {str("llvm.loop.vectorize.enable"), num(b_.getTrue())}));
            if (w->vector_width) ops.push_back(llvm::MDNode::get(ctx_, {str("llvm.loop.vectorize.width"), num(b_.getInt32(w->vector_width))}));
        }
        if (group) ops.push_back(llvm::MDNode::get(ctx_, {str("llvm.loop.parallel_accesses"), group}));
        llvm::MDNode *md = llvm::MDNode::getDistinct(ctx_, ops);
        md->replaceOperandWith(0, md);
        return md;
    }

    // ------------------------------------------------------------ 内建（hir::Intrinsic，syntax.md 第 11 节的表）

    // 原子：内存序、运算是检查时定好的 u8 常量（check/meta.cpp 的 atomic_builtin）
    static llvm::AtomicOrdering atomic_order(const hir::Expr *e) {
        switch (cast<hir::IntConst>(e)->value.getZExtValue()) {
        case 0: return llvm::AtomicOrdering::Monotonic;
        case 1: return llvm::AtomicOrdering::Acquire;
        case 2: return llvm::AtomicOrdering::Release;
        case 3: return llvm::AtomicOrdering::AcquireRelease;
        default: return llvm::AtomicOrdering::SequentiallyConsistent;
        }
    }

    // 在内存里的表示上做（bool 是 i8），对齐按大小（原子操作要自然对齐）
    Val atomic(hir::Intrinsic *x, const std::vector<Val> &v) {
        if (x->op == hir::Intr::fence) {
            b_.CreateFence(atomic_order(x->args[0]));
            return {};
        }
        if (x->op == hir::Intr::spin_hint) {
            b_.CreateIntrinsic(llvm::Intrinsic::x86_sse2_pause, llvm::ArrayRef<llvm::Type *>{}, llvm::ArrayRef<llvm::Value *>{});
            return {};
        }
        const Type *t = cast<PointerType>(x->args[0]->type)->elem;
        llvm::Type *mt = mem_type(t), *vt = value_type(t);
        llvm::Align al(type_size(t));
        llvm::Value *p = v[0].a;
        IntType *it = int_repr(t);
        auto to_mem = [&](llvm::Value *a) { return a->getType() == mt ? a : it && it->is_signed ? b_.CreateSExt(a, mt) : b_.CreateZExt(a, mt); };
        auto from_mem = [&](llvm::Value *m) { return mt == vt ? m : b_.CreateTrunc(m, vt); };
        switch (x->op) {
        case hir::Intr::atomic_load: {
            auto *l = b_.CreateAlignedLoad(mt, p, al);
            l->setAtomic(atomic_order(x->args[1]));
            return {from_mem(l)};
        }
        case hir::Intr::atomic_store: {
            auto *st = b_.CreateAlignedStore(to_mem(v[1].a), p, al);
            st->setAtomic(atomic_order(x->args[2]));
            return {};
        }
        case hir::Intr::atomic_rmw: {
            using B = llvm::AtomicRMWInst::BinOp;
            bool fl = t->is_float(), sg = it && it->is_signed;
            B op = B::Xchg;
            switch (cast<hir::IntConst>(x->args[1])->value.getZExtValue()) {
            case 1: op = fl ? B::FAdd : B::Add; break;
            case 2: op = fl ? B::FSub : B::Sub; break;
            case 3: op = B::And; break;
            case 4: op = B::Or; break;
            case 5: op = B::Xor; break;
            case 6: op = B::Nand; break;
            case 7: op = fl ? B::FMin : sg ? B::Min : B::UMin; break;
            case 8: op = fl ? B::FMax : sg ? B::Max : B::UMax; break;
            default: break;
            }
            return {from_mem(b_.CreateAtomicRMW(op, p, to_mem(v[2].a), al, atomic_order(x->args[3])))};
        }
        default: { // cmpxchg：?T，成功时 null、失败时是当前的值
            auto *c = b_.CreateAtomicCmpXchg(p, to_mem(v[1].a), to_mem(v[2].a), al, atomic_order(x->args[3]), atomic_order(x->args[4]));
            c->setWeak(cast<hir::BoolConst>(x->args[5])->value);
            llvm::Value *old = from_mem(b_.CreateExtractValue(c, 0)), *failed = b_.CreateNot(b_.CreateExtractValue(c, 1));
            auto *ot = cast<OptionalType>(x->type);
            if (cat(ot) == Cat::pair) return {old, failed};
            if (ot->is_pointer()) return {b_.CreateSelect(failed, old, llvm::Constant::getNullValue(old->getType()))};
            llvm::Value *slot = new_slot(ot, "cmpxchg"); // 放在内存里的 ?T：值写第 0 个字段、有没有写第 1 个
            store(b_.CreateStructGEP(opt_mem_t(ot), slot, 0), ot->elem, {old});
            b_.CreateStore(b_.CreateZExt(failed, b_.getInt8Ty()), b_.CreateStructGEP(opt_mem_t(ot), slot, 1));
            return {slot};
        }
        }
    }

    // 向量 / 矩阵的内建（check/vectors.cpp）
    Val vector_intrinsic(hir::Intrinsic *x, std::vector<Val> &v) {
        switch (x->op) {
        case hir::Intr::splat: return {b_.CreateVectorSplat(cast<VectorType>(x->type)->len, v[0].a)};
        case hir::Intr::vec_load: case hir::Intr::vec_store: {
            // 切片 debug 档查长度够不够；按分量的对齐读写（不要求按向量对齐），_aligned 的按向量的大小取 2 的幂（debug 档查地址）
            bool load = x->op == hir::Intr::vec_load;
            auto *vt = cast<VectorType>(load ? x->type : x->args[1]->type);
            size_t at = load ? 1 : 2; // aligned 在这里（第 1 位是 .nontemporal），后面可能跟着矩阵的 stride
            u64 flags = cast<hir::IntConst>(x->args[at])->value.getZExtValue();
            bool aligned = flags & 1, nontemporal = flags & 2;
            llvm::Value *p = v[0].a;
            if (x->args.size() > at + 1) return strided(x, vt, v, v[at + 1].a, load, aligned);
            if (isa<SliceType>(x->args[0]->type) && checks())
                require(b_.CreateICmpUGE(v[0].b, b_.getInt64(vt->len)), [&] { panic(load ? "#load: the slice is shorter than the vector" : "#store: the slice is shorter than the vector", x->span); });
            llvm::Align al = aligned ? llvm::Align(llvm::PowerOf2Ceil(size_of(vt->elem) * vt->len)) : align_of(vt->elem);
            if (aligned && checks()) {
                llvm::Value *low = b_.CreateAnd(b_.CreatePtrToInt(p, usize_t()), al.value() - 1);
                require(b_.CreateICmpEQ(low, b_.getInt64(0)), [&] { panic("the address isn't aligned for the vector (#load_aligned / #store_aligned)", x->span); });
            }
            if (load) return {load_vector(p, vt, al)};
            store_vector(p, vt, v[1].a, al);
            if (nontemporal)
                if (auto *st = dyn_cast<llvm::StoreInst>(&b_.GetInsertBlock()->back()))
                    st->setMetadata(llvm::LLVMContext::MD_nontemporal, llvm::MDNode::get(ctx_, {llvm::ConstantAsMetadata::get(b_.getInt32(1))}));
            return {};
        }
        case hir::Intr::masked_load: case hir::Intr::masked_store: case hir::Intr::gather: case hir::Intr::scatter: {
            bool load = x->op == hir::Intr::masked_load || x->op == hir::Intr::gather;
            bool scattered = x->op == hir::Intr::gather || x->op == hir::Intr::scatter;
            auto *vt = cast<VectorType>(load ? x->type : x->args[scattered ? 2 : 1]->type);
            llvm::Type *lt = value_type(vt), *et = mem_type(vt->elem); // 检查时只收内存和值一样的分量（不用截 / 扩）
            // {内存, mask, 补} / {内存, 下标, mask, 补} / {内存, v, mask} / {内存, 下标, v, mask}
            llvm::Value *p = v[0].a, *mask = v[(scattered ? 1 : 0) + (load ? 1 : 2)].a;
            llvm::Align al = align_of(vt->elem);
            llvm::Value *ptrs = nullptr, *lanes = nullptr; // 散着的：每个分量的地址、下标（i64）
            if (scattered) {
                auto *it = cast<VectorType>(x->args[1]->type);
                llvm::Type *iv = llvm::VectorType::get(b_.getInt64Ty(), vt->len, false);
                auto *ie = cast<IntType>(it->elem);
                lanes = ie->is_signed ? b_.CreateSExtOrTrunc(v[1].a, iv) : b_.CreateZExtOrTrunc(v[1].a, iv);
                ptrs = b_.CreateGEP(et, p, lanes);
            }
            // 切片：debug 档查 mask 是的分量没越界（连着的看分量的编号、散着的看下标；负的下标当无符号数也越界）
            if (isa<SliceType>(x->args[0]->type) && checks()) {
                llvm::Value *at = lanes;
                if (!at) {
                    llvm::SmallVector<llvm::Constant *, 16> iota;
                    for (u32 i = 0; i < vt->len; i++) iota.push_back(b_.getInt64(i));
                    at = llvm::ConstantVector::get(iota);
                }
                llvm::Value *oob = b_.CreateICmpUGE(at, b_.CreateVectorSplat(vt->len, v[0].b));
                llvm::Value *bad = b_.CreateOrReduce(b_.CreateAnd(oob, mask));
                require(b_.CreateNot(bad), [&] { panic(load ? "#masked_load / #gather: an enabled element is past the end of the slice" : "#masked_store / #scatter: an enabled element is past the end of the slice", x->span); });
            }
            switch (x->op) {
            case hir::Intr::masked_load: return {b_.CreateMaskedLoad(lt, p, al, mask, v[2].a)};
            case hir::Intr::masked_store: b_.CreateMaskedStore(v[1].a, p, al, mask); return {};
            case hir::Intr::gather: return {b_.CreateMaskedGather(lt, ptrs, al, mask, v[3].a)};
            default: b_.CreateMaskedScatter(v[2].a, ptrs, al, mask); return {};
            }
        }
        case hir::Intr::shuffle: {
            llvm::SmallVector<int, 16> mask;
            for (hir::Expr *e : cast<hir::ArrayInit>(x->args.back())->elems) mask.push_back((int)cast<hir::IntConst>(e)->value.getZExtValue());
            llvm::Value *a = v[0].a, *b = x->args.size() == 3 ? v[1].a : llvm::PoisonValue::get(a->getType());
            return {b_.CreateShuffleVector(a, b, mask)};
        }
        case hir::Intr::select: return {b_.CreateSelect(v[0].a, v[1].a, v[2].a)};
        case hir::Intr::transpose: {
            // R × C → C × R：结果的第 r * C + c 个（按列主序是第 c 行第 r 列）取原来的第 c * R + r 个
            auto *mt = cast<VectorType>(x->args[0]->type);
            llvm::SmallVector<int, 16> mask;
            for (u32 r = 0; r < mt->rows; r++)
                for (u32 c = 0; c < mt->cols(); c++) mask.push_back((int)(c * mt->rows + r));
            return {b_.CreateShuffleVector(v[0].a, mask)};
        }
        case hir::Intr::mat_mul: {
            auto *va = cast<VectorType>(x->args[0]->type), *vb = cast<VectorType>(x->args[1]->type);
            u32 r = va->is_matrix() ? va->rows : 1, k = va->is_matrix() ? va->cols() : va->len, c = vb->is_matrix() ? vb->cols() : 1;
            return {mat_multiply(v[0].a, v[1].a, r, k, c, va->elem->is_float())};
        }
        default: break;
        }
        // #reduce_*：llvm.vector.reduce.*；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 #min：有 NaN 时取不是 NaN 的
        const Type *et = cast<VectorType>(x->args[0]->type)->elem;
        llvm::Value *a = v[0].a;
        bool fl = et->is_float(), sg = int_repr(et) && int_repr(et)->is_signed;
        auto reassoc = [](llvm::Value *r) {
            cast<llvm::Instruction>(r)->setHasAllowReassoc(true);
            return r;
        };
        llvm::Type *st = a->getType()->getScalarType();
        switch (x->op) {
        case hir::Intr::reduce_add: return {fl ? reassoc(b_.CreateFAddReduce(llvm::ConstantFP::getNegativeZero(st), a)) : b_.CreateAddReduce(a)};
        case hir::Intr::reduce_mul: return {fl ? reassoc(b_.CreateFMulReduce(llvm::ConstantFP::get(st, 1.0), a)) : b_.CreateMulReduce(a)};
        case hir::Intr::reduce_min: return {fl ? b_.CreateFPMinReduce(a) : b_.CreateIntMinReduce(a, sg)};
        case hir::Intr::reduce_max: return {fl ? b_.CreateFPMaxReduce(a) : b_.CreateIntMaxReduce(a, sg)};
        case hir::Intr::reduce_and: return {b_.CreateAndReduce(a)};
        case hir::Intr::reduce_or: return {b_.CreateOrReduce(a)};
        default: return {b_.CreateXorReduce(a)};
        }
    }

    // 矩阵乘（按列主序）：R × K 乘 K × C，结果的第 j 列 = Σ A 的第 k 列 × B[k, j]（广播），浮点用 fmuladd 累加、整数回绕。
    // 同 LLVM 的 LowerMatrixIntrinsics 的拆法（自己定的：那个 pass 只在全局的 -enable-matrix 开着时进流水线，直接拆开 O0 / O2 一样）；
    // 向量当一列（C = 1）或一行（R = 1）
    llvm::Value *mat_multiply(llvm::Value *a, llvm::Value *b, u32 r, u32 k, u32 c, bool fl) {
        auto column = [&](llvm::Value *m, u32 rows, u32 j) {
            llvm::SmallVector<int, 16> idx;
            for (u32 i = 0; i < rows; i++) idx.push_back((int)(j * rows + i));
            return b_.CreateShuffleVector(m, idx);
        };
        llvm::SmallVector<llvm::Value *, 4> cols;
        for (u32 j = 0; j < c; j++) {
            llvm::Value *acc = nullptr;
            for (u32 q = 0; q < k; q++) {
                llvm::Value *aq = column(a, r, q);
                llvm::Value *bqj = b_.CreateVectorSplat(r, b_.CreateExtractElement(b, (uint64_t)(j * k + q)));
                if (!acc) acc = fl ? b_.CreateFMul(aq, bqj) : b_.CreateMul(aq, bqj);
                else acc = fl ? b_.CreateIntrinsic(I::fmuladd, {aq->getType()}, {aq, bqj, acc}) : b_.CreateAdd(b_.CreateMul(aq, bqj), acc);
            }
            cols.push_back(acc);
        }
        return llvm::concatenateVectors(b_, cols);
    }

    // 正在生成的函数带上一个目标特性（用了要它的内建：#aes_*、128 位的 #clmul）；内联只会往同样带了它的函数里内联
    void add_target_feature(llvm::StringRef feat) {
        std::string cur = fn_->getFnAttribute("target-features").getValueAsString().str();
        if (llvm::StringRef(cur).contains(feat)) return;
        fn_->addFnAttr("target-features", cur.empty() ? feat.str() : cur + "," + feat.str());
    }

    Val intrinsic(hir::Intrinsic *x) {
        std::vector<Val> v;
        for (hir::Expr *a : x->args) // 结构体的实参（#bit_cast）是地址；#shuffle 的掩码、#cpu_supports 的名字是常量，直接拿来用、不生成
            v.push_back((x->op == hir::Intr::shuffle && a == x->args.back()) || x->op == hir::Intr::cpu_supports ? Val{} : emit(a));
        at(x->span);
        const Type *t0 = x->args.empty() ? nullptr : scalar_of(x->args[0]->type); // #min / #abs / #sqrt ……对向量逐个分量
        auto signed_int = [&](const Type *t) { return int_repr(t) && int_repr(t)->is_signed; };
        switch (x->op) {
        case hir::Intr::checked_add: case hir::Intr::checked_sub: case hir::Intr::checked_mul: {
            bool sg = signed_int(t0);
            I::ID id = x->op == hir::Intr::checked_add ? (sg ? I::sadd_with_overflow : I::uadd_with_overflow)
                       : x->op == hir::Intr::checked_sub ? (sg ? I::ssub_with_overflow : I::usub_with_overflow)
                                                          : (sg ? I::smul_with_overflow : I::umul_with_overflow);
            llvm::Value *r = b_.CreateBinaryIntrinsic(id, v[0].a, v[1].a);
            llvm::Value *val = b_.CreateExtractValue(r, 0), *has = b_.CreateNot(b_.CreateExtractValue(r, 1));
            auto *ot = cast<OptionalType>(x->type);
            if (cat(ot) == Cat::pair) return {val, has};
            llvm::Value *slot = new_slot(ot, "checked"); // 放在内存里的 ?T：值写第 0 个字段、有没有写第 1 个
            store(b_.CreateStructGEP(opt_mem_t(ot), slot, 0), ot->elem, {val});
            b_.CreateStore(b_.CreateZExt(has, b_.getInt8Ty()), b_.CreateStructGEP(opt_mem_t(ot), slot, 1));
            return {slot};
        }
        case hir::Intr::ctz: case hir::Intr::clz: case hir::Intr::pop_count: {
            llvm::Value *r = x->op == hir::Intr::pop_count ? b_.CreateUnaryIntrinsic(I::ctpop, v[0].a)
                                                            : b_.CreateIntrinsic(x->op == hir::Intr::ctz ? I::cttz : I::ctlz, {v[0].a->getType()}, {v[0].a, b_.getFalse()});
            return {b_.CreateZExtOrTrunc(r, b_.getInt32Ty())};
        }
        case hir::Intr::min: case hir::Intr::max: {
            bool mn = x->op == hir::Intr::min;
            if (t0->is_float()) return {b_.CreateBinaryIntrinsic(mn ? I::minimumnum : I::maximumnum, v[0].a, v[1].a)}; // 有 NaN 时取不是 NaN 的那个
            bool sg = signed_int(t0);
            return {b_.CreateBinaryIntrinsic(mn ? (sg ? I::smin : I::umin) : (sg ? I::smax : I::umax), v[0].a, v[1].a)};
        }
        case hir::Intr::abs:
            if (t0->is_float()) return {b_.CreateUnaryIntrinsic(I::fabs, v[0].a)};
            if (!signed_int(t0)) return v[0];
            return {b_.CreateIntrinsic(I::abs, {v[0].a->getType()}, {v[0].a, b_.getFalse()})}; // 最小值的绝对值回绕成它自己
        case hir::Intr::atomic_load: case hir::Intr::atomic_store: case hir::Intr::atomic_rmw: case hir::Intr::cmpxchg: case hir::Intr::fence: case hir::Intr::spin_hint:
            return atomic(x, v);
        case hir::Intr::bounds:
            if (checks()) bounds(v[0].a, v[1].a, x->span);
            return v[0];
        case hir::Intr::coro_resume: b_.CreateIntrinsic(I::coro_resume, {}, {v[0].a}); return {};
        case hir::Intr::coro_destroy: b_.CreateIntrinsic(I::coro_destroy, {}, {v[0].a}); return {};
        case hir::Intr::coro_done: return {b_.CreateIntrinsic(I::coro_done, {}, {v[0].a})};
        case hir::Intr::coro_promise: { // promise 的对齐和协程里 promise 的栈槽一样（都是 T 的）
            const Type *pt = cast<PointerType>(x->type)->elem;
            return {b_.CreateIntrinsic(I::coro_promise, {}, {v[0].a, b_.getInt32((uint32_t)align_of(pt).value()), b_.getFalse()})};
        }
        case hir::Intr::prefetch: { // 第四个参数 1：数据缓存
            unsigned rw = (unsigned)cast<hir::IntConst>(x->args[1])->value.getZExtValue(), loc = (unsigned)cast<hir::IntConst>(x->args[2])->value.getZExtValue();
            b_.CreateIntrinsic(I::prefetch, {ptr_t()}, {v[0].a, b_.getInt32(rw), b_.getInt32(loc), b_.getInt32(1)});
            return {};
        }
        case hir::Intr::splat: case hir::Intr::vec_load: case hir::Intr::vec_store: case hir::Intr::shuffle: case hir::Intr::select: case hir::Intr::reduce_add:
        case hir::Intr::masked_load: case hir::Intr::masked_store: case hir::Intr::gather: case hir::Intr::scatter:
        case hir::Intr::reduce_mul: case hir::Intr::reduce_min: case hir::Intr::reduce_max: case hir::Intr::reduce_and: case hir::Intr::reduce_or: case hir::Intr::reduce_xor:
        case hir::Intr::transpose: case hir::Intr::mat_mul:
            return vector_intrinsic(x, v);
        case hir::Intr::sqrt: return {b_.CreateUnaryIntrinsic(I::sqrt, v[0].a)};
        case hir::Intr::floor: return {b_.CreateUnaryIntrinsic(I::floor, v[0].a)};
        case hir::Intr::ceil: return {b_.CreateUnaryIntrinsic(I::ceil, v[0].a)};
        case hir::Intr::trunc: return {b_.CreateUnaryIntrinsic(I::trunc, v[0].a)};
        case hir::Intr::round: return {b_.CreateUnaryIntrinsic(I::round, v[0].a)};
        case hir::Intr::fma: return {b_.CreateIntrinsic(I::fma, {v[0].a->getType()}, {v[0].a, v[1].a, v[2].a})};
        case hir::Intr::cpu_supports: return {cpu_supports(cast<hir::StrConst>(x->args[0])->value)};
        case hir::Intr::black_box: { // 存进一格、把地址交给空的内联汇编（有副作用、会改内存）、再读回来：优化器只能当它是任何值
            llvm::Value *slot = new_slot(x->type, "black_box");
            store(slot, x->type, v[0]);
            auto *fty = llvm::FunctionType::get(b_.getVoidTy(), {ptr_t()}, false);
            b_.CreateCall(fty, llvm::InlineAsm::get(fty, "", "r,~{memory}", true), {slot});
            return load(slot, x->type);
        }
        case hir::Intr::read_mxcsr: {
            llvm::Value *slot = new_slot(x->type, "mxcsr");
            b_.CreateIntrinsic(I::x86_sse_stmxcsr, {}, {slot});
            return {b_.CreateLoad(b_.getInt32Ty(), slot)};
        }
        case hir::Intr::write_mxcsr: {
            llvm::Value *slot = new_slot(x->args[0]->type, "mxcsr");
            b_.CreateStore(v[0].a, slot);
            b_.CreateIntrinsic(I::x86_sse_ldmxcsr, {}, {slot});
            return {};
        }
        case hir::Intr::sin: return {b_.CreateUnaryIntrinsic(I::sin, v[0].a)};
        case hir::Intr::cos: return {b_.CreateUnaryIntrinsic(I::cos, v[0].a)};
        case hir::Intr::tan: return {b_.CreateUnaryIntrinsic(I::tan, v[0].a)};
        case hir::Intr::asin: return {b_.CreateUnaryIntrinsic(I::asin, v[0].a)};
        case hir::Intr::acos: return {b_.CreateUnaryIntrinsic(I::acos, v[0].a)};
        case hir::Intr::atan: return {b_.CreateUnaryIntrinsic(I::atan, v[0].a)};
        case hir::Intr::exp: return {b_.CreateUnaryIntrinsic(I::exp, v[0].a)};
        case hir::Intr::exp2: return {b_.CreateUnaryIntrinsic(I::exp2, v[0].a)};
        case hir::Intr::log: return {b_.CreateUnaryIntrinsic(I::log, v[0].a)};
        case hir::Intr::log2: return {b_.CreateUnaryIntrinsic(I::log2, v[0].a)};
        case hir::Intr::log10: return {b_.CreateUnaryIntrinsic(I::log10, v[0].a)};
        case hir::Intr::atan2: return {b_.CreateBinaryIntrinsic(I::atan2, v[0].a, v[1].a)};
        case hir::Intr::pow: return {b_.CreateBinaryIntrinsic(I::pow, v[0].a, v[1].a)};
        case hir::Intr::bit_reverse: return {b_.CreateUnaryIntrinsic(I::bitreverse, v[0].a)};
        case hir::Intr::byte_swap: return {b_.CreateUnaryIntrinsic(I::bswap, v[0].a)};
        case hir::Intr::rotl: case hir::Intr::rotr:
            return {b_.CreateIntrinsic(x->op == hir::Intr::rotl ? I::fshl : I::fshr, {v[0].a->getType()}, {v[0].a, v[0].a, v[1].a})};
        case hir::Intr::clmul: { // LLVM 23 通用的 llvm.clmul；128 位的（64 × 64 的全乘积）选成 pclmulqdq，要 +pclmul
            if (v[0].a->getType()->getIntegerBitWidth() > 64) add_target_feature("+pclmul");
            return {b_.CreateIntrinsic(I::clmul, {v[0].a->getType()}, {v[0].a, v[1].a})};
        }
        case hir::Intr::aes_round: case hir::Intr::aes_last_round: case hir::Intr::aes_inv_round: case hir::Intr::aes_inv_last_round:
        case hir::Intr::aes_inv_mix: case hir::Intr::aes_keygen_assist: {
            add_target_feature("+aes");
            switch (x->op) {
            case hir::Intr::aes_round: return {b_.CreateIntrinsic(I::x86_aesni_aesenc, {}, {v[0].a, v[1].a})};
            case hir::Intr::aes_last_round: return {b_.CreateIntrinsic(I::x86_aesni_aesenclast, {}, {v[0].a, v[1].a})};
            case hir::Intr::aes_inv_round: return {b_.CreateIntrinsic(I::x86_aesni_aesdec, {}, {v[0].a, v[1].a})};
            case hir::Intr::aes_inv_last_round: return {b_.CreateIntrinsic(I::x86_aesni_aesdeclast, {}, {v[0].a, v[1].a})};
            case hir::Intr::aes_inv_mix: return {b_.CreateIntrinsic(I::x86_aesni_aesimc, {}, {v[0].a})};
            default: return {b_.CreateIntrinsic(I::x86_aesni_aeskeygenassist, {}, {v[0].a, v[1].a})};
            }
        }
        case hir::Intr::deposit_bits: case hir::Intr::extract_bits: // LLVM 23 通用的 llvm.pdep / pext（x86-64-v3 上选成 BMI2 的 pdep / pext）
            return {b_.CreateIntrinsic(x->op == hir::Intr::deposit_bits ? I::pdep : I::pext, {v[0].a->getType()}, {v[0].a, v[1].a})};
        case hir::Intr::bitmask: { // <N x i1> 直接 bitcast 成 iN（x86 上选成 movemsk）
            auto *mt = cast<VectorType>(x->args[0]->type);
            return {b_.CreateBitCast(v[0].a, b_.getIntNTy(mt->len))};
        }
        case hir::Intr::expect:
            if (x->args.size() == 3) {
                double p = cast<hir::FloatConst>(x->args[2])->value;
                return {b_.CreateIntrinsic(I::expect_with_probability, {v[0].a->getType()}, {v[0].a, v[1].a, llvm::ConstantFP::get(b_.getDoubleTy(), p)})};
            }
            return {b_.CreateIntrinsic(I::expect, {v[0].a->getType()}, {v[0].a, v[1].a})};
        case hir::Intr::int_from_ptr: return {b_.CreatePtrToInt(v[0].a, usize_t())};
        case hir::Intr::ptr_from_int: return {b_.CreateIntToPtr(v[0].a, ptr_t())};
        case hir::Intr::bit_cast: {
            // 经一个临时的内存：按原来的类型写、按新的类型读（大小一样，检查过；LLVM 会把标量、向量之间的折成 bitcast）。
            // 是实参本身的类型，不是 t0（t0 是向量的分量）
            const Type *from = x->args[0]->type;
            const Type *big = align_of(from).value() >= align_of(x->type).value() ? from : x->type;
            llvm::Value *slot = new_slot(big, "bits");
            store(slot, from, v[0]);
            return cat(x->type) == Cat::aggregate ? Val{slot} : load(slot, x->type);
        }
        case hir::Intr::assume:
            if (checks()) require(v[0].a, [&] { panic("an '#assume' doesn't hold", x->span); });
            b_.CreateAssumption(v[0].a);
            return {};
        case hir::Intr::assume_aligned: { // debug 档查地址；都发 llvm.assume 的 align 绑定
            u64 n = cast<hir::IntConst>(x->args[1])->value.getZExtValue();
            if (checks()) {
                llvm::Value *low = b_.CreateAnd(b_.CreatePtrToInt(v[0].a, usize_t()), n - 1);
                require(b_.CreateICmpEQ(low, b_.getInt64(0)), [&] { panic("the pointer isn't aligned as '#assume_aligned' says", x->span); });
            }
            b_.CreateAlignmentAssumption(m_.getDataLayout(), v[0].a, n);
            return {};
        }
        case hir::Intr::trap:
            b_.CreateIntrinsic(I::trap, llvm::ArrayRef<llvm::Type *>{}, llvm::ArrayRef<llvm::Value *>{});
            b_.CreateUnreachable();
            dead_block();
            return {};
        case hir::Intr::breakpoint: b_.CreateIntrinsic(I::debugtrap, llvm::ArrayRef<llvm::Type *>{}, llvm::ArrayRef<llvm::Value *>{}); return {};
        case hir::Intr::is_constant: return {b_.CreateIntrinsic(I::is_constant, {v[0].a->getType()}, {v[0].a})};
        case hir::Intr::return_address: return {b_.CreatePtrToInt(b_.CreateIntrinsic(I::returnaddress, {}, {b_.getInt32(0)}), usize_t())};
        case hir::Intr::frame_address: return {b_.CreatePtrToInt(b_.CreateIntrinsic(I::frameaddress, {ptr_t()}, {b_.getInt32(0)}), usize_t())};
        case hir::Intr::panic: case hir::Intr::panic_error: {
            const char *name = x->op == hir::Intr::panic ? "bs_panic_bytes" : "bs_panic_unwrap";
            llvm::Function *f = rt(name, b_.getVoidTy(), {ptr_t(), usize_t(), ptr_t(), b_.getInt32Ty()}, true);
            b_.CreateCall(f, {v[0].a, v[0].b, file_name(x->span), b_.getInt32(line(x->span))});
            b_.CreateUnreachable();
            dead_block();
            return {};
        }
        case hir::Intr::compile_error: break; // 只在 comptime { … } 里，那里不生成
        case hir::Intr::eval_quota: break; // 只管编译期求值
        }
        return {};
    }

    // 结构体 / 数组的值的地址：位置直接给，别的算进临时的
    llvm::Value *place_or_temp(hir::Expr *e) {
        if (is_place(e)) return place(e);
        llvm::Value *tmp = new_slot(e->type, "tmp");
        emit_into(e, tmp);
        return tmp;
    }

    // 位置的地址
    llvm::Value *place(hir::Expr *e) {
        switch (e->kind) {
        case hir::EK::local: return locals_.at(cast<hir::LocalRef>(e)->local);
        case hir::EK::intrinsic: return intrinsic(cast<hir::Intrinsic>(e)).a; // 放在内存里的结果：临时的地址
        case hir::EK::await_: return await_task(cast<hir::Await>(e)).a;      // 同上（放掉帧之前拷出来的临时）
        case hir::EK::global: { // threadlocal 的每次都经 llvm.threadlocal.address（协程可能在别的线程恢复，地址不能缓存过让出点，llvm.md 第 1 节）
            auto *g = cast<hir::GlobalRef>(e)->global;
            llvm::Value *gv = global(g);
            return g->is_threadlocal ? b_.CreateThreadLocalAddress(gv) : gv;
        }
        case hir::EK::deref: return value(cast<hir::Deref>(e)->ptr).a;
        case hir::EK::field: {
            auto *f = cast<hir::FieldRef>(e);
            auto *st = cast<StructType>(f->base->type);
            llvm::Value *base = place_or_temp(f->base);
            at(e->span);
            return field_addr(st, base, f->index);
        }
        case hir::EK::payload: {
            // 载荷在第 1 个字段的地址上；checked 时 debug 档先查标签
            auto *pr = cast<hir::PayloadRef>(e);
            auto *ut = cast<UnionType>(pr->base->type);
            llvm::Value *base = place_or_temp(pr->base);
            at(e->span);
            llvm::StructType *lt = union_type(ut);
            if (pr->checked && checks()) {
                llvm::Value *tag = load(b_.CreateStructGEP(lt, base, 0), ut->tag).a;
                llvm::Value *want = b_.getInt(ut->tag->members[pr->variant].value);
                require(b_.CreateICmpEQ(tag, want), [&] { panic("read a union variant that isn't the active one", e->span); });
            }
            return b_.CreateStructGEP(lt, base, 1);
        }
        case hir::EK::stmt_expr: {
            auto *se = cast<hir::StmtExpr>(e);
            stmt(se->body);
            if (terminated()) dead_block();
            return place(se->value);
        }
        case hir::EK::err_value: {
            // 放在内存里的 E!T 的值：第 0 个字段（已经判过不是错误）
            auto *ev = cast<hir::ErrValue>(e);
            llvm::Value *base = place_or_temp(ev->eu);
            return b_.CreateStructGEP(eu_mem_t(cast<ErrorUnionType>(ev->eu->type)), base, 0);
        }
        case hir::EK::opt_value: {
            // 放在内存里的 ?T 的值：第 0 个字段；checked 时 debug 档先查有没有
            auto *ov = cast<hir::OptValue>(e);
            auto *ot = cast<OptionalType>(ov->opt->type);
            llvm::Value *base = place_or_temp(ov->opt);
            at(e->span);
            llvm::StructType *lt = opt_mem_t(ot);
            if (ov->checked && checks()) {
                llvm::Value *has = load_part(b_.CreateStructGEP(lt, base, 1), {b_.getInt8Ty(), b_.getInt1Ty(), false, true});
                require(has, [&] { panic("unwrapped an empty optional ('.?')", e->span); });
            }
            return b_.CreateStructGEP(lt, base, 0);
        }
        case hir::EK::index: {
            auto *ix = cast<hir::IndexRef>(e);
            const Type *bt = ix->base->type;
            if (auto *vt = dyn_cast<VectorType>(bt)) {
                // 向量的一个分量：第 i 个在 i 倍分量大小的地方（bool 在内存里是 i8）；底下不是变量的先放进临时的，
                // SROA 会换成 extractelement / insertelement。下标在检查时查过了（常量编译期、运行时的 Intr::bounds）
                llvm::Value *base = place_or_temp(ix->base);
                llvm::Value *i = value(ix->index).a;
                at(e->span);
                return b_.CreateInBoundsGEP(mem_type(vt->elem), base, {i});
            }
            if (auto *a = dyn_cast<ArrayType>(bt)) {
                llvm::Value *base = place_or_temp(ix->base);
                llvm::Value *i = value(ix->index).a;
                at(e->span);
                if (ix->checked && checks()) bounds(i, b_.getInt64(a->len), e->span);
                llvm::Value *p = b_.CreateInBoundsGEP(mem_type(bt), base, {b_.getInt64(0), i});
                if (auto it = low_align_.find(base); it != low_align_.end()) low_align_[p] = it->second; // 没对齐的数组：元素也没对齐
                return p;
            }
            if (isa<SliceType>(bt)) {
                Val s = value(ix->base);
                llvm::Value *i = value(ix->index).a;
                at(e->span);
                if (ix->checked && checks()) bounds(i, s.b, e->span);
                return b_.CreateInBoundsGEP(mem_type(ix->type), s.a, i);
            }
            llvm::Value *p = value(ix->base).a; // [*]T
            llvm::Value *i = value(ix->index).a;
            return b_.CreateInBoundsGEP(mem_type(ix->type), p, i);
        }
        default: {
            // 不是位置的值（结构体的临时值上取字段时走到这里）；同一个表达式又回到这里说明 emit_into 和 place 都不认它，
            // 直接报内部错误（不然两边互相调到栈溢出）
            if (materializing_ == e) llvm::report_fatal_error("internal error: no way to emit this aggregate expression (a compiler bug)");
            const hir::Expr *outer = materializing_;
            materializing_ = e;
            llvm::Value *tmp = new_slot(e->type, "tmp");
            emit_into(e, tmp);
            materializing_ = outer;
            return tmp;
        }
        }
    }

    void bounds(llvm::Value *i, llvm::Value *len, Span s) {
        require(b_.CreateICmpULT(i, len), [&] {
            llvm::Function *f = rt("bs_panic_index", b_.getVoidTy(), {usize_t(), usize_t(), ptr_t(), b_.getInt32Ty()}, true);
            b_.CreateCall(f, {i, len, file_name(s), b_.getInt32(line(s))});
        });
    }

    // #expect / #expect_error（build.md 第 3 节）：调运行时的 bs_expect_*，不成立时它打出原文和两边的值、返回 error.expect_failed 的编号；
    // 值就是 E!void（错误编号）。C 的 bool、uint16_t 参数同 clang 标 zeroext
    llvm::Value *expect(hir::Expect *x) {
        llvm::Value *ok = value(x->ok).a;
        llvm::Value *code = b_.getInt16(P.error_code("expect_failed"));
        llvm::Value *text = string_global(x->text), *file = file_name(x->span), *ln = b_.getInt32(line(x->span));
        static const char *const ops[] = {"==", "!=", "<", "<=", ">", ">="};
        llvm::Value *op = string_global(ops[(int)x->op]);
        llvm::Type *p = ptr_t(), *i1 = b_.getInt1Ty(), *i16 = b_.getInt16Ty(), *i32 = b_.getInt32Ty(), *i64 = b_.getInt64Ty();
        const char *name = "bs_expect";
        std::vector<llvm::Type *> ps = {i1, i16, p, p, i32};
        std::vector<llvm::Value *> as = {ok, code, text, file, ln};
        auto two = [&](const char *fn, llvm::Type *t, llvm::Value *l, llvm::Value *r) {
            name = fn;
            ps = {i1, i16, p, t, p, t, p, i32};
            as = {ok, code, text, l, op, r, file, ln};
        };
        switch (x->kind) {
        case hir::ExpectKind::plain: break;
        case hir::ExpectKind::i64: case hir::ExpectKind::u64: {
            bool sg = x->kind == hir::ExpectKind::i64;
            two(sg ? "bs_expect_i64" : "bs_expect_u64", i64, b_.CreateIntCast(value(x->lhs).a, i64, sg), b_.CreateIntCast(value(x->rhs).a, i64, sg));
            break;
        }
        case hir::ExpectKind::f64: two("bs_expect_f64", b_.getDoubleTy(), b_.CreateFPCast(value(x->lhs).a, b_.getDoubleTy()), b_.CreateFPCast(value(x->rhs).a, b_.getDoubleTy())); break;
        case hir::ExpectKind::bool_: two("bs_expect_bool", i1, value(x->lhs).a, value(x->rhs).a); break;
        case hir::ExpectKind::ptr: two("bs_expect_ptr", p, value(x->lhs).a, value(x->rhs).a); break;
        case hir::ExpectKind::str: {
            Val l = value(x->lhs), r = value(x->rhs);
            name = "bs_expect_str";
            ps = {i1, i16, p, p, i64, p, p, i64, p, i32};
            as = {ok, code, text, l.a, l.b, op, r.a, r.b, file, ln};
            break;
        }
        case hir::ExpectKind::error:
            name = "bs_expect_error_cmp";
            ps = {i1, i16, p, i16, p, i16, p, p, i32};
            as = {ok, code, text, value(x->lhs).a, op, value(x->rhs).a, error_names(), file, ln};
            break;
        case hir::ExpectKind::error_union:
            name = "bs_expect_error";
            ps = {i1, i16, p, i16, i16, p, p, i32};
            as = {ok, code, text, value(x->lhs).a, value(x->rhs).a, error_names(), file, ln};
            break;
        }
        at(x->span);
        llvm::Function *f = rt(name, i16, ps);
        llvm::CallInst *c = b_.CreateCall(f, as);
        for (unsigned k = 0; k < ps.size(); k++)
            if (ps[k] == i1 || ps[k] == i16) f->addParamAttr(k, llvm::Attribute::ZExt), c->addParamAttr(k, llvm::Attribute::ZExt);
        f->addRetAttr(llvm::Attribute::ZExt);
        c->addRetAttr(llvm::Attribute::ZExt);
        return c;
    }

    // E!T 的错误编号（0 是没错）
    llvm::Value *err_code_of(hir::Expr *eu) {
        auto *u = cast<ErrorUnionType>(eu->type);
        switch (cat(u)) {
        case Cat::scalar: return value(eu).a;
        case Cat::pair: return value(eu).b;
        default: return b_.CreateAlignedLoad(b_.getInt16Ty(), b_.CreateStructGEP(eu_mem_t(u), place_or_temp(eu), 1), llvm::Align(2));
        }
    }

    // 没有用的值（noreturn 的那一支、undefined）
    Val poison(const Type *t) {
        switch (cat(t)) {
        case Cat::scalar: return {llvm::PoisonValue::get(value_type(t))};
        case Cat::pair: {
            auto [pa, pb] = pair_parts(t);
            return {llvm::PoisonValue::get(pa.val), llvm::PoisonValue::get(pb.val)};
        }
        default: return {llvm::PoisonValue::get(b_.getInt8Ty())};
        }
    }

    // 标量 / 成对的值
    Val value(hir::Expr *e) {
        switch (e->kind) {
        case hir::EK::int_const: {
            auto *c = cast<hir::IntConst>(e);
            return {b_.getInt(c->value.zextOrTrunc(const_repr(e->type)->bits))};
        }
        case hir::EK::float_const: return {llvm::ConstantFP::get(value_type(e->type), cast<hir::FloatConst>(e)->value)};
        case hir::EK::bool_const: return {b_.getInt1(cast<hir::BoolConst>(e)->value)};
        case hir::EK::str_const: {
            const std::string &s = cast<hir::StrConst>(e)->value;
            return {string_global(s), b_.getInt64(s.size())};
        }
        case hir::EK::const_slice: {
            auto *cs = cast<hir::ConstSlice>(e);
            return {const_array(cs), b_.getInt64(cast<ArrayType>(cs->array->type)->len)};
        }
        case hir::EK::undef: return poison(e->type);
        case hir::EK::global: {
            // 标量的常量（整数、浮点、bool、枚举）直接用值：别的模块里定义的在这里只是外部声明，load 了 LLVM 折不掉
            const hir::Global *g = cast<hir::GlobalRef>(e)->global;
            if (!g->is_mut && !g->is_extern && !g->is_threadlocal && g->init &&
                isa<hir::IntConst, hir::FloatConst, hir::BoolConst>(g->init) && g->init->type == e->type)
                return value(g->init);
            return load(place(e), e->type);
        }
        case hir::EK::local: case hir::EK::field: case hir::EK::index: case hir::EK::deref: case hir::EK::payload: {
            llvm::Value *addr = place(e);
            return load(addr, e->type);
        }
        case hir::EK::tag_of: {
            auto *t = cast<hir::TagOf>(e);
            auto *ut = cast<UnionType>(t->base->type);
            llvm::Value *base = place_or_temp(t->base);
            return load(b_.CreateStructGEP(union_type(ut), base, 0), ut->tag);
        }
        case hir::EK::stmt_expr: {
            auto *se = cast<hir::StmtExpr>(e);
            stmt(se->body);
            if (terminated()) dead_block(); // return / break / continue 当表达式：后面的是走不到的
            return value(se->value);
        }
        case hir::EK::union_init: return {place_or_temp(e)};
        case hir::EK::opt_wrap: {
            auto *ot = cast<OptionalType>(e->type);
            Val v = value(cast<hir::OptWrap>(e)->value);
            if (ot->is_pointer()) return v;
            if (cat(ot) == Cat::pair) return {v.a, b_.getTrue()};
            return {place_or_temp(e)};
        }
        case hir::EK::opt_none: {
            auto *ot = cast<OptionalType>(e->type);
            if (ot->is_pointer()) return {llvm::ConstantPointerNull::get(llvm::PointerType::get(ctx_, 0))};
            if (cat(ot) == Cat::pair) return {llvm::Constant::getNullValue(pair_parts(ot).first.val), b_.getFalse()};
            return {place_or_temp(e)};
        }
        case hir::EK::opt_has: {
            auto *oh = cast<hir::OptHas>(e);
            auto *ot = cast<OptionalType>(oh->opt->type);
            switch (cat(ot)) {
            case Cat::scalar: return {b_.CreateIsNotNull(value(oh->opt).a)};
            case Cat::pair: return {value(oh->opt).b};
            default: {
                llvm::Value *base = place_or_temp(oh->opt);
                return {load_part(b_.CreateStructGEP(opt_mem_t(ot), base, 1), {b_.getInt8Ty(), b_.getInt1Ty(), false, true})};
            }
            }
        }
        case hir::EK::opt_value: {
            auto *ov = cast<hir::OptValue>(e);
            auto *ot = cast<OptionalType>(ov->opt->type);
            switch (cat(ot)) {
            case Cat::scalar: {
                llvm::Value *p = value(ov->opt).a;
                at(e->span);
                if (ov->checked && checks()) require(b_.CreateIsNotNull(p), [&] { panic("unwrapped a null pointer ('.?')", e->span); });
                return {p};
            }
            case Cat::pair: {
                Val v = value(ov->opt);
                at(e->span);
                if (ov->checked && checks()) require(v.b, [&] { panic("unwrapped an empty optional ('.?')", e->span); });
                return {v.a};
            }
            default: return load(place(e), e->type);
            }
        }
        case hir::EK::error_const: return {b_.getInt16(P.error_code(cast<hir::ErrorConst>(e)->name))};
        case hir::EK::current_error: return {cur_err_};
        case hir::EK::err_wrap_ok: {
            auto *u = cast<ErrorUnionType>(e->type);
            if (u->payload->kind == TK::void_) return {b_.getInt16(0)};
            if (cat(u) == Cat::pair) return {value(cast<hir::ErrWrapOk>(e)->value).a, b_.getInt16(0)};
            return {place_or_temp(e)};
        }
        case hir::EK::err_wrap_err: {
            auto *u = cast<ErrorUnionType>(e->type);
            llvm::Value *code = value(cast<hir::ErrWrapErr>(e)->code).a;
            if (u->payload->kind == TK::void_) return {code};
            if (cat(u) == Cat::pair) return {llvm::Constant::getNullValue(pair_parts(u).first.val), code};
            return {place_or_temp(e)};
        }
        case hir::EK::err_is_err: case hir::EK::err_code: {
            hir::Expr *eu = e->kind == hir::EK::err_is_err ? cast<hir::ErrIsErr>(e)->eu : cast<hir::ErrCode>(e)->eu;
            llvm::Value *code = err_code_of(eu);
            if (e->kind == hir::EK::err_code) return {code};
            return {b_.CreateICmpNE(code, b_.getInt16(0))};
        }
        case hir::EK::err_value: {
            auto *ev = cast<hir::ErrValue>(e);
            if (cat(ev->eu->type) == Cat::pair) return {value(ev->eu).a};
            return load(place(e), e->type);
        }
        case hir::EK::addr_of: return {place(cast<hir::AddrOf>(e)->place)};
        case hir::EK::len: {
            auto *l = cast<hir::Len>(e);
            if (auto *a = dyn_cast<ArrayType>(l->base->type)) {
                if (!is_place(l->base)) emit(l->base); // 有副作用的照算
                return {b_.getInt64(a->len)};
            }
            return {value(l->base).b};
        }
        case hir::EK::slice: return slice(cast<hir::SliceOf>(e));
        case hir::EK::call: return call(cast<hir::Call>(e), nullptr);
        case hir::EK::binary: {
            auto *bi = cast<hir::Binary>(e);
            llvm::Value *a = value(bi->lhs).a;
            llvm::Value *c = value(bi->rhs).a;
            at(e->span);
            if (auto *pt = dyn_cast<PointerType>(e->type)) // [*]T ± n：按元素挪
                return {b_.CreateGEP(mem_type(pt->elem), a, bi->op == hir::BinOp::sub ? b_.CreateNeg(c) : c)};
            return {binop(bi->op, e->type, a, c, bi->rhs->type, e->span)};
        }
        case hir::EK::unary: return {unop(cast<hir::Unary>(e))};
        case hir::EK::compare: return {compare(cast<hir::Compare>(e))};
        case hir::EK::logical: {
            auto *l = cast<hir::Logical>(e);
            llvm::Value *a = value(l->lhs).a;
            llvm::BasicBlock *rhs = new_block(l->is_and ? "and.rhs" : "or.rhs"), *end = new_block("logic.end");
            // 短路的那条边（and 的假、or 的真）直接到 end：phi 的来处是它最后跳出的块
            llvm::BasicBlock *from = l->is_and ? cond_br(a, rhs, end, l->lhs).second : cond_br(a, end, rhs, l->lhs).first;
            b_.SetInsertPoint(rhs);
            cov_count(l->rhs, l->rhs->span);
            llvm::Value *c = value(l->rhs).a;
            llvm::BasicBlock *rhs_end = b_.GetInsertBlock();
            b_.CreateBr(end);
            b_.SetInsertPoint(end);
            llvm::PHINode *phi = b_.CreatePHI(b_.getInt1Ty(), 2);
            phi->addIncoming(b_.getInt1(!l->is_and), from);
            phi->addIncoming(c, rhs_end);
            return {phi};
        }
        case hir::EK::cast: return cast_value(cast<hir::Cast>(e));
        case hir::EK::expect: return {expect(cast<hir::Expect>(e))};
        case hir::EK::iface_call: return iface_call(cast<hir::IfaceCall>(e), nullptr);
        case hir::EK::hash: return {hash(cast<hir::Hash>(e))};
        case hir::EK::make_closure: {
            auto *m = cast<hir::MakeClosure>(e);
            llvm::Value *f = declare(m->fn).fn;
            llvm::Value *c = m->ctx ? value(m->ctx).a : llvm::ConstantPointerNull::get(llvm::PointerType::get(ctx_, 0));
            return {f, c};
        }
        case hir::EK::fn_ref: { // *fn 按 C 的约定：basalt 的函数取转接函数的地址
            auto *r = cast<hir::FnRef>(e);
            auto *pt = dyn_cast<PointerType>(r->type);
            if (auto *o = dyn_cast<OptionalType>(r->type)) pt = dyn_cast<PointerType>(o->elem);
            if (pt && isa<FnType>(pt->elem)) return {c_fn_ptr(r->fn, cast<FnType>(pt->elem))};
            return {declare(r->fn).fn};
        }
        case hir::EK::intrinsic: return intrinsic(cast<hir::Intrinsic>(e));
        case hir::EK::await_: return await_task(cast<hir::Await>(e));
        case hir::EK::enum_name: {
            // 枚举的成员名：按值 switch 到各个名字（不是哪个成员的，比如 @flags 的组合，是 "?"）
            auto *en = cast<hir::EnumName>(e);
            auto *et = cast<EnumType>(en->value->type);
            llvm::Value *v = value(en->value).a;
            at(e->span);
            llvm::BasicBlock *end = new_block("enum.name.end"), *other = new_block("enum.name.other");
            llvm::SwitchInst *sw = b_.CreateSwitch(v, other, (unsigned)et->members.size());
            std::vector<std::tuple<llvm::BasicBlock *, llvm::Constant *, size_t>> ins;
            llvm::DenseSet<u64> seen;
            for (const EnumMember &m : et->members) {
                if (!seen.insert(m.value.getZExtValue()).second) continue;
                llvm::BasicBlock *bb = new_block("enum.name");
                sw->addCase(llvm::ConstantInt::get(ctx_, m.value.zextOrTrunc(v->getType()->getIntegerBitWidth())), bb);
                b_.SetInsertPoint(bb);
                ins.push_back({bb, string_global(m.name), m.name.size()});
                b_.CreateBr(end);
            }
            b_.SetInsertPoint(other);
            ins.push_back({other, string_global("?"), 1});
            b_.CreateBr(end);
            b_.SetInsertPoint(end);
            llvm::PHINode *ptr = b_.CreatePHI(ptr_t(), (unsigned)ins.size()), *len = b_.CreatePHI(usize_t(), (unsigned)ins.size());
            for (auto &[bb, s, n] : ins) {
                ptr->addIncoming(s, bb);
                len->addIncoming(b_.getInt64(n), bb);
            }
            return {ptr, len};
        }
        case hir::EK::type_value: case hir::EK::make_type: // 只在编译期有：检查挡住了，走不到这里
            return {llvm::PoisonValue::get(ptr_t())};
        case hir::EK::error_name: {
            // 名字表里放 { 指针, 长度 }，按错误编号取（[0] 空着）
            llvm::Value *code = value(cast<hir::ErrorName>(e)->code).a;
            at(e->span);
            llvm::GlobalVariable *tab = error_slices();
            llvm::Value *p = b_.CreateInBoundsGEP(tab->getValueType(), tab, {b_.getInt64(0), b_.CreateZExt(code, b_.getInt64Ty())});
            return load(p, e->type);
        }
        case hir::EK::call_value: return call_value(cast<hir::CallValue>(e), nullptr);
        case hir::EK::make_iface: {
            // 接口值：（指针, 函数表）。函数表 linkonce_odr + COMDAT：哪个模块转换就在哪个模块里放一份，链接时只留一份
            auto *m = cast<hir::MakeIface>(e);
            llvm::Value *p = value(m->ptr).a;
            llvm::GlobalVariable *table = m_.getNamedGlobal(m->table);
            if (!table) {
                std::vector<llvm::Constant *> slots;
                for (hir::Function *f : m->slots) // 空的槽：只贴在调用处的方法（收 fmt.Interp 的）
                    slots.push_back(f ? (llvm::Constant *)declare(f).fn : llvm::ConstantPointerNull::get(llvm::PointerType::get(ctx_, 0)));
                auto *at = llvm::ArrayType::get(ptr_t(), slots.size());
                table = new llvm::GlobalVariable(m_, at, true, llvm::GlobalValue::LinkOnceODRLinkage, llvm::ConstantArray::get(at, slots), m->table);
                table->setComdat(m_.getOrInsertComdat(m->table));
                table->setUnnamedAddr(llvm::GlobalValue::UnnamedAddr::Global);
            }
            return {p, table};
        }
        case hir::EK::size_of: {
            auto *s = cast<hir::SizeOf>(e);
            if (cat(s->of) == Cat::none) return {b_.getInt64(0)};
            llvm::Type *lt = mem_type(s->of);
            return {b_.getInt64(s->align ? dl_.getABITypeAlign(lt).value() : dl_.getTypeAllocSize(lt).getFixedValue())};
        }
        case hir::EK::if_expr: {
            auto *i = cast<hir::IfExpr>(e);
            llvm::Value *c = value(i->cond).a;
            llvm::BasicBlock *then = new_block("if.then"), *els = new_block("if.else"), *end = new_block("if.end");
            cond_br(c, then, els, i->cond);
            b_.SetInsertPoint(then);
            cov_count(i->then, i->then->span);
            // 走不到后面的一支（return / continue 当表达式）不给值：它的入口给结果类型的 poison
            Val a = value(i->then);
            if (i->then->type->kind == TK::noreturn) a = poison(e->type);
            llvm::BasicBlock *then_end = b_.GetInsertBlock();
            b_.CreateBr(end);
            b_.SetInsertPoint(els);
            cov_count(i->otherwise, i->otherwise->span);
            Val d = value(i->otherwise);
            if (i->otherwise->type->kind == TK::noreturn) d = poison(e->type);
            llvm::BasicBlock *els_end = b_.GetInsertBlock();
            b_.CreateBr(end);
            b_.SetInsertPoint(end);
            Val out;
            llvm::PHINode *pa = b_.CreatePHI(a.a->getType(), 2);
            pa->addIncoming(a.a, then_end);
            pa->addIncoming(d.a, els_end);
            out.a = pa;
            if (a.b) {
                llvm::PHINode *pb = b_.CreatePHI(a.b->getType(), 2);
                pb->addIncoming(a.b, then_end);
                pb->addIncoming(d.b, els_end);
                out.b = pb;
            }
            return out;
        }
        case hir::EK::array_init:
            if (auto *vt = dyn_cast<VectorType>(e->type)) return {vector_init(cast<hir::ArrayInit>(e), vt)};
            return {place_or_temp(e)};
        case hir::EK::struct_init: return {place_or_temp(e)};
        }
        return {};
    }

    // .{ … } 当向量：全是常量就是一个常量向量（用值的类型，bool 是 i1），别的一个个 insertelement
    llvm::Value *vector_init(const hir::ArrayInit *ai, const VectorType *vt) {
        llvm::Type *lt = value_type(vt);
        llvm::Value *v = llvm::PoisonValue::get(lt);
        std::vector<llvm::Value *> xs;
        bool all_const = true;
        for (hir::Expr *x : ai->elems) {
            xs.push_back(value(x).a);
            all_const &= isa<llvm::Constant>(xs.back());
        }
        at(ai->span);
        if (all_const) {
            std::vector<llvm::Constant *> cs;
            for (llvm::Value *x : xs) cs.push_back(cast<llvm::Constant>(x));
            return llvm::ConstantVector::get(cs);
        }
        for (size_t i = 0; i < xs.size(); i++) v = b_.CreateInsertElement(v, xs[i], (uint64_t)i);
        return v;
    }

    Val slice(hir::SliceOf *s) {
        llvm::Value *ptr = nullptr, *len = nullptr;
        const Type *bt = s->base->type;
        llvm::Type *elem = nullptr;
        if (auto *a = dyn_cast<ArrayType>(bt)) {
            ptr = place(s->base);
            len = b_.getInt64(a->len);
            elem = mem_type(a->elem);
        } else if (auto *p = dyn_cast<PointerType>(bt)) { // [*]T：长度不知道，只查 lo <= hi
            ptr = value(s->base).a;
            elem = mem_type(p->elem);
        } else {
            Val v = value(s->base);
            ptr = v.a;
            len = v.b;
            elem = mem_type(cast<SliceType>(bt)->elem);
        }
        llvm::Value *lo = value(s->lo).a;
        llvm::Value *hi = s->hi ? value(s->hi).a : len;
        at(s->span);
        if (checks() && !len) {
            require(b_.CreateICmpULE(lo, hi), [&] {
                llvm::Function *f = rt("bs_panic_slice", b_.getVoidTy(), {usize_t(), usize_t(), usize_t(), ptr_t(), b_.getInt32Ty()}, true);
                b_.CreateCall(f, {lo, hi, hi, file_name(s->span), b_.getInt32(line(s->span))});
            });
        } else if (checks()) {
            require(b_.CreateAnd(b_.CreateICmpULE(lo, hi), b_.CreateICmpULE(hi, len)), [&] {
                llvm::Function *f = rt("bs_panic_slice", b_.getVoidTy(), {usize_t(), usize_t(), usize_t(), ptr_t(), b_.getInt32Ty()}, true);
                b_.CreateCall(f, {lo, hi, len, file_name(s->span), b_.getInt32(line(s->span))});
            });
        }
        return {b_.CreateInBoundsGEP(elem, ptr, lo), b_.CreateSub(hi, lo, "", /*HasNUW=*/true)};
    }

    Val call(hir::Call *c, llvm::Value *dst) {
        FnInfo &info = declare(c->callee);
        if (info.c) return c_call(*c->callee->c_plan, c->callee->type, c->callee->variadic, info.fn, c->args, c->type, c->span, dst);
        return call_with(info.fn->getFunctionType(), info.fn, info.sret, info.fn->getAttributes(), c->type, c->args, nullptr, c->span, dst);
    }

    // s.name()：从函数表里取出槽，第一个实参是接口值的上下文
    Val iface_call(hir::IfaceCall *c, llvm::Value *dst) {
        Val v = value(c->iface);
        bool sret = false;
        llvm::FunctionType *fty = lower_fn(c->sig, sret, nullptr);
        llvm::Value *slot = b_.CreateInBoundsGEP(ptr_t(), v.b, b_.getInt64(c->slot));
        auto *fp = b_.CreateAlignedLoad(ptr_t(), slot, dl_.getPointerABIAlignment(0));
        fp->setMetadata(llvm::LLVMContext::MD_invariant_load, llvm::MDNode::get(ctx_, {})); // 函数表不变（llvm.md 第 6 节）
        return call_with(fty, fp, sret, llvm::AttributeList(), c->type, c->args, v.a, c->span, dst);
    }

    // 调一个值：Fn（函数指针是前一半，上下文是后一半、排在实参前面）或者 *fn（就是函数指针）
    Val call_value(hir::CallValue *c, llvm::Value *dst) {
        Val v = value(c->callee);
        if (!c->closure) // *fn：按 C 的约定调（签名 C 里写不出来的照 basalt 之间的）
            if (auto it = P.c_fn_plans.find(c->lowered); it != P.c_fn_plans.end() && it->second)
                return c_call(*it->second, c->lowered, false, v.a, c->args, c->type, c->span, dst);
        bool sret = false;
        llvm::FunctionType *fty = lower_fn(c->lowered, sret, nullptr);
        llvm::AttributeList attrs;
        if (sret) attrs = attrs.addParamAttribute(ctx_, 0, llvm::Attribute::getWithStructRetType(ctx_, mem_type(c->type)));
        return call_with(fty, v.a, sret, attrs, c->type, c->args, c->closure ? v.b : nullptr, c->span, dst);
    }

    // 照调用约定排实参、调用、取结果；leading 是排在实参前面的一个（接口值、Fn 的上下文）
    Val call_with(llvm::FunctionType *fty, llvm::Value *callee, bool has_sret, llvm::AttributeList attrs, Type *ret_type, llvm::ArrayRef<hir::Expr *> call_args,
                  llvm::Value *leading, Span span, llvm::Value *dst) {
        std::vector<llvm::Value *> args;
        llvm::Value *sret = nullptr;
        if (has_sret) {
            sret = dst ? dst : new_slot(ret_type, "ret");
            args.push_back(sret);
        }
        if (leading) args.push_back(leading);
        for (hir::Expr *a : call_args) {
            switch (cat(a->type)) {
            case Cat::scalar: args.push_back(value(a).a); break;
            case Cat::pair: {
                Val v = value(a);
                args.push_back(v.a);
                args.push_back(v.b);
                break;
            }
            case Cat::aggregate: {
                // 参数不能改：调用方拷一份传地址（LLVM 能证明原值没变时去掉拷贝）
                llvm::Value *tmp = new_slot(a->type, "arg");
                emit_into(a, tmp);
                args.push_back(tmp);
                break;
            }
            case Cat::none: break;
            }
        }
        at(span);
        llvm::CallInst *call = b_.CreateCall(fty, callee, args);
        call->setAttributes(attrs);
        last_call_ = call;
        if (ret_type->kind == TK::noreturn) {
            b_.CreateUnreachable();
            dead_block();
            return {};
        }
        switch (cat(ret_type)) {
        case Cat::scalar: return {call};
        case Cat::pair: return {b_.CreateExtractValue(call, 0), b_.CreateExtractValue(call, 1)};
        case Cat::aggregate:
            if (dst && dst != sret) store(dst, ret_type, {sret});
            return {sret};
        case Cat::none: return {};
        }
        return {};
    }

    // 整数运算（debug 档查溢出，release 档标 nsw / nuw）、浮点运算；向量按分量的类型做（LLVM 的指令逐个分量）
    llvm::Value *binop(hir::BinOp op, const Type *vt, llvm::Value *a, llvm::Value *c, const Type *rhs_t, Span s) {
        const Type *t = scalar_of(vt);
        if (t->is_float()) {
            switch (op) {
            case hir::BinOp::add: return b_.CreateFAdd(a, c);
            case hir::BinOp::sub: return b_.CreateFSub(a, c);
            case hir::BinOp::mul: return b_.CreateFMul(a, c);
            case hir::BinOp::div: return b_.CreateFDiv(a, c);
            default: return a;
            }
        }
        IntType *it = int_repr(t); // 整数；@flags 的枚举按它的标签做 | & ^；bool 向量只有 & | ^（没有 it）
        bool sg = it && it->is_signed;
        switch (op) {
        case hir::BinOp::add: case hir::BinOp::sub: case hir::BinOp::mul: {
            if (checks()) {
                I::ID id = op == hir::BinOp::add ? (sg ? I::sadd_with_overflow : I::uadd_with_overflow)
                           : op == hir::BinOp::sub ? (sg ? I::ssub_with_overflow : I::usub_with_overflow)
                                                   : (sg ? I::smul_with_overflow : I::umul_with_overflow);
                llvm::Value *r = b_.CreateBinaryIntrinsic(id, a, c);
                require(b_.CreateNot(b_.CreateExtractValue(r, 1)), [&] { panic("integer overflow", s); });
                return b_.CreateExtractValue(r, 0);
            }
            if (op == hir::BinOp::add) return b_.CreateAdd(a, c, "", !sg, sg);
            if (op == hir::BinOp::sub) return b_.CreateSub(a, c, "", !sg, sg);
            return b_.CreateMul(a, c, "", !sg, sg);
        }
        case hir::BinOp::add_wrap: return b_.CreateAdd(a, c);
        case hir::BinOp::sub_wrap: return b_.CreateSub(a, c);
        case hir::BinOp::mul_wrap: return b_.CreateMul(a, c);
        case hir::BinOp::div: case hir::BinOp::rem: {
            // 除以 0 所有档都查；INT_MIN / -1 按回绕（商是 INT_MIN、余数是 0，syntax.md 第 2.2 节）
            llvm::Value *zero = llvm::ConstantInt::get(a->getType(), 0);
            require(b_.CreateICmpNE(c, zero), [&] { panic("division by zero", s); });
            if (!sg) return op == hir::BinOp::div ? b_.CreateUDiv(a, c) : b_.CreateURem(a, c);
            llvm::Value *m1 = b_.CreateICmpEQ(c, llvm::ConstantInt::getSigned(a->getType(), -1));
            llvm::Value *safe = b_.CreateSelect(m1, llvm::ConstantInt::get(a->getType(), 1), c);
            if (op == hir::BinOp::div) return b_.CreateSelect(m1, b_.CreateNeg(a), b_.CreateSDiv(a, safe));
            return b_.CreateSelect(m1, zero, b_.CreateSRem(a, safe));
        }
        case hir::BinOp::band: return b_.CreateAnd(a, c);
        case hir::BinOp::bor: return b_.CreateOr(a, c);
        case hir::BinOp::bxor: return b_.CreateXor(a, c);
        case hir::BinOp::shl: case hir::BinOp::shr: {
            // 位数的类型可以和左边不一样；位数 >= 位宽：debug 档停，release 档取模
            unsigned bits = it->bits;
            llvm::Value *n = b_.CreateZExtOrTrunc(c, a->getType());
            unsigned nbits = cast<IntType>(scalar_of(rhs_t))->bits;
            if (checks()) {
                llvm::Value *amount = nbits < 64 ? b_.CreateZExt(c, same_shape(c->getType(), b_.getInt64Ty())) : c;
                require(b_.CreateICmpULT(amount, llvm::ConstantInt::get(amount->getType(), bits)), [&] { panic("shift amount is too large", s); });
            } else {
                n = (bits & (bits - 1)) == 0 ? b_.CreateAnd(n, bits - 1) : b_.CreateURem(n, llvm::ConstantInt::get(a->getType(), bits));
            }
            if (op == hir::BinOp::shl) return b_.CreateShl(a, n);
            return sg ? b_.CreateAShr(a, n) : b_.CreateLShr(a, n);
        }
        // 饱和运算：LLVM 现成的内建（乘法是比例为 0 的定点饱和乘）
        case hir::BinOp::add_sat: return b_.CreateBinaryIntrinsic(sg ? I::sadd_sat : I::uadd_sat, a, c);
        case hir::BinOp::sub_sat: return b_.CreateBinaryIntrinsic(sg ? I::ssub_sat : I::usub_sat, a, c);
        case hir::BinOp::mul_sat: return b_.CreateIntrinsic(sg ? I::smul_fix_sat : I::umul_fix_sat, {a->getType()}, {a, c, b_.getInt32(0)});
        case hir::BinOp::shl_sat: {
            llvm::Value *n = b_.CreateZExtOrTrunc(c, a->getType());
            // 位数超过位宽也是饱和（LLVM 的 sshl.sat 要位数小于位宽）
            llvm::Value *big = b_.CreateICmpUGE(n, llvm::ConstantInt::get(a->getType(), it->bits));
            llvm::Value *safe = b_.CreateSelect(big, llvm::ConstantInt::get(a->getType(), it->bits - 1), n);
            llvm::Value *r = b_.CreateBinaryIntrinsic(sg ? I::sshl_sat : I::ushl_sat, a, safe);
            llvm::Value *zero = llvm::ConstantInt::get(a->getType(), 0);
            llvm::Value *ext = sg ? b_.CreateSelect(b_.CreateICmpSLT(a, zero), llvm::ConstantInt::get(a->getType(), llvm::APInt::getSignedMinValue(it->bits)),
                                                   llvm::ConstantInt::get(a->getType(), llvm::APInt::getSignedMaxValue(it->bits)))
                                  : llvm::ConstantInt::get(a->getType(), llvm::APInt::getMaxValue(it->bits));
            llvm::Value *sat = b_.CreateSelect(b_.CreateICmpEQ(a, zero), zero, ext);
            return b_.CreateSelect(big, sat, r);
        }
        }
        return a;
    }

    llvm::Value *unop(hir::Unary *u) {
        llvm::Value *x = value(u->operand).a;
        at(u->span);
        switch (u->op) {
        case hir::UnOp::not_: return b_.CreateNot(x);
        case hir::UnOp::bnot: return b_.CreateNot(x);
        case hir::UnOp::neg_wrap: return b_.CreateNeg(x);
        case hir::UnOp::neg:
            if (scalar_of(u->type)->is_float()) return b_.CreateFNeg(x);
            if (checks()) {
                llvm::Value *r = b_.CreateBinaryIntrinsic(I::ssub_with_overflow, llvm::ConstantInt::get(x->getType(), 0), x);
                require(b_.CreateNot(b_.CreateExtractValue(r, 1)), [&] { panic("integer overflow", u->span); });
                return b_.CreateExtractValue(r, 0);
            }
            return b_.CreateNSWNeg(x);
        }
        return x;
    }

    // #hash：乘法折叠（128 位的积高低两半异或，同 wyhash / rapidhash 的思路），种子是运行时的 bs_hash_seed；
    // 按内容的 []const u8 调运行时的 bs_hash_bytes（rapidhash）
    llvm::Value *mix64(llvm::Value *a, uint64_t k) {
        llvm::Type *i128 = b_.getInt128Ty(), *i64 = b_.getInt64Ty();
        llvm::Value *r = b_.CreateMul(b_.CreateZExt(a, i128), llvm::ConstantInt::get(i128, k));
        return b_.CreateXor(b_.CreateTrunc(r, i64), b_.CreateTrunc(b_.CreateLShr(r, 64), i64));
    }
    llvm::Value *hash_u64(llvm::Value *x) {
        llvm::Type *i64 = b_.getInt64Ty();
        llvm::Value *seed = b_.CreateLoad(i64, m_.getOrInsertGlobal("bs_hash_seed", i64));
        return mix64(b_.CreateXor(x, seed), 0x8bb84b93962eacc9ull);
    }
    llvm::Value *hash(hir::Hash *h) {
        llvm::Type *i64 = b_.getInt64Ty();
        switch (h->kind) {
        case hir::HashKind::u64: {
            llvm::Value *v = value(h->a).a;
            at(h->span);
            if (v->getType()->isPointerTy()) v = b_.CreatePtrToInt(v, i64);
            unsigned bits = v->getType()->getIntegerBitWidth();
            if (bits > 512) { // 很宽的：扩到 64 位的整数倍放进栈上，按字节哈希（不展开成成千上万条异或）
                unsigned w = (bits + 63) / 64 * 64;
                llvm::Value *slot = c_temp(b_.getIntNTy(w));
                b_.CreateStore(b_.CreateZExt(v, b_.getIntNTy(w)), slot);
                return b_.CreateCall(rt("bs_hash_bytes", i64, {ptr_t(), i64}), {slot, b_.getInt64(w / 8)});
            }
            if (bits > 64) { // u65 … u512：每 64 位一段异或起来
                llvm::Value *x = b_.CreateTrunc(v, i64);
                for (unsigned k = 64; k < bits; k += 64) x = b_.CreateXor(x, b_.CreateTrunc(b_.CreateLShr(v, k), i64));
                v = x;
            } else if (bits < 64) {
                v = b_.CreateZExt(v, i64);
            }
            return hash_u64(v);
        }
        case hir::HashKind::f64: {
            llvm::Value *v = value(h->a).a;
            at(h->span);
            if (v->getType()->isFloatTy()) v = b_.CreateFPExt(v, b_.getDoubleTy());
            llvm::Value *zero = llvm::ConstantFP::get(b_.getDoubleTy(), 0.0);
            v = b_.CreateSelect(b_.CreateFCmpOEQ(v, zero), zero, v); // -0.0 和 0.0 相等，哈希也要一样
            return hash_u64(b_.CreateBitCast(v, i64));
        }
        case hir::HashKind::bytes: {
            Val s = value(h->a);
            at(h->span);
            return b_.CreateCall(rt("bs_hash_bytes", i64, {ptr_t(), i64}), {s.a, s.b});
        }
        case hir::HashKind::mix: {
            llvm::Value *x = value(h->a).a, *y = value(h->b).a;
            at(h->span);
            return mix64(b_.CreateXor(x, y), 0x4b33a62ed433d4a3ull);
        }
        }
        return nullptr;
    }

    llvm::Value *compare(hir::Compare *c) {
        const Type *t = scalar_of(c->lhs->type); // 向量逐个分量比，得到 <N x i1>
        if (isa<SliceType>(t)) return str_equal(c); // 字符串：比内容
        llvm::Value *a = value(c->lhs).a, *d = value(c->rhs).a;
        at(c->span);
        if (t->is_float()) {
            switch (c->op) {
            case hir::CmpOp::eq: return b_.CreateFCmpOEQ(a, d);
            case hir::CmpOp::ne: return b_.CreateFCmpUNE(a, d);
            case hir::CmpOp::lt: return b_.CreateFCmpOLT(a, d);
            case hir::CmpOp::le: return b_.CreateFCmpOLE(a, d);
            case hir::CmpOp::gt: return b_.CreateFCmpOGT(a, d);
            case hir::CmpOp::ge: return b_.CreateFCmpOGE(a, d);
            }
        }
        IntType *it = int_repr(t);
        bool sg = it && it->is_signed;
        switch (c->op) {
        case hir::CmpOp::eq: return b_.CreateICmpEQ(a, d);
        case hir::CmpOp::ne: return b_.CreateICmpNE(a, d);
        case hir::CmpOp::lt: return sg ? b_.CreateICmpSLT(a, d) : b_.CreateICmpULT(a, d);
        case hir::CmpOp::le: return sg ? b_.CreateICmpSLE(a, d) : b_.CreateICmpULE(a, d);
        case hir::CmpOp::gt: return sg ? b_.CreateICmpSGT(a, d) : b_.CreateICmpUGT(a, d);
        case hir::CmpOp::ge: return sg ? b_.CreateICmpSGE(a, d) : b_.CreateICmpUGE(a, d);
        }
        return a;
    }

    // []const u8 的 == / !=：长度一样再按字节比（memcmp）
    llvm::Value *str_equal(hir::Compare *c) {
        Val a = value(c->lhs), d = value(c->rhs);
        at(c->span);
        llvm::BasicBlock *from = b_.GetInsertBlock(), *bytes = new_block("str.bytes"), *end = new_block("str.end");
        b_.CreateCondBr(b_.CreateICmpEQ(a.b, d.b), bytes, end);
        b_.SetInsertPoint(bytes);
        llvm::Function *memcmp = rt("memcmp", b_.getInt32Ty(), {ptr_t(), ptr_t(), usize_t()});
        llvm::Value *same = b_.CreateICmpEQ(b_.CreateCall(memcmp, {a.a, d.a, a.b}), b_.getInt32(0));
        llvm::BasicBlock *bytes_end = b_.GetInsertBlock();
        b_.CreateBr(end);
        b_.SetInsertPoint(end);
        llvm::PHINode *phi = b_.CreatePHI(b_.getInt1Ty(), 2);
        phi->addIncoming(b_.getFalse(), from);
        phi->addIncoming(same, bytes_end);
        return c->op == hir::CmpOp::eq ? (llvm::Value *)phi : b_.CreateNot(phi);
    }

    Val cast_value(hir::Cast *c) {
        Val v = value(c->value);
        at(c->span);
        const Type *from = scalar_of(c->value->type), *to = scalar_of(c->type); // 向量按分量的类型转（转换指令逐个分量）
        llvm::Type *tt = value_type(c->type);
        switch (c->cast) {
        case hir::CastKind::int_resize: {
            IntType *fi = int_repr(from), *ti = int_repr(to);
            llvm::Value *x = v.a;
            llvm::Value *r = ti->bits < fi->bits ? b_.CreateTrunc(x, tt) : ti->bits > fi->bits ? (fi->is_signed ? b_.CreateSExt(x, tt) : b_.CreateZExt(x, tt)) : x;
            if (c->checked && checks()) {
                // 装不装得下：截断的看截完再扩回来是不是原值；同宽或变宽、符号变了的看是不是负数
                llvm::Value *ok = nullptr;
                if (ti->bits < fi->bits) {
                    llvm::Value *back = ti->is_signed ? b_.CreateSExt(r, x->getType()) : b_.CreateZExt(r, x->getType());
                    ok = b_.CreateICmpEQ(back, x);
                } else if (fi->is_signed && !ti->is_signed) {
                    ok = b_.CreateICmpSGE(x, llvm::ConstantInt::get(x->getType(), 0));
                } else if (!fi->is_signed && ti->is_signed && ti->bits == fi->bits) {
                    ok = b_.CreateICmpSGE(x, llvm::ConstantInt::get(x->getType(), 0));
                }
                if (ok) require(ok, [&] { panic("integer cast doesn't fit", c->span); });
            }
            return {r};
        }
        case hir::CastKind::int_to_float:
            return {cast<IntType>(from)->is_signed ? b_.CreateSIToFP(v.a, tt) : b_.CreateUIToFP(v.a, tt)};
        case hir::CastKind::float_to_int: {
            // 越界饱和、NaN 变 0（syntax.md 第 2.1 节；就是 llvm.fptosi.sat）
            I::ID id = cast<IntType>(to)->is_signed ? I::fptosi_sat : I::fptoui_sat;
            return {b_.CreateIntrinsic(id, {tt, v.a->getType()}, {v.a})};
        }
        case hir::CastKind::float_resize:
            return {cast<FloatType>(to)->bits > cast<FloatType>(from)->bits ? b_.CreateFPExt(v.a, tt) : b_.CreateFPTrunc(v.a, tt)};
        case hir::CastKind::bool_to_int: return {b_.CreateZExt(v.a, tt)};
        case hir::CastKind::array_vector: { // 按内存里的样子：数组的地址上按元素的对齐读整个向量，或者写进一个数组的栈槽
            if (auto *vt = dyn_cast<VectorType>(c->type)) return {load_vector(v.a, vt, align_of(vt->elem))};
            auto *vf = cast<VectorType>(c->value->type);
            llvm::Value *slot = new_slot(c->type, "arr");
            store_vector(slot, vf, v.a, align_of(vf->elem));
            return {slot};
        }
        case hir::CastKind::array_ptr_to_slice: {
            auto *arr = cast<ArrayType>(cast<PointerType>(from)->elem);
            return {v.a, b_.getInt64(arr->len)};
        }
        case hir::CastKind::slice_to_const: case hir::CastKind::ptr_cast: case hir::CastKind::error_set: case hir::CastKind::reinterpret: return v;
        case hir::CastKind::slice_ptr: return {v.a};
        case hir::CastKind::closure_ctx: return {v.b};
        case hir::CastKind::int_to_enum: {
            // 先在原来的位宽上查是不是一个成员的值，再转成标签的位宽
            IntType *fi = int_repr(from);
            auto *et = cast<EnumType>(to);
            llvm::Value *x = v.a;
            if (c->checked && checks()) {
                llvm::Value *ok = b_.getFalse();
                for (const EnumMember &m : et->members) {
                    llvm::APInt w = et->tag->is_signed ? m.value.sextOrTrunc(fi->bits) : m.value.zextOrTrunc(fi->bits);
                    bool same = (et->tag->is_signed ? w.sextOrTrunc(et->tag->bits) : w.zextOrTrunc(et->tag->bits)) == m.value;
                    if (same) ok = b_.CreateOr(ok, b_.CreateICmpEQ(x, b_.getInt(w)));
                }
                require(ok, [&] { panic("the integer is not a value of the enum ('as' to an enum)", c->span); });
            }
            if (et->tag->bits < fi->bits) return {b_.CreateTrunc(x, tt)};
            if (et->tag->bits > fi->bits) return {fi->is_signed ? b_.CreateSExt(x, tt) : b_.CreateZExt(x, tt)};
            return {x};
        }
        }
        return v;
    }

    const hir::Program &P;
    const Sources &sources_;
    llvm::Module &m_;
    llvm::LLVMContext &ctx_;
    llvm::IRBuilder<> b_;
    const llvm::DataLayout &dl_;
    CodegenOptions o_;
    llvm::DIBuilder di_;
    llvm::DICompileUnit *cu_ = nullptr;
    std::map<u32, llvm::DIFile *> files_;
    llvm::DenseMap<const Type *, llvm::DIType *> di_types_;
    llvm::DenseMap<const StructType *, llvm::StructType *> structs_;
    llvm::DenseMap<const StructType *, std::vector<unsigned>> slots_; // 有 @align 的结构体：字段 → IR 里的元素下标
    llvm::CallInst *last_call_ = nullptr; // 刚生成的调用（return #tail 要给它标 musttail）
    struct CoroState {                    // 正在生成的协程
        llvm::Value *id = nullptr, *hdl = nullptr, *promise = nullptr;
        llvm::BasicBlock *cleanup = nullptr, *ret = nullptr;
        const StructType *task = nullptr; // 任务：promise 的类型（生成器是空）
        llvm::BasicBlock *final_bb = nullptr; // 唯一的 final 让出点所在的块
    };
    std::optional<CoroState> coro_;
    llvm::DenseMap<const StructType *, llvm::Function *> await_wrappers_, final_wrappers_;
    llvm::DenseMap<const UnionType *, llvm::StructType *> unions_;
    llvm::DenseMap<llvm::Value *, llvm::Align> low_align_; // 实际的对齐比类型小的地址（field_addr 记的）：读写按它
    llvm::DenseMap<const hir::ConstSlice *, llvm::Constant *> const_arrays_; // 编译期算出来的切片的元素
    llvm::DenseMap<const hir::Global *, llvm::GlobalVariable *> globals_;
    std::map<const hir::Function *, FnInfo> fns_;
    std::map<const hir::CPlan *, CLower> c_lowered_;            // C 的传法在这个模块里排出来的样子
    const hir::Expr *materializing_ = nullptr;                    // place() 正把哪个不是位置的值算进临时的（查互相递归）
    std::map<const hir::Function *, llvm::Function *> cfn_thunks_; // *fn 取地址时的转接函数
    std::map<std::string, llvm::Constant *> strings_;
    llvm::StructType *slice_ty_ = nullptr;
    llvm::DIType *usize_di_ = nullptr;
    // 正在生成的函数
    llvm::Function *fn_ = nullptr;
    hir::Function *cur_ = nullptr;
    llvm::Instruction *alloca_point_ = nullptr;
    llvm::Value *sret_ = nullptr;
    llvm::DIScope *scope_ = nullptr;
    // 贴进来的 inline fn 的调试信息：现在的 inlinedAt、进每一层内联前的作用域（贴回来的块回到它）
    struct InlineCtx {
        llvm::DIScope *scope;
        llvm::DILocation *inlined_at;
        u32 file; // 这一层的文件（函数或者 inline fn 写在哪个文件里）
    };
    llvm::DILocation *inlined_at_ = nullptr;
    u32 ctx_file_ = 0; // 当前这一层的文件
    std::vector<InlineCtx> inline_stack_;
    llvm::DenseMap<const hir::Function *, llvm::DISubprogram *> inline_sps_;
    llvm::DenseMap<std::pair<llvm::DIScope *, u32>, llvm::DILexicalBlockFile *> file_scopes_;
    // 覆盖率：正在生成的函数的计数（没开、或者这个函数不插时为空）、这个模块生成完的
    struct CovState {
        llvm::GlobalVariable *name = nullptr;        // __profn_：计数的 intrinsic 认它
        std::vector<llvm::CallInst *> incs;         // 插下的计数
        llvm::DenseMap<const void *, unsigned> ids; // 一段代码（语句、表达式、块里第几条语句起）→ 它的计数
        unsigned exits = 0;                         // 生成过几处跳出
        CoverageFunction rec;
    };
    std::optional<CovState> cov_;
    std::vector<CoverageFunction> cov_fns_;
    llvm::DenseMap<const hir::Local *, llvm::Value *> locals_;
    std::vector<std::vector<hir::DeferStmt *>> scopes_; // 每层作用域登记的 defer / errdefer
    llvm::Value *cur_err_ = nullptr;                     // 正在生成的 errdefer 的错误编号（errdefer |e| 的 e）
    struct LoopFrame {
        const hir::WhileStmt *loop;
        llvm::BasicBlock *brk, *cont;
        size_t depth; // 循环外面那几层作用域的个数：break / continue 跑这一层以内的 defer
    };
    std::vector<LoopFrame> loops_;
    unsigned k_; // 生成哪个模块（Program::modules 的下标）
};

} // namespace

std::unique_ptr<llvm::Module> emit_module(const hir::Program &p, const Sources &sources, llvm::LLVMContext &ctx, llvm::TargetMachine &tm,
                                          const CodegenOptions &o, unsigned module) {
    const hir::ModuleInfo &info = p.modules[module];
    auto m = std::make_unique<llvm::Module>(info.prefix, ctx);
    if (info.file) m->setSourceFileName(sources.get(info.file).path);
    m->setTargetTriple(tm.getTargetTriple());
    m->setDataLayout(tm.createDataLayout());
    Emitter(p, sources, *m, o, module).run();
    return m;
}

} // namespace bs
