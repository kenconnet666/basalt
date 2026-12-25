// basalt run --hot（syntax.md 第 20 节）的补丁这一半：对着 LLVM 模块做的几样（会话在自举的编译器里：selfhost/driver/hot.bsl）——
// 优化完给常量起名、给线程局部变量加取地址的函数（hot_prepare），每个外部可见函数优化完的指纹和全局变量、结构体的样子（hot_fingerprints），
// 把模块改成补丁：只留改了的函数，别的、可变的全局变量引用程序里原来的（hot_make_patch）。
//  - Windows 的补丁 DLL 拿不到 exe 的线程局部变量（编译器按 DLL 自己的 _tls_index 取）：每个线程局部变量有一个取地址的函数
//    （“名字.tls_addr”，起的那版和补丁里都生成，exe 导出全部符号），补丁里读写它的地方改成调 exe 里的那个。
#include "native.h"

#include <algorithm>
#include <llvm/ADT/StringExtras.h>
#include <llvm/IR/Constants.h>
#include <llvm/IR/DebugInfoMetadata.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/Instructions.h>
#include <llvm/IR/Intrinsics.h>
#include <llvm/IR/ModuleSlotTracker.h>
#include <llvm/Support/xxhash.h>

#include <map>
#include <memory>
#include <set>

