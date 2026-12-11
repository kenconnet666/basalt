// basalt doc [路径] [--out=目录]（syntax.md 第 1.2 节）：把入口所在的包里各模块 pub 的声明和它们的文档注释生成 Markdown。
// 一个模块一个文件（文件名是模块的名字：app.geo.md），再加一个 index.md 列出各模块和它的概要（//! 的第一段）。
// 写了什么：模块的说明；pub 的函数（源码里的签名 + 文档）；pub 的类型（文档、字段 / 成员 / 变体和它们的文档、pub 的方法）；
// pub 的常量、全局变量；类型构造器。不等检查通过（语法树有了就能出，有错的地方照样列）。
// 自己定的：出 Markdown 不出 HTML——编辑器、代码托管、文档站都能直接看，要 HTML 时交给现成的 Markdown 工具。
#include "build/driver.h"
#include "cinterop/cinterop.h"
#include "syntax/doc.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/raw_ostream.h>

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;
using llvm::dyn_cast;
using llvm::dyn_cast_or_null;
using llvm::isa_and_nonnull;

namespace {

// 文档接在后面（没有的不接）
void append_doc(std::string &out, const std::optional<DocComment> &d) {
    if (!d) return;
    std::string md = d->markdown();
    if (!md.empty()) out += md + "\n\n";
}

// 一行的说明：文档的概要和正文压成一行（字段、成员的列表里用）
std::string one_line(const std::optional<DocComment> &d) {
    if (!d) return "";
    std::string s = d->summary + (d->body.empty() ? "" : " " + d->body);
    for (char &c : s)
        if (c == '\n') c = ' ';
    return s;
}

std::string code(const std::string &s) { return "```basalt\n" + s + "\n```\n\n"; }

// 声明的源码（到 = 前面）：pub const max_len: usize
std::string var_head(const SourceFile &src, const VarDecl *v) {
    std::string s = std::string(v->is_pub ? "pub " : "") + (v->is_const ? "const " : "var ") + v->name.str();
    if (v->is_ctor) {
        s += "(";
        for (size_t i = 0; i < v->params.size(); i++) {
            const Param &p = v->params[i];
            s += (i ? ", " : "") + collapsed(StringRef(src.text).slice(p.span.begin, p.type ? p.type->span.end : p.span.end));
        }
        s += ")";
    }
    if (v->type) s += ": " + collapsed(StringRef(src.text).slice(v->type->span.begin, v->type->span.end));
    return s;
}

void document_container(std::string &out, const SourceFile &src, const VarDecl *v, const ContainerTypeExpr *c) {
    const char *what = c->ckind == ContainerKind::struct_ ? "Fields" : c->ckind == ContainerKind::enum_ ? "Members" : "Variants";
    if (!c->fields.empty()) {
        out += std::string("**") + what + "**\n\n";
        for (const FieldDecl &f : c->fields) {
            const Node *last = f.value ? f.value : f.type;
            std::string text = collapsed(StringRef(src.text).slice(f.span.begin, last ? last->span.end : f.span.end));
            std::string doc = one_line(doc_before(src, f.span.begin));
            out += "- `" + text + "`" + (doc.empty() ? "" : " — " + doc) + "\n";
        }
        out += "\n";
    }
    for (const Node *d : c->decls) { // pub 的方法和常量
        if (auto *fd = dyn_cast<FnDecl>(d); fd && fd->is_pub && !fd->is_test) {
            out += "### " + v->name.str() + "." + fd->name.str() + "\n\n" + code(fn_signature(src, fd));
            append_doc(out, doc_before(src, fd->span.begin));
        } else if (auto *cv = dyn_cast<VarDecl>(d); cv && cv->is_pub) {
            out += "### " + v->name.str() + "." + cv->name.str() + "\n\n" + code(var_head(src, cv));
            append_doc(out, doc_before(src, cv->span.begin));
        }
    }
}

// 一个模块的 Markdown
std::string module_markdown(const ModuleUnit &u) {
    const SourceFile &src = *u.ast.src;
    std::string out = "# " + u.prefix + "\n\n";
    append_doc(out, module_doc(src));
    for (const Node *d : u.ast.decls) {
        if (auto *fd = dyn_cast<FnDecl>(d)) {
            if (!fd->is_pub || fd->is_test) continue;
            out += "## fn " + fd->name.str() + "\n\n" + code(fn_signature(src, fd));
            append_doc(out, doc_before(src, fd->span.begin));
        } else if (auto *v = dyn_cast<VarDecl>(d)) {
            if (!v->is_pub || v->is_test || v->name.empty()) continue;
            auto *c = dyn_cast_or_null<ContainerTypeExpr>(v->value);
            const char *kind = c ? c->kind_name() : isa_and_nonnull<InterfaceExpr>(v->value) ? "interface" : v->is_const ? "const" : "var";
            out += std::string("## ") + kind + " " + v->name.str() + "\n\n" + code(var_head(src, v));
            append_doc(out, doc_before(src, v->span.begin));
            if (c) document_container(out, src, v, c);
            if (auto *i = dyn_cast_or_null<InterfaceExpr>(v->value)) {
                for (const FnDecl *m : i->methods) {
                    out += "### " + v->name.str() + "." + m->name.str() + "\n\n" + code(fn_signature(src, m));
                    append_doc(out, doc_before(src, m->span.begin));
                }
            }
        }
    }
    while (out.size() > 1 && out[out.size() - 1] == '\n' && out[out.size() - 2] == '\n') out.pop_back();
    return out;
}

} // namespace

