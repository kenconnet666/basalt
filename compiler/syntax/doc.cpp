// 文档注释的解析（写法见 doc.h）：按行取出 /// 或 //! 后面的文字，分成概要、正文和块标签
#include "syntax/doc.h"
#include "syntax/ast.h"

#include "test.h"

#include <llvm/ADT/StringExtras.h>

namespace bs {

namespace {

// 一行注释去掉前缀（/// 或 //!）和它后面的一个空格以后的文字，和这一行在文件里的位置
struct DocLine {
    StringRef text;
    Span span;
};

bool ident_char(char c) { return llvm::isAlnum(c) || c == '_'; }

void trim_trailing_blank_lines(std::string &s) {
    while (!s.empty() && (s.back() == '\n' || s.back() == ' ')) s.pop_back();
}

// 去掉各行共同的缩进（例子的代码常整体缩进几格写）
void dedent(std::string &s) {
    size_t common = std::string::npos;
    for (StringRef l : llvm::split(s, '\n')) {
        if (l.trim().empty()) continue;
        common = std::min(common, l.size() - l.ltrim(" ").size());
    }
    if (common == 0 || common == std::string::npos) return;
    std::string out;
    for (StringRef l : llvm::split(s, '\n')) {
        if (!out.empty()) out += "\n";
        out += l.size() >= common ? l.drop_front(common).str() : l.ltrim(" ").str();
    }
    s = out;
}

DocComment parse(llvm::ArrayRef<DocLine> lines) {
    DocComment d;
    d.span = Span{lines.front().span.file, lines.front().span.begin, lines.back().span.end};
    std::vector<std::string> paragraphs(1);
    DocTag *cur = nullptr;
    bool fence = false; // ``` 围起来的代码块里
    for (const DocLine &l : lines) {
        StringRef t = l.text;
        StringRef trimmed = t.trim();
        if (trimmed.starts_with("```")) fence = !fence;
        bool tag = !fence && trimmed.size() > 1 && trimmed[0] == '@' && llvm::isAlpha(trimmed[1]) && !trimmed.starts_with("```");
        if (tag) {
            size_t n = 1;
            while (n < trimmed.size() && ident_char(trimmed[n])) n++;
            DocTag dt;
            dt.tag = trimmed.substr(1, n - 1).str();
            if (dt.tag == "returns") dt.tag = "return";
            dt.span = l.span;
            StringRef rest = trimmed.drop_front(n).ltrim();
            if (dt.tag == "param" || dt.tag == "error" || dt.tag == "see") {
                size_t k = 0;
                while (k < rest.size() && (ident_char(rest[k]) || rest[k] == '.')) k++;
                dt.name = rest.substr(0, k).str();
                rest = rest.drop_front(k).ltrim();
                if (rest.starts_with("-") || rest.starts_with(":") || rest.starts_with("\xe2\x80\x94")) // - : —
                    rest = rest.drop_front(rest.starts_with("\xe2\x80\x94") ? 3 : 1).ltrim();
            }
            dt.text = rest.str();
            d.tags.push_back(std::move(dt));
            cur = &d.tags.back();
            continue;
        }
        if (cur) { // 标签后面的行接在它的说明后面（@example 照原样留缩进）
            if (!cur->text.empty()) cur->text += "\n";
            cur->text += (cur->tag == "example" ? t : trimmed).str();
            continue;
        }
        if (trimmed.empty() && !fence) {
            if (!paragraphs.back().empty()) paragraphs.emplace_back();
            continue;
        }
        std::string &p = paragraphs.back();
        if (!p.empty()) p += "\n";
        p += (fence ? t : trimmed).str();
    }
    for (DocTag &t : d.tags) {
        trim_trailing_blank_lines(t.text);
        if (t.tag == "example") dedent(t.text);
    }
    if (paragraphs.back().empty()) paragraphs.pop_back();
    if (!paragraphs.empty()) d.summary = paragraphs.front();
    for (size_t i = 1; i < paragraphs.size(); i++) d.body += (i > 1 ? "\n\n" : "") + paragraphs[i];
    return d;
}

// 一行是不是这种注释（/// 但不是 ////；//!），是的话给出前缀后面的文字
std::optional<StringRef> doc_text(StringRef line, StringRef prefix) {
    StringRef t = line.ltrim();
    if (!t.starts_with(prefix)) return std::nullopt;
    if (prefix == "///" && t.starts_with("////")) return std::nullopt;
    t = t.drop_front(prefix.size());
    if (t.starts_with(" ")) t = t.drop_front();
    return t.rtrim("\r");
}

DocLine make_line(const SourceFile &f, u32 line, StringRef text) {
    u32 begin = f.line_starts[line - 1];
    return DocLine{text, Span{f.id, begin, begin + (u32)f.line_text(line).size()}};
}

} // namespace

const DocTag *DocComment::param(StringRef name) const {
    for (const DocTag &t : tags)
        if (t.tag == "param" && t.name == name) return &t;
    return nullptr;
}

const DocTag *DocComment::first(StringRef tag) const {
    for (const DocTag &t : tags)
        if (t.tag == tag) return &t;
    return nullptr;
}

std::string DocComment::markdown() const {
    std::string out = summary;
    auto section = [&](const std::string &s) {
        if (!out.empty()) out += "\n\n";
        out += s;
    };
    if (!body.empty()) section(body);
    auto list = [&](StringRef tag, StringRef title, StringRef prefix) {
        std::string s;
        for (const DocTag &t : tags)
            if (t.tag == tag) s += "\n- `" + prefix.str() + t.name + "`" + (t.text.empty() ? "" : " — " + t.text);
        if (!s.empty()) section("**" + title.str() + "**" + s);
    };
    list("param", "Parameters", "");
    if (const DocTag *r = first("return")) section("**Returns** " + r->text);
    list("error", "Errors", "error.");
    for (const DocTag &t : tags)
        if (t.tag == "example") section("**Example**\n```basalt\n" + t.text + "\n```");
    std::string see;
    for (const DocTag &t : tags)
        if (t.tag == "see") see += (see.empty() ? "" : ", ") + ("`" + t.name + "`") + (t.text.empty() ? "" : " " + t.text);
    if (!see.empty()) section("**See also** " + see);
    return out;
}

std::optional<DocComment> doc_before(const SourceFile &f, u32 decl_begin) {
    if (decl_begin > f.text.size()) return std::nullopt;
    u32 line = f.line_of(decl_begin);
    std::vector<DocLine> lines;
    for (u32 l = line; l > 1;) {
        l--;
        StringRef text = f.line_text(l);
        StringRef t = text.trim();
        if (auto d = doc_text(text, "///")) {
            lines.push_back(make_line(f, l, *d));
            continue;
        }
        if (lines.empty() && (t.empty() || t.starts_with("@"))) continue; // 声明前的空行、属性行
        if (!lines.empty() && t.starts_with("@")) continue; // 文档和声明之间的属性行
        break;
    }
    if (lines.empty()) return std::nullopt;
    std::reverse(lines.begin(), lines.end());
    return parse(lines);
}

std::string collapsed(StringRef s) {
    std::string out;
    bool space = false;
    for (char c : s) {
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            space = !out.empty();
            continue;
        }
        if (space) out += ' ';
        space = false;
        out += c;
    }
    return out;
}

