// 文档注释的解析（写法见 doc.h）：贴在声明上面的一段注释（一串 //，或者 //* … *// 的块，去掉共同的缩进），
// 分成概要、正文和块标签
#include "syntax/doc.h"
#include "syntax/ast.h"
#include "syntax/token.h"

#include "test.h"

#include <llvm/ADT/StringExtras.h>

namespace bs {

namespace {

// 文档的一行：去掉 // 和它后面的一个空格（块里的去掉共同的缩进）以后的文字，和这一行在文件里的位置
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

// 认识的标签（@returns 当 @return）；不认识的给空
StringRef known_tag(StringRef w) {
    if (w == "returns") return "return";
    for (StringRef k : {"param", "return", "error", "example", "see", "deprecated"})
        if (w == k) return k;
    return {};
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
        // 行首的 @词：认识的是标签，像拼错了的标签也当标签（检查器报 S108）；别的是正文（说的是 @derive 这样的属性）
        size_t n = 1;
        bool at_word = !fence && trimmed.size() > 1 && trimmed[0] == '@' && llvm::isAlpha(trimmed[1]);
        while (at_word && n < trimmed.size() && ident_char(trimmed[n])) n++;
        StringRef word = at_word ? trimmed.substr(1, n - 1) : StringRef();
        StringRef known = known_tag(word);
        if (at_word && (!known.empty() || !suggest_doc_tag(word).empty())) {
            DocTag dt;
            dt.tag = (known.empty() ? word : known).str();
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

// 整行是一个 // 注释（不是块注释开头的 //* 那一行）时给出 // 后面的文字（去掉一个空格）
std::optional<StringRef> line_comment(StringRef line) {
    StringRef t = line.trim(" \t\r");
    if (!t.starts_with("//") || t == "//*") return std::nullopt;
    t = t.drop_front(2);
    if (t.starts_with(" ")) t = t.drop_front();
    return t;
}

DocLine make_line(const SourceFile &f, u32 line, StringRef text) {
    u32 begin = f.line_starts[line - 1];
    return DocLine{text, Span{f.id, begin, begin + (u32)f.line_text(line).size()}};
}

// 块注释（open、close 是 //* 和 *// 那两行的行号）的正文：去掉共同的缩进，开头结尾的空行不要
std::vector<DocLine> block_lines(const SourceFile &f, u32 open, u32 close) {
    size_t common = std::string::npos;
    for (u32 l = open + 1; l < close; l++) {
        StringRef t = f.line_text(l).rtrim(" \t\r");
        if (!t.trim().empty()) common = std::min(common, t.size() - t.ltrim(" ").size());
    }
    std::vector<DocLine> lines;
    for (u32 l = open + 1; l < close; l++) {
        StringRef t = f.line_text(l).rtrim(" \t\r");
        lines.push_back(make_line(f, l, common != std::string::npos && t.size() >= common ? t.drop_front(common) : t.ltrim(" ")));
    }
    while (!lines.empty() && lines.front().text.trim().empty()) lines.erase(lines.begin());
    while (!lines.empty() && lines.back().text.trim().empty()) lines.pop_back();
    return lines;
}

// 以第 close 行（*//）结尾的块从哪一行开始（嵌套的配对）
std::optional<u32> block_open(const SourceFile &f, u32 close) {
    unsigned depth = 0;
    for (u32 l = close; l >= 1; l--) {
        BlockMark m = block_mark(f.text, f.line_starts[l - 1]);
        if (m == BlockMark::close) depth++;
        else if (m == BlockMark::open && --depth == 0) return l;
    }
    return std::nullopt;
}

// 第 line 行（不含）往上紧挨着的一段注释：整行的 // 和 //* … *// 的块，连着的（中间没有空行和代码）
// 都算；范围连着块的两行记号。没有是 nullopt
std::optional<DocComment> group_above(const SourceFile &f, u32 line) {
    std::vector<std::vector<DocLine>> parts; // 从下往上
    u32 top = line;
    for (u32 l = line - 1; l >= 1;) {
        if (block_mark(f.text, f.line_starts[l - 1]) == BlockMark::close) {
            std::optional<u32> open = block_open(f, l);
            if (!open) break;
            parts.push_back(block_lines(f, *open, l));
            top = *open, l = *open - 1;
        } else if (std::optional<StringRef> t = line_comment(f.line_text(l))) {
            parts.push_back({make_line(f, l, *t)});
            top = l--;
        } else {
            break;
        }
    }
    std::vector<DocLine> lines;
    for (auto p = parts.rbegin(); p != parts.rend(); ++p) lines.insert(lines.end(), p->begin(), p->end());
    if (lines.empty()) return std::nullopt;
    DocComment d = parse(lines);
    d.span = Span{f.id, f.line_starts[top - 1], f.line_starts[line - 2] + (u32)f.line_text(line - 1).size()};
    return d;
}

} // namespace

StringRef suggest_doc_tag(StringRef word) {
    if (word.empty() || !known_tag(word).empty()) return {};
    static constexpr std::pair<StringRef, StringRef> kAliases[] = { // 别的语言的写法
        {"arg", "param"},   {"argument", "param"}, {"parameter", "param"}, {"throws", "error"},
        {"throw", "error"}, {"raises", "error"},   {"exception", "error"}, {"examples", "example"},
        {"seealso", "see"}, {"result", "return"},
    };
    std::string lower = word.lower();
    for (auto [a, k] : kAliases)
        if (lower == a) return k;
    for (StringRef k : {"param", "return", "error", "example", "see"}) // 编辑距离：短的差 1 个字，长的差 2 个
        if (StringRef(lower).edit_distance(k, true, 2) <= (k.size() >= 6 ? 2u : 1u)) return k;
    return {};
}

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
    while (line > 1 && f.line_text(line - 1).trim().starts_with("@")) line--; // 文档和声明之间的属性行
    return group_above(f, line);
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
    // 第一行代码之前的几段注释（中间隔着空行）取最后一段；它紧贴着一个声明（不是 import）时是那个声明的文档，
    // 取它前面那一段。last / before 是最后两段的最后一行；块和 // 连着的是同一段
    u32 n = (u32)f.line_starts.size(), l = 1, last = 0, before = 0;
    auto segment = [&](u32 begin, u32 end) {
        if (!last || begin != last + 1) before = last;
        last = end;
    };
    while (l <= n) {
        StringRef t = f.line_text(l).trim(" \t\r");
        u32 begin = l;
        if (t.empty()) {
            l++;
        } else if (block_mark(f.text, f.line_starts[l - 1]) == BlockMark::open) {
            std::optional<u32> end = block_comment_end(f.text, f.line_starts[l - 1]);
            if (!end) return std::nullopt;
            segment(begin, f.line_of(*end - 1));
            l = last + 1;
        } else if (line_comment(f.line_text(l))) {
            while (l <= n && line_comment(f.line_text(l))) l++;
            segment(begin, l - 1);
        } else {
            break; // 第一行代码
        }
    }
    if (last && l <= n && l == last + 1) { // 最后一段紧贴着代码：不是 import 就是那个声明的
        StringRef code = f.line_text(l).trim();
        if (!code.starts_with("import ") && !code.starts_with("pub import ") && !code.starts_with("auto import ")) last = before;
    }
    if (!last) return std::nullopt;
    return group_above(f, last + 1);
}

// ---------------------------------------------------------------- 转储

namespace {

std::string sp(u32 b, u32 e) { return std::to_string(b) + "-" + std::to_string(e); }

void dump_doc(std::string &out, const std::optional<DocComment> &d) {
    if (!d) {
        out += "  none\n";
        return;
    }
    out += "  span " + sp(d->span.begin, d->span.end) + "\n";
    out += "  summary " + dump_quote(d->summary) + "\n";
    out += "  body " + dump_quote(d->body) + "\n";
    for (const DocTag &t : d->tags)
        out += "  tag " + dump_quote(t.tag) + " " + dump_quote(t.name) + " " + dump_quote(t.text) + " " + sp(t.span.begin, t.span.end) + "\n";
    out += "  markdown " + dump_quote(d->markdown()) + "\n";
}

} // namespace

std::string dump_docs(const SourceFile &f, const Module &m) {
    std::string out = "module\n";
    dump_doc(out, module_doc(f));
    auto field_docs = [&](llvm::ArrayRef<FieldDecl> fs) {
        for (const FieldDecl &fd : fs) {
            out += "field " + dump_quote(fd.name) + " " + std::to_string(fd.span.begin) + "\n";
            dump_doc(out, doc_before(f, fd.span.begin));
        }
    };
    for (const Node *d : m.decls)
        walk(d, [&](const Node *n) {
            if (auto *fd = llvm::dyn_cast<FnDecl>(n)) {
                out += "fn " + dump_quote(fd->name) + " " + std::to_string(n->span.begin) + "\n";
                dump_doc(out, doc_before(f, n->span.begin));
                std::vector<std::pair<u32, u32>> ps;
                out += "  signature " + dump_quote(fn_signature(f, fd, &ps));
                for (auto [b, e] : ps) out += " " + sp(b, e);
                out += "\n";
            } else if (auto *vd = llvm::dyn_cast<VarDecl>(n)) {
                out += "var " + dump_quote(vd->name) + " " + std::to_string(n->span.begin) + "\n";
                dump_doc(out, doc_before(f, n->span.begin));
            } else if (auto *c = llvm::dyn_cast<ContainerTypeExpr>(n)) {
                field_docs(c->fields);
            } else if (auto *i = llvm::dyn_cast<InterfaceExpr>(n)) {
                field_docs(i->assoc);
            }
        });
    return out;
}

// ---------------------------------------------------------------- 测试

TEST("文档注释：贴在声明上面的 // 或 //* … *// 就是文档（中间隔着属性行），隔空行的不是；模块说明是第一行代码之前最后一段没贴着声明的") {
    Sources s;
    const SourceFile &f = s.add("doc.bsl", "// 版权说明\n"
                                           "\n"
                                           "//*\n"
                                           "几何。\n"
                                           "第二行\n"
                                           "*//\n"
                                           "\n"
                                           "import std.core.io;\n"
                                           "\n"
                                           "// 算面积。\n"
                                           "//\n"
                                           "// 详细的说明，\n"
                                           "// 跨两行。\n"
                                           "// ```\n"
                                           "// @not_a_tag\n"
                                           "// ```\n"
                                           "// @param w - 宽度（像素）\n"
                                           "// @param h: 高度\n"
                                           "//   接着上一行\n"
                                           "// @returns 面积\n"
                                           "// @error overflow 太大了\n"
                                           "// @example\n"
                                           "//     const a = area(3, 4);\n"
                                           "// @see Rect.area\n"
                                           "@inline(.always)\n"
                                           "pub fn area(w: u32, h: u32) !u32 { return w * h; }\n"
                                           "    //*\n"
                                           "    算周长。\n"
                                           "      @param w 宽\n"
                                           "      //*\n"
                                           "      嵌套的块\n"
                                           "      *//\n"
                                           "    *//\n"
                                           "fn perimeter(w: u32) u32 { return w * 4; }\n"
                                           "// 隔了空行，不是文档\n"
                                           "\n"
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
    CHECK(f.line_of(d->param("w")->span.begin) == 17); // S108 报在标签那一行
    std::string md = d->markdown();
    CHECK(md.find("**Parameters**\n- `w` — 宽度（像素）") != std::string::npos && md.find("- `error.overflow` — 太大了") != std::string::npos);
    auto p = doc_before(f, (u32)f.text.find("fn perimeter"));
    CHECK(p && p->summary == "算周长。" && p->param("w") && p->param("w")->text.find("宽") == 0);
    CHECK(p && StringRef(f.text).slice(p->span.begin, p->span.end).trim().starts_with("//*"));
    CHECK(!doc_before(f, (u32)f.text.find("fn plain")).has_value());
    auto m = module_doc(f);
    CHECK(m && m->summary == "几何。\n第二行");
    Sources s2; // 文件开头的注释紧贴着声明：是那个声明的，没有模块说明
    const SourceFile &g = s2.add("g.bsl", "// 只是 f 的\npub fn f() void {}\n");
    CHECK(!module_doc(g) && doc_before(g, (u32)g.text.find("pub fn")));
}

TEST("文档注释：行首的 @词 只有认识的和像拼错了的算标签；块和 // 连着的是同一段") {
    Sources s;
    const SourceFile &f = s.add("t.bsl", "// 版权\n"
                                         "//*\n"
                                         "模块说明\n"
                                         "*//\n"
                                         "\n"
                                         "//*\n"
                                         "读文件。\n"
                                         "@param path 路径\n"
                                         "*//\n"
                                         "// @derive 的说明，是正文\n"
                                         "// @parm n 拼错了\n"
                                         "// @Throws 别的语言的写法\n"
                                         "fn load(path: []const u8, n: u32) void {}\n");
    auto d = doc_before(f, (u32)f.text.find("fn load"));
    CHECK(d && d->summary == "读文件。" && d->param("path"));
    CHECK(d && d->tags.size() == 3 && d->tags[1].tag == "parm" && d->tags[2].tag == "Throws");
    CHECK(d && d->param("path")->text.find("@derive") != std::string::npos); // 接在上一个标签的说明后面
    CHECK(d && StringRef(f.text).slice(d->span.begin, d->span.end).starts_with("//*\n读文件"));
    CHECK(suggest_doc_tag("parm") == "param" && suggest_doc_tag("Throws") == "error" && suggest_doc_tag("retrun") == "return");
    CHECK(suggest_doc_tag("derive").empty() && suggest_doc_tag("todo").empty() && suggest_doc_tag("param").empty());
    auto m = module_doc(f); // 版权和块连着，是同一段
    CHECK(m && m->summary == "版权\n模块说明");
}
} // namespace bs