namespace bs {

namespace {

// 一个函数优化完的指纹：每条指令（去掉调试信息的编号）和它的行列，引用的常量的内容、引用的内部函数的指纹。
// 行号也算：插了一行，后面的函数都要补（不补的话调试器里它们的行是错的）
class Fingerprint {
public:
    u64 of(const llvm::Function &f) {
        if (auto it = memo_.find(&f); it != memo_.end()) return it->second;
        if (!active_.insert(&f).second) return 0; // 互相引用的内部函数：环上的按 0 算
        std::string text;
        llvm::raw_string_ostream os(text);
        std::set<const llvm::GlobalVariable *> seen;
        os << *f.getFunctionType() << ' ' << f.getAttributes().getFnAttrs().getAsString() << '\n';
        // 整个模块共用一个编号器：它第一次用要把模块里的元数据（调试信息）全编一遍号，每个函数新建一个的话每个函数都付一次
        // （2026-12-24 VTune 看热重载：一成半的时间在这里）。先把这个函数的指令都打印完，再追它引用的常量和内部函数——
        // 追引用会递归进别的函数、把编号器换到那个函数上
        if (!mst_ || module_ != f.getParent()) {
            module_ = f.getParent();
            mst_ = std::make_unique<llvm::ModuleSlotTracker>(module_);
        }
        mst_->incorporateFunction(f);
        for (const llvm::BasicBlock &bb : f) {
            for (const llvm::Instruction &i : bb) {
                std::string one;
                llvm::raw_string_ostream is(one);
                i.print(is, *mst_);
                os << llvm::StringRef(one).substr(0, one.find(", !")); // 元数据附件（!dbg !12）的编号跟着模块里别处变
                for (const llvm::DILocation *l = i.getDebugLoc().get(); l; l = l->getInlinedAt()) os << " @" << l->getLine() << ':' << l->getColumn();
                os << '\n';
            }
        }
        for (const llvm::BasicBlock &bb : f) {
            for (const llvm::Instruction &i : bb) {
                for (const llvm::Use &u : i.operands()) refs(u.get(), os, seen);
            }
        }
        u64 h = llvm::xxh3_64bits(text) | 1;
        active_.erase(&f);
        return memo_[&f] = h;
    }

private:
    void refs(const llvm::Value *v, llvm::raw_ostream &os, std::set<const llvm::GlobalVariable *> &seen) {
        if (auto *g = llvm::dyn_cast<llvm::GlobalVariable>(v)) {
            if (g->isConstant() && g->hasInitializer() && seen.insert(g).second) {
                os << "const " << *g->getInitializer() << '\n';
                refs(g->getInitializer(), os, seen);
            }
        } else if (auto *f = llvm::dyn_cast<llvm::Function>(v)) {
            if (f->hasLocalLinkage() && !f->isDeclaration()) os << "fn " << of(*f) << '\n';
        } else if (auto *c = llvm::dyn_cast<llvm::Constant>(v)) {
            for (const llvm::Use &u : c->operands()) refs(u.get(), os, seen);
        }
    }
    std::map<const llvm::Function *, u64> memo_;
    std::set<const llvm::Function *> active_;
    const llvm::Module *module_ = nullptr;
    std::unique_ptr<llvm::ModuleSlotTracker> mst_; // module_ 的
};

// 私有的常量按内容起名：编号随生成的先后变（前面加了一个字符串，后面的都换了号），函数的指纹就会跟着变
void name_constants(llvm::Module &m) {
    for (llvm::GlobalVariable &g : m.globals()) {
        if (!g.hasLocalLinkage() || !g.isConstant() || !g.hasInitializer()) continue;
        std::string text;
        llvm::raw_string_ostream os(text);
        os << *g.getInitializer();
        g.setName("c." + llvm::utohexstr(llvm::xxh3_64bits(text)));
    }
}

bool skip_name(llvm::StringRef name) { // C 的入口、编译器的转接：不进补丁
    return name == "main" || name.starts_with("LLVMFuzzer") || name.starts_with("llvm.");
}

// 一个模块的样子：可变全局变量（名字 → 类型、对齐、是不是线程局部的）、有名字的结构体（名字 → 字段）
void shapes(const llvm::Module &m, std::map<std::string, std::string> &out) {
    for (const llvm::GlobalVariable &g : m.globals()) {
        if (g.isConstant() || !g.hasInitializer() || g.getName().starts_with("llvm.")) continue;
        std::string s;
        llvm::raw_string_ostream os(s);
        os << *g.getValueType() << " align " << g.getAlign().valueOrOne().value() << (g.isThreadLocal() ? " tls" : "");
        out["var " + g.getName().str()] = s;
    }
    for (const llvm::StructType *st : m.getIdentifiedStructTypes()) {
        if (st->isOpaque()) continue;
        std::string s;
        llvm::raw_string_ostream os(s);
        os << (st->isPacked() ? "<{" : "{");
        for (llvm::Type *t : st->elements()) os << *t << ',';
        out["struct " + st->getName().str()] = s;
    }
}

// 把模块改成补丁：留下 keep 里的函数（导出，热重载的线程按名字找）；别的有外部链接的函数、可变的全局变量变成引用 exe 里的，
// 常量变成补丁自己的一份；没人用的内部函数和常量删掉
// 线程局部变量的取地址函数（Windows：补丁 DLL 经它读写 exe 的 TLS）
std::string tls_accessor_name(const llvm::GlobalVariable &g) { return (g.getName() + ".tls_addr").str(); }

llvm::Function *tls_accessor(llvm::Module &m, const llvm::GlobalVariable &g) {
    auto *fty = llvm::FunctionType::get(llvm::PointerType::get(m.getContext(), 0), false);
    return llvm::cast<llvm::Function>(m.getOrInsertFunction(tls_accessor_name(g), fty).getCallee());
}

// 模块里定义的每个线程局部变量配一个取地址的函数（起的那版、补丁都在算指纹以前加：两边一样，补丁里成了 exe 的导入）
void add_tls_accessors(llvm::Module &m) {
#ifdef _WIN32
    for (llvm::GlobalVariable &g : m.globals()) {
        if (!g.isThreadLocal() || g.isDeclaration()) continue;
        llvm::Function *f = tls_accessor(m, g);
        if (!f->isDeclaration()) continue;
        llvm::IRBuilder<> b(llvm::BasicBlock::Create(m.getContext(), "", f));
        b.CreateRet(b.CreateThreadLocalAddress(&g));
    }
#else
    (void)m;
#endif
}

// 导出指令按逗号分参数（lld 的 /export，加引号也照切）：名字里有逗号的函数（泛型用元组实例化的）另给一个换掉逗号的别名来导出；
// std/diag/hot.bsl 的 exported 按同样的规则找
void export_function(llvm::Function &f) {
    std::string name = f.getName().str();
    if (name.find(',') == std::string::npos) {
        f.setDLLStorageClass(llvm::GlobalValue::DLLExportStorageClass);
        return;
    }
    std::replace(name.begin(), name.end(), ',', '`');
    llvm::GlobalAlias::create(f.getValueType(), f.getAddressSpace(), llvm::GlobalValue::ExternalLinkage, name, &f, f.getParent())
        ->setDLLStorageClass(llvm::GlobalValue::DLLExportStorageClass);
}

void make_patch(llvm::Module &m, const std::set<std::string> &keep) {
#ifdef _WIN32
    const bool windows = true;
#else
    const bool windows = false;
#endif
    for (llvm::Function &f : m) {
        if (f.isDeclaration()) {
            if (!windows) f.setDSOLocal(false); // 在 exe 里：经 PLT
            continue;
        }
        if (keep.count(f.getName().str())) {
            if (windows) export_function(f);
            continue;
        }
        if (f.hasLocalLinkage()) continue;
        f.deleteBody(); // 变成声明：引用 exe 里的
        f.clearMetadata();
        f.setComdat(nullptr);
        if (!windows) f.setDSOLocal(false);
    }
    for (llvm::GlobalVariable &g : m.globals()) {
        if (g.getName().starts_with("llvm.")) continue;
        if (g.hasInitializer() && g.isConstant()) { // 常量：补丁里一份（内部的，不和 exe 的重名）
            g.setLinkage(llvm::GlobalValue::InternalLinkage);
            g.setComdat(nullptr);
            g.setDLLStorageClass(llvm::GlobalValue::DefaultStorageClass);
            continue;
        }
        if (g.hasInitializer()) { // 可变的：用 exe 里原地的那个（状态天然保留）
            g.setInitializer(nullptr);
            g.setLinkage(llvm::GlobalValue::ExternalLinkage);
            g.setComdat(nullptr);
            g.eraseMetadata(llvm::LLVMContext::MD_dbg);
        }
        if (windows && g.isThreadLocal()) { // 补丁 DLL 拿不到 exe 的 TLS：取地址的地方换成调 exe 里的取地址函数，变量本身不导入
            llvm::Function *acc = tls_accessor(m, g);
            for (llvm::User *u : llvm::make_early_inc_range(g.users()))
                if (auto *call = llvm::dyn_cast<llvm::CallInst>(u); call && call->getIntrinsicID() == llvm::Intrinsic::threadlocal_address) {
                    llvm::IRBuilder<> b(call);
                    call->replaceAllUsesWith(b.CreateCall(acc));
                    call->eraseFromParent();
                }
            continue;
        }
        if (windows) g.setDLLStorageClass(llvm::GlobalValue::DLLImportStorageClass);
        else g.setDSOLocal(false);
    }
    for (llvm::GlobalVariable &g : llvm::make_early_inc_range(m.globals())) // 换完了没人用的线程局部变量
        if (windows && g.isThreadLocal() && g.isDeclaration() && g.use_empty()) g.eraseFromParent();
    // 没人用的内部函数和常量删掉（改了的函数用到的留着）
    for (bool changed = true; changed;) {
        changed = false;
        for (llvm::Function &f : llvm::make_early_inc_range(m)) {
            f.removeDeadConstantUsers();
            if (f.hasLocalLinkage() && f.use_empty()) f.eraseFromParent(), changed = true;
        }
        for (llvm::GlobalVariable &g : llvm::make_early_inc_range(m.globals())) {
            g.removeDeadConstantUsers();
            if (g.hasLocalLinkage() && g.use_empty()) g.eraseFromParent(), changed = true;
        }
    }
}

} // namespace

void hot_prepare(llvm::Module &m) {
    add_tls_accessors(m);
    name_constants(m);
}

std::string hot_fingerprints(llvm::Module &m) {
    Fingerprint fp;
    std::string out;
    for (const llvm::Function &f : m)
        if (!f.isDeclaration() && !f.hasLocalLinkage() && !skip_name(f.getName())) out += "fn\t" + f.getName().str() + "\t" + std::to_string(fp.of(f)) + "\n";
    std::map<std::string, std::string> sh;
    shapes(m, sh);
    for (const auto &[key, s] : sh) { // 键是 "var 名字" / "struct 名字"
        size_t sp = key.find(' ');
        out += key.substr(0, sp) + "\t" + key.substr(sp + 1) + "\t" + s + "\n";
    }
    return out;
}

void hot_make_patch(llvm::Module &m, const std::set<std::string> &keep) {
    make_patch(m, keep);
}

} // namespace bs
