// 改写源码的两个命令（build.md 第 4.1 节）：
// - basalt fmt [--check] [路径…]：按 syntax/format.cpp 的唯一格式改写 .bsl 文件（只动空白）；语法错的文件报出来、不动
// - basalt fix [--check] [路径…]：查一遍，把诊断里带的改法（Diag::fixes，只给改了不会变意思的）改进文件；
//   只改用户自己的包（std、下载的包、C 头文件生成的不动），重叠的改动只改前一个（再跑一遍接着改）
// 路径是文件或文件夹（fmt 在文件夹里递归找 .bsl，跳过 basalt-out、. 开头的；fix 把文件夹当包查，同 basalt test）；
// 不给路径就是当前文件夹。--check：不改文件，列出要改的，有就退出码 1（CI 用）。
#include "build/driver.h"
#include "cinterop/cinterop.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>

#include <algorithm>
#include <map>
#include <set>
#include <tuple>

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

namespace {

void collect(const std::string &p, std::vector<std::string> &out) {
    if (!fs::is_directory(p)) {
        out.push_back(p);
        return;
    }
    std::error_code ec;
    for (fs::recursive_directory_iterator it(p, ec), end; it != end && !ec; it.increment(ec)) {
        StringRef name = path::filename(it->path());
        if (it->type() == fs::file_type::directory_file && (name.starts_with(".") || name == "basalt-out" || name == "node_modules")) {
            it.no_push();
            continue;
        }
        if (path::extension(it->path()) == ".bsl") out.push_back(display_path(it->path()));
    }
}

} // namespace

int format_paths(const std::vector<std::string> &paths, bool check, llvm::raw_ostream &out) {
    std::vector<std::string> files;
    for (const std::string &p : paths.empty() ? std::vector<std::string>{"."} : paths) collect(p, files);
    std::sort(files.begin(), files.end());
    unsigned changed = 0, failed = 0;
    for (const std::string &f : files) {
        auto buf = llvm::MemoryBuffer::getFile(f);
        if (!buf) {
            report(out) << "can't read " << f;
            failed++;
            continue;
        }
        Sources s;
        const SourceFile &src = s.add(f, (*buf)->getBuffer().str());
        std::optional<std::string> r = format_source(src);
        if (!r) {
            report(out) << f << " has syntax errors (basalt build shows them); left as it is";
            failed++;
            continue;
        }
        if (*r == src.text) continue;
        changed++;
        if (check) {
            out << f << "\n";
        } else if (!write_file_atomic(f, llvm::ArrayRef<char>(r->data(), r->size()))) {
            report(out) << "can't write " << f;
            failed++;
        }
    }
    if (check && changed) out << changed << " file" << (changed == 1 ? "" : "s") << " not formatted (run basalt fmt)\n";
    return failed || (check && changed) ? 1 : 0;
}

