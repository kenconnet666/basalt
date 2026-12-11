// 编译器的 C 接口（include/basalt.h；docs/plan.md 第十三批“自举”的 ①）：会话（工具链 + 编辑器里没存盘的文件）、分析、
// 按 LSP 的位置查（结果是 LSP 的 JSON 文本）、格式化。查询照搬 queries.cpp，这里只做 C 和 C++ 之间的转换。
// 编成 basalt.dll / libbasalt.so（CMake 的 basalt_lib）；可执行文件里也有这几个函数（单元测试在这里直接调）
#define BASALT_BUILDING_LIB
#include "../../include/basalt.h"

#include "codegen/codegen.h"
#include "daemon/daemon.h"
#include "test.h"

#include <llvm/Support/ConvertUTF.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/raw_ostream.h>

#include <cstdlib>
#include <cstring>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif

using namespace bs;

struct bs_session {
    Toolchain tc;
    std::map<std::string, std::string> overlay; // canonical_path → 文字
};

struct bs_analysis {
    std::unique_ptr<daemon::Analysis> a;
};

namespace {

char *dup(StringRef s) {
    char *p = static_cast<char *>(std::malloc(s.size() + 1));
    std::memcpy(p, s.data(), s.size());
    p[s.size()] = 0;
    return p;
}

char *to_json(const llvm::json::Value &v) {
    std::string out;
    llvm::raw_string_ostream os(out);
    os << v;
    return dup(out);
}

// 这个库（或者编进了它的可执行文件）所在的目录
std::string own_dir() {
#ifdef _WIN32
    HMODULE m = nullptr;
    wchar_t buf[MAX_PATH];
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, reinterpret_cast<LPCWSTR>(&own_dir), &m))
        return "";
    DWORD n = GetModuleFileNameW(m, buf, MAX_PATH);
    std::string utf8;
    if (n == 0 || !llvm::convertWideToUTF8(std::wstring(buf, n), utf8)) return "";
    return std::string(llvm::sys::path::parent_path(utf8));
#else
    Dl_info info;
    if (!dladdr(reinterpret_cast<void *>(&own_dir), &info) || !info.dli_fname) return "";
    return std::string(llvm::sys::path::parent_path(info.dli_fname));
#endif
}

// path 在这次分析里的源文件（没有是空）
const SourceFile *file_of(const bs_analysis *a, const char *path) {
    if (!a || !a->a || !path) return nullptr;
    return a->a->file(canonical_path(path));
}

} // namespace

