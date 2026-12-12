// 编译器的 C 接口（include/basalt.h；docs/plan.md 第十三批“自举”的 ①）：会话（工具链 + 编辑器里没存盘的文件）、分析、
// 按 LSP 的位置查（结果是 LSP 的 JSON 文本）、格式化。查询照搬 queries.cpp，这里只做 C 和 C++ 之间的转换。
// 编成 basalt.dll / libbasalt.so（CMake 的 basalt_lib）；可执行文件里也有这几个函数（单元测试在这里直接调）
#define BASALT_BUILDING_LIB
#include "../../include/basalt.h"

#include "codegen/codegen.h"
#include "daemon/daemon.h"
#include "syntax/doc.h"
#include "syntax/token.h"
#include "test.h"

#include <llvm/Support/ConvertUTF.h>
#include <llvm/Support/CrashRecoveryContext.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/raw_ostream.h>

#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <set>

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

// 命令行一类的位置：1 起的行、按码点数的列
llvm::json::Object where(const SourceFile &f, u32 offset) {
    return llvm::json::Object{{"path", f.path}, {"line", f.line_of(offset)}, {"column", f.col_of(offset)}};
}

std::string trimmed_line(const SourceFile &f, u32 offset) { return f.line_text(f.line_of(offset)).trim().str(); }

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
    static std::once_flag crash_once;                                        // 分析时编译器崩了（断言、空指针）只算这次分析崩了，
    std::call_once(crash_once, [] { llvm::CrashRecoveryContext::Enable(); }); // 不拖垮载着库的进程（同 basalt lsp / mcp）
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

char *bs_check(const bs_analysis *a) {
    llvm::json::Array items;
    unsigned errors = 0;
    if (a && a->a && a->a->fe)
        for (const Diag &d : a->a->fe->diags.all()) {
            if (!d.span.file || d.severity == Severity::note) continue;
            const SourceFile &f = a->a->fe->sources.get(d.span.file);
            llvm::json::Object o = where(f, d.span.begin);
            o["severity"] = d.severity == Severity::error ? "error" : d.severity == Severity::hint ? "hint" : "warning";
            o["code"] = d.code;
            o["message"] = d.message;
            llvm::json::Array notes, fixes;
            for (const Diag &n : d.notes) {
                if (!n.span.file) continue;
                llvm::json::Object no = where(a->a->fe->sources.get(n.span.file), n.span.begin);
                no["message"] = n.message;
                notes.push_back(std::move(no));
            }
            for (const Fix &fx : d.fixes) fixes.push_back(fx.title);
            o["notes"] = std::move(notes);
            o["fixes"] = std::move(fixes);
            items.push_back(std::move(o));
            if (d.severity == Severity::error) errors++;
        }
    return to_json(llvm::json::Object{{"errors", errors}, {"items", std::move(items)}});
}

char *bs_declaration(const bs_analysis *a, const char *path, int line, int character) {
    const SourceFile *f = file_of(a, path);
    if (!f) return dup("null");
    u32 at = daemon::offset_of(*f, line, character);
    std::optional<Span> decl = daemon::decl_at(*a->a, *f, at);
    if (!decl) return dup("null");
    const SourceFile &df = a->a->fe->sources.get(decl->file);
    const CodeIndex::Ref *r = daemon::ref_at(*a->a, *f, at);
    std::string detail = r ? r->detail : "";
    for (const CodeIndex::Ref &x : a->a->index.refs) // 在声明上：拿用到它的那些里的说法
        if (detail.empty() && x.decl.file == decl->file && x.decl.begin == decl->begin) detail = x.detail;
    u32 b = at, e = at; // 光标上的名字（文档里按名字找 @param 这些）
    auto ident = [&](char ch) { return llvm::isAlnum(ch) || ch == '_'; };
    while (b > 0 && ident(f->text[b - 1])) b--;
    while (e < f->text.size() && ident(f->text[e])) e++;
    llvm::json::Object o = where(df, decl->begin);
    o["detail"] = detail;
    o["source"] = trimmed_line(df, decl->begin);
    o["doc"] = daemon::doc_of(*a->a, *decl, r ? r->kind : SymbolKind::function, StringRef(f->text).slice(b, e));
    return to_json(std::move(o));
}

