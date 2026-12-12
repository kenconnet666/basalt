// basalt run --hot（syntax.md 第 20 节）：按函数打补丁的热重载会话。
// 1. 按热重载的开发档编出程序（BuildOptions::hot：入口留补丁位、符号都导出、编进热重载的线程），同时记下每个函数优化完的指纹、
//    可变全局变量和结构体的样子、错误表；
// 2. 起程序（环境变量 BASALT_HOT 指到放补丁的文件夹），每 0.2 秒看一次源文件的修改时间；
// 3. 变了：重新检查、生成整个程序，按函数比指纹——和起的那版不一样的（含新加的）编成一个补丁：没改的函数、可变的全局变量引用程序里
//    原来的，常量抄一份进补丁；链成 DLL / .so，写请求给程序里的热重载线程（运行时的 bs_hot_*），等它装好、改好入口；以前补过、
//    这次又和起的那版一样的改回去。补丁总是对着起的那版算（自己定的：不用记每个函数现在跑的是哪版，来回改也对）。
// 4. 打不了补丁、提示重起的（用户 2026-12-09 定先不做按字段搬）：改了可变全局变量的类型、加了可变全局变量、改了结构体的布局、
//    错误表变了（错误码会重新编号）、改了包里的 C。
//  - Windows 的补丁 DLL 拿不到 exe 的线程局部变量（编译器按 DLL 自己的 _tls_index 取）：每个线程局部变量有一个取地址的函数
//    （“名字.tls_addr”，起的那版和补丁里都生成，exe 导出全部符号），补丁里读写它的地方改成调 exe 里的那个。
// 补丁用 lld 链（自己定的：存档的自写补丁链接器和 PDB 写入省一点时间，代码多、要一直维护；用户说过热重载几秒到几十秒都能接受）。
#include "build/driver.h"
#include "cinterop/cinterop.h"

#include <llvm/ADT/StringExtras.h>
#include <llvm/IR/Constants.h>
#include <llvm/IR/DebugInfoMetadata.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/Instructions.h>
#include <llvm/IR/Intrinsics.h>
#include <llvm/IR/ModuleSlotTracker.h>
#include <llvm/Support/ConvertUTF.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/FormatVariadic.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Support/xxhash.h>