int fix_paths(const Toolchain *tc, const std::vector<std::string> &paths, bool check, llvm::raw_ostream &out) {
    struct Edit {
        u32 begin, end;
        std::string text, title;
        bool operator<(const Edit &o) const { return std::tie(begin, end, text) < std::tie(o.begin, o.end, o.text); }
    };
    std::map<std::string, std::set<Edit>> edits; // 文件 → 改动（几个入口查到同一个文件时同样的只留一份）
    std::map<std::string, std::string> texts;
    int failed = 0;
    for (const std::string &p : paths.empty() ? std::vector<std::string>{"."} : paths) {
        Frontend fe;
        fe.tc = tc;
        fe.tests = true; // test / bench / fuzz 块里的也查；文件夹当包
        std::string sink;
        llvm::raw_string_ostream diag(sink);
        if (!fe.load(p, diag)) {
            out << sink;
            failed = 1;
            continue;
        }
        fe.check_all(diag);
        std::set<u32> user_files; // 用户自己的包里的 .bsl
        for (size_t i = 0; i < fe.units.size(); i++) {
            const Package &pkg = fe.packages[fe.unit_package[i]];
            if (fe.units[i].ast.src && !pkg.external && !fe.c_files.count(fe.units[i].ast.src->id)) // std 不是根包时也算 external
                user_files.insert(fe.units[i].ast.src->id);
        }
        for (const Diag &d : fe.diags.all())
            for (const Fix &f : d.fixes) {
                if (!llvm::all_of(f.edits, [&](const auto &e) { return user_files.count(e.first.file); })) continue;
                for (const auto &[span, text] : f.edits) {
                    const SourceFile &src = fe.sources.get(span.file);
                    texts.emplace(src.path, src.text);
                    edits[src.path].insert({span.begin, span.end, text, f.title});
                }
            }
    }
    unsigned files = 0, applied = 0;
    for (auto &[file, list] : edits) {
        std::string text = texts[file];
        std::vector<const Edit *> keep; // 按位置排；和前一个重叠的不改
        for (const Edit &e : list)
            if (keep.empty() || e.begin >= keep.back()->end) keep.push_back(&e);
        for (auto it = keep.rbegin(); it != keep.rend(); ++it) text.replace((*it)->begin, (*it)->end - (*it)->begin, (*it)->text);
        files++, applied += (unsigned)keep.size();
        if (check) {
            for (const Edit *e : keep) out << display_path(file) << ": " << e->title << "\n";
        } else if (!write_file_atomic(file, llvm::ArrayRef<char>(text.data(), text.size()))) {
            report(out) << "can't write " << file;
            failed = 1;
        } else {
            out << "fixed " << keep.size() << " in " << display_path(file) << "\n";
        }
    }
    if (check && applied) out << applied << " fix" << (applied == 1 ? "" : "es") << " in " << files << " file" << (files == 1 ? "" : "s") << " (run basalt fix)\n";
    return failed || (check && applied) ? 1 : 0;
}

// ---------------------------------------------------------------- 测试

TEST("格式化：std、用例语料（含调试信息测试的程序）、engine 的每个文件都格式化得了（记号和注释不变）并且幂等") {
    std::string std_root = std_dir();
    CHECK(!std_root.empty());
    if (std_root.empty()) return;
    std::string root = path::parent_path(path::parent_path(std_root)).str(); // std_dir 是仓库的 std/core
    std::vector<std::string> files;
    for (const char *d : {"std", "tests/cases", "tests/debug", "engine"}) {
        llvm::SmallString<256> p(root);
        path::append(p, d);
        if (fs::is_directory(p)) collect(std::string(p), files);
    }
    unsigned formatted = 0;
    for (const std::string &f : files) {
        auto buf = llvm::MemoryBuffer::getFile(f);
        if (!buf) continue;
        Sources s;
        const SourceFile &src = s.add(f, (*buf)->getBuffer().str());
        Diags d(s);
        std::vector<Token> toks = lex(src, d);
        AstArena arena;
        parse(src, toks, arena, d);
        if (d.errors()) continue; // 语法错的用例跳过
        formatted++;
        std::optional<std::string> once = format_source(src);
        if (!once) {
            ::bs::test::fail(t_, ("formatting changed the code of " + f).c_str(), __FILE__, __LINE__);
            continue;
        }
        Sources s2;
        std::optional<std::string> twice = format_source(s2.add(f, *once));
        if (!twice || *twice != *once) {
            size_t k = 0, line = 1, ls = 0;
            for (; twice && k < once->size() && k < twice->size() && (*once)[k] == (*twice)[k]; k++)
                if ((*once)[k] == '\n') line++, ls = k + 1;
            std::string l1 = once->substr(ls, 80), l2 = twice ? twice->substr(ls, 80) : "<failed>";
            ::bs::test::fail(t_, ("formatting " + f + " twice differs at line " + std::to_string(line) + ":\n    once:  " + l1 + "\n    twice: " + l2).c_str(),
                             __FILE__, __LINE__);
        }
    }
    CHECK(formatted > 100);
}

