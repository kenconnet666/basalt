// 进程内用 clang 读 C / C++ 头文件、按 clang 算的调用约定调过去（ir_route 的 interop / lto、cpp_interop 共用）：
// 一趟 clang 前端里 MultiplexConsumer 串起 [自己的、CodeGenerator、自己的]——前面那个在 clang 收尾之前算调用约定、记布局、
// 让 clang 生成要用的 static inline 和声明；后面那个把 clang 生成的模块拿走。basalt 这边的代码由 Emitter 按计划生成。
#pragma once

#include "ir.h"

#include <clang/AST/ASTConsumer.h>
#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/AST/DeclCXX.h>
#include <clang/AST/GlobalDecl.h>
#include <clang/AST/RecordLayout.h>
#include <clang/CodeGen/CGFunctionInfo.h>
#include <clang/CodeGen/CodeGenABITypes.h>
#include <clang/CodeGen/ModuleBuilder.h>
#include <clang/Frontend/FrontendAction.h>
#include <clang/Frontend/MultiplexConsumer.h>
#include <clang/Lex/MacroInfo.h>
#include <clang/Lex/Preprocessor.h>

#include <algorithm>
#include <map>

namespace spike {

using Kind = clang::CodeGen::ABIArgInfo::Kind;

// 一个参数（或返回值）怎么传：从 clang 的 ABIArgInfo 抄下来的纯数据，读头文件那一趟结束（AST 销毁）后照样能用
struct ArgPlan {
    Kind kind = Kind::Ignore;
    llvm::Type *mem = nullptr;    // 这个类型在内存里的 LLVM 类型（clang 的 convertTypeForMemory）
    llvm::Type *coerce = nullptr; // Direct / Extend：按什么类型传
    bool flatten = false;         // Direct 且 coerce 是结构体：拆成几个参数
    bool byval = false;           // Indirect：SysV 上按值压栈（byval）；Win64 上传调用方拷贝的地址
    unsigned align = 0;           // Indirect 的对齐
    bool sext = false, zext = false;
    unsigned first = 0, count = 0; // 占 IR 参数的第几个起、几个
};

struct CallPlan {
    ArgPlan ret;
    std::vector<ArgPlan> args;
    bool variadic = false, sret = false;
    bool sret_after_this = false; // C++ 方法：有的 ABI 把返回值的指针排在 this 后面（clang 的 isSRetAfterThis）
    unsigned sret_index = 0;
    llvm::FunctionType *fty = nullptr;
    llvm::AttributeList attrs;
    std::string symbol;      // 链接用的名字（C 的就是原名，C++ 的是修饰过的）
    std::string unsupported; // 不为空：有这里没实现的传法
};

inline ArgPlan plan_arg(const clang::CodeGen::ABIArgInfo &ai, llvm::Type *mem, std::string &unsupported) {
    ArgPlan p;
    p.kind = ai.getKind();
    p.mem = mem;
    switch (ai.getKind()) {
    case Kind::Direct:
    case Kind::Extend:
        p.coerce = ai.getCoerceToType();
        if (ai.getDirectOffset() != 0 || ai.getPaddingType()) unsupported = "direct with offset / padding";
        p.flatten = ai.isDirect() && ai.getCanBeFlattened() && llvm::isa<llvm::StructType>(p.coerce);
        if (ai.isExtend()) {
            p.sext = ai.isSignExt();
            p.zext = ai.isZeroExt();
        }
        break;
    case Kind::Indirect:
        p.byval = ai.getIndirectByVal();
        p.align = (unsigned)ai.getIndirectAlign().getQuantity();
        if (ai.getIndirectRealign()) unsupported = "indirect realign";
        break;
    case Kind::Ignore:
        break;
    default:
        unsupported = "ABI kind " + std::to_string((int)ai.getKind());
    }
    return p;
}

// 按计划排出 IR 的参数表和 ABI 相关的属性（sret、byval、zeroext / signext）
inline void lay_out(CallPlan &p, llvm::LLVMContext &lc) {
    llvm::Type *ptr = llvm::PointerType::get(lc, 0);
    std::vector<llvm::Type *> params;
    llvm::Type *ret = llvm::Type::getVoidTy(lc);
    if (p.ret.kind == Kind::Direct || p.ret.kind == Kind::Extend) ret = p.ret.coerce;
    p.sret = p.ret.kind == Kind::Indirect;
    if (p.sret && !p.sret_after_this) {
        p.sret_index = 0;
        params.push_back(ptr);
    }
    for (ArgPlan &a : p.args) {
        if (p.sret && p.sret_after_this && &a == &p.args[1]) {
            p.sret_index = (unsigned)params.size();
            params.push_back(ptr);
        }
        a.first = (unsigned)params.size();
        if (a.kind == Kind::Direct && a.flatten)
            for (llvm::Type *e : llvm::cast<llvm::StructType>(a.coerce)->elements()) params.push_back(e);
        else if (a.kind == Kind::Direct || a.kind == Kind::Extend) params.push_back(a.coerce);
        else if (a.kind == Kind::Indirect) params.push_back(ptr);
        a.count = (unsigned)params.size() - a.first;
    }
    p.fty = llvm::FunctionType::get(ret, params, p.variadic);
    llvm::AttributeList al;
    if (p.ret.sext) al = al.addRetAttribute(lc, llvm::Attribute::SExt);
    if (p.ret.zext) al = al.addRetAttribute(lc, llvm::Attribute::ZExt);
    if (p.sret) {
        llvm::AttrBuilder ab(lc);
        ab.addStructRetAttr(p.ret.mem);
        ab.addAttribute(llvm::Attribute::NoAlias);
        ab.addAlignmentAttr(llvm::Align(std::max(1u, p.ret.align)));
        al = al.addParamAttributes(lc, p.sret_index, ab);
    }
    for (ArgPlan &a : p.args) {
        if (a.sext) al = al.addParamAttribute(lc, a.first, llvm::Attribute::SExt);
        if (a.zext) al = al.addParamAttribute(lc, a.first, llvm::Attribute::ZExt);
        if (a.kind == Kind::Indirect && a.byval) {
            llvm::AttrBuilder ab(lc);
            ab.addByValAttr(a.mem);
            ab.addAlignmentAttr(llvm::Align(std::max(1u, a.align)));
            al = al.addParamAttributes(lc, a.first, ab);
        }
    }
    p.attrs = al;
}

inline std::string describe(const ArgPlan &a, bool is_ret) {
    switch (a.kind) {
    case Kind::Direct:
        return "direct " + type_text(a.coerce) + (a.flatten ? " (split)" : "");
    case Kind::Extend:
        return std::string(a.sext ? "sext " : a.zext ? "zext " : "") + type_text(a.coerce);
    case Kind::Indirect:
        return is_ret ? "sret" : a.byval ? "byval" : "pointer to a copy";
    case Kind::Ignore:
        return "void";
    default:
        return "?";
    }
}

struct Record {
    llvm::Type *mem = nullptr;
    uint64_t size = 0, align = 0;
    std::map<std::string, uint64_t> offsets; // 字段 → 字节偏移（clang 的布局）
};

// 要从头文件里拿的东西；名字可以带命名空间（phys::World），记录可以写 typedef / using 的名字（模板的实例就这样点名）
struct ImportRequest {
    std::vector<std::string> fns;      // 函数（C 的，或 extern "C" 的）
    std::vector<std::string> methods;  // C++ 的方法：不经转接层，按 clang 算的 C++ 调用约定、修饰过的名字直接调
    std::vector<std::string> fn_types; // 函数指针的 typedef（basalt 实现、对面来调）
    std::vector<std::string> records;
    std::vector<std::string> macros;
    std::vector<std::string> globals;
};

// 读头文件那一趟拿到的东西
struct Imported {
    std::map<std::string, CallPlan> fns; // 函数和直接调的 C++ 方法
    std::map<std::string, CallPlan> fn_types;
    std::map<std::string, Record> records;
    std::map<std::string, std::string> macros;
    std::map<std::string, std::string> globals; // 名字 → 链接用的名字
    std::vector<std::string> notes;             // 布局对照、和 clang 自己的声明对不上的地方
    int abi_mismatch = 0, layout_diff = 0;
    std::unique_ptr<llvm::Module> module; // clang 生成的：函数声明（按对面的调用约定）、static inline / 转接层的定义、全局变量
    double ms = 0;
};

// 按带命名空间的名字收集声明（命名空间、extern "C" 块、类的成员都往里找；同名的重载留第一个）
inline void collect_decls(clang::DeclContext *dc, std::map<std::string, clang::NamedDecl *> &out) {
    for (clang::Decl *d : dc->decls()) {
        if (auto *nd = llvm::dyn_cast<clang::NamedDecl>(d))
            if (nd->getDeclName().isIdentifier()) out.emplace(nd->getQualifiedNameAsString(), nd);
        if (llvm::isa<clang::NamespaceDecl, clang::LinkageSpecDecl>(d)) collect_decls(llvm::cast<clang::DeclContext>(d), out);
        if (auto *rd = llvm::dyn_cast<clang::CXXRecordDecl>(d))
            if (rd->isThisDeclarationADefinition()) collect_decls(rd, out);
    }
}

// clang 的 CodeGenerator 前面的那个消费者：在 clang 收尾（Release）之前，
// 要用的 static inline 函数登记成要生成的，按 clang 的 ABI 信息算好每个函数的调用约定，记下结构体的布局
class BeforeCodegen : public clang::ASTConsumer {
public:
    BeforeCodegen(clang::CompilerInstance &ci, clang::CodeGenerator &cg, llvm::LLVMContext &lc, const ImportRequest &req,
                  Imported &out)
        : ci_(ci), cg_(cg), lc_(lc), req_(req), out_(out) {}