char *bs_uses(const bs_analysis *a, const char *path, int line, int character) {
    const SourceFile *f = file_of(a, path);
    if (!f) return dup("null");
    std::optional<Span> decl = daemon::decl_at(*a->a, *f, daemon::offset_of(*f, line, character));
    if (!decl) return dup("null");
    const SourceFile &df = a->a->fe->sources.get(decl->file);
    llvm::json::Object d = where(df, decl->begin);
    d["source"] = trimmed_line(df, decl->begin);
    llvm::json::Array uses;
    std::set<std::pair<u32, u32>> seen{{decl->file, decl->begin}};
    for (const CodeIndex::Ref &r : a->a->index.refs)
        if (r.decl.file == decl->file && r.decl.begin == decl->begin && seen.insert({r.use.file, r.use.begin}).second) {
            const SourceFile &uf = a->a->fe->sources.get(r.use.file);
            llvm::json::Object u = where(uf, r.use.begin);
            u["source"] = trimmed_line(uf, r.use.begin);
            uses.push_back(std::move(u));
        }
    return to_json(llvm::json::Object{{"declaration", std::move(d)}, {"uses", std::move(uses)}});
}

char *bs_line_names(const bs_analysis *a, const char *path, int first_line, int last_line) {
    const SourceFile *f = file_of(a, path);
    llvm::json::Array hints, refs;
    if (f) {
        auto in = [&](u32 off) {
            u32 l = f->line_of(off);
            return (int)l >= first_line && (int)l <= last_line;
        };
        for (const CodeIndex::Hint &h : a->a->index.hints) // 没写类型的变量、捕获推出来的：名字接上 ": T"
            if (h.at.file == f->id && in(h.at.begin)) {
                u32 b = h.at.begin;
                while (b > 0 && (llvm::isAlnum(f->text[b - 1]) || f->text[b - 1] == '_')) b--;
                hints.push_back(llvm::json::Object{{"line", f->line_of(h.at.begin)}, {"text", f->text.substr(b, h.at.begin - b) + h.label}});
            }
        for (const CodeIndex::Ref &r : a->a->index.refs)
            if (r.use.file == f->id && in(r.use.begin)) refs.push_back(llvm::json::Object{{"line", f->line_of(r.use.begin)}, {"detail", r.detail}});
    }
    return to_json(llvm::json::Object{{"hints", std::move(hints)}, {"refs", std::move(refs)}});
}

char *bs_rename_edits(const bs_analysis *a, const char *path, int line, int character, const char *new_name) {
    const SourceFile *f = file_of(a, path);
    if (!f) return to_json(llvm::json::Object{{"error", "the file isn't part of this analysis"}});
    std::string why;
    std::optional<std::vector<daemon::RenameEdit>> edits = daemon::rename_edits(*a->a, *f, daemon::offset_of(*f, line, character), new_name ? new_name : "", &why);
    if (!edits) return to_json(llvm::json::Object{{"error", why.empty() ? std::string("can't rename this") : why}});
    std::map<u32, std::vector<const daemon::RenameEdit *>> by_file; // 按文件分好（文件按读进来的先后）
    for (const daemon::RenameEdit &e : *edits) by_file[e.at.file].push_back(&e);
    llvm::json::Array out;
    for (auto &[id, list] : by_file) {
        const SourceFile &sf = a->a->fe->sources.get(id);
        for (const daemon::RenameEdit *e : list) {
            llvm::json::Object o = where(sf, e->at.begin);
            o["source"] = trimmed_line(sf, e->at.begin);
            o["begin"] = e->at.begin;
            o["end"] = e->at.end;
            o["text"] = e->text;
            out.push_back(std::move(o));
        }
    }
    return to_json(llvm::json::Object{{"edits", std::move(out)}});
}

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

char *bs_lex(const char *text, size_t len) {
    Sources src;
    const SourceFile &f = src.add("<text>", std::string(text ? text : "", text ? len : 0));
    Diags diags(src);
    std::string out;
    llvm::raw_string_ostream os(out);
    for (const Token &t : lex(f, diags)) os << tok_id(t.kind) << ' ' << t.begin << ' ' << t.end << (t.newline_before ? " nl\n" : "\n");
    for (const Diag &d : diags.all()) os << "! " << d.code << ' ' << d.span.begin << ' ' << d.span.end << ' ' << d.message << '\n';
    return dup(out);
}

char *bs_parse(const char *text, size_t len) {
    Sources src;
    const SourceFile &f = src.add("<text>", std::string(text ? text : "", text ? len : 0));
    Diags diags(src);
    AstArena arena;
    Module m = parse(f, lex(f, diags), arena, diags);
    return dup(dump_ast(m) + dump_diags(diags));
}

char *bs_docs(const char *text, size_t len) {
    Sources src;
    const SourceFile &f = src.add("<text>", std::string(text ? text : "", text ? len : 0));
    Diags diags(src);
    AstArena arena;
    Module m = parse(f, lex(f, diags), arena, diags);
    return dup(dump_docs(f, m));
}