extern "C" {

const char *bs_version(void) { return kVersion; }

bs_session *bs_session_new(const char *home) {
    init_llvm(); // 库里没有 main：备注要生成代码，目标在这注册
    auto *s = new bs_session;
    std::string dir = home ? std::string(home) : std::string();
    if (dir.empty())
        if (auto env = llvm::sys::Process::GetEnv("BASALT_HOME")) dir = *env;
    s->tc = find_toolchain_in(dir.empty() ? own_dir() : dir);
    return s;
}

const char *bs_session_error(const bs_session *s) { return s && !s->tc.ok() ? s->tc.error.c_str() : nullptr; }

void bs_session_free(bs_session *s) { delete s; }

void bs_session_set_file(bs_session *s, const char *path, const char *text) {
    if (!s || !path) return;
    std::string key = canonical_path(path);
    if (text) s->overlay[key] = text;
    else s->overlay.erase(key);
}

bs_analysis *bs_analyze(bs_session *s, const char *path) {
    if (!s || !path) return nullptr;
    auto *a = new bs_analysis;
    a->a = daemon::analyze(s->tc.ok() ? &s->tc : nullptr, path, s->overlay);
    return a;
}

void bs_analysis_free(bs_analysis *a) { delete a; }

char *bs_diagnostics(const bs_analysis *a) {
    llvm::json::Object out;
    if (a && a->a)
        for (auto &[key, fd] : daemon::diagnostics(*a->a)) out[fd.path] = llvm::json::Array(fd.items);
    return to_json(std::move(out));
}

char *bs_hover(const bs_analysis *a, const char *path, int line, int character) {
    const SourceFile *f = file_of(a, path);
    if (!f) return dup("null");
    std::optional<llvm::json::Value> h = daemon::hover(*a->a, *f, daemon::offset_of(*f, line, character));
    return to_json(h ? std::move(*h) : llvm::json::Value(nullptr));
}

char *bs_definition(const bs_analysis *a, const char *path, int line, int character) {
    const SourceFile *f = file_of(a, path);
    return f ? to_json(daemon::definition(*a->a, *f, daemon::offset_of(*f, line, character))) : dup("null");
}

char *bs_references(const bs_analysis *a, const char *path, int line, int character, int include_declaration) {
    const SourceFile *f = file_of(a, path);
    return f ? to_json(daemon::references(*a->a, *f, daemon::offset_of(*f, line, character), include_declaration != 0)) : dup("null");
}

char *bs_document_symbols(const bs_analysis *a, const char *path) {
    const SourceFile *f = file_of(a, path);
    return f ? to_json(daemon::document_symbols(*a->a, *f)) : dup("null");
}

char *bs_semantic_tokens(const bs_analysis *a, const char *path) {
    const SourceFile *f = file_of(a, path);
    return f ? to_json(daemon::semantic_tokens(*a->a, *f)) : dup("null");
}

char *bs_inlay_hints(const bs_analysis *a, const char *path, int first_line, int last_line) {
    const SourceFile *f = file_of(a, path);
    if (!f) return dup("[]");
    u32 begin = daemon::offset_of(*f, first_line, 0), end = daemon::offset_of(*f, last_line + 1, 0);
    return to_json(daemon::inlay_hints(*a->a, *f, begin, end));
}

char *bs_remarks(bs_session *s, const char *path) {
    llvm::json::Object out;
    if (s && path && s->tc.ok())
        for (auto &[key, fd] : daemon::remark_diagnostics(s->tc, path)) out[fd.path] = llvm::json::Array(fd.items);
    return to_json(std::move(out));
}

char *bs_semantic_legend(void) { return to_json(daemon::semantic_legend()); }

char *bs_signature_help(const bs_analysis *a, const char *path, const char *text, int line, int character) {
    const SourceFile *f = file_of(a, path);
    if (!a || !a->a || (!f && !text)) return dup("null");
    Sources src; // 按文档现在的文字找调用（同 C++ 版的 basalt lsp）
    const SourceFile &cur = src.add(f ? f->path : std::string(path), text ? std::string(text) : f->text);
    return to_json(daemon::signature_help(*a->a, f, cur, daemon::offset_of(cur, line, character)));
}

char *bs_code_actions(const bs_analysis *a, const char *path, int start_line, int start_character, int end_line, int end_character) {
    const SourceFile *f = file_of(a, path);
    if (!f) return dup("[]");
    return to_json(daemon::code_actions(*a->a, *f, daemon::offset_of(*f, start_line, start_character), daemon::offset_of(*f, end_line, end_character)));
}

char *bs_prepare_rename(const bs_analysis *a, const char *path, int line, int character) {
    const SourceFile *f = file_of(a, path);
    if (!f) return to_json(llvm::json::Object{{"error", "the file isn't part of this analysis"}});
    std::string why;
    llvm::json::Value r = daemon::prepare_rename(*a->a, *f, daemon::offset_of(*f, line, character), &why);
    if (r.kind() == llvm::json::Value::Null) return to_json(llvm::json::Object{{"error", why.empty() ? std::string("can't rename this") : why}});
    return to_json(std::move(r));
}

char *bs_rename(const bs_analysis *a, const char *path, int line, int character, const char *new_name) {
    const SourceFile *f = file_of(a, path);
    if (!f) return to_json(llvm::json::Object{{"error", "the file isn't part of this analysis"}});
    std::string why;
    llvm::json::Value edit = daemon::rename(*a->a, *f, daemon::offset_of(*f, line, character), new_name ? new_name : "", &why);
    if (edit.kind() == llvm::json::Value::Null) return to_json(llvm::json::Object{{"error", why.empty() ? std::string("can't rename this") : why}});
    return to_json(std::move(edit));
}

char *bs_completion(bs_session *s, const char *path, int line, int character) {
    if (!s || !path) return dup("null");
    std::string key = canonical_path(path);
    std::string text;
    if (auto it = s->overlay.find(key); it != s->overlay.end()) {
        text = it->second;
    } else if (auto buf = llvm::MemoryBuffer::getFile(path)) {
        text = (*buf)->getBuffer().str();
    } else {
        return dup("null");
    }
    Sources src;
    const SourceFile &f = src.add(key, std::move(text));
    return to_json(daemon::completion(s->tc.ok() ? &s->tc : nullptr, f, daemon::offset_of(f, line, character), s->overlay));
}

char *bs_format(const char *text) {
    if (!text) return nullptr;
    Sources src;
    std::optional<std::string> out = format_source(src.add("<text>", text));
    return out ? dup(*out) : nullptr;
}

void bs_free(char *p) { std::free(p); }

} // extern "C"

// ---------------------------------------------------------------- 单元测试（可执行文件里直接调这几个 C 函数）