    void HandleTranslationUnit(clang::ASTContext &ctx) override {
        std::map<std::string, clang::NamedDecl *> by_name;
        collect_decls(ctx.getTranslationUnitDecl(), by_name);
        clang::CodeGen::CodeGenModule &cgm = cg_.CGM();

        for (const std::string &name : req_.fns) {
            auto *fd = llvm::dyn_cast_or_null<clang::FunctionDecl>(by_name[name]);
            if (!fd) {
                missing("function", name);
                continue;
            }
            auto fpt = clang::CanQual<clang::FunctionProtoType>::CreateUnsafe(ctx.getCanonicalType(fd->getType()));
            CallPlan plan = make_plan(clang::CodeGen::arrangeFreeFunctionType(cgm, fpt));
            // clang 自己按 C 调用约定生成的声明（static inline 的顺便登记成要生成定义），拿来对照
            auto *decl = llvm::dyn_cast<llvm::Function>(cg_.GetAddrOfGlobal(clang::GlobalDecl(fd), false));
            plan.symbol = decl ? decl->getName().str() : name;
            compare(name, plan, decl);
            out_.fns[name] = std::move(plan);
        }
        for (const std::string &name : req_.methods) {
            auto *md = llvm::dyn_cast_or_null<clang::CXXMethodDecl>(by_name[name]);
            if (!md || md->isStatic()) {
                missing("method", name);
                continue;
            }
            CallPlan plan = make_plan(clang::CodeGen::arrangeCXXMethodType(
                cgm, md->getParent(), md->getType()->castAs<clang::FunctionProtoType>(), md));
            auto *decl = llvm::dyn_cast<llvm::Function>(cg_.GetAddrOfGlobal(clang::GlobalDecl(md), false));
            plan.symbol = decl ? decl->getName().str() : name;
            compare(name, plan, decl);
            out_.fns[name] = std::move(plan);
        }
        for (const std::string &name : req_.fn_types) {
            auto *td = llvm::dyn_cast_or_null<clang::TypedefNameDecl>(by_name[name]);
            if (!td) {
                missing("function type", name);
                continue;
            }
            auto fpt = clang::CanQual<clang::FunctionProtoType>::CreateUnsafe(
                ctx.getCanonicalType(td->getUnderlyingType()->getPointeeType()));
            out_.fn_types[name] = make_plan(clang::CodeGen::arrangeFreeFunctionType(cgm, fpt));
        }
        for (const std::string &name : req_.records) record(ctx, by_name[name], name);
        clang::Preprocessor &pp = ci_.getPreprocessor();
        for (const std::string &name : req_.macros) {
            const clang::MacroInfo *mi = pp.getMacroInfo(pp.getIdentifierInfo(name));
            std::string text;
            if (mi)
                for (const clang::Token &tok : mi->tokens()) text += pp.getSpelling(tok);
            out_.macros[name] = text;
        }
        for (const std::string &name : req_.globals) {
            auto *vd = llvm::dyn_cast_or_null<clang::VarDecl>(by_name[name]);
            if (!vd) {
                missing("global", name);
                continue;
            }
            // 生成 extern 的全局变量声明；C++ 的名字是修饰过的
            out_.globals[name] = cg_.GetAddrOfGlobal(clang::GlobalDecl(vd), false)->getName().str();
        }
    }

private:
    void missing(const char *what, const std::string &name) {
        out_.notes.push_back(std::string("missing ") + what + " " + name);
        out_.abi_mismatch++;
    }

