#include "syntax/source.h"

#include "test.h"

#include <llvm/ADT/StringExtras.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/JSON.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>

#include <algorithm>
#include <set>
#include <tuple>

namespace bs {

static void index_lines(SourceFile &f) {
    f.line_starts.clear();
    f.line_starts.push_back(0);
    for (u32 i = 0; i < f.text.size(); i++)
        if (f.text[i] == '\n') f.line_starts.push_back(i + 1);
}

u32 SourceFile::line_of(u32 offset) const {
    auto it = std::upper_bound(line_starts.begin(), line_starts.end(), offset);
    return (u32)(it - line_starts.begin());
}

u32 SourceFile::col_of(u32 offset) const {
    u32 start = line_starts[line_of(offset) - 1];
    u32 col = 1;
    for (u32 i = start; i < offset && i < text.size(); i++)
        if (((u8)text[i] & 0xC0) != 0x80) col++; // 只数每个码点的第一个字节
    return col;
}

StringRef SourceFile::line_text(u32 line) const {
    if (line == 0 || line > line_starts.size()) return {};
    u32 begin = line_starts[line - 1];
    u32 end = line < line_starts.size() ? line_starts[line] - 1 : (u32)text.size();
    if (end > begin && text[end - 1] == '\r') end--;
    return StringRef(text).slice(begin, end);
}

const SourceFile &Sources::add(std::string path, std::string text) {
    auto f = std::make_unique<SourceFile>();
    f->id = (u32)files_.size() + 1;
    f->path = std::move(path);
    f->text = std::move(text);
    index_lines(*f);
    files_.push_back(std::move(f));
    return *files_.back();
}

std::string canonical_path(StringRef p) {
    llvm::SmallString<256> s(p);
    llvm::sys::fs::make_absolute(s);
    llvm::sys::path::remove_dots(s, true);
    llvm::sys::path::native(s);
    std::string out(s);
#ifdef _WIN32
    for (char &c : out) c = (char)llvm::toLower(c); // Windows 的文件名不分大小写
#endif
    return out;
}

const SourceFile *Sources::load(const std::string &path, std::string *error) {
    if (overlay_) // 编辑器里打开的（LSP）：用还没存盘的内容
        if (auto it = overlay_->find(canonical_path(path)); it != overlay_->end()) return &add(path, it->second);
    auto buf = llvm::MemoryBuffer::getFile(path, /*IsText=*/false, /*RequiresNullTerminator=*/false);
    if (!buf) {
        if (error) *error = buf.getError().message();
        return nullptr;
    }
    return &add(path, (*buf)->getBuffer().str());
}

Diag &Diags::error(StringRef code, Span span, const llvm::Twine &message) {
    errors_++;
    list_.push_back({Severity::error, code.str(), span, message.str(), {}, {}});
    return list_.back();
}

Diag &Diags::warning(StringRef code, Span span, const llvm::Twine &message) {
    warnings_++;
    list_.push_back({Severity::warning, code.str(), span, message.str(), {}, {}});
    return list_.back();
}

void Diags::note_since(size_t first, Span span, const llvm::Twine &message) {
    std::string m = message.str();
    for (size_t i = first; i < list_.size(); i++) list_[i].notes.push_back({Severity::note, "", span, m, {}, {}});
}

void Diags::retarget(size_t first, Span within, Span at, const std::string &prefix) {
    for (size_t i = first; i < list_.size(); i++) {
        Diag &d = list_[i];
        if (d.span.file != within.file || d.span.begin < within.begin || d.span.end > within.end) continue;
        d.span = at;
        d.message = prefix + d.message;
    }
}

void Diags::truncate(size_t n) {
    if (n >= list_.size()) return;
    list_.resize(n);
    errors_ = warnings_ = 0;
    for (const Diag &d : list_) {
        if (d.severity == Severity::error) errors_++;
        if (d.severity == Severity::warning) warnings_++;
    }
}

void Diags::drop_since(size_t first, Span within) {
    if (first >= list_.size()) return;
    std::vector<Diag> kept;
    errors_ = warnings_ = 0;
    for (size_t i = 0; i < list_.size(); i++) {
        Diag &d = list_[i];
        bool inside = d.span.file == within.file && d.span.begin >= within.begin && d.span.end <= within.end;
        if (i >= first && inside) continue;
        if (d.severity == Severity::error) errors_++;
        if (d.severity == Severity::warning) warnings_++;
        kept.push_back(std::move(d));
    }
    list_ = std::move(kept);
}

void Diags::dedupe(size_t first) {
    if (first >= list_.size()) return;
    std::set<std::tuple<int, std::string, u32, u32, u32, std::string>> seen;
    std::vector<Diag> kept(std::make_move_iterator(list_.begin()), std::make_move_iterator(list_.begin() + (std::ptrdiff_t)first));
    for (size_t i = first; i < list_.size(); i++) {
        Diag &d = list_[i];
        if (!seen.insert({(int)d.severity, d.code, d.span.file, d.span.begin, d.span.end, d.message}).second) continue;
        kept.push_back(std::move(d));
    }
    list_ = std::move(kept);
    errors_ = warnings_ = 0;
    for (const Diag &d : list_) {
        if (d.severity == Severity::error) errors_++;
        if (d.severity == Severity::warning) warnings_++;
    }
}

void Diags::adjust(llvm::function_ref<Action(const Diag &)> f) {
    std::vector<Diag> kept;
    errors_ = warnings_ = 0;
    for (Diag &d : list_) {
        Action a = d.severity == Severity::note ? Keep : f(d);
        if (a == Drop) continue;
        if (a == ToError) d.severity = Severity::error;
        if (d.severity == Severity::error) errors_++;
        if (d.severity == Severity::warning) warnings_++;
        kept.push_back(std::move(d));
    }
    list_ = std::move(kept);
}

Diag &Diags::hint(StringRef code, Span span, const llvm::Twine &message) {
    list_.push_back({Severity::hint, code.str(), span, message.str(), {}, {}});
    return list_.back();
}

void Diags::note(Span span, const llvm::Twine &message) {
    if (list_.empty()) return;
    list_.back().notes.push_back({Severity::note, "", span, message.str(), {}, {}});
}

namespace {

DiagFormat current_format = DiagFormat::text;

const char *severity_name(Severity s) {
    return s == Severity::error ? "error" : s == Severity::warning ? "warning" : s == Severity::hint ? "hint" : "note";
}

bool hints_on = false;

// llvm::json 只收合法的 UTF-8（源码里坏掉的字节可能被引进说明里）
std::string utf8(StringRef s) { return llvm::json::isUTF8(s) ? s.str() : llvm::json::fixUTF8(s); }

// 位置：file、line、col、end_line、end_col（从 1 数，列按码点、同文字的；end 是结尾的后一列，同 LSP）；不带位置的 file 是 null
void json_span(llvm::json::OStream &j, const Sources &src, Span sp) {
    if (sp.file == 0) {
        j.attribute("file", nullptr);
        return;
    }
    const SourceFile &f = src.get(sp.file);
    u32 end = std::max(sp.end, sp.begin);
    j.attribute("file", utf8(f.path));
    j.attribute("line", f.line_of(sp.begin));
    j.attribute("col", f.col_of(sp.begin));
    j.attribute("end_line", f.line_of(end));
    j.attribute("end_col", f.col_of(end));
}

// 一条诊断：severity、code（有的话）、位置（有的话）、message，再是 notes（同样的样子）和 fixes（title、edits：位置和换上的 text）
void json_diag(llvm::json::OStream &j, const Sources &src, const Diag &d) {
    j.object([&] {
        j.attribute("severity", severity_name(d.severity));
        if (!d.code.empty()) j.attribute("code", d.code);
        json_span(j, src, d.span);
        j.attribute("message", utf8(d.message));
        if (!d.notes.empty())
            j.attributeArray("notes", [&] {
                for (const Diag &n : d.notes) json_diag(j, src, n);
            });
        if (!d.fixes.empty())
            j.attributeArray("fixes", [&] {
                for (const Fix &fx : d.fixes)
                    j.object([&] {
                        j.attribute("title", utf8(fx.title));
                        j.attributeArray("edits", [&] {
                            for (const auto &[sp, text] : fx.edits)
                                j.object([&] {
                                    json_span(j, src, sp);
                                    j.attribute("text", utf8(text));
                                });
                        });
                    });
            });
    });
}

} // namespace

void set_diag_format(DiagFormat f) { current_format = f; }
void set_show_hints(bool on) { hints_on = on; }
bool show_hints() { return hints_on; }
DiagFormat diag_format() { return current_format; }

Report::~Report() {
    StringRef m = StringRef(buf_.str()).rtrim('\n');
    if (current_format == DiagFormat::text) {
        os_ << severity_name(severity_) << ": " << m << "\n";
        return;
    }
    llvm::json::OStream j(os_);
    j.object([&] {
        j.attribute("severity", severity_name(severity_));
        j.attribute("file", nullptr);
        j.attribute("message", utf8(m));
    });
    os_ << "\n";
}

void Diags::render_one(llvm::raw_ostream &os, const Diag &d, bool is_note) const {
    if (current_format == DiagFormat::json && !is_note) { // 附注在它那条里面
        {
            llvm::json::OStream j(os);
            json_diag(j, sources_, d);
        }
        os << "\n";
        return;
    }
    const char *sev = severity_name(d.severity);
    std::string indent = is_note ? "  " : "";
    if (d.span.file == 0) {
        os << indent << sev;
        if (!d.code.empty()) os << "[" << d.code << "]";
        os << ": " << d.message << "\n";
        return;
    }
    const SourceFile &f = sources_.get(d.span.file);
    u32 line = f.line_of(d.span.begin), col = f.col_of(d.span.begin);
    os << indent << f.path << ":" << line << ":" << col << ": " << sev;
    if (!d.code.empty()) os << "[" << d.code << "]";
    os << ": " << d.message << "\n";
    StringRef text = f.line_text(line);
    os << indent << "    " << text << "\n" << indent << "    ";
    // ^ 对齐到列（按码点数空格；制表符保留），长度按这一行里的部分
    u32 line_begin = f.line_starts[line - 1];
    for (u32 i = line_begin; i < d.span.begin && i < f.text.size(); i++)
        if (((u8)f.text[i] & 0xC0) != 0x80) os << (f.text[i] == '\t' ? '\t' : ' ');
    u32 end = std::min<u32>(std::max(d.span.end, d.span.begin + 1), line_begin + (u32)text.size());
    u32 width = 0;
    for (u32 i = d.span.begin; i < end; i++)
        if (((u8)f.text[i] & 0xC0) != 0x80) width++;
    os << std::string(std::max<u32>(width, 1), '^') << "\n";
    for (const Diag &n : d.notes) render_one(os, n, true);
}

void Diags::render(llvm::raw_ostream &os) const {
    for (const Diag &d : list_)
        if (d.severity != Severity::hint || hints_on) render_one(os, d);
}

TEST("源文件：行列按码点数，诊断带源码行和 ^") {
    Sources s;
    const SourceFile &f = s.add("t.bsl", "const a = 1;\nconst 中文 = 2;\n");
    CHECK(f.line_of(0) == 1);
    CHECK(f.line_of(13) == 2);
    CHECK_EQ(f.col_of(19), 7u); // "中" 是第 7 列
    CHECK_EQ(f.col_of(22), 8u); // "文" 是第 8 列
    CHECK(f.line_text(2) == "const 中文 = 2;");
    Diags d(s);
    d.error("S001", {f.id, 6, 7}, "unknown name 'a'");
    std::string out;
    llvm::raw_string_ostream os(out);
    d.render(os);
    CHECK(out == "t.bsl:1:7: error[S001]: unknown name 'a'\n    const a = 1;\n          ^\n");
}

TEST("诊断按 json 一条一行：位置、编号、附注、改法；不带位置的也是") {
    Sources s;
    const SourceFile &f = s.add("t.bsl", "const a = 1;\n");
    Diags d(s);
    d.warning("S101", {f.id, 6, 7}, "unused 'a'").fixes.push_back({"rename to '_a'", {{Span{f.id, 6, 7}, "_a"}}});
    d.note({f.id, 0, 5}, "declared here");
    std::string out;
    llvm::raw_string_ostream os(out);
    set_diag_format(DiagFormat::json);
    d.render(os);
    report(os) << "linking failed:\n" << "lld: undefined symbol: f\n";
    set_diag_format(DiagFormat::text);
    report(os, Severity::warning) << "plain";
    CHECK_EQ(out, std::string(R"({"severity":"warning","code":"S101","file":"t.bsl","line":1,"col":7,"end_line":1,"end_col":8,)"
                              R"("message":"unused 'a'","notes":[{"severity":"note","file":"t.bsl","line":1,"col":1,"end_line":1,)"
                              R"("end_col":6,"message":"declared here"}],"fixes":[{"title":"rename to '_a'","edits":[{"file":"t.bsl",)"
                              R"("line":1,"col":7,"end_line":1,"end_col":8,"text":"_a"}]}]})"
                              "\n"
                              R"({"severity":"error","file":null,"message":"linking failed:\nlld: undefined symbol: f"})"
                              "\n"
                              "warning: plain\n"));
}

} // namespace bs
