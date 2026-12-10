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

std::string file_key(StringRef p) {
    llvm::SmallString<256> s;
    if (fs::real_path(p, s)) {
        s = p;
        fs::make_absolute(s);
        path::remove_dots(s, true);
    }
    return std::string(s);
}

// ---------------------------------------------------------------- 前端

// 名字的一段：不是名字的字符换成 _，数字开头的前面加 _（隐式包的名字、模块路径里的文件夹名）
std::string name_part(StringRef s) {
    std::string out = s.str();
    for (char &c : out)
        if (!llvm::isAlnum(c) && c != '_') c = '_';
    if (out.empty() || llvm::isDigit(out[0])) out = "_" + out;
    return out;
}

namespace {

std::string path_join(StringRef a, StringRef b) {
    llvm::SmallString<256> s(a);
    path::append(s, b);
    return std::string(s);
}

// 文件夹里有没有正好叫 name 的项（Windows 的文件系统不分大小写：import .Geo 不该找到 geo.bsl）
bool exact_name(StringRef dir, StringRef name) {
    std::error_code ec;
    for (fs::directory_iterator it(dir.empty() ? "." : dir, ec), end; it != end && !ec; it.increment(ec))
        if (path::filename(it->path()) == name) return true;
    return false;
}

// key 在不在文件夹 dir 里（两个都是 file_key 规整过的）
bool inside(StringRef key, StringRef dir) {
    return key.starts_with(dir) && (key.size() == dir.size() || path::is_separator(key[dir.size()]));
}

// 一次加载（build.md 第 1 节）：入口、按 import 读进来的模块；在包里时还有每个模块同文件夹的别的文件、往上各层的 index.bsl。
// 自己定的：读进来的都检查（文档说的"同文件夹的只解析、不检查没用到的"跟常驻进程的增量检查一起做）
class Loader {
public:
    explicit Loader(Frontend &fe) : fe_(fe), D(fe.diags) {}

    bool run(const std::string &input, llvm::raw_ostream &diag) {
        const Package &pk = fe_.package;
        base_ = pk.implicit ? std::string(path::parent_path(file_key(input))) : pk.dir;
        if (module(input, Span{}, true) == kNoUnit) {
            diag << "error: can't read " << input << ": " << read_error_ << "\n";
            return false;
        }
        // 一层层往下读：units 会变长，按下标走、不拿引用
        for (size_t i = 0; i < fe_.units.size(); i++) {
            for (Node *n : fe_.units[i].ast.decls)
                if (auto *imp = llvm::dyn_cast<ImportDecl>(n)) {
                    ImportTarget t = resolve((unsigned)i, imp);
                    fe_.units[i].imports[imp] = std::move(t);
                }
            if (!pk.implicit) folder((unsigned)i);
        }
        return true;
    }

private:
    Frontend &fe_;
    Diags &D;
    std::string base_;               // 模块路径从这里算：包的目录，散文件是入口所在的目录（file_key）
    std::vector<std::string> disk_;  // 每个模块的路径（照入口的写法拼的，显示和找文件用）
    std::map<std::string, unsigned> by_key_;
    std::string read_error_;

    // 符号名前缀（build.md 第 1.1 节）：包的 prefix + 包里的路径（index.bsl 是它的文件夹）；散文件是 入口的文件名 + 相对它的路径
    std::string prefix_of(StringRef key, bool entry) const {
        const Package &pk = fe_.package;
        if (pk.implicit && entry) return pk.prefix;
        StringRef rel = key;
        if (!inside(key, base_) || key.size() == base_.size()) return pk.prefix + "." + name_part(path::stem(key));
        rel = rel.drop_front(base_.size() + 1);
        llvm::SmallVector<StringRef, 4> parts;
        for (auto it = path::begin(rel), end = path::end(rel); it != end; ++it)
            if (*it != "/" && *it != "\\") parts.push_back(*it);
        if (!parts.empty() && parts.back() == "index.bsl") parts.pop_back();
        else if (!parts.empty()) parts.back() = path::stem(parts.back());
        std::string out = pk.prefix;
        for (StringRef s : parts) out += "." + name_part(s);
        return out;
    }

    // 读进一个模块并解析（同一个文件只读一次）；读不了时报在 from 上、返回 kNoUnit
    unsigned module(const std::string &file, Span from, bool entry = false) {
        std::string key = file_key(file);
        auto [it, inserted] = by_key_.try_emplace(key, (unsigned)fe_.units.size());
        if (!inserted) return it->second;
        const SourceFile *f = fe_.sources.load(file, &read_error_);
        if (!f) {
            by_key_.erase(it);
            if (!entry) D.error("S004", from, "can't read " + display_path(file) + ": " + read_error_);
            return kNoUnit;
        }
        const_cast<SourceFile *>(f)->path = display_path(file); // 显示的路径统一成 /
        ModuleUnit u{parse(*f, lex(*f, D), fe_.arena, D), prefix_of(key, entry)};
        u.is_index = path::filename(file) == "index.bsl";
        fe_.units.push_back(std::move(u));
        disk_.push_back(file);
        return it->second;
    }