    void record(clang::ASTContext &ctx, clang::NamedDecl *nd, const std::string &name) {
        clang::QualType qt;
        if (auto *td = llvm::dyn_cast_or_null<clang::TypedefNameDecl>(nd)) qt = td->getUnderlyingType();
        else if (auto *rd = llvm::dyn_cast_or_null<clang::RecordDecl>(nd)) qt = ctx.getCanonicalTagType(rd);
        const clang::RecordDecl *rd = qt.isNull() ? nullptr : qt->getAsRecordDecl();
        if (!rd || !rd->getDefinition()) {
            missing("record", name);
            return;
        }
        rd = rd->getDefinition();
        clang::CodeGen::CodeGenModule &cgm = cg_.CGM();
        const clang::ASTRecordLayout &lay = ctx.getASTRecordLayout(rd);
        Record r;
        r.mem = clang::CodeGen::convertTypeForMemory(cgm, qt);
        r.size = (uint64_t)lay.getSize().getQuantity();
        r.align = (uint64_t)lay.getAlignment().getQuantity();
        std::vector<llvm::Type *> fields;
        for (const clang::FieldDecl *f : rd->fields()) {
            r.offsets[f->getName().str()] = lay.getFieldOffset(f->getFieldIndex()) / 8;
            fields.push_back(clang::CodeGen::convertTypeForMemory(cgm, f->getType()));
        }
        // 对照：basalt 自己排布局（字段类型按顺序拼成普通的 LLVM 结构体）和 clang 的差在哪；有基类、虚函数的 C++ 类不比
        auto *cxx = llvm::dyn_cast<clang::CXXRecordDecl>(rd);
        std::string note = std::string("layout ") + name + " (size " + std::to_string(r.size) + ", align " +
                           std::to_string(r.align) + ")";
        if (cxx && (cxx->getNumBases() || cxx->isPolymorphic())) {
            out_.notes.push_back(note + ": C++ class with bases / virtuals, clang's layout taken as is");
        } else {
            const llvm::StructLayout *own = cg_.GetModule()->getDataLayout().getStructLayout(llvm::StructType::get(lc_, fields));
            std::string diff;
            unsigned i = 0;
            for (const clang::FieldDecl *f : rd->fields()) {
                uint64_t want = r.offsets[f->getName().str()], got = own->getElementOffset(i++);
                if (want != got)
                    diff += " " + f->getName().str() + "@" + std::to_string(got) + "(clang " + std::to_string(want) + ")";
            }
            if (own->getSizeInBytes() != r.size)
                diff += " size " + std::to_string(own->getSizeInBytes()) + "(clang " + std::to_string(r.size) + ")";
            if (own->getAlignment().value() != r.align)
                diff += " align " + std::to_string(own->getAlignment().value()) + "(clang " + std::to_string(r.align) + ")";
            out_.notes.push_back(note + ": " + (diff.empty() ? "same as basalt's own rule" : "DIFFERS:" + diff));
            if (!diff.empty()) out_.layout_diff++;
        }
        out_.records[name] = std::move(r);
    }

