// 目标机器、优化管线、出目标文件（做法和数字见 docs/daemon.md 第 2.2 节）。
#include "codegen/codegen.h"

#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Verifier.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/TargetParser/Triple.h>

namespace bs {

const char *target_triple() {
#ifdef _WIN32
    return "x86_64-w64-windows-gnu";
#else
    return "x86_64-linux-gnu";
#endif
}

void init_llvm() {
    LLVMInitializeX86TargetInfo();
    LLVMInitializeX86Target();
    LLVMInitializeX86TargetMC();
    LLVMInitializeX86AsmPrinter();
    LLVMInitializeX86AsmParser();
}

std::unique_ptr<llvm::TargetMachine> make_target_machine(bool release, std::string *error) {
    llvm::Triple tt(target_triple());
    std::string err;
    const llvm::Target *t = llvm::TargetRegistry::lookupTarget(tt, err);
    if (!t) {
        if (error) *error = err;
        return nullptr;
    }
    llvm::TargetOptions opts;
    // Broadwell 的 AVX2（AGENTS.md）：x86-64-v3，和编运行时的 -march 一样
    return std::unique_ptr<llvm::TargetMachine>(t->createTargetMachine(tt, "x86-64-v3", "", opts, llvm::Reloc::PIC_, std::nullopt,
                                                                       release ? llvm::CodeGenOptLevel::Default : llvm::CodeGenOptLevel::None));
}

bool verify_module(llvm::Module &m, std::string *why) {
    std::string msg;
    llvm::raw_string_ostream os(msg);
    bool broken = llvm::verifyModule(m, &os);
    if (why) *why = msg;
    return !broken;
}

// O0 也跑 O0 的管线：AlwaysInliner、协程的 pass 在里面（daemon.md 第 2.2 节第 7 条）
void optimize_module(llvm::Module &m, llvm::TargetMachine &tm, bool release) {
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
    llvm::ModulePassManager mpm = release ? pb.buildPerModuleDefaultPipeline(llvm::OptimizationLevel::O2)
                                          : pb.buildO0DefaultPipeline(llvm::OptimizationLevel::O0);
    mpm.run(m, mam);
}

bool emit_object(llvm::Module &m, llvm::TargetMachine &tm, llvm::SmallVectorImpl<char> &out) {
    out.clear();
    llvm::raw_svector_ostream os(out);
    llvm::legacy::PassManager pm;
    if (tm.addPassesToEmitFile(pm, os, nullptr, llvm::CodeGenFileType::ObjectFile)) return false;
    pm.run(m);
    return !out.empty();
}

} // namespace bs