std::string fn_signature(const SourceFile &src, const FnDecl *fd, std::vector<std::pair<u32, u32>> *params) {
    auto text = [&](u32 b, u32 e) { return collapsed(StringRef(src.text).slice(b, e)); };
    std::string s = std::string(fd->is_pub ? "pub " : "") + (fd->is_async ? "async " : "") + "fn " + fd->name.str() + "(";
    for (size_t i = 0; i < fd->params.size(); i++) {
        const Param &p = fd->params[i];
        if (i) s += ", ";
        u32 begin = (u32)s.size();
        const Node *last = p.value ? p.value : p.type;
        s += std::string(p.is_comptime ? "comptime " : "") + text(p.span.begin, last ? last->span.end : p.span.end);
        if (params) params->push_back({begin, (u32)s.size()});
    }
    s += ")";
    if (fd->ret) s += " " + text(fd->ret->span.begin, fd->ret->span.end);
    return s;
}

std::optional<DocComment> module_doc(const SourceFile &f) {
    std::vector<DocLine> lines;
    for (u32 l = 1; l <= f.line_starts.size(); l++) {
        auto d = doc_text(f.line_text(l), "//!");
        if (!d) break;
        lines.push_back(make_line(f, l, *d));
    }
    if (lines.empty()) return std::nullopt;
    return parse(lines);
}

// ---------------------------------------------------------------- 测试

TEST("文档注释：概要、正文、@param / @return / @error / @example / @see，代码块里的 @ 不算标签") {
    Sources s;
    const SourceFile &f = s.add("doc.bsl", "//! 几何。\n"
                                           "//! 第二行\n"
                                           "\n"
                                           "/// 算面积。\n"
                                           "///\n"
                                           "/// 详细的说明，\n"
                                           "/// 跨两行。\n"
                                           "/// ```\n"
                                           "/// @not_a_tag\n"
                                           "/// ```\n"
                                           "/// @param w - 宽度（像素）\n"
                                           "/// @param h: 高度\n"
                                           "///   接着上一行\n"
                                           "/// @returns 面积\n"
                                           "/// @error overflow 太大了\n"
                                           "/// @example\n"
                                           "///     const a = area(3, 4);\n"
                                           "/// @see Rect.area\n"
                                           "@inline(.always)\n"
                                           "pub fn area(w: u32, h: u32) !u32 { return w * h; }\n"
                                           "//// 不是文档\n"
                                           "fn plain() void {}\n");
    auto d = doc_before(f, (u32)f.text.find("pub fn"));
    CHECK(d.has_value());
    CHECK(d->summary == "算面积。");
    CHECK(d->body.find("跨两行") != std::string::npos && d->body.find("@not_a_tag") != std::string::npos);
    CHECK(d->tags.size() == 6);
    CHECK(d->param("w") && d->param("w")->text == "宽度（像素）");
    CHECK(d->param("h") && d->param("h")->text == "高度\n接着上一行");
    CHECK(d->first("return") && d->first("return")->text == "面积");
    CHECK(d->first("error")->name == "overflow" && d->first("example")->text == "const a = area(3, 4);");
    CHECK(d->first("see")->name == "Rect.area");
    CHECK(f.line_of(d->param("w")->span.begin) == 11);
    std::string md = d->markdown();
    CHECK(md.find("**Parameters**\n- `w` — 宽度（像素）") != std::string::npos && md.find("- `error.overflow` — 太大了") != std::string::npos);
    CHECK(!doc_before(f, (u32)f.text.find("fn plain")).has_value());
    auto m = module_doc(f);
    CHECK(m && m->summary == "几何。\n第二行");
}

} // namespace bs
