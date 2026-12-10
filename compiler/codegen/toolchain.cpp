// 工具链：找 clang 和运行时、进程内把运行时的 C 编成目标文件（按内容缓存）、链接。
// 链接现在起 clang driver（它再起 lld）；以后常驻进程里直接调 lld 的库（docs/plan.md 记着）。
#include "codegen/codegen.h"

#include <clang/Basic/Diagnostic.h>
#include <clang/Basic/DiagnosticOptions.h>
#include <clang/CodeGen/CodeGenAction.h>
#include <clang/Driver/CreateInvocationFromArgs.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/CompilerInvocation.h>
#include <clang/Frontend/TextDiagnosticPrinter.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/VirtualFileSystem.h>
#include <llvm/Support/xxhash.h>

#include <algorithm>

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

std::string exe_suffix() {
#ifdef _WIN32
    return ".exe";
#else
    return "";
#endif
}

static bool exists(const std::string &p) { return fs::exists(p); }

// 只接不空的段：path::append 把空的 StringRef 也当一段（Twine 不是"平凡地空"），会在末尾多出一个分隔符
static std::string join(llvm::StringRef a, llvm::StringRef b, llvm::StringRef c = "", llvm::StringRef d = "") {
    llvm::SmallString<256> s(a);
    for (llvm::StringRef part : {b, c, d})
        if (!part.empty()) path::append(s, part);
    return std::string(s);
}

Toolchain find_toolchain(const char *argv0) {
    Toolchain tc;
    std::string exe = fs::getMainExecutable(argv0, (void *)&find_toolchain);
    std::string dir = std::string(path::parent_path(exe));
    // 运行时：可执行文件往上找 runtime/basalt_rt.c（发布出去的布局、仓库里的 build/<预设>/ 都找得到）
    if (auto home = llvm::sys::Process::GetEnv("BASALT_HOME")) {
        if (exists(join(*home, "runtime", "basalt_rt.c"))) tc.runtime = join(*home, "runtime");
    }
    for (std::string d = dir; tc.runtime.empty() && !d.empty();) {
        if (exists(join(d, "runtime", "basalt_rt.c"))) tc.runtime = join(d, "runtime");
        std::string up = std::string(path::parent_path(d));
        if (up == d) break;
        d = up;
    }
    if (tc.runtime.empty()) {
        tc.error = "can't find runtime/basalt_rt.c above " + dir + " (set BASALT_HOME to the basalt directory)";
        return tc;
    }
    std::vector<std::string> candidates;
#ifdef _WIN32
    const char *name = "llvm-mingw-20261202-ucrt-x86_64"; // 和 tools/toolchain.ps1 里的版本一样
    candidates.push_back(join(dir, "..", "toolchain", name));
    if (auto local = llvm::sys::Process::GetEnv("LOCALAPPDATA")) candidates.push_back(join(*local, "basalt", "toolchain", name));
    for (const std::string &c : candidates)
        if (exists(join(c, "bin", "clang.exe"))) {
            tc.clang = join(c, "bin", "clang.exe");
            return tc;
        }
    tc.error = "llvm-mingw not found; run tools\\toolchain.ps1";
#else
    candidates.push_back(join(dir, "..", "toolchain", "llvm"));
    candidates.push_back("/usr/lib/llvm-23"); // 临时：apt.llvm.org 的 LLVM 23（docs/plan.md）
    for (const std::string &c : candidates)
        if (exists(join(c, "bin", "clang"))) {
            tc.clang = join(c, "bin", "clang");
            return tc;
        }
    tc.error = "clang 23 not found (looked in /usr/lib/llvm-23)";
#endif
    return tc;
}

// ---------------------------------------------------------------- 进程内编 C

namespace {

struct CDiags {
    clang::DiagnosticOptions opts;
    std::string text;
    llvm::raw_string_ostream os{text};
    llvm::IntrusiveRefCntPtr<clang::DiagnosticsEngine> engine;
    explicit CDiags(llvm::vfs::FileSystem &vfs)
        : engine(clang::CompilerInstance::createDiagnostics(vfs, opts, new clang::TextDiagnosticPrinter(os, opts), true)) {}
};

bool compile_c(const Toolchain &tc, const std::string &src, const std::vector<std::string> &flags, llvm::SmallVectorImpl<char> &out,
               std::string *error) {
    auto vfs = llvm::vfs::getRealFileSystem();
    CDiags d(*vfs);
    std::vector<const char *> args = {tc.clang.c_str()};
    for (const std::string &f : flags) args.push_back(f.c_str());
    args.push_back(src.c_str());
    clang::CreateInvocationOptions o;
    o.Diags = d.engine;
    o.VFS = vfs;
    std::shared_ptr<clang::CompilerInvocation> inv = clang::createInvocation(args, o);
    if (!inv) {
        if (error) *error = d.text;
        return false;
    }
    // driver 给 cc1 加了 -disable-free（一次性的进程靠退出回收内存）；常驻进程里必须关掉（daemon.md 第 2 节）
    inv->getFrontendOpts().DisableFree = false;
    inv->getCodeGenOpts().DisableFree = false;
    clang::CompilerInstance ci(std::move(inv));
    ci.setDiagnostics(d.engine);
    ci.setVirtualFileSystem(vfs);
    ci.createFileManager();
    out.clear();
    ci.setOutputStream(std::make_unique<llvm::raw_svector_ostream>(out));
    clang::EmitObjAction act;
    bool ok = ci.ExecuteAction(act) && !d.engine->hasErrorOccurred() && !out.empty();
    if (!ok && error) *error = d.text;
    return ok;
}

bool write_file(const std::string &p, llvm::ArrayRef<char> data) {
    fs::create_directories(path::parent_path(p));
    std::string tmp = p + ".tmp" + std::to_string(llvm::sys::Process::getProcessId());
    std::error_code ec;
    {
        llvm::raw_fd_ostream os(tmp, ec, fs::OF_None);
        if (ec) return false;
        os.write(data.data(), data.size());
    }
    return !fs::rename(tmp, p); // 先写临时文件再改名：几个构建同时跑也不会读到半个文件
}

} // namespace

