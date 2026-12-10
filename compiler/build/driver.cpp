#include "build/driver.h"

#include <llvm/IR/LLVMContext.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/ThreadPool.h>
#include <llvm/Support/Threading.h>
#include <llvm/Support/raw_ostream.h>

#include <map>

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

std::string display_path(StringRef p) {
    llvm::SmallString<256> s(p);
    path::native(s, path::Style::posix);
    std::string out(s);
    if (StringRef(out).starts_with("./")) out.erase(0, 2);
    return out;
}

// 名字的一段：不是名字的字符换成 _，数字开头的前面加 _
static std::string name_part(StringRef s) {
    std::string out = s.str();
    for (char &c : out)
        if (!isalnum((unsigned char)c) && c != '_') c = '_';
    if (out.empty() || isdigit((unsigned char)out[0])) out = "_" + out;
    return out;
}

// 判断两个 import 是不是同一个文件用的路径：真实路径（Windows 上大小写也规整了），取不到时用绝对路径
static std::string file_key(StringRef p) {
    llvm::SmallString<256> s;
    if (fs::real_path(p, s)) {
        s = p;
        fs::make_absolute(s);
        path::remove_dots(s, true);
    }
    return std::string(s);
}

// ---------------------------------------------------------------- 前端

bool Frontend::load(const std::string &input, llvm::raw_ostream &diag) {
    std::string err;
    const SourceFile *root = sources.load(input, &err);
    if (!root) {
        diag << "error: can't read " << input << ": " << err << "\n";
        return false;
    }
    // 显示的路径统一成 /（文件已经读进来了，路径只用来显示）
    const_cast<SourceFile *>(root)->path = display_path(input);
    std::string root_prefix = name_part(path::stem(input));
    std::string root_dir = file_key(path::parent_path(input).empty() ? "." : path::parent_path(input));

    // 符号名前缀：入口.相对入口文件夹的路径（文件夹的 index.bsl 用文件夹的路径；build.md 第 1.1 节）
    auto prefix_of = [&](StringRef key) {
        StringRef rel = key;
        if (!rel.consume_front(root_dir) || rel.empty() || !path::is_separator(rel[0])) return root_prefix + "." + name_part(path::stem(key));
        llvm::SmallVector<StringRef, 4> parts;
        for (auto it = path::begin(rel), end = path::end(rel); it != end; ++it)
            if (*it != "/" && *it != "\\") parts.push_back(*it);
        if (!parts.empty() && parts.back() == "index.bsl") parts.pop_back();
        else if (!parts.empty()) parts.back() = path::stem(parts.back());
        std::string out = root_prefix;
        for (StringRef s : parts) out += "." + name_part(s);
        return out;
    };

    std::vector<std::string> disk = {input}; // 每个模块在磁盘上的路径（找它 import 的文件用）
    std::map<std::string, unsigned> by_key = {{file_key(input), 0}};
    units.push_back({parse(*root, lex(*root, diags), arena, diags), root_prefix});
    // 一层层往下读：units 会变长，按下标走、不拿引用
    for (size_t i = 0; i < units.size(); i++) {
        llvm::ArrayRef<Node *> decls = units[i].ast.decls;
        for (Node *n : decls) {
            auto *imp = llvm::dyn_cast<ImportDecl>(n);
            if (!imp || imp->dots != 1 || imp->path.empty() || imp->path.back().empty()) continue;
            llvm::SmallString<256> base(path::parent_path(disk[i]));
            std::string dotted;
            for (StringRef seg : imp->path) {
                path::append(base, seg);
                dotted += "." + seg.str();
            }
            // 先找 名字.bsl，再找文件夹里的 index.bsl
            std::string file = std::string(base) + ".bsl";
            if (!fs::is_regular_file(file)) {
                llvm::SmallString<256> index(base);
                path::append(index, "index.bsl");
                if (!fs::is_regular_file(index)) {
                    diags.error("S004", imp->path_span,
                                "can't find module '" + dotted + "': no " + display_path(file) + " (or " + display_path(index) + ")");
                    continue;
                }
                file = std::string(index);
            }
            std::string key = file_key(file);
            auto [it, inserted] = by_key.try_emplace(key, (unsigned)units.size());
            if (inserted) {
                const SourceFile *f = sources.load(file, &err);
                if (!f) {
                    diags.error("S004", imp->path_span, "can't read " + display_path(file) + ": " + err);
                    by_key.erase(it);
                    continue;
                }
                const_cast<SourceFile *>(f)->path = display_path(file);
                disk.push_back(file);
                units.push_back({parse(*f, lex(*f, diags), arena, diags), prefix_of(key)});
            }
            units[i].imports[imp] = it->second;
        }
    }
    return true;
}

bool Frontend::check_all(llvm::raw_ostream &diag) {
    program = check(units, types, diags, CheckOptions{tests});
    diags.render(diag);
    return diags.errors() == 0;
}

// ---------------------------------------------------------------- 生成