TEST("basalt fix：没用的 import 删掉、没用的局部变量改成 _名字、没用的返回值加 _ =；--check 只列出来") {
    llvm::SmallString<256> dir;
    CHECK(!fs::createUniqueDirectory("basalt-fix", dir));
    llvm::SmallString<256> file(dir);
    path::append(file, "app.bsl");
    const char *before = "import std.core.io;\nimport std.core.{List, mem};\n\nfn one() u32 {\n    return 1;\n}\n\npub fn main() void {\n    const count: u32 = 2;\n    one();\n    var xs: List(u32) = .{};\n    _ = &xs;\n}\n";
    const char *after = "import std.core.{List};\n\nfn one() u32 {\n    return 1;\n}\n\npub fn main() void {\n    const _count: u32 = 2;\n    _ = one();\n    var xs: List(u32) = .{};\n    _ = &xs;\n}\n";
    CHECK(write_file_atomic(std::string(file), llvm::ArrayRef<char>(before, strlen(before))));
    std::string log;
    llvm::raw_string_ostream os(log);
    CHECK_EQ(fix_paths(nullptr, {std::string(file)}, /*check=*/true, os), 1);
    CHECK(log.find("remove the unused import") != std::string::npos && log.find("4 fixes") != std::string::npos);
    CHECK_EQ(fix_paths(nullptr, {std::string(file)}, /*check=*/false, os), 0);
    auto buf = llvm::MemoryBuffer::getFile(file);
    CHECK(buf && (*buf)->getBuffer() == after);
    log.clear();
    CHECK_EQ(fix_paths(nullptr, {std::string(file)}, /*check=*/true, os), 0); // 改完没有要改的了
    fs::remove_directories(dir);
}

// 意图明确的错误也带改法（第十二批）：改完这个文件就没有错了。
// 缺 ';' 的放在单独的函数里：语法错恢复时同一个函数里后面的错可能要下一遍才报出来（改法也就下一遍才有）
TEST("basalt fix：意图明确的错误的改法（行尾的 ';'、'?.'、|*x|、take、没用的值、没有载荷的变体、接口值取地址）") {
    llvm::SmallString<256> dir;
    CHECK(!fs::createUniqueDirectory("basalt-fix", dir));
    llvm::SmallString<256> file(dir);
    path::append(file, "app.bsl");
    const std::string head = R"(const Shape = interface {
    fn area(self: *const Self) f32;
};

const Circle = struct {
    r: f32,

    pub fn area(self: *const Circle) f32 {
        return self.r;
    }
};

const Kind = union(enum) {
    big: u32,
    none,
};

const P = struct {
    x: u32,
};

fn keep(v: u32) u32 {
    return v;
}
)";
    const std::string before = head + R"(
fn half(p: ?*u32) u32 {
    if (p) |*q| {
        return q.* / 2;
    }
    return 0;
}

fn three() u32 {
    const x: u32 = 3
    return x;
}

pub fn main() void {
    const x = three();
    const p: P = .{ .x = x };
    _ = p?.x;
    _ = keep(take x);
    x + 1;
    const k = Kind{ .none = 1 };
    _ = k;
    const c = Circle{ .r = 1 };
    const s = c as Shape;
    _ = s.area();
    var n: u32 = 4;
    _ = half(&n);
}
)";
    const std::string after = head + R"(
fn half(p: ?*u32) u32 {
    if (p) |q| {
        return q.* / 2;
    }
    return 0;
}

fn three() u32 {
    const x: u32 = 3;
    return x;
}

pub fn main() void {
    const x = three();
    const p: P = .{ .x = x };
    _ = p.x;
    _ = keep(x);
    _ = x + 1;
    const k = Kind.none;
    _ = k;
    const c = Circle{ .r = 1 };
    const s = &c as Shape;
    _ = s.area();
    var n: u32 = 4;
    _ = half(&n);
}
)";
    CHECK(write_file_atomic(std::string(file), llvm::ArrayRef<char>(before.data(), before.size())));
    std::string log;
    llvm::raw_string_ostream os(log);
    CHECK_EQ(fix_paths(nullptr, {std::string(file)}, /*check=*/true, os), 1);
    CHECK(log.find("7 fixes") != std::string::npos);
    CHECK_EQ(fix_paths(nullptr, {std::string(file)}, /*check=*/false, os), 0);
    auto buf = llvm::MemoryBuffer::getFile(file);
    CHECK(buf && (*buf)->getBuffer() == after);
    // 改完的文件查一遍没有错
    Frontend fe;
    fe.tests = true;
    std::string sink;
    llvm::raw_string_ostream diag(sink);
    CHECK(fe.load(std::string(file), diag) && fe.check_all(diag));
    CHECK_EQ(sink, std::string());
    fs::remove_directories(dir);
}

} // namespace bs
