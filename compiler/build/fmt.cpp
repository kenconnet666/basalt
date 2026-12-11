// basalt fmt [--check] [路径…]（build.md 第 4.1 节）：按 syntax/format.cpp 的唯一格式改写 .bsl 文件（只动空白）。
// 路径是文件或文件夹（文件夹里递归找 .bsl，跳过 basalt-out、. 开头的）；不给路径就是当前文件夹。
// --check：不改文件，列出要改的，有就退出码 1（CI 用）。语法错的文件报出来、不动。
#include "build/driver.h"
#include "cinterop/cinterop.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>

#include <algorithm>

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
            out << "error: can't read " << f << "\n";
            failed++;
            continue;
        }
        Sources s;
        const SourceFile &src = s.add(f, (*buf)->getBuffer().str());
        std::optional<std::string> r = format_source(src);
        if (!r) {
            out << "error: " << f << " has syntax errors (basalt build shows them); left as it is\n";
            failed++;
            continue;
        }
        if (*r == src.text) continue;
        changed++;
        if (check) {
            out << f << "\n";
        } else if (!write_file_atomic(f, llvm::ArrayRef<char>(r->data(), r->size()))) {
            out << "error: can't write " << f << "\n";
            failed++;
        }
    }
    if (check && changed) out << changed << " file" << (changed == 1 ? "" : "s") << " not formatted (run basalt fmt)\n";
    return failed || (check && changed) ? 1 : 0;
}

// ---------------------------------------------------------------- 测试

TEST("格式化：std、用例语料、examples、engine 的每个文件都格式化得了（记号和注释不变）并且幂等") {
    std::string std_root = std_dir();
    CHECK(!std_root.empty());
    if (std_root.empty()) return;
    std::string root = path::parent_path(std_root).str();
    std::vector<std::string> files;
    for (const char *d : {"std", "tests/cases", "examples", "engine"}) {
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

} // namespace bs