int doc_paths(const Toolchain *tc, const std::string &input, const std::string &out_dir, llvm::raw_ostream &out) {
    if (std::error_code ec = fs::create_directories(out_dir)) {
        out << "error: can't create " << out_dir << ": " << ec.message() << "\n";
        return 1;
    }
    Frontend fe;
    fe.tc = tc;
    fe.tests = true; // 按测试构建读：路径能是包的目录，根包的文件都读进来（不只是入口 import 到的）
    std::string diag;
    llvm::raw_string_ostream sink(diag);
    if (!fe.load(input, sink)) {
        out << diag;
        return 1;
    }
    std::string index = "# " + (fe.packages.empty() ? input : fe.packages[0].name) + "\n\n";
    unsigned n = 0;
    for (size_t i = 0; i < fe.units.size(); i++) {
        const ModuleUnit &u = fe.units[i];
        if (!u.ast.src || (i < fe.unit_package.size() && fe.unit_package[i] != 0)) continue; // 只写根包（依赖、std 各有各的；std 自己的文档是 basalt doc std）
        llvm::SmallString<256> file(out_dir);
        path::append(file, u.prefix + ".md");
        std::string md = module_markdown(u) + "\n";
        if (!write_file_atomic(std::string(file), llvm::ArrayRef<char>(md.data(), md.size()))) {
            out << "error: can't write " << file << "\n";
            return 1;
        }
        std::optional<DocComment> m = module_doc(*u.ast.src);
        index += "- [" + u.prefix + "](" + u.prefix + ".md)" + (m && !m->summary.empty() ? " — " + one_line(m) : "") + "\n";
        n++;
    }
    llvm::SmallString<256> idx(out_dir);
    path::append(idx, "index.md");
    if (!write_file_atomic(std::string(idx), llvm::ArrayRef<char>(index.data(), index.size()))) {
        out << "error: can't write " << idx << "\n";
        return 1;
    }
    out << "wrote " << n << " module" << (n == 1 ? "" : "s") << " to " << out_dir << "\n";
    return 0;
}

// ---------------------------------------------------------------- 测试

TEST("basalt doc：模块说明、pub 的函数（签名和 @param）、类型的字段和方法，不 pub 的不写") {
    llvm::SmallString<256> dir;
    CHECK(!fs::createUniqueDirectory("basalt-doc", dir));
    llvm::SmallString<256> file(dir);
    path::append(file, "geo.bsl");
    const char *src = "//! 平面几何。\n"
                      "\n"
                      "/// 二维的点\n"
                      "pub const Vec2 = struct {\n"
                      "    /// 横坐标\n"
                      "    x: f32,\n"
                      "    y: f32 = 0,\n"
                      "\n"
                      "    /// 长度的平方\n"
                      "    /// @return x² + y²\n"
                      "    pub fn len2(self: Vec2) f32 {\n"
                      "        return self.x * self.x + self.y * self.y;\n"
                      "    }\n"
                      "};\n"
                      "\n"
                      "/// 两点的距离的平方\n"
                      "/// @param a 一个点\n"
                      "/// @param b 另一个点\n"
                      "pub fn dist2(a: Vec2, b: Vec2) f32 {\n"
                      "    const d = Vec2{ .x = a.x - b.x, .y = a.y - b.y };\n"
                      "    return d.len2();\n"
                      "}\n"
                      "\n"
                      "fn hidden() void {}\n";
    CHECK(write_file_atomic(std::string(file), llvm::ArrayRef<char>(src, strlen(src))));
    llvm::SmallString<256> out(dir);
    path::append(out, "doc");
    std::string log;
    llvm::raw_string_ostream os(log);
    CHECK(doc_paths(nullptr, std::string(file), std::string(out), os) == 0);
    llvm::SmallString<256> md(out);
    path::append(md, "geo.md");
    auto buf = llvm::MemoryBuffer::getFile(md);
    CHECK(bool(buf));
    if (buf) {
        StringRef t = (*buf)->getBuffer();
        CHECK(t.starts_with("# geo\n\n平面几何。"));
        CHECK(t.contains("## struct Vec2\n\n```basalt\npub const Vec2\n```\n\n二维的点"));
        CHECK(t.contains("- `x: f32` — 横坐标") && t.contains("- `y: f32 = 0`"));
        CHECK(t.contains("### Vec2.len2\n\n```basalt\npub fn len2(self: Vec2) f32\n```\n\n长度的平方\n\n**Returns** x² + y²"));
        CHECK(t.contains("## fn dist2") && t.contains("- `a` — 一个点"));
        CHECK(!t.contains("hidden"));
    }
    fs::remove_directories(dir);
}

} // namespace bs
