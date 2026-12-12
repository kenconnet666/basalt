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
#include <llvm/Support/Threading.h>
#include <llvm/Support/VirtualFileSystem.h>
#include <llvm/Support/xxhash.h>

#include <algorithm>
#include <atomic>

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

// 先写进同目录的临时文件再改名：别的进程、线程读到的要么是旧的要么是完整的新的。临时文件名带进程号、线程号和一个计数
// （用例并行跑时几个线程会同时写同一个按内容命名的缓存文件）；改名失败（Windows 上目标正被别人打开）时目标里已经是同样的内容也算成了
bool write_file_atomic(const std::string &p, llvm::ArrayRef<char> data) {
    static std::atomic<unsigned> serial{0};
    llvm::sys::fs::create_directories(llvm::sys::path::parent_path(p));
    std::string tmp = p + ".tmp" + std::to_string(llvm::sys::Process::getProcessId()) + "." + std::to_string(llvm::get_threadid()) + "." +
                      std::to_string(serial.fetch_add(1));
    std::error_code ec;
    {
        llvm::raw_fd_ostream os(tmp, ec, llvm::sys::fs::OF_None);
        if (ec) return false;
        os.write(data.data(), data.size());
    }
    if (!llvm::sys::fs::rename(tmp, p)) return true;
    llvm::sys::fs::remove(tmp);
    auto now = llvm::MemoryBuffer::getFile(p);
    return now && (*now)->getBuffer() == llvm::StringRef(data.data(), data.size());
}

uint64_t cache_mix(uint64_t key, llvm::StringRef s) { return llvm::xxh3_64bits(s) ^ (key * 1099511628211ull); }

namespace {

std::string cache_file(const std::string &dir, llvm::StringRef stem, uint64_t key, const char *ext) {
    char hex[17];
    snprintf(hex, sizeof hex, "%016llx", (unsigned long long)key);
    llvm::SmallString<256> p(dir);
    llvm::sys::path::append(p, stem + "-" + hex + ext);
    return std::string(p);
}

// 二级键；清单里的头文件读不到（删了、改名了）时算不出，当没缓存
bool with_headers(uint64_t key, llvm::ArrayRef<std::string> headers, uint64_t &out) {
    out = key;
    for (const std::string &h : headers) {
        auto b = llvm::MemoryBuffer::getFile(h);
        if (!b) return false;
        out = cache_mix(cache_mix(out, h), (*b)->getBuffer());
    }
    return true;
}

} // namespace

std::string cache_lookup(const std::string &dir, llvm::StringRef stem, uint64_t key, const char *ext) {
    auto m = llvm::MemoryBuffer::getFile(cache_file(dir, stem, key, ".deps"));
    if (!m) return {};
    llvm::SmallVector<llvm::StringRef, 16> lines;
    (*m)->getBuffer().split(lines, '\n', -1, false);
    std::vector<std::string> headers(lines.begin(), lines.end());
    uint64_t k2;
    if (!with_headers(key, headers, k2)) return {};
    std::string path = cache_file(dir, stem, k2, ext);
    return llvm::sys::fs::exists(path) ? path : std::string();
}

// 按内容命名的缓存文件（目标文件、编好的 C、读 C 头文件的结果）写好了就不再换：先写临时文件，再给它建一个正式名字的硬链接
// （名字已经有了就建不成——别人放上的内容一样，算成）。以前改名换掉：几十个构建同时编改过的运行时，一个换掉文件的时候另一个的
// 链接器正要打开它，Windows 上会短暂没有这个文件（2026-12-11 CI 里报过找不到 basalt_rt-….o）。建不了硬链接的文件系统退回改名
bool write_cache_file(const std::string &p, llvm::ArrayRef<char> data) {
    if (llvm::sys::fs::exists(p)) return true;
    static std::atomic<unsigned> serial{0};
    llvm::sys::fs::create_directories(llvm::sys::path::parent_path(p));
    std::string tmp = p + ".tmp" + std::to_string(llvm::sys::Process::getProcessId()) + "." + std::to_string(llvm::get_threadid()) + "." +
                      std::to_string(serial.fetch_add(1));
    std::error_code ec;
    {
        llvm::raw_fd_ostream os(tmp, ec, llvm::sys::fs::OF_None);
        if (ec) return false;
        os.write(data.data(), data.size());
    }
    std::error_code linked = llvm::sys::fs::create_hard_link(tmp, p);
    if (!linked || llvm::sys::fs::exists(p)) {
        llvm::sys::fs::remove(tmp);
        return true;
    }
    llvm::sys::fs::remove(tmp);
    return write_file_atomic(p, data);
}

bool cache_store(const std::string &dir, llvm::StringRef stem, uint64_t key, std::vector<std::string> headers, llvm::ArrayRef<char> data, const char *ext,
                 std::string &path) {
    std::sort(headers.begin(), headers.end());
    headers.erase(std::unique(headers.begin(), headers.end()), headers.end());
    uint64_t k2;
    if (!with_headers(key, headers, k2)) k2 = key;
    path = cache_file(dir, stem, k2, ext);
    std::string list = llvm::join(headers, "\n");
    // .deps 记这个源文件用到的头文件（头文件变了要换），照旧改名换掉
    return write_cache_file(path, data) && write_file_atomic(cache_file(dir, stem, key, ".deps"), llvm::ArrayRef<char>(list.data(), list.size()));
}

// 包里的 C / C++ 源文件：一级键是 clang 的位置、参数、源文件的内容；改了用到的头文件重编、重写清单，没用到的头文件改了不重编
bool compile_cached(const Toolchain &tc, const std::string &src, const std::vector<std::string> &flags, const std::string &cache_dir, std::string &obj,
                    std::string *error) {
    auto source = llvm::MemoryBuffer::getFile(src);
    if (!source) {
        if (error) *error = "can't read " + src;
        return false;
    }
    uint64_t key = llvm::xxh3_64bits(llvm::StringRef(tc.clang));
    for (const std::string &f : flags) key = cache_mix(key, f);
    key = cache_mix(key, (*source)->getBuffer());
    std::string dir = (llvm::Twine(cache_dir) + "/c").str();
    std::string stem(llvm::sys::path::stem(src));
    if (obj = cache_lookup(dir, stem, key, ".o"); !obj.empty()) return true;
    llvm::SmallVector<char, 0> out;
    std::vector<std::string> headers;
    if (!compile_c(tc, src, flags, out, error, &headers)) return false;
    if (!cache_store(dir, stem, key, std::move(headers), out, ".o", obj)) {
        if (error) *error = "can't write " + obj;
        return false;
    }
    return true;
}

} // namespace bs
