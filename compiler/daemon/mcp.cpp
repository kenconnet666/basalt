// MCP（Model Context Protocol）：给 AI 代理的接口（daemon.md 第 1.3 节）。basalt mcp 在标准输入输出上讲 MCP（一行一条 JSON-RPC 消息）。
// 工具照代理的需要设计（同存档 basalt-llvm 的 mcp.c）：紧凑的文字、一行一件事、文件:行:列，结果有大小上限（超了说还有多少、怎么收窄）；
// 比 LSP 多的是“按行看推出来的类型”、找声明 / 引用按名字和行给（代理不用数列号）、编译 / 运行 / 测试直接拿结果。
// 分析和查询和 LSP 共用（queries.cpp）；每次调用从头查一遍。
#include "cinterop/cinterop.h"
#include "daemon/daemon.h"
#include "test.h"

#include <llvm/Support/CrashRecoveryContext.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/raw_ostream.h>

#include <cstdio>
#include <iostream>
#include <set>
#include <string>

namespace bs::daemon {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

namespace {

constexpr size_t kMaxOutput = 24 * 1024;
constexpr unsigned kMaxLines = 200;

// 一次工具调用：参数、输出（超过上限的行只计数）
struct Call {
    const Toolchain *tc;
    const std::string &cwd;
    const json::Object &args;
    std::string out;
    unsigned lines = 0, dropped = 0;
    bool error = false;

    void line(const llvm::Twine &s) {
        if (lines >= kMaxLines || out.size() >= kMaxOutput) {
            dropped++;
            return;
        }
        out += s.str();
        out += '\n';
        lines++;
    }
    void fail(const llvm::Twine &s) {
        line(s);
        error = true;
    }
    std::string str(StringRef key) const { return args.getString(key).value_or("").str(); }
    int64_t num(StringRef key, int64_t def = 0) const { return args.getInteger(key).value_or(def); }
    bool flag(StringRef key) const { return args.getBoolean(key).value_or(false); }

