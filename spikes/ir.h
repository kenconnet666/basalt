// 直接出 LLVM IR 的几个验证程序（ir_route、coro、hotpatch）共用的后端小工具：目标机器、模块、校验、优化、出目标文件、调试信息。
#pragma once

#include "common.h"

#include <llvm/IR/DIBuilder.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/Instructions.h>
#include <llvm/IR/IntrinsicInst.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/Verifier.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/TargetParser/Triple.h>

#include <functional>

namespace spike {

inline std::unique_ptr<llvm::TargetMachine> make_tm(llvm::CodeGenOptLevel ol = llvm::CodeGenOptLevel::None) {
    llvm::Triple tt(kTriple);
    std::string err;
    const llvm::Target *t = llvm::TargetRegistry::lookupTarget(tt, err);
    if (!t) {
        std::fprintf(stderr, "no target for %s: %s\n", kTriple, err.c_str());
        std::exit(1);
    }
    llvm::TargetOptions opts;
    return std::unique_ptr<llvm::TargetMachine>(
        t->createTargetMachine(tt, "x86-64", "", opts, llvm::Reloc::PIC_, std::nullopt, ol));
}

inline std::unique_ptr<llvm::Module> new_module(llvm::LLVMContext &ctx, llvm::StringRef name,
                                                const llvm::TargetMachine &tm) {
    auto m = std::make_unique<llvm::Module>(name, ctx);
    m->setTargetTriple(tm.getTargetTriple());
    m->setDataLayout(tm.createDataLayout());
    return m;
}

// IR 先过校验：生成器的 bug 在这里变成一条报错，不会带进后端里崩
inline bool verify(llvm::Module &m, std::string *why = nullptr) {
    std::string msg;
    llvm::raw_string_ostream os(msg);
    bool broken = llvm::verifyModule(m, &os);
    if (why) *why = msg;
    return !broken;
}

// O0 走 buildO0DefaultPipeline：不优化，但协程这类必须跑的 pass（CoroEarly / CoroSplit / CoroCleanup）照样在里面
inline void optimize(llvm::Module &m, llvm::TargetMachine &tm, llvm::OptimizationLevel level) {
    llvm::LoopAnalysisManager lam;
    llvm::FunctionAnalysisManager fam;
    llvm::CGSCCAnalysisManager cgam;
    llvm::ModuleAnalysisManager mam;
    llvm::PassBuilder pb(&tm);
    pb.registerModuleAnalyses(mam);
    pb.registerCGSCCAnalyses(cgam);
    pb.registerFunctionAnalyses(fam);
    pb.registerLoopAnalyses(lam);
    pb.crossRegisterProxies(lam, fam, cgam, mam);
    llvm::ModulePassManager mpm = level == llvm::OptimizationLevel::O0 ? pb.buildO0DefaultPipeline(level)
                                                                        : pb.buildPerModuleDefaultPipeline(level);
    mpm.run(m, mam);
}

inline bool emit_object(llvm::Module &m, llvm::TargetMachine &tm, llvm::SmallVectorImpl<char> &out) {
    out.clear();
    llvm::raw_svector_ostream os(out);
    llvm::legacy::PassManager pm;
    if (tm.addPassesToEmitFile(pm, os, nullptr, llvm::CodeGenFileType::ObjectFile)) return false;
    pm.run(m);
    return !out.empty();
}

inline std::string ir_text(const llvm::Value &v) {
    std::string s;
    llvm::raw_string_ostream os(s);
    v.print(os);
    return s;
}

inline std::string type_text(llvm::Type *t) {
    std::string s;
    llvm::raw_string_ostream os(s);
    t->print(os);
    return s;
}

// 不算调试信息内建的调用有几个（看内联、消堆分配的效果）
inline int count_calls(llvm::Function &f, llvm::StringRef callee = "") {
    int n = 0;
    for (auto &bb : f)
        for (auto &inst : bb)
            if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst)) {
                if (callee.empty() ? !llvm::isa<llvm::IntrinsicInst>(inst)
                                   : (cb->getCalledFunction() && cb->getCalledFunction()->getName() == callee))
                    n++;
            }
    return n;
}

// 跑 n 次，打出每次的毫秒数
inline void bench(const char *label, int n, const std::function<bool()> &fn) {
    std::printf("%-34s", label);
    for (int i = 0; i < n; i++) {
        double t0 = now_ms();
        bool ok = fn();
        std::printf(" %6.1f%s", now_ms() - t0, ok ? "" : "(FAIL)");
    }
    std::printf("  ms\n");
}

// ---- 调试信息 ----

struct Dbg {
    llvm::DIBuilder di;
    llvm::DIFile *file;
    llvm::DICompileUnit *cu;
    Dbg(llvm::Module &m, const std::string &file_name) : di(m) {
        file = di.createFile(file_name, g_out_dir);
        cu = di.createCompileUnit(llvm::dwarf::DW_LANG_C11, file, "basalt spike", false, "", 0);
        if (m.getModuleFlag("Debug Info Version")) return; // 和 clang 编的代码放在一个模块里：标志它已经加过
#ifdef _WIN32
        m.addModuleFlag(llvm::Module::Warning, "CodeView", 1);
#else
        m.addModuleFlag(llvm::Module::Warning, "Dwarf Version", 5);
#endif
        m.addModuleFlag(llvm::Module::Warning, "Debug Info Version", llvm::DEBUG_METADATA_VERSION);
    }
    llvm::DIBasicType *basic(const char *name, uint64_t bits, unsigned encoding) {
        return di.createBasicType(name, bits, encoding);
    }
    struct Field {
        const char *name;
        llvm::DIType *type;
        uint64_t offset_bits;
    };
    llvm::DICompositeType *record(const char *name, uint64_t size_bits, uint32_t align_bits,
                                  std::initializer_list<Field> fields) {
        llvm::SmallVector<llvm::Metadata *, 8> els;
        for (const Field &f : fields) {
            uint64_t size = f.type->getSizeInBits();
            els.push_back(
                di.createMemberType(file, f.name, file, 0, size, 0, f.offset_bits, llvm::DINode::FlagZero, f.type));
        }
        return di.createStructType(file, name, file, 0, size_bits, align_bits, llvm::DINode::FlagZero, nullptr,
                                   di.getOrCreateArray(els));
    }
    llvm::DISubprogram *function(llvm::Function *f, const std::string &name, unsigned line,
                                 std::initializer_list<llvm::Metadata *> sig) {
        auto *ty = di.createSubroutineType(di.getOrCreateTypeArray(llvm::SmallVector<llvm::Metadata *, 8>(sig)));
        auto *sp = di.createFunction(file, name, "", file, line, ty, line, llvm::DINode::FlagPrototyped,
                                     llvm::DISubprogram::SPFlagDefinition);
        f->setSubprogram(sp);
        return sp;
    }
    // 局部变量（arg_no 不为 0 就是参数）：alloca 上挂一条 dbg.declare
    void local(llvm::IRBuilder<> &b, llvm::DISubprogram *sp, llvm::Value *slot, const char *name, llvm::DIType *ty,
               unsigned line, unsigned arg_no = 0) {
        llvm::DILocalVariable *v = arg_no ? di.createParameterVariable(sp, name, arg_no, file, line, ty, true)
                                          : di.createAutoVariable(sp, name, file, line, ty, true);
        di.insertDeclare(slot, v, di.createExpression(), llvm::DILocation::get(b.getContext(), line, 0, sp),
                         b.GetInsertBlock());
    }
};

} // namespace spike
