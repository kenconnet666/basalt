#include "build/driver.h"
#include "cinterop/cinterop.h"

#include <llvm/ADT/StringExtras.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/Support/CachePruning.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/ThreadPool.h>
#include <llvm/Support/Threading.h>
#include <llvm/Support/TimeProfiler.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Support/xxhash.h>

#include <map>
#include <mutex>
#include <tuple>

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
        std::string entry = input;
        if (fs::is_directory(input)) { // basalt test 目录：根包的文件下面都读进来，入口取 index.bsl（没有就是第一个文件）
            if (fe_.packages[0].implicit) {
                report(diag) << input << " isn't in a package (a folder with package.jsonc, or below one)";
                return false;
            }
            entry = path_join(input, "index.bsl");
            if (!fs::is_regular_file(entry)) {
                std::vector<std::string> all = package_files(fe_.packages[0].dir);
                if (all.empty()) {
                    report(diag) << input << " has no .bsl files";
                    return false;
                }
                entry = all[0];
            }
        }
        if (module(entry, Span{}, 0, true) == kNoUnit) {
            report(diag) << "can't read " << entry << ": " << read_error_;
            return false;
        }
        // 测试构建把根包的文件都读进来（build.md 第 3 节：测试块写在哪个文件里都跑）
        if (fe_.tests && !fe_.packages[0].implicit)
            for (const std::string &f : package_files(fe_.packages[0].dir)) module(f, Span{}, 0);
        // 有包写了 "c": { "hooks": true }：把 std.core.hooks 读进来（没有 basalt 代码 import 它，是包里的 C / C++ 经 basalt_std.h 调）
        if (fe_.std_package >= 0 && llvm::any_of(fe_.packages, [](const Package &p) { return p.c.hooks; })) {
            const Package &sp = fe_.packages[(size_t)fe_.std_package];
            fe_.hooks = module(path_join(path_join(sp.source, "hooks"), "index.bsl"), Span{}, (unsigned)fe_.std_package) != kNoUnit;
        }
        if (fe_.test_runner && fe_.std_package >= 0) {
            const Package &sp = fe_.packages[(size_t)fe_.std_package];
            if (module(path_join(path_join(sp.source, "diag"), "runner.bsl"), Span{}, (unsigned)fe_.std_package) == kNoUnit) {
                report(diag) << "can't read std's test runner (std.core.diag.runner): " << read_error_;
                return false;
            }
        }
        // 一层层往下读：units 会变长，按下标走、不拿引用
        for (size_t i = 0; i < fe_.units.size(); i++) {
            {
                llvm::TimeTraceScope trace("imports", fe_.units[i].prefix);
                for (Node *n : fe_.units[i].ast.decls)
                    if (auto *imp = llvm::dyn_cast<ImportDecl>(n)) {
                        ImportTarget t = resolve((unsigned)i, imp);
                        fe_.units[i].imports[imp] = std::move(t);
                    }
            }
            llvm::TimeTraceScope trace("folder", fe_.units[i].prefix);
            if (!fe_.packages[fe_.unit_package[i]].implicit && !disk_[i].empty()) folder((unsigned)i); // 读 C 头文件生成的没有兄弟文件
        }
        return true;
    }