    CallPlan make_plan(const clang::CodeGen::CGFunctionInfo &fi) {
        clang::CodeGen::CodeGenModule &cgm = cg_.CGM();
        auto mem_of = [&](clang::CanQualType t) -> llvm::Type * {
            return t->isVoidType() ? nullptr : clang::CodeGen::convertTypeForMemory(cgm, t);
        };
        CallPlan p;
        p.variadic = fi.isVariadic();
        p.sret_after_this = fi.getReturnInfo().isIndirect() && fi.getReturnInfo().isSRetAfterThis();
        p.ret = plan_arg(fi.getReturnInfo(), mem_of(fi.getReturnType()), p.unsupported);
        p.ret.flatten = false; // 只有参数会拆开；返回值的 coerce 结构体整个返回
        for (const auto &a : fi.arguments()) p.args.push_back(plan_arg(a.info, mem_of(a.type), p.unsupported));
        lay_out(p, lc_);
        return p;
    }

    // 自己按计划排的函数类型、ABI 属性要和 clang 生成的声明一模一样
    void compare(const std::string &name, const CallPlan &p, llvm::Function *decl) {
        std::string diff;
        if (!decl) diff = " no declaration from clang";
        else {
            if (decl->getFunctionType() != p.fty)
                diff += " type " + type_text(p.fty) + " vs clang " + type_text(decl->getFunctionType());
            const llvm::Attribute::AttrKind abi[] = {llvm::Attribute::StructRet, llvm::Attribute::ByVal,
                                                     llvm::Attribute::ZExt, llvm::Attribute::SExt,
                                                     llvm::Attribute::InReg};
            for (auto k : abi) {
                if (p.attrs.hasRetAttr(k) != decl->getAttributes().hasRetAttr(k))
                    diff += std::string(" ret ") + llvm::Attribute::getNameFromAttrKind(k).str();
                for (unsigned i = 0; i < p.fty->getNumParams(); i++)
                    if (p.attrs.hasParamAttr(i, k) != decl->getAttributes().hasParamAttr(i, k))
                        diff += " param" + std::to_string(i) + " " + llvm::Attribute::getNameFromAttrKind(k).str();
            }
        }
        if (!p.unsupported.empty()) diff += " unsupported: " + p.unsupported;
        if (!diff.empty()) {
            out_.notes.push_back("ABI of " + name + " differs from clang:" + diff);
            out_.abi_mismatch++;
        }
    }