#include <chrono>
#include <cstdlib>
#include <map>
#include <mutex>
#include <set>
#include <thread>

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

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
        llvm::ModuleSlotTracker mst(f.getParent());
        mst.incorporateFunction(f);
        for (const llvm::BasicBlock &bb : f) {
            for (const llvm::Instruction &i : bb) {
                std::string one;
                llvm::raw_string_ostream is(one);
                i.print(is, mst);
                os << llvm::StringRef(one).substr(0, one.find(", !")); // 元数据附件（!dbg !12）的编号跟着模块里别处变
                for (const llvm::DILocation *l = i.getDebugLoc().get(); l; l = l->getInlinedAt()) os << " @" << l->getLine() << ':' << l->getColumn();
                os << '\n';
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
            if (windows) f.setDLLStorageClass(llvm::GlobalValue::DLLExportStorageClass);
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

namespace {

struct FileStamp {
    u64 size = 0;
    llvm::sys::TimePoint<> mtime;
    bool operator==(const FileStamp &o) const = default;
};

std::map<std::string, FileStamp> stamps(const std::vector<std::string> &files) {
    std::map<std::string, FileStamp> out;
    for (const std::string &f : files) {
        fs::file_status st;
        if (!fs::status(f, st)) out[f] = {st.getSize(), st.getLastModificationTime()};
        else out[f] = {};
    }
    return out;
}

void set_env(const std::string &name, const std::string &value) {
#ifdef _WIN32
    std::wstring n, v;
    llvm::ConvertUTF8toWide(name, n);
    llvm::ConvertUTF8toWide(value, v);
    _wputenv_s(n.c_str(), v.c_str());
#else
    setenv(name.c_str(), value.c_str(), 1);
#endif
}

void nap(int ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); }

// 一次热重载的会话
class HotSession {
public:
    HotSession(const Toolchain &tc, BuildOptions o) : tc_(tc), o_(std::move(o)) { o_.hot = true; }

    int run(const std::vector<std::string> &args) {
        auto t0 = std::chrono::steady_clock::now();
        o_.on_module = [&](unsigned, llvm::Module &m) { record_base(m); return true; };
        if (!build(tc_, o_, exe_, llvm::errs(), &info_)) return 1;
        o_.exe = exe_; // 补丁链到它上面
        base_errors_ = info_.error_names;
        std::vector<std::string> c_sources = info_.c_sources;
        auto files = stamps(watched());
        dir_ = coverage_path(exe_ + ".hot"); // 绝对路径（程序可能改了当前目录）；不叫 hot/：Linux 上程序可能就叫 hot
        fs::remove_directories(dir_);
        fs::create_directories(dir_);
        set_env("BASALT_HOT", dir_);
        std::vector<llvm::StringRef> argv = {exe_};
        for (const std::string &a : args) argv.push_back(a);
        ChildProcess child;
        std::string err;
        if (!start_process(exe_, argv, child, &err)) {
            report(llvm::errs()) << "running " << exe_ << " failed: " << err;
            return 1;
        }
        note("watching " + std::to_string(files.size()) + " files (built in " + ms_since(t0) + "); save a file to patch the running program");
        for (;;) {
            if (std::optional<int> rc = poll_process(child, &err)) {
                if (!err.empty()) report(llvm::errs()) << exe_ << " " << err;
                return *rc;
            }
            nap(200);
            auto now = stamps(watched());
            if (now == files) continue;
            nap(100); // 编辑器可能分几次写完
            auto before = std::move(files);
            files = stamps(watched());
            std::string c_changed;
            for (const std::string &c : c_sources)
                if (before[c] != files[c]) c_changed = c;
            if (!c_changed.empty()) note("can't patch C sources (" + c_changed + " changed); restart the program");
            else patch();
            // 新 import 的文件也看；已有的以开始编之前的那份为准（编的时候又存了盘的，下一圈接着补）
            for (auto &[f, st] : stamps(watched())) files.try_emplace(f, st);
        }
    }

private:
    std::vector<std::string> watched() const {
        std::vector<std::string> w = info_.sources;
        w.insert(w.end(), info_.c_sources.begin(), info_.c_sources.end());
        return w;
    }

    static std::string ms_since(std::chrono::steady_clock::time_point t0) {
        auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
        return ms < 1000 ? std::to_string(ms) + " ms" : llvm::formatv("{0:f1} s", ms / 1000.0).str();
    }

    static void note(const std::string &s) {
        llvm::errs() << "hot: " << s << "\n";
        llvm::errs().flush();
    }

    // 起的那版：每个函数的指纹、模块的样子
    void record_base(llvm::Module &m) {
        add_tls_accessors(m);
        name_constants(m);
        Fingerprint fp;
        std::lock_guard<std::mutex> lock(mu_);
        for (const llvm::Function &f : m)
            if (!f.isDeclaration() && !f.hasLocalLinkage() && !skip_name(f.getName())) base_[f.getName().str()] = fp.of(f);
        shapes(m, base_shapes_);
    }

    // 存盘以后：重新生成整个程序，和起的那版不一样的函数编成补丁
    void patch_module(llvm::Module &m, std::set<std::string> &keep_here) {
        add_tls_accessors(m);
        name_constants(m);
        Fingerprint fp;
        std::map<std::string, std::string> sh;
        shapes(m, sh);
        std::vector<std::string> why;
        for (const auto &[key, s] : sh) {
            auto it = base_shapes_.find(key);
            if (it == base_shapes_.end() && StringRef(key).starts_with("var ")) why.push_back("added " + key.substr(4));
            else if (it != base_shapes_.end() && it->second != s) why.push_back("changed the layout of " + key.substr(key.find(' ') + 1));
        }
        for (const llvm::Function &f : m) {
            if (f.isDeclaration() || f.hasLocalLinkage() || skip_name(f.getName())) continue;
            auto it = base_.find(f.getName().str());
            if (it == base_.end() || it->second != fp.of(f)) keep_here.insert(f.getName().str());
        }
        std::lock_guard<std::mutex> lock(mu_);
        restart_.insert(restart_.end(), why.begin(), why.end());
        changed_.insert(keep_here.begin(), keep_here.end());
    }

    void patch() {
        auto t0 = std::chrono::steady_clock::now();
        changed_.clear();
        restart_.clear();
        BuildOptions o = o_;
        unsigned no = ++patches_;
        o.patch = display_path(dir_ + "/patch-" + std::to_string(no) + exe_suffix_dll());
        o.on_module = [&](unsigned, llvm::Module &m) {
            std::set<std::string> keep;
            patch_module(m, keep);
            if (keep.empty()) return false;
            make_patch(m, keep);
            return true;
        };
        std::string patch_path, diag;
        llvm::raw_string_ostream ds(diag);
        BuildInfo info;
        if (!build(tc_, o, patch_path, ds, &info)) {
            llvm::errs() << diag;
            note("not patched (fix the errors and save again)");
            return;
        }
        if (!diag.empty()) llvm::errs() << diag; // 警告
        info_.sources = info.sources;            // 新 import 的文件
        if (info.error_names != base_errors_) restart_.push_back("the set of error names changed (error codes are renumbered)");
        if (!restart_.empty()) {
            note("can't patch the running program; restart it (" + llvm::join(restart_, "; ") + ")");
            return;
        }
        std::vector<std::string> revert;
        for (const std::string &n : applied_)
            if (!changed_.count(n) && base_.count(n)) revert.push_back(n);
        if (changed_.empty() && revert.empty()) {
            note("no code changed");
            return;
        }
        std::string req;
        if (!patch_path.empty()) req += "dll " + patch_path + "\n";
        for (const std::string &n : changed_) req += "fn " + n + "\n";
        for (const std::string &n : revert) req += "revert " + n + "\n";
        if (!info.on_reload.empty()) req += "reload " + info.on_reload + "\n";
        std::string txt = dir_ + "/patch-" + std::to_string(no) + ".txt", done = dir_ + "/patch-" + std::to_string(no) + ".done";
        if (!write_file_atomic(txt, llvm::ArrayRef<char>(req.data(), req.size()))) {
            note("can't write " + txt);
            return;
        }
        // 等程序里的热重载线程装好（它每 50 ms 看一次）
        for (int i = 0; i < 200 && !fs::exists(done); i++) nap(50);
        auto reply = llvm::MemoryBuffer::getFile(done);
        if (!reply) {
            note("the program didn't take the patch (is it still running?)");
            return;
        }
        llvm::StringRef r = (*reply)->getBuffer().trim();
        if (r != "ok") {
            note("patch failed: " + r.str());
            return;
        }
        applied_.assign(changed_.begin(), changed_.end());
        std::string names;
        unsigned shown = 0;
        for (const std::string &n : changed_)
            if (shown++ < 5) names += (names.empty() ? "" : ", ") + n;
        if (changed_.size() > 5) names += ", …";
        note("patched " + std::to_string(changed_.size()) + " function" + (changed_.size() == 1 ? "" : "s") +
             (revert.empty() ? "" : " (reverted " + std::to_string(revert.size()) + ")") + " in " + ms_since(t0) + (names.empty() ? "" : ": " + names));
    }

    static std::string exe_suffix_dll() {
#ifdef _WIN32
        return ".dll";
#else
        return ".so";
#endif
    }

    const Toolchain &tc_;
    BuildOptions o_;
    std::string exe_, dir_;
    BuildInfo info_;
    std::mutex mu_;
    std::map<std::string, u64> base_;                // 起的那版：函数名 → 指纹
    std::map<std::string, std::string> base_shapes_; // 起的那版：可变全局变量、结构体的样子
    std::vector<std::string> base_errors_;
    std::set<std::string> changed_;                  // 这次：和起的那版不一样的函数
    std::vector<std::string> restart_;               // 这次：打不了补丁的原因
    std::vector<std::string> applied_;               // 程序里现在换掉了的函数
    unsigned patches_ = 0;
};

} // namespace

int run_hot(const Toolchain &tc, const BuildOptions &o, const std::vector<std::string> &args) {
    if (o.release) {
        report(llvm::errs()) << "--hot works on the development build (drop --release)";
        return 2;
    }
    return HotSession(tc, o).run(args);
}

} // namespace bs