    // 参数里的路径：相对服务的工作目录，或者绝对的
    std::string file() const {
        llvm::SmallString<256> p(str("file"));
        if (!p.empty() && !path::is_absolute(p)) {
            llvm::SmallString<256> abs(cwd);
            path::append(abs, p);
            p = abs;
        }
        path::remove_dots(p, true);
        return std::string(p);
    }
    // 显示用的路径：在工作目录下面的写成相对的
    std::string shown(StringRef p) const {
        llvm::SmallString<256> s(p), base(cwd);
        path::native(s, path::Style::posix);
        path::native(base, path::Style::posix);
        StringRef r = s;
        if (r.size() > base.size() + 1 && r.starts_with_insensitive(base) && r[base.size()] == '/') r = r.drop_front(base.size() + 1);
        return r.str();
    }
    std::string where(const SourceFile &f, u32 offset) const {
        return shown(f.path) + ":" + std::to_string(f.line_of(offset)) + ":" + std::to_string(f.col_of(offset));
    }
};

std::unique_ptr<Analysis> analyze_file(Call &c, const std::string &file) {
    if (!fs::is_regular_file(file)) {
        c.fail("error: can't read " + c.shown(file));
        return nullptr;
    }
    std::unique_ptr<Analysis> a = analyze(c.tc, file, {});
    if (!a->loaded || !a->file(file)) {
        c.fail("error: can't read " + c.shown(file));
        return nullptr;
    }
    return a;
}

// 文件里第 line 行（从 1 数）上叫 name 的那个名字的位置；column（从 1 数，可选）挑同一行的第几个
std::optional<u32> name_at(Call &c, const SourceFile &f) {
    int64_t line = c.num("line");
    std::string name = c.str("name");
    if (line < 1 || line > (int64_t)f.line_starts.size() || name.empty()) {
        c.fail("error: give 'line' (1-based, inside the file) and 'name'");
        return std::nullopt;
    }
    StringRef text = f.line_text((u32)line);
    u32 base = f.line_starts[(size_t)line - 1];
    int64_t column = c.num("column");
    auto ident = [](char ch) { return llvm::isAlnum(ch) || ch == '_'; };
    std::optional<u32> best;
    for (size_t at = text.find(name); at != StringRef::npos; at = text.find(name, at + 1)) {
        bool whole = (at == 0 || !ident(text[at - 1])) && (at + name.size() >= text.size() || !ident(text[at + name.size()]));
        if (!whole) continue;
        u32 off = base + (u32)at;
        if (column <= 0) return off;
        if (!best || std::abs((int64_t)f.col_of(off) - column) < std::abs((int64_t)f.col_of(*best) - column)) best = off;
    }
    if (!best) c.fail("error: no '" + name + "' on line " + std::to_string(line) + " of " + c.shown(f.path));
    return best;
}

std::string trimmed_line(const SourceFile &f, u32 offset) { return f.line_text(f.line_of(offset)).trim().str(); }

// ---------------------------------------------------------------- 工具

void tool_check(Call &c) {
    std::string file = c.file();
    std::unique_ptr<Analysis> a = analyze_file(c, file);
    if (!a) return;
    unsigned n = 0;
    for (const Diag &d : a->fe->diags.all()) {
        if (!d.span.file || d.severity == Severity::note) continue;
        const SourceFile &f = a->fe->sources.get(d.span.file);
        const char *sev = d.severity == Severity::error ? "error" : d.severity == Severity::hint ? "hint" : "warning"; // 弱警告照实说
        c.line(c.where(f, d.span.begin) + ": " + sev + (d.code.empty() ? "" : "[" + d.code + "]") + ": " + d.message);
        for (const Diag &note : d.notes)
            if (note.span.file) c.line("  note: " + c.where(a->fe->sources.get(note.span.file), note.span.begin) + ": " + note.message);
        for (const Fix &fix : d.fixes) c.line("  fix: " + fix.title + " (basalt fix applies it)");
        n++;
    }
    if (!n) c.line("no problems in " + c.shown(file) + " and what it imports");
    c.error = a->fe->diags.errors() > 0;
}

void tool_types(Call &c) {
    std::string file = c.file();
    std::unique_ptr<Analysis> a = analyze_file(c, file);
    if (!a) return;
    const SourceFile &f = *a->file(file);
    int64_t first = c.num("line"), last = c.num("end_line", first);
    if (first < 1 || first > (int64_t)f.line_starts.size()) return c.fail("error: 'line' is outside the file");
    last = std::min<int64_t>({last, (int64_t)f.line_starts.size(), first + 99});
    for (int64_t l = first; l <= last; l++) {
        c.line(std::to_string(l) + ": " + f.line_text((u32)l).str());
        std::set<std::string> seen; // 一行里同一个名字用几次只列一次
        std::string names;
        auto add = [&](std::string s) {
            if (seen.insert(s).second) names += (names.empty() ? "" : "; ") + s;
        };
        for (const CodeIndex::Hint &h : a->index.hints) // 没写类型的变量、捕获推出来的（声明在前）
            if (h.at.file == f.id && f.line_of(h.at.begin) == (u32)l) {
                u32 b = h.at.begin;
                while (b > 0 && (llvm::isAlnum(f.text[b - 1]) || f.text[b - 1] == '_')) b--;
                add(f.text.substr(b, h.at.begin - b) + h.label);
            }
        for (const CodeIndex::Ref &r : a->index.refs) // 名字和它的类型
            if (r.use.file == f.id && f.line_of(r.use.begin) == (u32)l) add(r.detail);
        if (!names.empty()) c.line("    " + names);
    }
}

void tool_definition(Call &c) {
    std::string file = c.file();
    std::unique_ptr<Analysis> a = analyze_file(c, file);
    if (!a) return;
    const SourceFile &f = *a->file(file);
    std::optional<u32> at = name_at(c, f);
    if (!at) return;
    std::optional<Span> decl = decl_at(*a, f, *at);
    if (!decl) return c.fail("error: '" + c.str("name") + "' there isn't a name the checker resolved (a keyword, a field in an initializer, or code that isn't checked)");
    const SourceFile &df = a->fe->sources.get(decl->file);
    const CodeIndex::Ref *r = ref_at(*a, f, *at);
    std::string detail = r ? r->detail : "";
    for (const CodeIndex::Ref &x : a->index.refs)
        if (detail.empty() && x.decl.file == decl->file && x.decl.begin == decl->begin) detail = x.detail;
    c.line(c.where(df, decl->begin) + ": " + detail);
    c.line("    " + trimmed_line(df, decl->begin));
    std::string doc = doc_of(*a, *decl, r ? r->kind : SymbolKind::function, c.str("name")); // 它的文档（贴在上面的注释和 @param 这些）
    for (StringRef l : llvm::split(StringRef(doc).rtrim(), '\n'))
        if (!doc.empty()) c.line("    | " + l.str());
}

void tool_references(Call &c) {
    std::string file = c.file();
    std::unique_ptr<Analysis> a = analyze_file(c, file);
    if (!a) return;
    const SourceFile &f = *a->file(file);
    std::optional<u32> at = name_at(c, f);
    if (!at) return;
    std::optional<Span> decl = decl_at(*a, f, *at);
    if (!decl) return c.fail("error: '" + c.str("name") + "' there isn't a name the checker resolved");
    std::set<std::pair<u32, u32>> seen{{decl->file, decl->begin}};
    const SourceFile &df = a->fe->sources.get(decl->file);
    c.line(c.where(df, decl->begin) + ": (declaration) " + trimmed_line(df, decl->begin));
    unsigned uses = 0;
    for (const CodeIndex::Ref &r : a->index.refs)
        if (r.decl.file == decl->file && r.decl.begin == decl->begin && seen.insert({r.use.file, r.use.begin}).second) {
            const SourceFile &uf = a->fe->sources.get(r.use.file);
            c.line(c.where(uf, r.use.begin) + ": " + trimmed_line(uf, r.use.begin));
            uses++;
        }
    if (!uses) c.line("(no uses in " + c.shown(file) + " and what it imports)");
}

void tool_symbols(Call &c) {
    std::string file = c.file();
    std::unique_ptr<Analysis> a = analyze_file(c, file);
    if (!a) return;
    const SourceFile &f = *a->file(file);
    json::Value syms = document_symbols(*a, f);
    static const std::map<int64_t, const char *> kinds = {{12, "fn"}, {6, "fn"}, {8, "field"}, {14, "const"}, {13, "var"}, {23, "struct"}, {10, "enum"}, {22, "member"}, {11, "interface"}};
    std::function<void(const json::Array &, int)> walk = [&](const json::Array &list, int depth) {
        for (const json::Value &v : list) {
            const json::Object *o = v.getAsObject();
            if (!o) continue;
            int64_t line = o->getObject("selectionRange")->getObject("start")->getInteger("line").value_or(0) + 1;
            auto k = kinds.find(o->getInteger("kind").value_or(0));
            c.line(std::string((size_t)depth * 2, ' ') + std::to_string(line) + ": " + (k != kinds.end() ? k->second : "") + " " + o->getString("name").value_or("").str());
            if (const json::Array *kids = o->getArray("children")) walk(*kids, depth + 1);
        }
    };
    if (const json::Array *list = syms.getAsArray()) walk(*list, 0);
}

void tool_rename(Call &c) {
    std::string file = c.file();
    std::unique_ptr<Analysis> a = analyze_file(c, file);
    if (!a) return;
    const SourceFile &f = *a->file(file);
    std::optional<u32> at = name_at(c, f);
    if (!at) return;
    std::string why, new_name = c.str("new_name");
    std::optional<std::vector<RenameEdit>> edits = rename_edits(*a, f, *at, new_name, &why);
    if (!edits) return c.fail("error: can't rename: " + why);
    std::map<u32, std::vector<RenameEdit>> by_file;
    for (const RenameEdit &e : *edits) by_file[e.at.file].push_back(e);
    bool dry = c.flag("dry_run");
    for (auto &[id, list] : by_file) {
        const SourceFile &sf = a->fe->sources.get(id);
        for (const RenameEdit &e : list) c.line(c.where(sf, e.at.begin) + ": " + trimmed_line(sf, e.at.begin));
        if (dry) continue;
        std::string text = sf.text;
        std::sort(list.begin(), list.end(), [](const RenameEdit &x, const RenameEdit &y) { return x.at.begin > y.at.begin; }); // 从后往前换，前面的偏移不变
        for (const RenameEdit &e : list) text.replace(e.at.begin, e.at.end - e.at.begin, e.text);
        if (!write_file_atomic(sf.path, llvm::ArrayRef<char>(text.data(), text.size()))) c.fail("error: can't write " + c.shown(sf.path));
    }
    c.line(std::string(dry ? "would rename " : "renamed ") + std::to_string(edits->size()) + " place(s) to '" + new_name + "'");
}

// 编出来（tests：测试程序），诊断写进输出；失败时返回空
std::string build_for(Call &c, Entry entry) {
    if (!c.tc) {
        c.fail("error: the toolchain isn't installed (see basalt env)");
        return "";
    }
    BuildOptions o;
    o.input = c.shown(c.file()); // 在工作目录下面的传相对的：报错、panic、#expect 里的文件名短
    o.release = c.flag("release");
    o.entry = entry;
    o.out_dir = (llvm::Twine(c.cwd) + "/basalt-out").str();
    std::string exe, diag;
    llvm::raw_string_ostream os(diag);
    bool ok = build(*c.tc, o, exe, os);
    for (StringRef l : llvm::split(StringRef(diag).rtrim(), '\n'))
        if (!l.empty()) c.line(l);
    if (!ok) {
        c.error = true;
        return "";
    }
    return exe;
}

// 跑一个程序（标准输出、标准错误进同一个文件，先后不乱），超时 30 秒
void run_exe(Call &c, const std::string &exe, const std::vector<std::string> &args) {
    llvm::SmallString<128> log;
    fs::createTemporaryFile("basalt-mcp", "txt", log);
    std::vector<StringRef> argv{exe};
    for (const std::string &x : args) argv.push_back(x);
    std::optional<StringRef> redirects[] = {StringRef(""), StringRef(log), StringRef(log)};
    std::string err;
    int rc = run_process(exe, argv, redirects, 30, &err);
    if (auto buf = llvm::MemoryBuffer::getFile(log); buf && !(*buf)->getBuffer().rtrim().empty())
        for (StringRef l : llvm::split((*buf)->getBuffer().rtrim(), '\n')) c.line(l.rtrim("\r"));
    fs::remove(log);
    if (rc == -2) c.line("(stopped: " + err + ")");
    else if (rc < 0) c.line("error: " + err);
    c.line("exit code " + std::to_string(rc));
    c.error = rc != 0;
}

std::vector<std::string> strings(const json::Object &args, StringRef key) {
    std::vector<std::string> out;
    if (const json::Array *list = args.getArray(key))
        for (const json::Value &v : *list)
            if (auto s = v.getAsString()) out.push_back(s->str());
    if (auto s = args.getString(key)) out.push_back(s->str());
    return out;
}

void tool_build(Call &c) {
    std::string exe = build_for(c, Entry::program);
    if (!exe.empty()) c.line("built " + c.shown(exe));
}

void tool_run(Call &c) {
    std::string exe = build_for(c, Entry::program);
    if (!exe.empty()) run_exe(c, exe, strings(c.args, "args"));
}

void tool_test(Call &c) {
    std::string exe = build_for(c, Entry::tests);
    if (!exe.empty()) run_exe(c, exe, strings(c.args, "filter"));
}

void tool_explain(Call &c) {
    std::optional<std::string> text = explain_code(c.str("code"));
    if (!text) return c.fail("error: no error code '" + c.str("code") + "' (codes look like S021, L004, P001, B002, C001)");
    for (StringRef l : llvm::split(StringRef(*text).rtrim(), '\n')) c.line(l);
}

void tool_format(Call &c) {
    std::string out;
    llvm::raw_string_ostream os(out);
    int rc = format_paths({c.file()}, c.flag("check"), os);
    for (StringRef l : llvm::split(StringRef(out).rtrim(), '\n'))
        if (!l.empty()) c.line(l);
    if (out.empty()) c.line(c.flag("check") ? "formatted already" : "done");
    c.error = rc != 0 && !c.flag("check");
}

void tool_fix(Call &c) {
    std::string out;
    llvm::raw_string_ostream os(out);
    fix_paths(c.tc, {c.file()}, c.flag("dry_run"), os);
    for (StringRef l : llvm::split(StringRef(out).rtrim(), '\n'))
        if (!l.empty()) c.line(l);
    if (out.empty()) c.line("nothing to fix");
}

struct Tool {
    const char *name, *description, *schema;
    void (*run)(Call &);
};

#define FILE_PROP "\"file\":{\"type\":\"string\",\"description\":\"Path of the .bsl file (relative to the server's working directory or absolute)\"}"
#define NAME_PROPS                                                                                                                                   \
    FILE_PROP ",\"line\":{\"type\":\"integer\",\"description\":\"1-based line\"},\"name\":{\"type\":\"string\",\"description\":\"The name on that line\"}," \
              "\"column\":{\"type\":\"integer\",\"description\":\"Optional 1-based column, to pick one of several uses of the name on the line\"}"

const Tool kTools[] = {
    {"check", "Check a basalt file and what it imports: one line per diagnostic, file:line:col: error[CODE]: message (notes and machine fixes under it).",
     "{\"type\":\"object\",\"properties\":{" FILE_PROP "},\"required\":[\"file\"]}", tool_check},
    {"types", "Print lines of a file with the type of every name on each line, and the inferred type of variables written without one.",
     "{\"type\":\"object\",\"properties\":{" FILE_PROP ",\"line\":{\"type\":\"integer\",\"description\":\"First 1-based line\"},"
     "\"end_line\":{\"type\":\"integer\",\"description\":\"Last line (default: line; at most 100 lines)\"}},\"required\":[\"file\",\"line\"]}",
     tool_types},
    {"definition", "Where a name on a given line is declared, with its type, the declaration's source line and its doc comment (the comment right above it: text, @param, @return, @error).",
     "{\"type\":\"object\",\"properties\":{" NAME_PROPS "},\"required\":[\"file\",\"line\",\"name\"]}", tool_definition},
    {"references", "Every use of the declaration that a name on a given line refers to (in the file and the files it imports).",
     "{\"type\":\"object\",\"properties\":{" NAME_PROPS "},\"required\":[\"file\",\"line\",\"name\"]}", tool_references},
    {"symbols", "The declarations of a file with their kinds; members of structs, enums and unions indented.",
     "{\"type\":\"object\",\"properties\":{" FILE_PROP "},\"required\":[\"file\"]}", tool_symbols},
    {"rename", "Rename a local, parameter, function, method, global, type, field, enum member or union variant (the name on a given line) "
               "together with every use in its package, and write the files; dry_run lists the places only. Refused: names in std or a downloaded "
               "package, interface methods, modules, and pub names in a file outside any package.",
     "{\"type\":\"object\",\"properties\":{" NAME_PROPS ",\"new_name\":{\"type\":\"string\"},\"dry_run\":{\"type\":\"boolean\"}},\"required\":[\"file\",\"line\",\"name\",\"new_name\"]}",
     tool_rename},
    {"build", "Build a program (the file has pub fn main) into basalt-out/; its diagnostics if it doesn't compile.",
     "{\"type\":\"object\",\"properties\":{" FILE_PROP ",\"release\":{\"type\":\"boolean\",\"description\":\"Optimize\"}},\"required\":[\"file\"]}", tool_build},
    {"run", "Build and run a program: its output (stdout and stderr together) and exit code; 30 s timeout. A panic prints 'panic: …' and a stack trace.",
     "{\"type\":\"object\",\"properties\":{" FILE_PROP ",\"release\":{\"type\":\"boolean\"},\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},"
     "\"description\":\"Arguments for the program\"}},\"required\":[\"file\"]}",
     tool_run},
    {"test", "Build and run the test blocks of a file: one line per test ('ok   NAME' / 'FAIL NAME  (file:line)' with the failed #expect and its values "
             "above it), a summary and the exit code.",
     "{\"type\":\"object\",\"properties\":{" FILE_PROP ",\"release\":{\"type\":\"boolean\"},\"filter\":{\"type\":[\"string\",\"array\"],\"items\":{\"type\":\"string\"},"
     "\"description\":\"Only tests whose name contains this (or any of these)\"}},\"required\":[\"file\"]}",
     tool_test},
    {"explain", "What an error code (S021, L004, P001, B002, C001…) means, with examples.",
     "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\"}},\"required\":[\"code\"]}", tool_explain},
    {"format", "Format a .bsl file in basalt's one format (whitespace only); check lists whether it would change instead of writing.",
     "{\"type\":\"object\",\"properties\":{" FILE_PROP ",\"check\":{\"type\":\"boolean\"}},\"required\":[\"file\"]}", tool_format},
    {"fix", "Apply the machine fixes the diagnostics carry (unused imports, unused locals, unused results) to the file's package; dry_run lists them.",
     "{\"type\":\"object\",\"properties\":{" FILE_PROP ",\"dry_run\":{\"type\":\"boolean\"}},\"required\":[\"file\"]}", tool_fix},
};

json::Value reply(const json::Value &id, json::Value result) { return json::Object{{"jsonrpc", "2.0"}, {"id", id}, {"result", std::move(result)}}; }

json::Value reply_error(const json::Value &id, int code, std::string message) {
    return json::Object{{"jsonrpc", "2.0"}, {"id", id}, {"error", json::Object{{"code", code}, {"message", std::move(message)}}}};
}

} // namespace

McpServer::McpServer(const Toolchain *tc, std::string cwd) : tc_(tc), cwd_(std::move(cwd)) {}

std::optional<json::Value> McpServer::handle(const json::Value &msg) {
    const json::Object *m = msg.getAsObject();
    if (!m) return reply_error(nullptr, -32700, "parse error");
    const json::Value *id = m->get("id");
    if (!id) return std::nullopt; // 通知（initialized、cancelled……）不回
    StringRef method = m->getString("method").value_or("");
    static const json::Object empty;
    const json::Object *params = m->getObject("params");
    if (!params) params = &empty;
    if (method == "initialize") {
        std::string version = params->getString("protocolVersion").value_or("2025-06-18").str();
        return reply(*id, json::Object{{"protocolVersion", version},
                                       {"capabilities", json::Object{{"tools", json::Object{{"listChanged", false}}}}},
                                       {"serverInfo", json::Object{{"name", "basalt"}, {"version", kVersion}}},
                                       {"instructions", "The basalt compiler as tools: check a .bsl file, see the types on a range of lines, find a "
                                                        "declaration and its uses by name and line, list a file's symbols, rename, build / run / test "
                                                        "programs, explain error codes, format and fix. Output is compact text with file:line:col."}});
    }
    if (method == "tools/list") {
        json::Array tools;
        for (const Tool &t : kTools) {
            llvm::Expected<json::Value> schema = json::parse(t.schema);
            if (!schema) {
                llvm::consumeError(schema.takeError());
                continue;
            }
            tools.push_back(json::Object{{"name", t.name}, {"description", t.description}, {"inputSchema", std::move(*schema)}});
        }
        return reply(*id, json::Object{{"tools", std::move(tools)}});
    }
    if (method == "tools/call") {
        StringRef name = params->getString("name").value_or("");
        const Tool *tool = nullptr;
        for (const Tool &t : kTools)
            if (name == t.name) tool = &t;
        if (!tool) return reply_error(*id, -32602, "unknown tool '" + name.str() + "'");
        const json::Object *args = params->getObject("arguments");
        Call c{tc_, cwd_, args ? *args : empty, {}};
        tool->run(c);
        if (c.dropped) c.out += "… " + std::to_string(c.dropped) + " more line(s) not shown: narrow the request (a smaller line range, one file)\n";
        while (!c.out.empty() && c.out.back() == '\n') c.out.pop_back();
        return reply(*id, json::Object{{"content", json::Array{json::Object{{"type", "text"}, {"text", c.out}}}}, {"isError", c.error}});
    }
    if (method == "ping") return reply(*id, json::Object{});
    return reply_error(*id, -32601, "method not found: " + method.str());
}

int run_mcp(const Toolchain *tc) {
    llvm::CrashRecoveryContext::Enable(); // 分析时编译器崩了只算那次分析失败（analyze）
    llvm::SmallString<256> cwd;
    fs::current_path(cwd);
    McpServer server(tc, std::string(cwd));
    std::string line;
    while (std::getline(std::cin, line)) { // 一行一条消息，直到输入关掉
        if (StringRef(line).trim().empty()) continue;
        llvm::Expected<json::Value> msg = json::parse(line);
        std::optional<json::Value> out;
        if (!msg) {
            llvm::consumeError(msg.takeError());
            out = reply_error(nullptr, -32700, "parse error");
        } else {
            out = server.handle(*msg);
        }
        if (!out) continue;
        std::string text;
        llvm::raw_string_ostream os(text);
        os << *out;
        std::fwrite(text.data(), 1, text.size(), stdout);
        std::fputc('\n', stdout);
        std::fflush(stdout);
    }
    return 0;
}

// ---------------------------------------------------------------- 测试

TEST("MCP：列出工具；check 一行一个诊断；按名字和行找声明、引用；types；symbols；rename 改文件；explain") {
    llvm::SmallString<256> dir;
    CHECK(!fs::createUniqueDirectory("basalt-mcp", dir));
    llvm::SmallString<256> file(dir);
    path::append(file, "app.bsl");
    const char *src = "const limit: u32 = 40;\n"
                      "fn twice(x: u32) u32 { return x * 2; }\n"
                      "pub fn main() void {\n"
                      "    const n = twice(limit);\n"
                      "    _ = twice(n);\n"
                      "    const bad: bool = 1;\n"
                      "    _ = bad;\n"
                      "}\n";
    CHECK(write_file_atomic(std::string(file), llvm::ArrayRef<char>(src, strlen(src))));
    McpServer s(nullptr, std::string(dir));
    int64_t next = 1;
    auto call = [&](StringRef tool, json::Object args) -> std::string {
        std::optional<json::Value> r = s.handle(json::Object{{"jsonrpc", "2.0"}, {"id", next++}, {"method", "tools/call"},
                                                             {"params", json::Object{{"name", tool}, {"arguments", std::move(args)}}}});
        const json::Object *res = r ? r->getAsObject()->getObject("result") : nullptr;
        if (!res) return "<no result>";
        return res->getArray("content")->front().getAsObject()->getString("text").value_or("").str();
    };
    std::optional<json::Value> list = s.handle(json::Object{{"jsonrpc", "2.0"}, {"id", 0}, {"method", "tools/list"}});
    std::string listed;
    llvm::raw_string_ostream os(listed);
    os << *list;
    CHECK(listed.find("\"name\":\"check\"") != std::string::npos && listed.find("\"name\":\"rename\"") != std::string::npos);
    std::string check = call("check", json::Object{{"file", "app.bsl"}});
    CHECK(check.find("app.bsl:6:23: error[S002]") != std::string::npos);
    CHECK(call("definition", json::Object{{"file", "app.bsl"}, {"line", 4}, {"name", "limit"}}).find("app.bsl:1:7: const limit: u32") != std::string::npos);
    std::string refs = call("references", json::Object{{"file", "app.bsl"}, {"line", 2}, {"name", "twice"}});
    CHECK(refs.find("app.bsl:4:15") != std::string::npos && refs.find("app.bsl:5:9") != std::string::npos);
    std::string types = call("types", json::Object{{"file", "app.bsl"}, {"line", 4}});
    CHECK(types.find("n: u32") != std::string::npos && types.find("fn twice") != std::string::npos);
    std::string syms = call("symbols", json::Object{{"file", "app.bsl"}});
    CHECK(syms.find("2: fn twice") != std::string::npos && syms.find("3: fn main") != std::string::npos);
    CHECK(call("rename", json::Object{{"file", "app.bsl"}, {"line", 2}, {"name", "twice"}, {"new_name", "double"}}).find("renamed 3 place(s)") != std::string::npos);
    auto buf = llvm::MemoryBuffer::getFile(file);
    CHECK(buf && (*buf)->getBuffer().contains("fn double(x: u32)") && (*buf)->getBuffer().contains("_ = double(n);"));
    CHECK(call("explain", json::Object{{"code", "S021"}}).find("exhaustive") != std::string::npos);
    CHECK(call("definition", json::Object{{"file", "app.bsl"}, {"line", 4}, {"name", "nope"}}).find("no 'nope' on line 4") != std::string::npos);
    fs::remove_directories(dir);
}

} // namespace bs::daemon