namespace {

// 一个模块：生成 IR → 校验 → 优化 → 目标文件。每个线程自己的 LLVMContext 和 TargetMachine，HIR、源文件只读
bool compile_module(const Frontend &fe, const BuildOptions &o, unsigned k, llvm::LLVMContext &ctx, std::unique_ptr<llvm::Module> &module,
                    llvm::SmallVectorImpl<char> *obj, std::string &err) {
    std::unique_ptr<llvm::TargetMachine> tm = make_target_machine(o.release, &err);
    if (!tm) {
        err = "error: no target machine: " + err + "\n";
        return false;
    }
    CodegenOptions co;
    co.release = o.release;
    co.entry = o.entry;
    module = emit_module(*fe.program, fe.sources, ctx, *tm, co, k);
    std::string verr;
    if (!verify_module(*module, &verr)) {
        err = "internal error: the generated IR of " + fe.program->modules[k].prefix + " is invalid (a compiler bug):\n" + verr + "\n";
        return false;
    }
    optimize_module(*module, *tm, o.release);
    if (o.o2_again && o.release) {
        std::string shrunk = o2_again(*module, *tm);
        if (!shrunk.empty()) {
            err = "o2-again: a second -O2 still shrinks " + fe.program->modules[k].prefix + ":\n" + shrunk;
            return false;
        }
    }
    if (obj && !emit_object(*module, *tm, *obj)) {
        err = "internal error: emitting the object file of " + fe.program->modules[k].prefix + " failed\n";
        return false;
    }
    return true;
}

} // namespace

bool build(const Toolchain &tc, const BuildOptions &o, std::string &exe, llvm::raw_ostream &diag) {
    Frontend fe;
    fe.tests = o.entry != Entry::program;
    if (!fe.load(o.input, diag) || !fe.check_all(diag)) return false;
    if (o.deny_warnings && fe.diags.warnings()) {
        diag << "error: " << fe.diags.warnings() << " warning" << (fe.diags.warnings() == 1 ? "" : "s") << ", and --deny-warnings turns them into errors\n";
        return false;
    }
    if (o.entry == Entry::program && !fe.program->main) {
        diag << "error: " << fe.root()->path << " has no 'pub fn main() void'\n";
        return false;
    }
    // 一个模块一个目标文件，线程并行（模块少于两个时就在这个线程里）
    size_t n = fe.program->modules.size();
    std::vector<llvm::SmallVector<char, 0>> objs(n);
    std::vector<std::string> errs(n);
    std::vector<char> ok(n, 0);
    auto job = [&](unsigned k) {
        llvm::LLVMContext ctx;
        std::unique_ptr<llvm::Module> m;
        ok[k] = compile_module(fe, o, k, ctx, m, &objs[k], errs[k]);
    };
    if (n < 2) {
        job(0);
    } else {
        llvm::DefaultThreadPool pool(llvm::hardware_concurrency());
        for (unsigned k = 0; k < n; k++) pool.async(job, k);
        pool.wait();
    }
    bool all_ok = true;
    for (size_t k = 0; k < n; k++)
        if (!ok[k]) diag << errs[k], all_ok = false;
    if (!all_ok) return false;

    // 测试构建的目标文件里多了测试：和普通构建的分开放
    const char *suffix = o.entry == Entry::tests ? "_test" : o.entry == Entry::benches ? "_bench" : "";
    std::string kind = std::string(o.release ? "release" : "debug") + suffix;
    std::vector<std::string> obj_paths;
    for (size_t k = 0; k < n; k++) {
        llvm::SmallString<256> p(o.out_dir);
        path::append(p, "obj", kind, fe.program->modules[k].prefix + ".o");
        fs::create_directories(path::parent_path(p));
        std::error_code ec;
        llvm::raw_fd_ostream os(p, ec, fs::OF_None);
        if (ec) {
            diag << "error: can't write " << p << ": " << ec.message() << "\n";
            return false;
        }
        os.write(objs[k].data(), objs[k].size());
        obj_paths.push_back(std::string(p));
    }
    std::string err;
    llvm::SmallString<256> cache(o.out_dir);
    path::append(cache, "cache");
    if (!runtime_objects(tc, o.release, std::string(cache), obj_paths, &err)) {
        diag << "error: " << err << "\n";
        return false;
    }
    if (o.exe.empty()) {
        llvm::SmallString<256> e(o.out_dir);
        path::append(e, "bin", kind, fe.program->modules[0].prefix + suffix + exe_suffix());
        exe = std::string(e);
    } else {
        exe = o.exe;
    }
    std::string link_output;
    if (!link_exe(tc, obj_paths, exe, &link_output)) {
        diag << "error: linking failed:\n" << link_output;
        return false;
    }
    return true;
}

int dump(const Toolchain &tc, StringRef what, const BuildOptions &o) {
    (void)tc;
    Frontend fe;
    if (!fe.load(o.input, llvm::errs())) return 1;
    if (what == "tokens") {
        const SourceFile &f = *fe.root();
        Diags diags(fe.sources);
        std::vector<Token> toks = lex(f, diags);
        for (const Token &t : toks) {
            llvm::outs() << f.line_of(t.begin) << ":" << f.col_of(t.begin) << " " << tok_id(t.kind);
            if (t.end > t.begin) llvm::outs() << " " << StringRef(f.text).slice(t.begin, t.end);
            llvm::outs() << "\n";
        }
        diags.render(llvm::errs());
        return diags.errors() ? 1 : 0;
    }
    if (what == "llvm") {
        if (!fe.check_all(llvm::errs())) return 1;
        for (unsigned k = 0; k < fe.program->modules.size(); k++) {
            llvm::LLVMContext ctx;
            std::unique_ptr<llvm::Module> m;
            std::string err;
            if (!compile_module(fe, o, k, ctx, m, nullptr, err)) {
                llvm::errs() << err;
                return 1;
            }
            if (fe.program->modules.size() > 1) llvm::outs() << "; ---- module " << fe.program->modules[k].prefix << "\n";
            m->print(llvm::outs(), nullptr);
        }
        return 0;
    }
    llvm::errs() << "error: basalt dump takes 'tokens' or 'llvm'\n";
    return 2;
}

} // namespace bs