bool runtime_objects(const Toolchain &tc, bool release, const std::string &cache_dir, std::vector<std::string> &out, std::string *error) {
    std::vector<std::string> sources = {"basalt_rt.c"};
#ifndef _WIN32
    // Linux 上 panic 的栈回溯读 DWARF 用 libbacktrace（Windows 用系统的 DbgHelp）
    for (const char *n : {"atomic", "backtrace", "dwarf", "elf", "fileline", "mmap", "mmapio", "posix", "print", "simple", "sort", "state"})
        sources.push_back(std::string("third_party/libbacktrace/") + n + ".c");
#endif
    std::vector<std::string> flags = {std::string("--target=") + target_triple(), "-std=gnu23", "-O2", "-g", "-w", "-march=x86-64-v3",
                                      "-ffunction-sections", "-fdata-sections", release ? "-DBS_CHECKS=0" : "-DBS_CHECKS=1",
                                      "-I" + tc.runtime, "-I" + join(tc.runtime, "third_party", "libbacktrace")};
#ifdef _WIN32
    flags.push_back("-gcodeview"); // PDB 要的 CodeView
#else
    flags.push_back("-fPIC");
#endif
    // 缓存的键：运行时目录里所有文件的内容 + 参数 + 工具链的位置（改了哪个头文件都重编）
    std::vector<std::string> files;
    std::error_code ec;
    for (fs::recursive_directory_iterator it(tc.runtime, ec), end; it != end && !ec; it.increment(ec))
        if (it->type() == fs::file_type::regular_file) files.push_back(it->path());
    std::sort(files.begin(), files.end());
    uint64_t key = llvm::xxh3_64bits(llvm::StringRef(tc.clang));
    for (const std::string &f : flags) key ^= llvm::xxh3_64bits(llvm::StringRef(f)) * 31;
    for (const std::string &f : files) {
        auto buf = llvm::MemoryBuffer::getFile(f);
        if (!buf) continue;
        key = llvm::xxh3_64bits((*buf)->getBuffer()) ^ (key * 1099511628211ull);
    }
    char hex[17];
    snprintf(hex, sizeof hex, "%016llx", (unsigned long long)key);
    for (const std::string &s : sources) {
        std::string stem = std::string(path::stem(s));
        std::string obj = join(cache_dir, "rt", stem + "-" + hex + ".o");
        if (!exists(obj)) {
            llvm::SmallVector<char, 0> buf;
            std::string err;
            if (!compile_c(tc, join(tc.runtime, s), flags, buf, &err) || !write_file(obj, buf)) {
                if (error) *error = "compiling the runtime (" + s + ") failed:\n" + err;
                return false;
            }
        }
        out.push_back(obj);
    }
    return true;
}

bool link_exe(const Toolchain &tc, const std::vector<std::string> &objs, const std::string &exe, std::string *output) {
    std::vector<std::string> args = {tc.clang, std::string("--target=") + target_triple(), "-g", "-o", exe};
    args.insert(args.end(), objs.begin(), objs.end());
#ifdef _WIN32
    // 调试信息全在 PDB 里。mingw 的 CRT 目标文件带 DWARF，留在 exe 里的话 lldb 只读它、不看 PDB：--strip-debug 去掉
    args.push_back("-Wl,--pdb=" + exe.substr(0, exe.size() - 4) + ".pdb");
    args.push_back("-Wl,--strip-debug");
    args.push_back("-ldbghelp"); // panic 的栈回溯：DbgHelp 读 PDB（系统自带）
#else
    args.push_back("-fuse-ld=lld");
    args.push_back("-lm");
#endif
    fs::create_directories(path::parent_path(exe));
    llvm::SmallString<128> log;
    fs::createTemporaryFile("basalt-link", "txt", log);
    std::vector<llvm::StringRef> argv(args.begin(), args.end());
    std::optional<llvm::StringRef> redirects[] = {std::nullopt, llvm::StringRef(log), llvm::StringRef(log)};
    std::string err;
    int rc = llvm::sys::ExecuteAndWait(tc.clang, argv, std::nullopt, redirects, 0, 0, &err);
    if (auto buf = llvm::MemoryBuffer::getFile(log)) {
        if (output) *output = (*buf)->getBuffer().str();
    }
    fs::remove(log);
    if (rc != 0 && output && output->empty()) *output = err;
    return rc == 0;
}

} // namespace bs