char *bs_units(const char *path) {
    if (!path) return nullptr;
    Frontend fe;
    std::string ignored;
    llvm::raw_string_ostream diag(ignored);
    std::string out = fe.load(path, diag) ? "" : "failed\n";
    for (size_t i = 0; i < fe.packages.size(); i++) {
        const Package &p = fe.packages[i];
        out += "package " + std::to_string(i) + " " + p.name + " prefix=" + p.prefix + (p.implicit ? " implicit" : "") + (p.external ? " external" : "");
        for (auto &[n, d] : p.deps) out += " dep=" + n + ":" + std::to_string(d);
        out += "\n";
    }
    auto list = [&](const char *what, const std::vector<unsigned> &xs) {
        if (xs.empty()) return;
        out += std::string("  ") + what;
        for (unsigned x : xs) out += " " + std::to_string(x);
        out += "\n";
    };
    for (size_t i = 0; i < fe.units.size(); i++) {
        const ModuleUnit &u = fe.units[i];
        out += "unit " + std::to_string(i) + " " + u.prefix + " pkg=" + std::to_string(fe.unit_package[i]) + (u.is_index ? " index" : "") + (u.lazy ? " lazy" : "") +
               " " + (u.ast.src ? u.ast.src->path : std::string()) + "\n";
        for (const Node *n : u.ast.decls)
            if (auto *imp = llvm::dyn_cast<ImportDecl>(n)) {
                auto it = u.imports.find(imp);
                ImportTarget t = it == u.imports.end() ? ImportTarget{} : it->second;
                out += "  import " + std::to_string(imp->span.begin) + " " + (t.unit == kNoUnit ? std::string("-") : std::to_string(t.unit)) + (t.member.empty() ? "" : " " + t.member) + "\n";
            }
        list("siblings", u.siblings);
        list("chain", u.index_chain);
    }
    for (const Diag &d : fe.diags.all()) out += "! " + d.code + " " + std::to_string(d.span.begin) + " " + std::to_string(d.span.end) + " " + d.message + "\n";
    return dup(out);
}

char *bs_names(const char *path) {
    if (!path) return nullptr;
    Frontend fe;
    std::string ignored;
    llvm::raw_string_ostream diag(ignored);
    if (!fe.load(path, diag)) return dup("failed\n");
    return dup(dump_collected(fe.units, fe.types, fe.diags));
}

// 解析完声明的转储（自举的对照，dump_decls）
char *bs_decls(const char *path) {
    if (!path) return nullptr;
    Frontend fe;
    std::string ignored;
    llvm::raw_string_ostream diag(ignored);
    if (!fe.load(path, diag)) return dup("failed\n");
    return dup(dump_decls(fe.units, fe.types, fe.diags));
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
    char *chk = bs_check(a); // 先后照报出来的、带上能自动改的
    CHECK(StringRef(chk).contains("\"errors\":1") && StringRef(chk).contains("\"line\":4") && StringRef(chk).contains("undefined_name"));
    char *decl = bs_declaration(a, file.c_str(), 3, 15); // answer：声明在第 1 行
    CHECK(StringRef(decl).contains("\"line\":1") && StringRef(decl).contains("answer: u32") && StringRef(decl).contains("\"source\":\"const answer: u32 = 42;\""));
    char *uses = bs_uses(a, file.c_str(), 0, 7);
    CHECK(StringRef(uses).contains("\"declaration\"") && StringRef(uses).contains("\"line\":4"));
    char *names = bs_line_names(a, file.c_str(), 4, 4);
    CHECK(StringRef(names).contains("answer: u32"));
    char *ren = bs_rename_edits(a, file.c_str(), 0, 7, "reply");
    CHECK(StringRef(ren).contains("\"begin\":6") && StringRef(ren).contains("\"text\":\"reply\""));
    for (char *p : {chk, decl, uses, names, ren}) bs_free(p);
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
    char *lx = bs_lex("a..=b\n'", 7); // 记号带字节位置和换行；诊断在后面
    CHECK(StringRef(lx) == "identifier 0 1\ndot2_eq 1 4\nidentifier 4 5\ninvalid 6 7 nl\neof 7 7 nl\n! L004 6 7 unterminated character literal\n");
    char *ps = bs_parse("const x = a + 1", 15); // 语法树一行一个节点，缺的 ';' 报错、带改法
    CHECK(StringRef(ps) == "decl var_decl 0-15 \"x\" 6-7 const\n"
                           "  value binary 10-15 plus 12-13\n"
                           "    lhs ident 10-11 \"a\"\n"
                           "    rhs int_lit 14-15 1\n"
                           "keywords\n"
                           "! P001 15 15 expected ';', found end of file\n"
                           "  fix \"add the missing ';'\" 15-15 \";\"\n");
    for (char *p : {d, h, def, sym, none, c, f, lx, ps}) bs_free(p);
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