    clang::CompilerInstance &ci_;
    clang::CodeGenerator &cg_;
    llvm::LLVMContext &lc_;
    const ImportRequest &req_;
    Imported &out_;
};

// CodeGenerator 后面的那个：clang 收尾完，模块交给我们（CompilerInstance 结束时会销毁消费者，所以在这里拿）
class AfterCodegen : public clang::ASTConsumer {
public:
    AfterCodegen(clang::CodeGenerator &cg, Imported &out) : cg_(cg), out_(out) {}
    void HandleTranslationUnit(clang::ASTContext &) override { out_.module = cg_.ReleaseModule(); }

private:
    clang::CodeGenerator &cg_;
    Imported &out_;
};

class ImportAction : public clang::ASTFrontendAction {
public:
    ImportAction(llvm::LLVMContext &lc, const ImportRequest &req, Imported &out) : lc_(lc), req_(req), out_(out) {}
    std::unique_ptr<clang::ASTConsumer> CreateASTConsumer(clang::CompilerInstance &ci, llvm::StringRef) override {
        std::unique_ptr<clang::CodeGenerator> cg = clang::CreateLLVMCodeGen(ci, "import", lc_);
        clang::CodeGenerator &ref = *cg;
        std::vector<std::unique_ptr<clang::ASTConsumer>> cs;
        cs.push_back(std::make_unique<BeforeCodegen>(ci, ref, lc_, req_, out_));
        cs.push_back(std::move(cg));
        cs.push_back(std::make_unique<AfterCodegen>(ref, out_));
        return std::make_unique<clang::MultiplexConsumer>(std::move(cs));
    }

private:
    llvm::LLVMContext &lc_;
    const ImportRequest &req_;
    Imported &out_;
};

// 读一个文件（C 的或 C++ 的，按扩展名）：拿到计划、布局，还有 clang 生成的模块（在 lc 里，和 basalt 的代码放一起）
inline bool import_file(llvm::LLVMContext &lc, const std::string &path, const std::vector<std::string> &flags,
                        const ImportRequest &req, Imported &out) {
    double t0 = now_ms();
    auto vfs = llvm::vfs::getRealFileSystem();
    Diags d(*vfs);
    auto inv = make_invocation(path, d, vfs, flags);
    ImportAction act(lc, req, out);
    bool ok = inv && run_action(std::move(inv), d, vfs, act) && out.module;
    out.ms = now_ms() - t0;
    return ok;
}

// 生成 basalt 这边的代码：值都放在栈上的槽里（-O0 的样子），调过去时按计划把槽里的值转成对面要的样子
struct Emitter {
    llvm::LLVMContext &lc;
    llvm::Module &m;
    Imported &im;
    llvm::IRBuilder<> b;
    const llvm::DataLayout &dl;
    Emitter(llvm::Module &mod, Imported &i) : lc(mod.getContext()), m(mod), im(i), b(lc), dl(mod.getDataLayout()) {}