    // 包里的模块：同文件夹的别的 .bsl（按名字排，输出确定）、这个文件夹往上到包根各层的 index.bsl（近的先）
    void folder(unsigned i) {
        std::string dir = std::string(path::parent_path(disk_[i]));
        std::vector<std::string> names;
        std::error_code ec;
        for (fs::directory_iterator it(dir.empty() ? "." : dir, ec), end; it != end && !ec; it.increment(ec))
            if (path::extension(it->path()) == ".bsl" && it->type() != fs::file_type::directory_file) names.push_back(std::string(path::filename(it->path())));
        std::sort(names.begin(), names.end());
        std::vector<unsigned> sibs;
        for (const std::string &n : names)
            if (unsigned u = module(path_join(dir, n), Span{}); u != kNoUnit && u != i) sibs.push_back(u);
        std::vector<unsigned> chain;
        for (std::string d = dir;;) {
            std::string idx = path_join(d, "index.bsl");
            if (fs::is_regular_file(idx))
                if (unsigned u = module(idx, Span{}); u != kNoUnit) chain.push_back(u);
            std::string key = file_key(d.empty() ? "." : d);
            if (key == fe_.package.dir || !inside(key, fe_.package.dir)) break;
            std::string up = std::string(path::parent_path(d));
            d = up.empty() ? std::string(path::parent_path(key)) : up;
        }
        fe_.units[i].siblings = std::move(sibs);
        fe_.units[i].index_chain = std::move(chain);
    }

    // import 的路径 → 模块（和最后一段的声明）。std 的交给检查（这一批编译器只认 std.io）
    ImportTarget resolve(unsigned i, const ImportDecl *imp) {
        const Package &pk = fe_.package;
        ImportTarget t;
        if (imp->path.empty() || imp->path.back().empty()) return t; // 语法错，报过了
        Span span = imp->path_span;
        if (imp->dots == 0) {
            StringRef head = imp->path[0];
            if (head == "std") return t;
            if (!pk.implicit && head == pk.name) { // 自己的包名：从包的根目录按文件走
                if (imp->path.size() < 2) {
                    D.error("S004", span, "import a module of the package, e.g. 'import " + head + ".util;'");
                    return t;
                }
                walk(pk.dir, imp->path.drop_front(1), span, t);
                return t;
            }
            D.error("S004", span, "unknown package '" + head + "' (a module next to this file is 'import ." + head + ";'; other packages go in \"deps\" of package.jsonc)");
            return t;
        }
        std::string dir = std::string(path::parent_path(disk_[i]));
        if (imp->dots == 2) {
            std::string key = file_key(dir.empty() ? "." : dir);
            std::string up = std::string(path::parent_path(dir));
            dir = up.empty() ? std::string(path::parent_path(key)) : up;
        }
        if (!pk.implicit && !inside(file_key(dir.empty() ? "." : dir), pk.dir)) {
            D.error("S004", span, "this import goes outside the package (its top is the folder with package.jsonc)");
            return t;
        }
        walk(dir, imp->path, span, t);
        return t;
    }

    // 从 dir 起按文件走（照存档 resolve.c 的 walk_files）：一段段是文件夹、文件（.bsl 或者文件夹的 index.bsl）；
    // 文件后面最多还有一段，是它里面的声明；文件夹后面的最后一段不是文件、子文件夹时，是文件夹 index.bsl 里的声明
    bool walk(std::string dir, llvm::ArrayRef<StringRef> parts, Span span, ImportTarget &out) {
        for (size_t i = 0; i < parts.size(); i++) {
            std::string name = (parts[i] + ".bsl").str();
            std::string file = path_join(dir, name), sub = path_join(dir, parts[i]);
            bool last = i + 1 == parts.size();
            bool has_file = fs::is_regular_file(file), has_dir = fs::is_directory(sub);
            bool exact_file = has_file && exact_name(dir, name), exact_dir = has_dir && exact_name(dir, parts[i]);
            std::string index = path_join(dir, "index.bsl");
            if (last && i > 0 && !exact_file && !exact_dir && fs::is_regular_file(index)) { // import .collections.List
                out = {module(index, span), parts[i].str()};
                return out.unit != kNoUnit;
            }
            if (has_file && (last || i + 2 == parts.size() || !has_dir)) {
                if (!exact_file) {
                    D.error("S004", span, "module '" + parts[i] + "' is spelled with different letter case on disk");
                    return false;
                }
                if (!last && i + 2 != parts.size()) {
                    D.error("S004", span, "'" + parts[i] + "' is a file: after it comes at most one name");
                    return false;
                }
                out = {module(file, span), last ? std::string() : parts[i + 1].str()};
                return out.unit != kNoUnit;
            }
            std::string sub_index = path_join(sub, "index.bsl");
            if (last && exact_dir && fs::is_regular_file(sub_index)) { // 文件夹：它的 index.bsl
                out = {module(sub_index, span), {}};
                return out.unit != kNoUnit;
            }
            if (!last && exact_dir) {
                dir = sub;
                continue;
            }
            D.error("S004", span, "can't find module '" + parts[i] + "': no " + display_path(file) + (has_dir ? "" : " or " + display_path(sub_index)));
            return false;
        }
        return false;
    }
};

} // namespace

bool Frontend::load(const std::string &input, llvm::raw_ostream &diag) {
    if (!fs::is_regular_file(input)) {
        diag << "error: can't read " << input << ": no such file\n";
        return false;
    }
    // 包和依赖有错时不查代码（build.md 第 2 节：不然后面一串"名字没定义"）
    unsigned before = diags.errors();
    package = find_package(input, sources, diags);
    if (diags.errors() > before) {
        diags.render(diag);
        return false;
    }
    return Loader(*this).run(input, diag);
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