TEST("C 接口：库在可执行文件旁边、载得进来、导出的函数能调（Linux 上顺带查出静态链进去的 LLVM 有没有缺的符号）") {
    std::string exe = llvm::sys::fs::getMainExecutable(nullptr, (void *)&own_dir);
    std::string dir(llvm::sys::path::parent_path(exe));
#ifdef _WIN32
    std::string lib = dir + "/basalt.dll";
    std::wstring wide;
    CHECK(llvm::ConvertUTF8toWide(lib, wide));
    HMODULE h = LoadLibraryW(wide.c_str());
    CHECK(h != nullptr);
    if (!h) return;
    auto version = reinterpret_cast<const char *(*)()>(reinterpret_cast<void *>(GetProcAddress(h, "bs_version")));
    CHECK(version && StringRef(version()) == kVersion);
    FreeLibrary(h);
#else
    std::string lib = dir + "/libbasalt.so";
    void *h = dlopen(lib.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!h) std::fprintf(stderr, "  dlopen: %s\n", dlerror());
    CHECK(h != nullptr);
    if (!h) return;
    auto version = reinterpret_cast<const char *(*)()>(dlsym(h, "bs_version"));
    CHECK(version && StringRef(version()) == kVersion);
    CHECK(dlsym(h, "_ZN4llvm11raw_ostreamD2Ev") == nullptr); // LLVM 的符号不露出来
    dlclose(h);
#endif
}

TEST("C 接口：会话、没存盘的文件、分析、诊断、悬停、跳转、大纲、补全、格式化") {
    llvm::SmallString<128> dir;
    CHECK(!llvm::sys::fs::createUniqueDirectory("basalt-capi", dir));
    std::string file = std::string(dir) + "/main.bsl";
    {
        std::error_code ec;
        llvm::raw_fd_ostream os(file, ec);
        os << "pub fn main() void {}\n"; // 磁盘上的是旧的：分析要用会话里没存盘的那份
    }
    bs_session *s = bs_session_new(nullptr);
    CHECK(StringRef(bs_version()) == kVersion);
    bs_session_set_file(s, file.c_str(), "const answer: u32 = 42;\n\npub fn main() void {\n    const x = answer + undefined_name;\n    _ = x;\n}\n");
    bs_analysis *a = bs_analyze(s, file.c_str());
    char *d = bs_diagnostics(a);
    CHECK(StringRef(d).contains("undefined_name"));
    char *h = bs_hover(a, file.c_str(), 3, 15); // answer 上
    CHECK(StringRef(h).contains("u32"));
    char *def = bs_definition(a, file.c_str(), 3, 15);
    CHECK(StringRef(def).contains("\"line\":0"));
    char *sym = bs_document_symbols(a, file.c_str());
    CHECK(StringRef(sym).contains("answer") && StringRef(sym).contains("main"));
    char *none = bs_hover(a, (std::string(dir) + "/other.bsl").c_str(), 0, 0);
    CHECK(StringRef(none) == "null");
    char *c = bs_completion(s, file.c_str(), 3, 16); // "answer" 的中间：给 answer
    CHECK(StringRef(c).contains("answer"));
    char *ih = bs_inlay_hints(a, file.c_str(), 0, 5); // const x = answer + nope; 的 x 没写类型
    CHECK(StringRef(ih).starts_with("["));
    char *rn = bs_rename(a, file.c_str(), 0, 7, "reply"); // answer → reply：声明和用到的地方
    CHECK(StringRef(rn).contains("\"changes\"") && StringRef(rn).contains("reply"));
    char *bad = bs_rename(a, file.c_str(), 0, 7, "has space");
    CHECK(StringRef(bad).contains("\"error\""));
    char *rm = bs_remarks(s, file.c_str()); // 有错编不过：没有备注
    CHECK(StringRef(rm) == "{}");
    bs_free(rm);
    char *leg = bs_semantic_legend();
    CHECK(StringRef(leg).contains("tokenTypes"));
    char *pr = bs_prepare_rename(a, file.c_str(), 0, 7);
    CHECK(StringRef(pr).contains("\"placeholder\":\"answer\""));
    char *ca = bs_code_actions(a, file.c_str(), 0, 0, 5, 0);
    CHECK(StringRef(ca).starts_with("["));
    char *sh = bs_signature_help(a, file.c_str(), nullptr, 0, 0); // 不在调用里：null
    CHECK(StringRef(sh) == "null");
    for (char *p : {ih, rn, bad, leg, pr, ca, sh}) bs_free(p);
    char *f = bs_format("pub fn  main()  void {}\n");
    CHECK(f && StringRef(f) == "pub fn main() void {}\n");
    CHECK(bs_format("pub fn (") == nullptr);
    for (char *p : {d, h, def, sym, none, c, f}) bs_free(p);
    bs_analysis_free(a);
    bs_session_set_file(s, file.c_str(), nullptr); // 去掉：再分析用磁盘上的
    bs_analysis *b = bs_analyze(s, file.c_str());
    char *d2 = bs_diagnostics(b);
    CHECK(!StringRef(d2).contains("undefined_name"));
    bs_free(d2);
    bs_analysis_free(b);
    bs_session_free(s);
    llvm::sys::fs::remove_directories(dir);
}