    llvm::Value *slot(llvm::Type *t, unsigned align = 0) {
        auto *a = b.CreateAlloca(t);
        a->setAlignment(llvm::Align(std::max<uint64_t>({align, dl.getABITypeAlign(t).value(), 1})));
        return a;
    }
    llvm::Value *scalar(llvm::Type *t, llvm::Value *v) {
        llvm::Value *s = slot(t);
        b.CreateStore(v, s);
        return s;
    }
    llvm::Value *i32(int v) { return scalar(b.getInt32Ty(), b.getInt32(v)); }
    llvm::Value *f32(float v) { return scalar(b.getFloatTy(), llvm::ConstantFP::get(b.getFloatTy(), v)); }
    llvm::Value *f64(double v) { return scalar(b.getDoubleTy(), llvm::ConstantFP::get(b.getDoubleTy(), v)); }
    llvm::Value *ptr(llvm::Value *p) { return scalar(b.getPtrTy(), p); }
    llvm::Value *field(const std::string &rec, llvm::Value *addr, const char *name) {
        return b.CreateConstInBoundsGEP1_64(b.getInt8Ty(), addr, im.records.at(rec).offsets.at(name));
    }
    // 按 clang 给的大小和对齐在栈上留一块（C++ 的对象也能按值放在 basalt 这边）
    llvm::Value *record(const std::string &rec) {
        const Record &r = im.records.at(rec);
        return slot(r.mem, (unsigned)r.align);
    }
    llvm::Value *vec3(float x, float y, float z, const std::string &rec = "Vec3") {
        llvm::Value *v = record(rec);
        b.CreateStore(llvm::ConstantFP::get(b.getFloatTy(), x), field(rec, v, "x"));
        b.CreateStore(llvm::ConstantFP::get(b.getFloatTy(), y), field(rec, v, "y"));
        b.CreateStore(llvm::ConstantFP::get(b.getFloatTy(), z), field(rec, v, "z"));
        return v;
    }
    llvm::GlobalVariable *global(const std::string &name) { return m.getNamedGlobal(im.globals.at(name)); }
    uint64_t size_of(llvm::Type *t) { return dl.getTypeAllocSize(t); }

