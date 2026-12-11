// 进程内跑 clang（daemon.md 第 2.2 节）：普通的 clang 命令行经 driver 算出 cc1 的参数，源文件可以在内存里。
// 编运行时、算 C 的调用约定（以后还有读头文件、编包里的 C 源文件）都走这里
#include "cinterop/cinterop.h"

#include <clang/Basic/Diagnostic.h>
#include <clang/Basic/DiagnosticOptions.h>
#include <clang/CodeGen/CodeGenAction.h>
#include <clang/Driver/Compilation.h>
#include <clang/Driver/CreateInvocationFromArgs.h>
#include <clang/Driver/Driver.h>
#include <clang/Driver/Job.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/CompilerInvocation.h>
#include <clang/Frontend/TextDiagnosticPrinter.h>
#include <clang/Frontend/Utils.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/VirtualFileSystem.h>
#include <llvm/Support/xxhash.h>

namespace bs {

int run_driver(const Toolchain &tc, const std::vector<std::string> &args, llvm::ArrayRef<std::optional<llvm::StringRef>> redirects, std::string *error) {
    clang::DiagnosticOptions opts;
    std::string diag_text;
    llvm::raw_string_ostream os(diag_text);
    clang::DiagnosticsEngine diags(llvm::makeIntrusiveRefCnt<clang::DiagnosticIDs>(), opts, new clang::TextDiagnosticPrinter(os, opts));
    clang::driver::Driver drv(tc.clang, target_triple(), diags, "basalt");
    std::vector<const char *> argv = {tc.clang.c_str()};
    for (const std::string &a : args) argv.push_back(a.c_str());
    std::unique_ptr<clang::driver::Compilation> c(drv.BuildCompilation(argv)); // --driver-mode=g++ 这样的它自己认
    if (!c || diags.hasErrorOccurred()) {
        if (error) *error = diag_text;
        return -1;
    }
    for (const clang::driver::Command &job : c->getJobs()) { // 输入都是目标文件时只有链接这一步
        std::string err;
        bool failed = false;
        int rc = job.Execute(redirects, &err, &failed);
        if (failed) {
            if (error) *error = "running " + std::string(job.getExecutable()) + " failed: " + err;
            return -1;
        }
        if (rc != 0) return rc;
    }
    return 0;
}

bool run_clang(const Toolchain &tc, const std::vector<std::string> &args, const std::string &src_name, const std::string *text, clang::FrontendAction &act,
               llvm::SmallVectorImpl<char> *out, std::string *error, std::vector<std::string> *deps) {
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
    // 诊断引擎是先建的：参数里的 -w / -Wno-… 要套上去（不然 -w 不管用）
    clang::ProcessWarningOptions(*engine, inv->getDiagnosticOpts(), *vfs);
    clang::CompilerInstance ci(std::move(inv));
    ci.setDiagnostics(engine);
    ci.setVerboseOutputStream(llvm::nulls()); // “N warnings generated.” 不打到标准错误（诊断都收在 diag_text 里）
    ci.setVirtualFileSystem(vfs);
    ci.createFileManager();
    if (out) {
        out->clear();
        ci.setOutputStream(std::make_unique<llvm::raw_svector_ostream>(*out));
    }
    // 读到的头文件（同 -MD，默认不含系统头文件）：预处理器建好时挂上
    auto collector = deps ? std::make_shared<clang::DependencyCollector>() : nullptr;
    if (collector) ci.addDependencyCollector(collector);
    bool ok = ci.ExecuteAction(act) && !engine->hasErrorOccurred() && (!out || !out->empty());
    if (!ok && error) *error = diag_text;
    if (ok && collector) {
        auto norm = [](llvm::StringRef p) { // 绝对路径、本机的分隔符（clang 记的和传进来的写法不一定一样）
            llvm::SmallString<256> a(p);
            llvm::sys::fs::make_absolute(a);
            llvm::sys::path::remove_dots(a, true);
            llvm::sys::path::native(a);
            return std::string(a);
        };
        std::string self = norm(src);
        for (const std::string &d : collector->getDependencies())
            if (std::string n = norm(d); n != self) deps->push_back(n);
    }
    return ok;
}

bool compile_c(const Toolchain &tc, const std::string &src, const std::vector<std::string> &flags, llvm::SmallVectorImpl<char> &out, std::string *error,
               std::vector<std::string> *deps) {
    clang::EmitObjAction act;
    return run_clang(tc, flags, src, nullptr, act, &out, error, deps);
}

bool write_file_atomic(const std::string &p, llvm::ArrayRef<char> data) {
    llvm::sys::fs::create_directories(llvm::sys::path::parent_path(p));
    std::string tmp = p + ".tmp" + std::to_string(llvm::sys::Process::getProcessId());
    std::error_code ec;
    {
        llvm::raw_fd_ostream os(tmp, ec, llvm::sys::fs::OF_None);
        if (ec) return false;
        os.write(data.data(), data.size());
    }
    return !llvm::sys::fs::rename(tmp, p);
}

// 按内容缓存（同 ccache 的 direct 模式）：一级键是 clang 的位置、参数、源文件的内容，指到一份清单——上次编的时候实际读到的头文件；
// 二级键再加上清单里每个头文件的路径和内容，指到目标文件。改了哪个用到的头文件二级键就变，重编、重写清单；没用到的头文件改了不重编。
// 系统头文件不在清单里：它们跟工具链走，工具链的版本在 clang 的路径里
bool compile_cached(const Toolchain &tc, const std::string &src, const std::vector<std::string> &flags, const std::string &cache_dir, std::string &obj,
                    std::string *error) {
    auto mix = [](uint64_t k, llvm::StringRef s) { return llvm::xxh3_64bits(s) ^ (k * 1099511628211ull); };
    auto source = llvm::MemoryBuffer::getFile(src);
    if (!source) {
        if (error) *error = "can't read " + src;
        return false;
    }
    uint64_t k1 = llvm::xxh3_64bits(llvm::StringRef(tc.clang));
    for (const std::string &f : flags) k1 = mix(k1, f);
    k1 = mix(k1, (*source)->getBuffer());
    std::string stem(llvm::sys::path::stem(src));
    auto at = [&](uint64_t k, const char *ext) {
        char hex[17];
        snprintf(hex, sizeof hex, "%016llx", (unsigned long long)k);
        llvm::SmallString<256> p(cache_dir);
        llvm::sys::path::append(p, "c", stem + "-" + hex + ext);
        return std::string(p);
    };
    // 二级键；清单里的头文件读不到（删了、改名了）时算不出，当没缓存
    auto with_headers = [&](llvm::ArrayRef<std::string> hs, uint64_t &k) {
        k = k1;
        for (const std::string &h : hs) {
            auto b = llvm::MemoryBuffer::getFile(h);
            if (!b) return false;
            k = mix(mix(k, h), (*b)->getBuffer());
        }
        return true;
    };
    std::string manifest = at(k1, ".deps");
    if (auto m = llvm::MemoryBuffer::getFile(manifest)) {
        llvm::SmallVector<llvm::StringRef, 16> lines;
        (*m)->getBuffer().split(lines, '\n', -1, false);
        std::vector<std::string> hs(lines.begin(), lines.end());
        uint64_t k2;
        if (with_headers(hs, k2) && llvm::sys::fs::exists(obj = at(k2, ".o"))) return true;
    }
    llvm::SmallVector<char, 0> out;
    std::vector<std::string> hs;
    if (!compile_c(tc, src, flags, out, error, &hs)) return false;
    std::sort(hs.begin(), hs.end());
    hs.erase(std::unique(hs.begin(), hs.end()), hs.end());
    uint64_t k2;
    if (!with_headers(hs, k2)) k2 = k1;
    obj = at(k2, ".o");
    std::string list = llvm::join(hs, "\n");
    if (!write_file_atomic(obj, out) || !write_file_atomic(manifest, llvm::ArrayRef<char>(list.data(), list.size()))) {
        if (error) *error = "can't write " + obj;
        return false;
    }
    return true;
}

} // namespace bs
