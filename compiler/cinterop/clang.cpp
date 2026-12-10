// 进程内跑 clang（daemon.md 第 2.2 节）：普通的 clang 命令行经 driver 算出 cc1 的参数，源文件可以在内存里。
// 编运行时、算 C 的调用约定（以后还有读头文件、编包里的 C 源文件）都走这里
#include "cinterop/cinterop.h"

#include <clang/Basic/Diagnostic.h>
#include <clang/Basic/DiagnosticOptions.h>
#include <clang/CodeGen/CodeGenAction.h>
#include <clang/Driver/CreateInvocationFromArgs.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/CompilerInvocation.h>
#include <clang/Frontend/TextDiagnosticPrinter.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/VirtualFileSystem.h>

namespace bs {

bool run_clang(const Toolchain &tc, const std::vector<std::string> &args, const std::string &src_name, const std::string *text, clang::FrontendAction &act,
               llvm::SmallVectorImpl<char> *out, std::string *error) {
    llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> vfs = llvm::vfs::getRealFileSystem();
    std::string src = src_name;
    if (text) { // 内存里的源文件：叠在真的文件系统上（#include 照常找磁盘上的）；内存里的文件要用绝对路径
        llvm::SmallString<256> abs(src);
        llvm::sys::fs::make_absolute(abs);
        src = std::string(abs);
        auto mem = llvm::makeIntrusiveRefCnt<llvm::vfs::InMemoryFileSystem>();
        mem->addFile(src, 0, llvm::MemoryBuffer::getMemBufferCopy(*text, src));
        auto overlay = llvm::makeIntrusiveRefCnt<llvm::vfs::OverlayFileSystem>(vfs);
        overlay->pushOverlay(mem);
        vfs = overlay;
    }
    clang::DiagnosticOptions opts;
    std::string diag_text;
    llvm::raw_string_ostream os(diag_text);
    llvm::IntrusiveRefCntPtr<clang::DiagnosticsEngine> engine = clang::CompilerInstance::createDiagnostics(*vfs, opts, new clang::TextDiagnosticPrinter(os, opts), true);
    std::vector<const char *> argv = {tc.clang.c_str()};
    for (const std::string &a : args) argv.push_back(a.c_str());
    argv.push_back(src.c_str());
    clang::CreateInvocationOptions o;
    o.Diags = engine;
    o.VFS = vfs;
    std::shared_ptr<clang::CompilerInvocation> inv = clang::createInvocation(argv, o);
    if (!inv) {
        if (error) *error = diag_text;
        return false;
    }
    // driver 给 cc1 加了 -disable-free（一次性的进程靠退出回收内存）；常驻进程里必须关掉（daemon.md 第 2 节）
    inv->getFrontendOpts().DisableFree = false;
    inv->getCodeGenOpts().DisableFree = false;
    clang::CompilerInstance ci(std::move(inv));
    ci.setDiagnostics(engine);
    ci.setVirtualFileSystem(vfs);
    ci.createFileManager();
    if (out) {
        out->clear();
        ci.setOutputStream(std::make_unique<llvm::raw_svector_ostream>(*out));
    }
    bool ok = ci.ExecuteAction(act) && !engine->hasErrorOccurred() && (!out || !out->empty());
    if (!ok && error) *error = diag_text;
    return ok;
}

bool compile_c(const Toolchain &tc, const std::string &src, const std::vector<std::string> &flags, llvm::SmallVectorImpl<char> &out, std::string *error) {
    clang::EmitObjAction act;
    return run_clang(tc, flags, src, nullptr, act, &out, error);
}

} // namespace bs