    // 槽里的值按 Direct 的样子取出来（类型不一样时经一块 coerce 类型的临时内存转）
    void load_direct(const ArgPlan &a, llvm::Value *addr, std::vector<llvm::Value *> &out) {
        if (a.coerce == a.mem) {
            out.push_back(b.CreateLoad(a.coerce, addr));
            return;
        }
        llvm::Value *tmp = slot(a.coerce, dl.getABITypeAlign(a.mem).value());
        b.CreateMemCpy(tmp, llvm::MaybeAlign(), addr, llvm::MaybeAlign(), std::min(size_of(a.mem), size_of(a.coerce)));
        if (a.flatten) {
            auto *st = llvm::cast<llvm::StructType>(a.coerce);
            for (unsigned j = 0; j < st->getNumElements(); j++)
                out.push_back(b.CreateLoad(st->getElementType(j), b.CreateStructGEP(st, tmp, j)));
        } else
            out.push_back(b.CreateLoad(a.coerce, tmp));
    }
    // 反过来：Direct 传进来 / 返回来的值放回槽里
    llvm::Value *store_direct(const ArgPlan &a, llvm::ArrayRef<llvm::Value *> vals) {
        llvm::Value *res = slot(a.mem);
        if (a.coerce == a.mem) {
            b.CreateStore(vals[0], res);
            return res;
        }
        llvm::Value *tmp = slot(a.coerce, dl.getABITypeAlign(a.mem).value());
        if (a.flatten)
            for (unsigned j = 0; j < vals.size(); j++) b.CreateStore(vals[j], b.CreateStructGEP(a.coerce, tmp, j));
        else
            b.CreateStore(vals[0], tmp);
        b.CreateMemCpy(res, llvm::MaybeAlign(), tmp, llvm::MaybeAlign(), std::min(size_of(a.mem), size_of(a.coerce)));
        return res;
    }

    // 调过去：args 是放着各参数的槽；varargs 是已经按 C 的默认提升好的标量。返回放结果的槽（void 时空指针）
    llvm::Value *call(const std::string &name, std::vector<llvm::Value *> args, std::vector<llvm::Value *> varargs = {}) {
        const CallPlan &p = im.fns.at(name);
        const std::string &sym = p.symbol.empty() ? name : p.symbol;
        llvm::Function *f = m.getFunction(sym);
        llvm::FunctionCallee callee = f ? llvm::FunctionCallee(p.fty, f) : m.getOrInsertFunction(sym, p.fty);
        return call_plan(p, callee.getCallee(), args, varargs);
    }
    llvm::Value *call_plan(const CallPlan &p, llvm::Value *callee, std::vector<llvm::Value *> args,
                           std::vector<llvm::Value *> varargs = {}) {
        std::vector<llvm::Value *> ir(p.fty->getNumParams(), nullptr);
        llvm::Value *ret_slot = nullptr;
        if (p.sret) ir[p.sret_index] = ret_slot = slot(p.ret.mem, p.ret.align);
        for (size_t i = 0; i < p.args.size(); i++) {
            const ArgPlan &a = p.args[i];
            if (a.kind == Kind::Direct || a.kind == Kind::Extend) {
                std::vector<llvm::Value *> vals;
                load_direct(a, args[i], vals);
                for (unsigned j = 0; j < vals.size(); j++) ir[a.first + j] = vals[j];
            } else if (a.kind == Kind::Indirect) {
                // 一律传一份拷贝：Win64 上被调的一方可以改它，SysV 的 byval 由后端再压栈
                llvm::Value *copy = slot(a.mem, a.align);
                b.CreateMemCpy(copy, llvm::MaybeAlign(), args[i], llvm::MaybeAlign(), size_of(a.mem));
                ir[a.first] = copy;
            }
        }
        ir.insert(ir.end(), varargs.begin(), varargs.end());
        llvm::CallInst *c = b.CreateCall(p.fty, callee, ir);
        c->setAttributes(p.attrs);
        if (p.ret.kind == Kind::Direct || p.ret.kind == Kind::Extend) return store_direct(p.ret, {c});
        return ret_slot;
    }