private:
    Frontend &fe_;
    Diags &D;
    std::string entry_dir_;          // 散文件的模块路径从入口所在的目录算（file_key）
    std::vector<std::string> disk_;  // 每个模块的路径（照入口的写法拼的，显示和找文件用）
    std::map<std::string, unsigned> by_key_;
    std::string read_error_;
    // 文件夹的内容和它的模块只列一遍（一个文件夹里每个模块都要问同一个文件夹；Windows 上列一次目录约 12 ms，
    // std 的三十来个模块重复列就是大半秒，--time-trace 量出来的）
    struct Dir {
        std::set<std::string> files, dirs, lower_files, lower_dirs; // 文件 / 子文件夹（照磁盘上的大小写）；小写的给不分大小写的文件系统用
        std::vector<std::string> bsl; // .bsl 文件，按名字排
        bool folded = false;          // folder() 读过它的模块了
        std::vector<unsigned> units, chain;
    };
    std::map<std::string, Dir> dirs_;
    // file_key 要碰磁盘（Windows 上开句柄取最终路径），一次加载里同一个路径会问几百次：记下来（只在这次加载里有效）
    std::map<std::string, std::string> keys_;
    const std::string &key_of(const std::string &p) {
        auto [it, inserted] = keys_.try_emplace(p);
        if (inserted) it->second = file_key(p);
        return it->second;
    }

    Dir &list_dir(const std::string &dir) {
        auto [it, inserted] = dirs_.try_emplace(dir);
        if (inserted) {
            std::error_code ec;
            for (fs::directory_iterator d(dir.empty() ? "." : dir, ec), end; d != end && !ec; d.increment(ec)) {
                std::string name(path::filename(d->path()));
                bool is_dir = d->type() == fs::file_type::directory_file; // 列目录时就有（Windows 是 FindFirstFile 的数据），不再 stat
                if (path::extension(name) == ".bsl" && !is_dir) it->second.bsl.push_back(name);
                (is_dir ? it->second.dirs : it->second.files).insert(name);
                (is_dir ? it->second.lower_dirs : it->second.lower_files).insert(StringRef(name).lower());
            }
            std::sort(it->second.bsl.begin(), it->second.bsl.end());
        }
        return it->second;
    }


    // 包里的全部 .bsl（按路径排；不进别的包、. 开头的目录、basalt-out）
    static std::vector<std::string> package_files(StringRef dir) {
        std::vector<std::string> out;
        std::error_code ec;
        for (fs::recursive_directory_iterator it(dir, ec), end; it != end && !ec; it.increment(ec)) {
            StringRef p = it->path(), name = path::filename(p);
            if (it->type() == fs::file_type::directory_file) {
                if (name.starts_with(".") || name == "basalt-out" || fs::exists(path_join(p, "package.jsonc"))) it.no_push();
                continue;
            }
            if (path::extension(p) == ".bsl") out.push_back(p.str());
        }
        std::sort(out.begin(), out.end());
        return out;
    }

    // 符号名前缀（build.md 第 1.1 节）：包的 prefix + 包里的路径（index.bsl 是它的文件夹）；散文件是 入口的文件名 + 相对它的路径
    std::string prefix_of(StringRef key, unsigned pkg, bool entry) const {
        const Package &pk = fe_.packages[pkg];
        if (pk.implicit && entry) return pk.prefix;
        StringRef base = pk.implicit ? StringRef(entry_dir_) : StringRef(pk.dir);
        StringRef rel = key;
        if (!inside(key, base) || key.size() == base.size()) return pk.prefix + "." + name_part(path::stem(key));
        rel = rel.drop_front(base.size() + 1);
        llvm::SmallVector<StringRef, 4> parts;
        for (auto it = path::begin(rel), end = path::end(rel); it != end; ++it)
            if (*it != "/" && *it != "\\") parts.push_back(*it);
        if (!parts.empty() && parts.back() == "index.bsl") parts.pop_back();
        else if (!parts.empty()) parts.back() = path::stem(parts.back());
        std::string out = pk.prefix;
        for (StringRef s : parts) out += "." + name_part(s);
        return out;
    }

    // 读进包 pkg 的一个模块并解析（同一个文件只读一次）；读不了时报在 from 上、返回 kNoUnit
    unsigned module(const std::string &file, Span from, unsigned pkg, bool entry = false) {
        std::string key = key_of(file);
        if (entry) entry_dir_ = path::parent_path(key).str();
        auto [it, inserted] = by_key_.try_emplace(key, (unsigned)fe_.units.size());
        if (!inserted) return it->second;
        const SourceFile *f = nullptr;
        {
            llvm::TimeTraceScope read("read", file);
            f = fe_.sources.load(file, &read_error_);
        }
        if (!f) {
            by_key_.erase(it);
            if (!entry) D.error("S004", from, "can't read " + display_path(file) + ": " + read_error_);
            return kNoUnit;
        }
        const_cast<SourceFile *>(f)->path = display_path(file); // 显示的路径统一成 /
        llvm::TimeTraceScope trace("parse", f->path);
        ModuleUnit u{parse(*f, lex(*f, D), fe_.arena, D), prefix_of(key, pkg, entry)};
        u.is_index = path::filename(file) == "index.bsl";
        u.lazy = pkg != 0; // 依赖包（std 不是根包时也算）：按需检查，只查用到的函数
        fe_.units.push_back(std::move(u));
        fe_.unit_package.push_back(pkg);
        disk_.push_back(file);
        return it->second;
    }

    // 包里起了名字的 C 头文件模块：头文件翻成 basalt 源码（cinterop/cimport.cpp），当一个模块读进来（同一个只翻一次）；
    // static inline 的包装记进 Frontend::c_wraps（生成时和包里的 C 源文件一起编）
    unsigned c_module(unsigned pkg, const CModule &m, Span span) {
        const Package &pk = fe_.packages[pkg];
        std::string key = "<c>" + pk.dir + "/" + m.name;
        if (auto it = by_key_.find(key); it != by_key_.end()) return it->second;
        if (!fe_.tc) {
            D.error("C001", span, "reading C headers needs the toolchain (this command doesn't set it up)");
            return kNoUnit;
        }
        std::vector<std::string> flags = {"-I" + pk.dir};
        for (const std::string &inc : pk.c.include) flags.push_back("-I" + inc);
        for (const std::string &d : pk.c.defines) flags.push_back("-D" + d);
        for (const std::string &d : m.defines) flags.push_back("-D" + d);
        CImport ci;
        if (!import_cached(m, flags, ci, span)) return kNoUnit;
        const SourceFile &f = fe_.sources.add("<c:" + m.name + ">", ci.source);
        unsigned u = (unsigned)fe_.units.size();
        by_key_[key] = u;
        fe_.units.push_back(ModuleUnit{parse(f, lex(f, D), fe_.arena, D), pk.prefix + ".c." + m.name});
        fe_.unit_package.push_back(pkg);
        disk_.push_back("");
        fe_.c_files.insert(f.id);
        if (!ci.wrappers.empty()) {
            std::string text;
            for (const std::string &h : m.headers) text += "#include \"" + h + "\"\n";
            fe_.c_wraps.push_back({m.name, text + ci.wrappers, flags});
        }
        return u;
    }

    // 读 C 头文件按读到的头文件缓存（cache_lookup，同编包里的 C 源文件）：windows.h 这样的大头文件 clang 读一遍要一秒，
    // 每次构建、LSP 每次重新分析都要；键是编译器自己、clang、目标、参数、头文件名和 strip_prefix，产物是翻好的源码和 static inline 的包装
    bool import_cached(const CModule &m, const std::vector<std::string> &flags, CImport &ci, Span span) {
        uint64_t key = cache_mix(cache_mix(cache_mix(0, compiler_stamp()), fe_.tc->clang), target_triple());
        for (const std::string &f : flags) key = cache_mix(key, f);
        for (const std::string &h : m.headers) key = cache_mix(key, "h:" + h);
        for (const std::string &p : m.strip_prefix) key = cache_mix(key, "p:" + p);
        std::string dir = path_join(fe_.cache_dir.empty() ? path_join(path_join(fe_.packages[0].dir, "basalt-out"), "cache") : fe_.cache_dir, "c-import");
        if (std::string hit = cache_lookup(dir, m.name, key, ".bsl"); !hit.empty())
            if (auto buf = llvm::MemoryBuffer::getFile(hit)) {
                auto [source, wrappers] = (*buf)->getBuffer().split('\x1e'); // 翻好的源码、包装之间用记录分隔符
                ci.source = source.str();
                ci.wrappers = wrappers.str();
                return true;
            }
        std::string err;
        std::vector<std::string> read;
        if (!import_c_module(*fe_.tc, m.headers, flags, m.strip_prefix, ci, &err, &read)) {
            D.error("C001", span, "reading the headers of C module '" + m.name + "' failed:\n" + err);
            return false;
        }
        std::string data = ci.source + '\x1e' + ci.wrappers, stored;
        cache_store(dir, m.name, key, std::move(read), llvm::ArrayRef<char>(data.data(), data.size()), ".bsl", stored); // 写不了就下次再翻
        return true;
    }

    // 包里的模块：同文件夹的别的 .bsl（按名字排，输出确定）、这个文件夹往上到包根各层的 index.bsl（近的先）
    void folder(unsigned i) {
        unsigned pkg = fe_.unit_package[i];
        const std::string &pkg_dir = fe_.packages[pkg].dir;
        std::string dir = std::string(path::parent_path(disk_[i]));
        Dir &here = list_dir(dir);
        if (!here.folded) { // 这个文件夹的模块和往上各层的 index.bsl：同文件夹的模块共用
            here.folded = true;
            std::vector<unsigned> units, chain;
            for (const std::string &n : std::vector<std::string>(here.bsl)) // 拷一份：module() 里可能再列别的文件夹
                if (unsigned u = module(path_join(dir, n), Span{}, pkg); u != kNoUnit) units.push_back(u);
            for (std::string d = dir;;) {
                if (list_dir(d).files.count("index.bsl"))
                    if (unsigned u = module(path_join(d, "index.bsl"), Span{}, pkg); u != kNoUnit) chain.push_back(u);
                std::string key = key_of(d.empty() ? "." : d);
                if (key == pkg_dir || !inside(key, pkg_dir)) break;
                std::string up = std::string(path::parent_path(d));
                d = up.empty() ? std::string(path::parent_path(key)) : up;
            }
            Dir &again = list_dir(dir); // map 的引用不会失效，这里只是说清楚用的是同一项
            again.units = std::move(units);
            again.chain = std::move(chain);
        }
        std::vector<unsigned> sibs;
        for (unsigned u : here.units)
            if (u != i) sibs.push_back(u);
        fe_.units[i].siblings = std::move(sibs);
        fe_.units[i].index_chain = here.chain;
    }

    // 包名（可以是 std.core 这样几段）是不是 import 路径开头的几段：是就给出段数，不是给 0
    static size_t name_prefix(llvm::ArrayRef<StringRef> path, StringRef name) {
        llvm::SmallVector<StringRef, 4> parts;
        name.split(parts, '.');
        if (parts.size() > path.size()) return 0;
        for (size_t k = 0; k < parts.size(); k++)
            if (parts[k] != path[k]) return 0;
        return parts.size();
    }

    // import 的路径 → 模块（和最后一段的声明）
    ImportTarget resolve(unsigned i, const ImportDecl *imp) {
        unsigned pkg = fe_.unit_package[i];
        const Package &pk = fe_.packages[pkg];
        ImportTarget t;
        if (imp->path.empty() || imp->path.back().empty()) return t; // 语法错，报过了
        Span span = imp->path_span;
        if (imp->dots == 0) {
            StringRef head = imp->path[0];
            if (head == "builtin" && imp->path.size() == 1) return t; // 编译器给的（不是文件）
            if (size_t n = pk.implicit ? 0 : name_prefix(imp->path, pk.name)) { // 自己的包名：从包的根目录按文件走（std.core 里的 import std.core.mem 也是）
                if (imp->path.size() <= n) {
                    D.error("S004", span, "import a module of the package, e.g. 'import " + pk.name + ".util;'");
                    return t;
                }
                walk(pk.dir, imp->path.drop_front(n), span, pkg, t);
                return t;
            }
            if (head == "std" && imp->path.size() >= 2 && imp->path[1] == "core") { // 标准库的核心包：只看得见 std/core/index.bsl 导出的
                if (fe_.std_package < 0) D.error("S004", span, "can't find the standard library: set BASALT_STD to the folder of std.core (the one with index.bsl)");
                else if (imp->path.size() < 3 && imp->items.empty() && !imp->glob) D.error("S004", span, "import a module of std.core, e.g. 'import std.core.io;'");
                else exports((unsigned)fe_.std_package, imp->path.drop_front(2), span, t);
                return t;
            }
            for (const CModule &cm : pk.c.modules) // 包里起了名字的 C 头文件模块（package.jsonc 的 "c" 的 "modules"）
                if (head == cm.name) {
                    if (imp->path.size() > 1) D.error("S004", span, "a C module is imported whole: 'import " + head + ";'");
                    else t.unit = c_module(pkg, cm, span);
                    return t;
                }
            for (auto &[name, dep] : pk.deps) // 依赖的包（名字可以是 std.http 这样几段）：只看得见它的 index.bsl 导出的
                if (size_t n = name_prefix(imp->path, name)) {
                    exports(dep, imp->path.drop_front(n), span, t);
                    return t;
                }
            if (head == "std") {
                D.error("S004", span, "unknown standard package 'std." + (imp->path.size() > 1 ? imp->path[1].str() : std::string()) +
                                          "' (std.core comes with the toolchain; the other std. packages go in \"deps\" of package.jsonc)");
                return t;
            }
            D.error("S004", span, "unknown package '" + head + "' (a module next to this file is 'import ." + head + ";'; other packages go in \"deps\" of package.jsonc)");
            return t;
        }
        std::string dir = std::string(path::parent_path(disk_[i]));
        if (imp->dots == 2) {
            std::string key = key_of(dir.empty() ? "." : dir);
            std::string up = std::string(path::parent_path(dir));
            dir = up.empty() ? std::string(path::parent_path(key)) : up;
        }
        if (!pk.implicit && !inside(key_of(dir.empty() ? "." : dir), pk.dir)) {
            D.error("S004", span, "this import goes outside the package (its top is the folder with package.jsonc)");
            return t;
        }
        walk(dir, imp->path, span, pkg, t);
        return t;
    }

    // 别的包：从它的根 index.bsl 起，每一段是 index 导出的模块（pub import），最后一段也可以是导出的声明（是不是 pub 检查时查）
    bool exports(unsigned pkg, llvm::ArrayRef<StringRef> parts, Span span, ImportTarget &out) {
        std::string idx = path_join(fe_.packages[pkg].dir, "index.bsl");
        if (!fs::is_regular_file(idx)) {
            D.error("S004", span, "package '" + fe_.packages[pkg].name + "' has no index.bsl to import from");
            return false;
        }
        unsigned m = module(idx, span, pkg);
        if (m == kNoUnit) return false;
        for (size_t i = 0; i < parts.size(); i++) {
            const ImportDecl *hit = nullptr;
            for (Node *n : fe_.units[m].ast.decls)
                if (auto *imp = llvm::dyn_cast<ImportDecl>(n); imp && imp->is_pub && !imp->glob && imp->items.empty() && imp->bound_name() == parts[i]) hit = imp;
            if (hit) {
                ImportTarget t = resolve(m, hit);
                if (t.unit != kNoUnit && t.member.empty()) {
                    m = t.unit;
                    continue;
                }
            }
            if (i + 1 == parts.size()) {
                out = {m, parts[i].str()};
                return true;
            }
            D.error("S004", span, "'" + fe_.units[m].prefix + "' doesn't export a module '" + parts[i] + "' (other packages only see what its index.bsl exports)");
            return false;
        }
        out = {m, {}};
        return true;
    }

    // 从 dir 起按文件走（照存档 resolve.c 的 walk_files）：一段段是文件夹、文件（.bsl 或者文件夹的 index.bsl）；
    // 文件后面最多还有一段，是它里面的声明；文件夹后面的最后一段不是文件、子文件夹时，是文件夹 index.bsl 里的声明
    bool walk(std::string dir, llvm::ArrayRef<StringRef> parts, Span span, unsigned pkg, ImportTarget &out) {
#ifdef _WIN32
        constexpr bool fold_case = true; // 文件系统不分大小写：大小写不一样的也“在”，报出来让人改
#else
        constexpr bool fold_case = false;
#endif
        for (size_t i = 0; i < parts.size(); i++) {
            std::string name = (parts[i] + ".bsl").str();
            std::string file = path_join(dir, name), sub = path_join(dir, parts[i]);
            bool last = i + 1 == parts.size();
            const Dir &here = list_dir(dir);
            bool exact_file = here.files.count(name) > 0, exact_dir = here.dirs.count(parts[i].str()) > 0;
            bool has_file = exact_file || (fold_case && here.lower_files.count(StringRef(name).lower()));
            bool has_dir = exact_dir || (fold_case && here.lower_dirs.count(parts[i].lower()));
            std::string index = path_join(dir, "index.bsl");
            if (last && i > 0 && !exact_file && !exact_dir && here.files.count("index.bsl")) { // import .collections.List
                out = {module(index, span, pkg), parts[i].str()};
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
                out = {module(file, span, pkg), last ? std::string() : parts[i + 1].str()};
                return out.unit != kNoUnit;
            }
            std::string sub_index = path_join(sub, "index.bsl");
            if (last && exact_dir && list_dir(sub).files.count("index.bsl")) { // 文件夹：它的 index.bsl
                out = {module(sub_index, span, pkg), {}};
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
    llvm::TimeTraceScope trace("load", input);
    if (!fs::is_regular_file(input) && !(tests && fs::is_directory(input))) {
        report(diag) << "can't read " << input << ": no such file";
        return false;
    }
    // 包和依赖有错时不查代码（build.md 第 2 节：不然后面一串"名字没定义"）
    unsigned before = diags.errors();
    load_packages(input);
    if (diags.errors() > before) {
        diags.render(diag);
        return false;
    }
    return Loader(*this).run(input, diag);
}

bool Frontend::check_all(llvm::raw_ostream &diag) {
    llvm::TimeTraceScope trace("check");
    CheckOptions co{tests, release, sanitize, profile, index, probe, {}};
    if (tests && unit_package.size() == units.size()) // 只跑根包（包 0）的测试块
        for (unsigned p : unit_package) co.test_modules.push_back(p == 0);
    program = check(units, types, diags, co);
    // 警告按它所在的包调（build.md 第 4.5 节）：外部包（下载的）的不报，包的 "warnings" 把一种调成 error / off
    llvm::DenseMap<u32, unsigned> file_package;
    for (size_t i = 0; i < units.size(); i++)
        if (units[i].ast.src) file_package[units[i].ast.src->id] = unit_package[i];
    diags.adjust([&](const Diag &d) {
        if (d.severity != Severity::warning && d.severity != Severity::hint) return Diags::Keep;
        if (c_files.count(d.span.file)) return Diags::Drop; // 读 C 头文件生成的（C 的名字不照 basalt 的命名习惯）
        auto it = file_package.find(d.span.file);
        if (it == file_package.end()) return Diags::Keep;
        const Package &p = packages[it->second];
        if (p.external) return Diags::Drop;
        int k = warning_kind(d.code);
        if (k < 0) return Diags::Keep;
        return p.warn[k] == 1 ? Diags::ToError : p.warn[k] == 2 ? Diags::Drop : Diags::Keep;
    });
    diags.render(diag);
    return diags.errors() == 0;
}

// 检查完：extern / export 的函数按 C 的调用约定传参，让 clang 算传法（cinterop/abi.cpp）；只报这一步新加的诊断
bool Frontend::plan_c(const Toolchain &tc, llvm::raw_ostream &diag) {
    llvm::TimeTraceScope trace("C calling convention");
    size_t before = diags.count();
    bool ok = plan_c_calls(tc, *program, diags);
    for (size_t i = before; i < diags.count(); i++) diags.render_one(diag, diags.all()[i]);
    return ok;
}

// ---------------------------------------------------------------- 生成

const std::string &compiler_stamp() {
    static const std::string stamp = [] {
        static int anchor;
        fs::file_status st;
        if (fs::status(fs::getMainExecutable(nullptr, &anchor), st)) return std::string("?");
        return std::to_string(st.getSize()) + ":" + std::to_string(st.getLastModificationTime().time_since_epoch().count());
    }();
    return stamp;
}

std::string cache_root(const BuildOptions &o) { return o.cache_dir.empty() ? path_join(o.out_dir, "cache") : o.cache_dir; }

namespace {

// 模块的目标文件按内容缓存（build.md 第 4.3 节）：键是没优化的 IR（bitcode）+ 影响优化和后端的选项 + 编译器。
// 生成 IR 很快，慢的是优化和出目标文件；按 IR 算不用管依赖关系（别的模块改了签名，这个模块的 IR 自然就变了）。
// 文件名是 llvmcache-…：LLVM 的 pruneCache 只动这样的文件
std::string object_cache_key(const llvm::Module &m, const CodegenOptions &co) {
    llvm::SmallVector<char, 0> bc;
    llvm::raw_svector_ostream os(bc);
    llvm::WriteBitcodeToFile(m, os);
    std::string opts = std::string(co.release ? "r" : "d") + "/" + std::to_string((int)co.sanitize) + "/" + std::to_string((int)co.entry) + "/" +
                       (co.coverage ? co.profile : "") + "/" + (co.hot ? "h" : "") + (co.thin_lto ? "t" : "") + "/" + target_triple() + "/" +
                       compiler_stamp();
    bc.append(opts.begin(), opts.end());
    llvm::XXH128_hash_t h = llvm::xxh3_128bits(reinterpret_cast<const u8 *>(bc.data()), bc.size());
    return "llvmcache-" + llvm::utohexstr(h.high64, true, 16) + llvm::utohexstr(h.low64, true, 16) + ".o";
}

// 一个模块：生成 IR → 校验 → 优化 → 目标文件。每个线程自己的 LLVMContext 和 TargetMachine，HIR、源文件只读。
// 要目标文件、又不要优化完的模块（热重载、备注、再过一遍 O2 的自查要）时先查缓存
bool compile_module(const Frontend &fe, const BuildOptions &o, const CodegenOptions &co, unsigned k, llvm::LLVMContext &ctx,
                    std::unique_ptr<llvm::Module> &module, llvm::SmallVectorImpl<char> *obj, std::string *in_cache, std::string &err) {
    std::unique_ptr<llvm::TargetMachine> tm = make_target_machine(o.release, &err);
    if (!tm) {
        err = "no target machine: " + err;
        return false;
    }
    llvm::TimeTraceScope trace("module", fe.program->modules[k].prefix);
    {
        llvm::TimeTraceScope emit("emit IR");
        module = emit_module(*fe.program, fe.sources, ctx, *tm, co, k);
    }
    std::string verr;
    if (!verify_module(*module, &verr)) {
        err = "the generated IR of " + fe.program->modules[k].prefix + " is invalid (a compiler bug):\n" + verr;
        return false;
    }
    std::string cached;
    if (obj && !o.on_module && !co.remarks && !o.o2_again) {
        cached = path_join(path_join(cache_root(o), "obj"), object_cache_key(*module, co));
        if (fs::exists(cached)) { // 命中：不读进来，链接时直接用缓存里的那份（见 build 里链进产物目录的地方）
            *in_cache = cached;
            return true;
        }
    }
    optimize_module(*module, *tm, co);
    if (o.on_module && !o.on_module(k, *module)) { // 热重载：这个模块没有要进补丁的函数
        if (obj) obj->clear();
        return true;
    }
    if (o.o2_again && o.release) {
        std::string shrunk = o2_again(*module, *tm);
        if (!shrunk.empty()) {
            err = "o2-again: a second -O2 still shrinks " + fe.program->modules[k].prefix + ":\n" + shrunk;
            return false;
        }
    }
    llvm::TimeTraceScope backend("emit object");
    if (obj && co.thin_lto) emit_bitcode(*module, *obj); // ThinLTO：后端在链接时（lld）
    else if (obj && !emit_object(*module, *tm, *obj)) {
        err = "emitting the object file of " + fe.program->modules[k].prefix + " failed (a compiler bug)";
        return false;
    }
    if (!cached.empty()) { // 写不进去只是下次没有缓存
        fs::create_directories(path::parent_path(cached));
        if (write_cache_file(cached, llvm::ArrayRef<char>(obj->data(), obj->size()))) *in_cache = cached;
    }
    return true;
}

// 包里的 C / C++ 源文件（"c" 的 "sources"）进程内编、按内容缓存（键里有它用到的头文件，含生成的 export 头文件）；"libs" 和各模块的 "link" 交给链接。
// 有 C++ 的时候按 C++ 链，C++ 的运行时静态链进去（Windows 是 llvm-mingw 的 libc++ / libunwind，Linux 是 libstdc++）：产物只依赖系统的 C 运行时
bool c_sources(const Toolchain &tc, const Frontend &fe, bool release, Sanitizer sanitize, bool profile, const std::string &cache, const std::string &gen_include,
               std::vector<std::string> &objs, std::vector<std::string> &link, std::string &err) {
    bool cxx = false;
    for (const Package &pk : fe.packages) {
        if (pk.c.sources.empty() && pk.c.libs.empty() && pk.c.modules.empty()) continue;
        // 包里的源文件照下面的参数编（和读头文件的 -I / -D 一样）；第二个参数是语言的标准，C++ 的源文件换成 gnu++23
        std::vector<std::string> flags = {std::string("--target=") + target_triple(), "-std=gnu23", "-g", release ? "-O2" : "-O0", "-march=x86-64-v3", "-fms-extensions"};
#ifdef _WIN32
        flags.push_back("-gcodeview");
#else
        flags.push_back("-fPIC");
#endif
        if (const char *sf = sanitize_flag(sanitize)) flags.push_back(sf); // 消毒时包里的 C 也插桩
        if (profile) flags.push_back("-DBS_PROFILE=1");                      // --profile：钩子的 BS_ZONE 接到 Tracy（basalt_hooks.h）
        flags.push_back("-I" + gen_include); // 生成的 export 头文件
        for (const std::string &inc : pk.c.include) flags.push_back("-I" + inc);
        for (const std::string &d : pk.c.defines) flags.push_back("-D" + d);
        for (const std::string &src : pk.c.sources) {
            StringRef ext = path::extension(src);
            bool is_cxx = ext == ".cpp" || ext == ".cc" || ext == ".cxx" || ext == ".c++";
            std::vector<std::string> mine = flags;
            if (is_cxx) mine[1] = "-std=gnu++23";
            cxx |= is_cxx;
            std::string obj, why;
            if (!compile_cached(tc, src, mine, cache, obj, &why)) {
                err = "compiling " + display_path(src) + " failed:\n" + why;
                return false;
            }
            objs.push_back(obj);
        }
        for (const std::string &d : pk.c.lib_dirs) link.push_back("-L" + d);
        for (const std::string &l : pk.c.libs) link.push_back("-l" + l);
        for (const CModule &m : pk.c.modules)
            for (const std::string &l : m.link) link.push_back("-l" + l);
    }
    if (cxx) link.insert(link.end(), {"--driver-mode=g++", "-static-libstdc++", "-static-libgcc"});
    for (const Frontend::CWrap &w : fe.c_wraps) { // static inline 的包装：写进缓存目录再编
        std::vector<std::string> flags = {std::string("--target=") + target_triple(), "-std=gnu23", "-g", release ? "-O2" : "-O0", "-march=x86-64-v3", "-fms-extensions", "-w"};
#ifdef _WIN32
        flags.push_back("-gcodeview");
#endif
        flags.insert(flags.end(), w.flags.begin(), w.flags.end());
        char hex[17];
        snprintf(hex, sizeof hex, "%016llx", (unsigned long long)llvm::xxh3_64bits(llvm::StringRef(w.text)));
        llvm::SmallString<256> src(cache);
        path::append(src, "cwrap", w.name + "-" + hex + ".c");
        if (!fs::exists(src) && !write_file_atomic(std::string(src), llvm::ArrayRef<char>(w.text.data(), w.text.size()))) {
            err = "can't write " + std::string(src);
            return false;
        }
        std::string obj, why;
        if (!compile_cached(tc, std::string(src), flags, cache, obj, &why)) {
            err = "compiling the wrappers of C module '" + w.name + "' failed (a compiler bug):\n" + why;
            return false;
        }
        objs.push_back(obj);
    }
    return true;
}

} // namespace

std::string fuzz_dir_name(StringRef name) {
    std::string s = name.str();
    for (char &c : s)
        if ((unsigned char)c < 32 || StringRef("/\\:*?\"<>|").contains(c)) c = '_';
    while (!s.empty() && (s.back() == '.' || s.back() == ' ')) s.pop_back(); // Windows 的文件名不能以点和空格结尾
    return s.empty() ? "_" : s;
}

int check(const Toolchain &tc, const BuildOptions &o, llvm::raw_ostream &diag) {
    Frontend fe;
    fe.tc = &tc;
    fe.cache_dir = cache_root(o);
    fe.tests = true;
    fe.release = o.release;
    fe.sanitize = o.sanitize;
    fe.profile = o.profile;
    if (!fe.load(o.input, diag) || !fe.check_all(diag) || !fe.plan_c(tc, diag)) return 1;
    if (o.deny_warnings && fe.diags.warnings()) {
        report(diag) << fe.diags.warnings() << " warning" << (fe.diags.warnings() == 1 ? "" : "s") << ", and --deny-warnings turns them into errors";
        return 1;
    }
    return 0;
}

bool build(const Toolchain &tc, const BuildOptions &o, std::string &exe, llvm::raw_ostream &diag, BuildInfo *info) {
    Frontend fe;
    fe.tc = &tc;
    fe.cache_dir = cache_root(o);
    fe.tests = o.entry != Entry::program;
    fe.test_runner = o.entry == Entry::tests;
    fe.release = o.release;
    fe.sanitize = o.sanitize;
    fe.profile = o.profile;
    if (!fe.load(o.input, diag) || !fe.check_all(diag) || !fe.plan_c(tc, diag)) return false;
    // 模糊测试块的语料：它所在的包的 fuzz/<名字>/（basalt test 拿里面的文件跑、basalt fuzz 把新找到的输入放进去）
    std::vector<unsigned> fuzzes;
    for (unsigned i = 0; i < fe.program->tests.size(); i++) {
        hir::Test &t = fe.program->tests[i];
        if (!t.is_fuzz) continue;
        t.corpus = display_path(path_join(path_join(fe.packages[fe.unit_package[t.fn->module]].dir, "fuzz"), fuzz_dir_name(t.name)));
        if (StringRef(t.name).contains(o.fuzz)) fuzzes.push_back(i);
    }
    unsigned fuzz_target = 0;
    if (o.entry == Entry::fuzz) {
        if (fuzzes.size() != 1) {
            Report r = report(diag);
            r << (fuzzes.empty() ? "no fuzz block" : "more than one fuzz block") << " in " << fe.root()->path
              << (o.fuzz.empty() ? "" : " has '" + o.fuzz + "' in its name") << (fuzzes.empty() ? "" : "; pick one with -- <part of its name>:");
            for (unsigned i : fuzzes) r << "\n  fuzz \"" << fe.program->tests[i].name << "\"";
            return false;
        }
        fuzz_target = fuzzes[0];
        if (info) info->fuzz_name = fe.program->tests[fuzz_target].name, info->fuzz_corpus = fe.program->tests[fuzz_target].corpus;
    }
    // 热重载：入口模块的 on_reload 由运行时的热重载线程调（按名字找），没人调也要留着、外部可见
    std::string on_reload;
    for (hir::Function *f : fe.program->functions)
        if (f->module == 0 && f->display == "on_reload" && f->body) {
            on_reload = f->symbol;
            if (o.hot) f->used_outside = true;
        }
    if (info) {
        info->sources.clear();
        for (u32 id = 1; id <= fe.sources.count(); id++)
            if (!fe.c_files.count(id)) info->sources.push_back(fe.sources.get(id).path);
        info->c_sources.clear();
        for (const Package &pk : fe.packages) info->c_sources.insert(info->c_sources.end(), pk.c.sources.begin(), pk.c.sources.end());
        info->on_reload = on_reload;
        info->error_names = fe.program->error_names;
    }
    // export 的函数生成 C 头文件（basalt-out/include/包名.h），包里的 C 源文件能 include 它（先于编 C 源文件）；
    // std 的（"hooks": true 时读进来的 std.core.hooks）写进 basalt_std.h，旁边放 C++ 的适配器（std/core/hooks/ 里的 .hpp，std.md 第 9 节）
    llvm::SmallString<256> inc_dir(o.out_dir);
    path::append(inc_dir, "include");
    const std::string &pkg_name = fe.packages[fe.unit_package[0]].prefix;
    auto in_std = [&](const hir::Function &f) { return fe.std_package >= 0 && fe.unit_package[f.module] == (unsigned)fe.std_package; };
    std::vector<std::pair<std::string, std::string>> headers = {
        {pkg_name + ".h", export_header(*fe.program, pkg_name, [&](const hir::Function &f) { return !in_std(f); })}};
    if (fe.hooks) {
        // 宏（BS_C_ASSERT、BS_ERR_TRACE、BS_ZONE）在固定的 basalt_hooks.h 里：生成的 basalt_std.h 末尾 include 它
        std::string std_h = export_header(*fe.program, "basalt_std", in_std);
        if (!std_h.empty()) std_h += "#include \"basalt_hooks.h\"\n";
        headers.push_back({"basalt_std.h", std_h});
        std::string src = path_join(fe.packages[(size_t)fe.std_package].source, "hooks");
        for (const char *f : {"basalt_hooks.h", "basalt_std.hpp", "basalt_new_delete.hpp"}) {
            auto buf = llvm::MemoryBuffer::getFile(path_join(src, f));
            if (!buf) {
                report(diag) << "can't read " << path_join(src, f) << " (the std hooks)";
                return false;
            }
            headers.push_back({f, (*buf)->getBuffer().str()});
        }
    }
    for (const auto &[file, text] : headers) {
        if (text.empty()) continue;
        llvm::SmallString<256> hp(inc_dir);
        path::append(hp, file);
        if (!write_file_atomic(std::string(hp), llvm::ArrayRef<char>(text.data(), text.size()))) {
            report(diag) << "can't write " << hp;
            return false;
        }
    }
    if (o.deny_warnings && fe.diags.warnings()) {
        report(diag) << fe.diags.warnings() << " warning" << (fe.diags.warnings() == 1 ? "" : "s") << ", and --deny-warnings turns them into errors";
        return false;
    }
    if (o.entry == Entry::program && !fe.program->main) {
        report(diag) << fe.root()->path << " has no 'pub fn main() void'";
        return false;
    }
    // 测试构建的目标文件里多了测试：和普通构建的分开放；插桩的（消毒器、覆盖率）和不插桩的分开放
    const char *suffix = o.entry == Entry::tests ? "_test" : o.entry == Entry::benches ? "_bench" : o.entry == Entry::fuzz ? "_fuzz" : "";
    const char *san = o.sanitize == Sanitizer::address ? "_asan" : o.sanitize == Sanitizer::thread ? "_tsan" : "";
    std::string kind = std::string(o.release ? "release" : "debug") + san + (o.coverage ? "_cov" : "") + (o.profile ? "_prof" : "") +
                       (o.hot ? (o.patch.empty() ? "_hot" : "_patch") : "") + suffix;
    size_t n = fe.program->modules.size();
    CodegenOptions co;
    co.release = o.release;
    co.entry = o.entry;
    co.sanitize = o.sanitize;
    co.fuzz_target = fuzz_target;
    co.hot = o.hot;
    // release 档的普通构建交给 lld 做 ThinLTO；插桩的（消毒器、覆盖率、模糊测试）、热重载、要备注和“再过一遍 O2”的自查
    // 要的是每个模块优化完的样子，照旧一个模块一个目标文件
    co.thin_lto = o.release && o.sanitize == Sanitizer::none && !o.coverage && o.entry != Entry::fuzz && !o.hot && !o.on_remark && !o.o2_again &&
                  !o.compile_only;
    // --coverage：插计数的是用户自己的包的文件（不是 std、下载的包、C 头文件翻成的）；程序退出时计数写进 out_dir/coverage/<名字>.profraw
    std::set<u32> cov_files;
    if (o.coverage) {
        for (size_t k = 0; k < n; k++) {
            unsigned pk = fe.unit_package[k];
            u32 file = fe.program->modules[k].file;
            if (!fe.packages[pk].external && !fe.c_files.count(file)) cov_files.insert(file); // std 不是根包时也算 external
        }
        co.coverage = &cov_files;
        co.profile = coverage_path(path_join(o.out_dir, "coverage/" + fe.program->modules[0].prefix + suffix + ".profraw"));
        fs::create_directories(path::parent_path(co.profile));
        if (info) {
            info->profile = co.profile;
            info->coverage_sources.clear();
            for (u32 f : cov_files) info->coverage_sources.push_back(coverage_path(fe.sources.get(f).path));
        }
    }
    // 优化备注：只留用户自己的包里的（不是 std、下载的包、C 头文件翻成的）；几个线程一起报
    std::mutex remark_mu;
    std::vector<Remark> remarks;
    std::set<std::string> user_paths;
    if (o.on_remark) {
        for (size_t k = 0; k < n; k++) {
            unsigned pk = fe.unit_package[k];
            u32 file = fe.program->modules[k].file;
            if (!fe.packages[pk].external && !fe.c_files.count(file)) user_paths.insert(canonical_path(fe.sources.get(file).path));
        }
        co.remarks = [&](Remark r) {
            if (!user_paths.count(canonical_path(r.file))) return;
            std::lock_guard<std::mutex> lock(remark_mu);
            remarks.push_back(std::move(r));
        };
    }
    // 一个模块一个目标文件，线程并行（模块少于两个时就在这个线程里）；在缓存里的（命中的、刚写进去的）只记路径
    std::vector<llvm::SmallVector<char, 0>> objs(n);
    std::vector<std::string> cached_objs(n);
    std::vector<std::string> errs(n);
    std::vector<char> ok(n, 0);
    bool tracing = llvm::timeTraceProfilerEnabled();
    auto job = [&](unsigned k) {
        bool own = tracing && !llvm::timeTraceProfilerEnabled(); // --time-trace：线程池里的线程各记各的，结束时交给主线程的
        if (own) llvm::timeTraceProfilerInitialize(500, "basalt");
        {
            llvm::LLVMContext ctx;
            std::unique_ptr<llvm::Module> m;
            ok[k] = compile_module(fe, o, co, k, ctx, m, o.compile_only ? nullptr : &objs[k], &cached_objs[k], errs[k]);
        }
        if (own) llvm::timeTraceProfilerFinishThread();
    };
    if (n < 2 || o.threads == 1) {
        for (unsigned k = 0; k < n; k++) job(k);
    } else {
        llvm::DefaultThreadPool pool(llvm::hardware_concurrency(o.threads));
        for (unsigned k = 0; k < n; k++) pool.async(job, k);
        pool.wait();
    }
    bool all_ok = true;
    for (size_t k = 0; k < n; k++)
        if (!ok[k]) report(diag) << errs[k], all_ok = false;
    if (!all_ok) return false;
    // 目标文件的缓存：LLVM 的默认策略（20 分钟最多查一次、一周没用的删掉、不超过可用空间的 75%，同 ThinLTO 的缓存）
    if (llvm::Expected<bool> pruned = llvm::pruneCache(path_join(cache_root(o), "obj"), llvm::CachePruningPolicy{}); !pruned)
        llvm::consumeError(pruned.takeError()); // 清理失败不影响这次构建
    // @vectorize(.require)（release 档）：有这种循环的模块照“一个模块一个目标文件”的管线另外优化一遍（不写目标文件，只为收向量化的备注；
    // ThinLTO 的构建在链接时才向量化，那时拿不到备注），这个位置要有“向量化了”的备注，没有的报 S032、附上 LLVM 说的原因
    if (o.release && !fe.program->vectorize_required.empty()) {
        std::vector<Remark> vec_remarks;
        CodegenOptions vc = co;
        vc.thin_lto = false;
        vc.remarks = [&](Remark r) {
            if (r.pass != "loop-vectorize") return;
            std::lock_guard<std::mutex> lock(remark_mu);
            vec_remarks.push_back(std::move(r));
        };
        std::set<unsigned> mods;
        for (Span s : fe.program->vectorize_required)
            for (unsigned k = 0; k < n; k++)
                if (fe.program->modules[k].file == s.file) mods.insert(k);
        for (unsigned k : mods) {
            llvm::LLVMContext ctx;
            std::unique_ptr<llvm::Module> m;
            std::string e;
            BuildOptions vo = o;
            vo.on_module = nullptr;
            vo.o2_again = false;
            compile_module(fe, vo, vc, k, ctx, m, nullptr, nullptr, e);
        }
        bool bad = false;
        for (Span s : fe.program->vectorize_required) {
            const SourceFile &f = fe.sources.get(s.file);
            std::string path = canonical_path(f.path);
            u32 line = f.line_of(s.begin), col = f.col_of(s.begin);
            bool done = false, missed = false;
            std::vector<std::string> why;
            for (const Remark &r : vec_remarks) { // 做成了的备注在循环的位置；原因常在循环里那条指令的位置（同一行）
                if (r.line != line || canonical_path(r.file) != path) continue;
                if (r.kind == Remark::Kind::passed && r.col == col) done = true;
                if (r.kind == Remark::Kind::missed && r.col == col) missed = true;
                if (r.kind != Remark::Kind::passed && !StringRef(r.message).starts_with("loop not vectorized (Force") &&
                         r.message != "loop not vectorized" && llvm::find(why, r.message) == why.end())
                    why.push_back(r.message);
            }
            // 没有备注：循环整个算掉了、展开没了、函数内联后删了——没有要向量化的循环，不算错
            if (done || !missed) continue;
            bad = true;
            std::string reasons;
            for (const std::string &w : why) reasons += "\n  " + w;
            diag << display_path(f.path) << ":" << line << ":" << col << ": error[S032]: '@vectorize(.require)': this loop wasn't vectorized" << reasons << "\n";
        }
        if (bad) return false;
    }
    if (o.on_remark) {
        auto key = [](const Remark &r) { return std::tie(r.file, r.line, r.col, r.pass, r.message); };
        std::sort(remarks.begin(), remarks.end(), [&](const Remark &a, const Remark &b) { return key(a) < key(b); });
        for (size_t i = 0; i < remarks.size(); i++)
            if (i == 0 || key(remarks[i]) != key(remarks[i - 1])) o.on_remark(remarks[i]);
    }
    if (o.compile_only) return true;

    // 产物目录的 obj/ 里按模块名放一份（调试信息、PDB 里记的是这个名字）。在缓存里的建硬链接：不再写一遍内容——
    // 以前每次构建都把几十个目标文件从缓存读出来再写一遍，几个构建一起跑时写文件是整台机器上排队的那一段
    // （2026-12-11 量过：分进程同时编，6 个和 18 个并发都是每秒一个构建）；缓存清理删掉缓存里的那个名字也不影响这边。
    // 建不了硬链接（不在一个卷上）就拷
    std::vector<std::string> obj_paths;
    for (size_t k = 0; k < n; k++) {
        if (objs[k].empty() && cached_objs[k].empty()) continue; // 热重载的补丁里没有这个模块的函数
        llvm::SmallString<256> p(o.out_dir);
        path::append(p, "obj", kind, fe.program->modules[k].prefix + ".o");
        fs::create_directories(path::parent_path(p));
        if (!cached_objs[k].empty()) {
            fs::remove(p);
            if (!fs::create_hard_link(cached_objs[k], p) || !fs::copy_file(cached_objs[k], p)) {
                obj_paths.push_back(std::string(p));
                continue;
            }
            if (objs[k].empty()) { // 命中了但链不过来、也拷不过来：读进来写
                auto buf = llvm::MemoryBuffer::getFile(cached_objs[k]);
                if (!buf) {
                    report(diag) << "can't read " << cached_objs[k] << ": " << buf.getError().message();
                    return false;
                }
                objs[k].assign((*buf)->getBufferStart(), (*buf)->getBufferEnd());
            }
        }
        std::error_code ec;
        llvm::raw_fd_ostream os(p, ec, fs::OF_None);
        if (ec) {
            report(diag) << "can't write " << p << ": " << ec.message();
            return false;
        }
        os.write(objs[k].data(), objs[k].size());
        obj_paths.push_back(std::string(p));
    }
    std::string err;
    if (!o.patch.empty()) { // 热重载的补丁：这次改了的函数链成 DLL / .so，没改的、全局变量、运行时都用 exe 里的
        exe = obj_paths.empty() ? std::string() : o.patch; // 没有改了的函数：不出补丁
        if (exe.empty()) return true;
        std::string link_output;
#ifdef _WIN32
        std::vector<std::string> args = {"-shared", o.exe + ".a"}; // exe 的导入库（链 exe 时生成的）
#else
        std::vector<std::string> args = {"-shared", "-Wl,-Bsymbolic"}; // 补丁里定义了的绑定到自己，没定义的装的时候到 exe 里找
#endif
        if (!link_exe(tc, obj_paths, exe, &link_output, args)) {
            report(diag) << "linking the patch failed:\n" << link_output;
            return false;
        }
        return true;
    }
    llvm::SmallString<256> cache(cache_root(o));
    std::vector<std::string> link_args;
    {
        llvm::TimeTraceScope trace_c("runtime and C sources"); // 只包这一段（以前一直包到链接完，链接的时间算到了它头上）
        if (!runtime_objects(tc, std::string(cache), obj_paths, &err, o.sanitize, o.hot)) {
            report(diag) << err;
            return false;
        }
        if (!c_sources(tc, fe, o.release, o.sanitize, o.profile, std::string(cache), std::string(inc_dir), obj_paths, link_args, err)) {
            report(diag) << err;
            return false;
        }
        if (o.profile && !profiler_objects(tc, std::string(cache), obj_paths, link_args, &err)) { // Tracy 的客户端
            report(diag) << err;
            return false;
        }
    }
    if (o.exe.empty()) {
        llvm::SmallString<256> e(o.out_dir);
        path::append(e, "bin", kind, fe.program->modules[0].prefix + suffix + exe_suffix());
        exe = std::string(e);
    } else {
        exe = o.exe;
    }
    if (const char *sf = sanitize_flag(o.sanitize)) link_args.push_back(sf); // clang 驱动链上消毒器的运行时
    if (o.coverage) link_args.push_back("-fprofile-instr-generate");       // ……和覆盖率的 profile 运行时
    if (o.entry == Entry::fuzz)                                             // ……和 libFuzzer（它带 main）
        for (const std::string &a : fuzzer_link_args(tc)) link_args.push_back(a);
    if (co.thin_lto) // lld 认出 bitcode 自己做 ThinLTO；它的缓存放在这（没改的模块不重新优化、生成，lld 自己清理）
        link_args.push_back("-Wl,--thinlto-cache-dir=" + path_join(std::string(cache), "lto"));
    if (o.hot) { // 热重载：符号都导出（补丁按名字链到这里、热重载的线程按名字找入口）；Windows 另出导入库给补丁链
#ifdef _WIN32
        link_args.insert(link_args.end(), {"-Wl,--export-all-symbols", "-Wl,--out-implib=" + exe + ".a"});
#else
        link_args.push_back("-rdynamic");
#endif
    } else if (!o.coverage && o.entry != Entry::fuzz && !sanitize_flag(o.sanitize)) {
        // 删掉没用到的函数和数据（一个函数一个段，target.cpp）。热重载不删：补丁以后可能用到任何一个；
        // 插桩的不删：覆盖率的映射、消毒器登记的全局变量、libFuzzer 的计数没有别处引用，会被当成没用到的删掉（覆盖率的用例踩过）
        link_args.push_back("-Wl,--gc-sections"); // debug 档的错误名字表没人引用，Windows 上会被删：格式化器先读调试信息里错误集的枚举名，表只当后备
    }
    std::string link_output;
    llvm::TimeTraceScope trace_link("link");
    if (!link_exe(tc, obj_paths, exe, &link_output, link_args)) {
        report(diag) << "linking failed:\n" << link_output;
        return false;
    }
#ifdef _WIN32
    // Windows 的 ASan 是动态库（它又用 llvm-mingw 的 libc++ / libunwind）：拷到 exe 旁边（只装了我们的工具链也能跑）
    if (o.sanitize == Sanitizer::address) {
        for (const char *name : {"libclang_rt.asan_dynamic-x86_64.dll", "libc++.dll", "libunwind.dll"}) {
            std::string dll = path_join(path::parent_path(tc.clang).str(), name);
            std::string to = path_join(path::parent_path(exe).str(), name);
            if (!fs::exists(to) && fs::copy_file(dll, to)) {
                report(diag) << "can't copy " << dll << " next to the program";
                return false;
            }
        }
    }
#endif
    return true;
}

int run_fuzz(const std::string &exe, StringRef name, StringRef corpus, StringRef out_dir, const std::vector<std::string> &extra,
             llvm::ArrayRef<std::optional<StringRef>> redirects, llvm::raw_ostream &note) {
    std::string artifacts = display_path(path_join(path_join(out_dir, "fuzz"), fuzz_dir_name(name)));
    fs::create_directories(corpus);
    fs::remove_directories(artifacts); // 上一次的：跑完这里有的就是这次出事的输入
    fs::create_directories(artifacts);
    std::vector<std::string> args = {exe, corpus.str(), "-artifact_prefix=" + artifacts + "/"};
    args.insert(args.end(), extra.begin(), extra.end());
    std::vector<StringRef> argv(args.begin(), args.end());
    std::string err;
    int rc = run_process(exe, argv, redirects, 0, &err);
    if (rc == -1) {
        report(note) << "running " << exe << " failed: " << err;
        return rc;
    }
    std::error_code ec;
    for (fs::directory_iterator it(artifacts, ec), end; it != end && !ec; it.increment(ec)) {
        std::string to = display_path(path_join(corpus, path::filename(it->path())));
        if (fs::copy_file(it->path(), to)) continue;
        note << "fuzz: the input that broke 'fuzz \"" << name << "\"' is saved as " << to << "; 'basalt test' runs it until it's fixed\n";
    }
    return rc;
}

int minimize_corpus(const std::string &exe, StringRef name, StringRef corpus, StringRef out_dir, llvm::raw_ostream &note,
                    llvm::ArrayRef<std::optional<StringRef>> redirects) {
    auto count = [](StringRef dir) {
        unsigned n = 0;
        std::error_code ec;
        for (fs::directory_iterator it(dir, ec), end; it != end && !ec; it.increment(ec))
            if (it->type() == fs::file_type::regular_file) n++;
        return n;
    };
    unsigned before = count(corpus);
    if (before == 0) {
        note << "fuzz: the corpus of 'fuzz \"" << name << "\"' (" << corpus << ") is empty: nothing to minimize\n";
        return 0;
    }
    // libFuzzer 的 -merge 在子进程里重跑自己，拼命令行时参数不加引号（FuzzerCommand.h 的 toString）：路径里有空格就断。
    // 所以在 <out_dir>/fuzz 里跑：语料先拷进没有空格的 merge_in，挑到 merge_out，程序按相对路径给；出事时语料不动
    auto absolute = [](StringRef p) {
        llvm::SmallString<256> a(p);
        fs::make_absolute(a);
        return display_path(std::string(a));
    };
    std::string out_abs = absolute(out_dir), abs_exe = absolute(exe);
    std::string work = path_join(out_abs, "fuzz");
    llvm::SmallString<256> rel(StringRef(abs_exe).starts_with(out_abs + "/") ? "../" + abs_exe.substr(out_abs.size() + 1) : abs_exe);
    std::string rel_exe(rel);
#ifdef _WIN32
    std::replace(rel_exe.begin(), rel_exe.end(), '/', '\\'); // Windows 上子进程经 cmd.exe 起：正斜杠会被当成开关
#endif
    if (StringRef(rel_exe).contains(' ')) {
        report(note) << "can't minimize: libFuzzer's merge breaks on a space in the program's path (" << rel_exe << ")";
        return 1;
    }
    std::string in = path_join(work, "merge_in"), out = path_join(work, "merge_out");
    fs::remove_directories(in);
    fs::remove_directories(out);
    fs::create_directories(in);
    fs::create_directories(out);
    std::error_code ec;
    for (fs::directory_iterator it(corpus, ec), end; it != end && !ec; it.increment(ec))
        if (it->type() == fs::file_type::regular_file) fs::copy_file(it->path(), path_join(in, path::filename(it->path()).str()));
    // 换当前目录之前把重定向的文件变成绝对路径（空的是“丢掉”，原样）
    std::vector<std::string> redirect_paths;
    for (const std::optional<StringRef> &r : redirects) redirect_paths.push_back(r && !r->empty() ? absolute(*r) : "");
    std::vector<std::optional<StringRef>> abs_redirects;
    for (size_t i = 0; i < redirects.size(); i++)
        abs_redirects.push_back(redirects[i] ? std::optional<StringRef>(redirects[i]->empty() ? StringRef("") : StringRef(redirect_paths[i])) : std::nullopt);
    llvm::SmallString<256> saved;
    fs::current_path(saved);
    fs::set_current_path(work);
    std::vector<std::string> args = {rel_exe, "-merge=1", "merge_out", "merge_in"};
    std::vector<StringRef> argv(args.begin(), args.end());
    std::string err;
    int rc = run_process(abs_exe, argv, abs_redirects, 0, &err);
    fs::set_current_path(saved);
    unsigned after = count(out);
    if (rc != 0 || after == 0) {
        report(note) << "minimizing the corpus failed" << (rc == -1 ? ": " + err : rc ? " (libFuzzer exited with " + std::to_string(rc) + ")" : " (nothing came out)")
             << "; the corpus is unchanged";
        fs::remove_directories(in);
        fs::remove_directories(out);
        return rc ? (rc == -1 ? 1 : rc) : 1;
    }
    // 换掉：先删旧的输入，再把挑出来的拷回去（名字是内容的哈希）
    for (fs::directory_iterator it(corpus, ec), end; it != end && !ec; it.increment(ec))
        if (it->type() == fs::file_type::regular_file) fs::remove(it->path());
    for (fs::directory_iterator it(out, ec), end; it != end && !ec; it.increment(ec))
        fs::copy_file(it->path(), display_path(path_join(corpus, path::filename(it->path()))));
    fs::remove_directories(in);
    fs::remove_directories(out);
    note << "fuzz: minimized the corpus of 'fuzz \"" << name << "\"': " << before << " -> " << count(corpus) << " inputs (" << corpus << ")\n";
    return 0;
}

int dump(const Toolchain &tc, StringRef what, const BuildOptions &o) {
    Frontend fe;
    fe.tc = &tc;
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
    if (what == "ast") { // 语法树（同 C 接口的 bs_parse，用 basalt 写的语法拿它对照）
        const SourceFile &f = *fe.root();
        Diags diags(fe.sources);
        AstArena arena;
        Module m = parse(f, lex(f, diags), arena, diags);
        llvm::outs() << dump_ast(m);
        diags.render(llvm::errs());
        return diags.errors() ? 1 : 0;
    }
    if (what == "names") { // 收完名字的符号表（同 C 接口的 bs_names，用 basalt 写的检查器拿它对照）
        llvm::outs() << dump_collected(fe.units, fe.types, fe.diags);
        return 0;
    }
    if (what == "decls") { // 解析完声明（同 C 接口的 bs_decls）
        llvm::outs() << dump_decls(fe.units, fe.types, fe.diags);
        return 0;
    }
    if (what == "llvm") {
        if (!fe.check_all(llvm::errs()) || !fe.plan_c(tc, llvm::errs())) return 1;
        CodegenOptions co;
        co.release = o.release;
        co.entry = o.entry;
        for (unsigned k = 0; k < fe.program->modules.size(); k++) {
            llvm::LLVMContext ctx;
            std::unique_ptr<llvm::Module> m;
            std::string err;
            if (!compile_module(fe, o, co, k, ctx, m, nullptr, nullptr, err)) {
                report(llvm::errs()) << err;
                return 1;
            }
            if (fe.program->modules.size() > 1) llvm::outs() << "; ---- module " << fe.program->modules[k].prefix << "\n";
            m->print(llvm::outs(), nullptr);
        }
        return 0;
    }
    if (what == "c-import") { // 程序 import 到的 C 模块：头文件翻成的 basalt 源码（末尾列着翻不了的）、static inline 的 C 包装
        for (u32 id : fe.c_files) {
            const SourceFile &f = fe.sources.get(id);
            llvm::outs() << "// ---- " << f.path << "\n" << f.text << "\n";
        }
        for (const Frontend::CWrap &w : fe.c_wraps) llvm::outs() << "// ---- C wrappers of '" << w.name << "' (compiled with the program)\n" << w.text << "\n";
        if (fe.c_files.empty()) llvm::errs() << "note: the program imports no C module (package.jsonc \"c\".\"modules\")\n";
        return 0;
    }
    report(llvm::errs()) << "basalt dump takes 'tokens', 'ast', 'llvm' or 'c-import'";
    return 2;
}

} // namespace bs