    // 定义一个按对面调用约定的 basalt 函数（给对面当回调、或导出给对面调）：body 拿到放参数的槽，返回放结果的槽
    llvm::Function *define(const std::string &name, const CallPlan &p,
                           const std::function<llvm::Value *(std::vector<llvm::Value *> &)> &body) {
        llvm::Function *f = m.getFunction(name);
        if (f && f->isDeclaration()) f->setAttributes(p.attrs); // 对面的头文件已经声明过（同一个模块里）：补上定义
        else f = llvm::Function::Create(p.fty, llvm::Function::ExternalLinkage, name, m);
        f->setAttributes(p.attrs);
        llvm::IRBuilderBase::InsertPointGuard guard(b);
        b.SetInsertPoint(llvm::BasicBlock::Create(lc, "entry", f));
        b.SetCurrentDebugLocation(llvm::DebugLoc()); // 序言不带位置；body 里按 f 自己的 DISubprogram 设
        std::vector<llvm::Value *> slots;
        for (const ArgPlan &a : p.args) {
            if (a.kind == Kind::Direct || a.kind == Kind::Extend) {
                std::vector<llvm::Value *> vals;
                for (unsigned j = 0; j < a.count; j++) vals.push_back(f->getArg(a.first + j));
                slots.push_back(store_direct(a, vals));
            } else if (a.kind == Kind::Indirect)
                slots.push_back(f->getArg(a.first)); // byval 是自己的拷贝；Win64 是调用方专门做的拷贝
            else
                slots.push_back(slot(a.mem));
        }
        llvm::Value *res = body(slots);
        if (p.ret.kind == Kind::Direct || p.ret.kind == Kind::Extend) {
            std::vector<llvm::Value *> vals;
            load_direct(p.ret, res, vals);
            b.CreateRet(vals[0]);
        } else if (p.sret) {
            b.CreateMemCpy(f->getArg(p.sret_index), llvm::MaybeAlign(), res, llvm::MaybeAlign(), size_of(p.ret.mem));
            b.CreateRetVoid();
        } else
            b.CreateRetVoid();
        return f;
    }

    // 测试用：report_i / report_f 是对面（C）实现的，打 ok / FAIL
    void report_i(const char *name, llvm::Value *got, long long want) {
        if (got->getType() != b.getInt64Ty()) got = b.CreateSExt(got, b.getInt64Ty());
        call("report_i", {ptr(b.CreateGlobalString(name)), scalar(b.getInt64Ty(), got),
                          scalar(b.getInt64Ty(), b.getInt64(want))});
    }
    void report_f(const char *name, llvm::Value *got, double want) {
        if (got->getType()->isFloatTy()) got = b.CreateFPExt(got, b.getDoubleTy());
        call("report_f", {ptr(b.CreateGlobalString(name)), scalar(b.getDoubleTy(), got), f64(want)});
    }
    llvm::Value *load_f32(llvm::Value *p) { return b.CreateLoad(b.getFloatTy(), p); }
};

} // namespace spike
