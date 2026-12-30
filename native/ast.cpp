// clang 的语法树写成紧凑的一段字节，给 basalt translate-c 读（selfhost/cinterop/translate/tree.bsl，格式两边对着改）。
// clang 自己的 -ast-dump=json 一行 C 摊到二十多 KB（两万九千行的 Lua 吐 787 MB、一分多钟）；这里只写翻译用得着的，字符串只写一份。
// 走树照 clang 的 ASTNodeTraverser（和它的 JSON 导出是同一个），节点的先后、多少和 JSON 的一样——没有进程内 clang 的平台读 JSON。
// 系统头文件里没人提到的函数、变量不写。
//
// 格式：数都是 LEB128。"BAST1"，字符串个数，每个：长度、字节；然后是树：
//   节点 = 种类（字符串的编号 + 1）、有哪几样（下面的 F_*）、照位的先后一样样写、孩子……、0
#include "native.h"

#if defined(BASALT_HAS_CLANG)
#include <clang/AST/ASTConsumer.h>
#include <clang/AST/ASTContext.h>
#include <clang/AST/ASTNodeTraverser.h>
#include <clang/AST/Attr.h>
#include <clang/AST/AttrVisitor.h>
#include <clang/AST/DeclCXX.h>
#include <clang/AST/DeclVisitor.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/StmtVisitor.h>
#include <clang/AST/TypeVisitor.h>
#include <clang/Basic/SourceManager.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/FrontendAction.h>
#include <clang/Lex/Lexer.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/StringMap.h>

namespace {

using bs::u32;
using bs::u64;
using bs::u8;

enum Field : u32 {
    F_ID = 1 << 0, F_NAME = 1 << 1, F_TYPE = 1 << 2, F_LOC = 1 << 3, F_BEGIN = 1 << 4, F_VALUE = 1 << 5, F_CODE = 1 << 6,
    F_WORD = 1 << 7,  // 运算符、转换的种类、存储类别、struct / union：一种节点只有其中一样
    F_OTHER = 1 << 8, // 另一个类型：复合赋值算的时候的、sizeof 的
    F_DECL = 1 << 9,  // 提到的声明：编号、种类、名字、类型
    F_LABEL = 1 << 10, // 标号、字段的声明的编号
    // 是不是
    F_POSTFIX = 1 << 11, F_ARROW = 1 << 12, F_COMPLETE = 1 << 13, F_BITFIELD = 1 << 14, F_VARIADIC = 1 << 15,
    F_IMPLICIT = 1 << 16, F_ELSE = 1 << 17, F_SELECTED = 1 << 18, F_FILLER = 1 << 19, F_THREAD = 1 << 20,
};

class Bytes {
public:
    std::string body;

    void num(u64 v) {
        while (v >= 0x80) {
            body.push_back(static_cast<char>(v | 0x80));
            v >>= 7;
        }
        body.push_back(static_cast<char>(v));
    }

    u32 word(llvm::StringRef s) {
        auto [at, fresh] = known.try_emplace(s, static_cast<u32>(list.size()));
        if (fresh) list.push_back(at->getKey());
        return at->second;
    }

    std::string whole() {
        Bytes head;
        head.body = "BAST1";
        head.num(list.size());
        for (llvm::StringRef s : list) {
            head.num(s.size());
            head.body.append(s.data(), s.size());
        }
        head.body += body;
        return std::move(head.body);
    }

private:
    llvm::StringMap<u32> known;
    std::vector<llvm::StringRef> list;
};

struct Record {
    u32 kind = 0, mask = 0;
    u32 id = 0, name = 0, value = 0, word = 0, label = 0;
    u64 code = 0;
    clang::QualType type, other;
    clang::SourceLocation loc, begin, end;
    const clang::Decl *decl = nullptr;
};

// 写一个节点自己的那几样（孩子由 ASTNodeTraverser 一层层叫）
class Writer : public clang::ConstStmtVisitor<Writer>,
               public clang::ConstDeclVisitor<Writer>,
               public clang::ConstAttrVisitor<Writer>,
               public clang::TypeVisitor<Writer> {
    using Stmts = clang::ConstStmtVisitor<Writer>;
    using Decls = clang::ConstDeclVisitor<Writer>;
    using Types = clang::TypeVisitor<Writer>;

public:
    explicit Writer(clang::ASTContext &c) : ctx(c), sm(c.getSourceManager()), policy(c.getPrintingPolicy()) {}

    Bytes out;

    template <typename Fn> void AddChild(Fn f) { AddChild("", f); }
    template <typename Fn> void AddChild(llvm::StringRef label, Fn f) {
        filler = label == "array_filler";
        f();
        out.num(0);
    }

    // ---------------------------------------------------------------- 各种节点

    void Visit(const clang::Decl *d) {
        Record r;
        if (!d) return put(r, "");
        cur = &r;
        ids(r, d);
        set(F_LOC).loc = d->getLocation();
        where(r, d->getSourceRange());
        if (d->isImplicit()) set(F_IMPLICIT);
        Decls::Visit(d);
        put(r, (llvm::Twine(d->getDeclKindName()) + "Decl").str());
    }

    void Visit(const clang::Stmt *s) {
        Record r;
        if (!s) return put(r, "");
        cur = &r;
        where(r, s->getSourceRange());
        if (const auto *e = llvm::dyn_cast<clang::Expr>(s)) set(F_TYPE).type = e->getType();
        Stmts::Visit(s);
        put(r, s->getStmtClassName());
    }

    void Visit(const clang::Type *t) {
        Record r;
        if (!t) return put(r, "");
        cur = &r;
        Types::Visit(t);
        put(r, (llvm::Twine(t->getTypeClassName()) + "Type").str());
    }

    void Visit(clang::QualType) { bare("QualType"); }
    void Visit(clang::TypeLoc) { bare("TypeLoc"); }

    void Visit(const clang::Attr *a) {
        Record r;
        if (!a) return put(r, "");
        const char *name = "Attr";
        switch (a->getKind()) {
#define ATTR(X) \
    case clang::attr::X: name = #X "Attr"; break;
#include <clang/Basic/AttrList.inc>
#undef ATTR
        }
        put(r, name);
    }

    void Visit(const clang::GenericSelectionExpr::ConstAssociation &a) {
        Record r;
        if (a.isSelected()) r.mask |= F_SELECTED;
        put(r, "Association");
    }

    void Visit(const clang::comments::Comment *, const clang::comments::FullComment *) { bare("Comment"); }
    void Visit(const clang::TemplateArgument &, clang::SourceRange = {}, const clang::Decl * = nullptr,
               llvm::StringRef = {}) { bare("TemplateArgument"); }
    void Visit(const clang::CXXCtorInitializer *) { bare("CXXCtorInitializer"); }
    void Visit(const clang::OpenACCClause *) { bare("OpenACCClause"); }
    void Visit(const clang::OMPClause *) { bare("OMPClause"); }
    void Visit(const clang::BlockDecl::Capture &) { bare("Capture"); }
    void Visit(const clang::concepts::Requirement *) { bare("Requirement"); }
    void Visit(const clang::APValue &, clang::QualType) { bare("Value"); }
    void Visit(const clang::ConceptReference *) { bare("ConceptReference"); }

    // ---------------------------------------------------------------- 声明

    void VisitNamedDecl(const clang::NamedDecl *d) {
        if (d->getDeclName()) named(d->getDeclName().getAsString());
    }
    void VisitTypedefNameDecl(const clang::TypedefNameDecl *d) {
        VisitNamedDecl(d);
        set(F_TYPE).type = d->getUnderlyingType();
    }
    void VisitValueDecl(const clang::ValueDecl *d) {
        VisitNamedDecl(d);
        set(F_TYPE).type = d->getType();
    }
    void VisitVarDecl(const clang::VarDecl *d) {
        VisitValueDecl(d);
        if (d->getStorageClass() != clang::SC_None)
            say(clang::VarDecl::getStorageClassSpecifierString(d->getStorageClass()));
        if (d->getTLSKind() != clang::VarDecl::TLS_None) set(F_THREAD);
    }
    void VisitFieldDecl(const clang::FieldDecl *d) {
        VisitValueDecl(d);
        if (d->isBitField()) set(F_BITFIELD);
    }
    void VisitFunctionDecl(const clang::FunctionDecl *d) {
        VisitValueDecl(d);
        if (d->getStorageClass() != clang::SC_None)
            say(clang::VarDecl::getStorageClassSpecifierString(d->getStorageClass()));
        if (d->isVariadic()) set(F_VARIADIC);
    }
    void VisitRecordDecl(const clang::RecordDecl *d) {
        VisitNamedDecl(d);
        say(d->getKindName());
        if (d->isCompleteDefinition()) set(F_COMPLETE);
    }

    // ---------------------------------------------------------------- 类型：只要写的是哪个声明

    void VisitTypedefType(const clang::TypedefType *t) { set(F_DECL).decl = t->getDecl(); }
    void VisitTagType(const clang::TagType *t) { set(F_DECL).decl = t->getDecl(); }

    // ---------------------------------------------------------------- 语句、表达式

    void VisitDeclRefExpr(const clang::DeclRefExpr *e) { set(F_DECL).decl = e->getDecl(); }
    void VisitPredefinedExpr(const clang::PredefinedExpr *e) {
        named(clang::PredefinedExpr::getIdentKindName(e->getIdentKind()));
    }
    void VisitUnaryOperator(const clang::UnaryOperator *e) {
        say(clang::UnaryOperator::getOpcodeStr(e->getOpcode()));
        if (e->isPostfix()) set(F_POSTFIX);
    }
    void VisitBinaryOperator(const clang::BinaryOperator *e) {
        say(clang::BinaryOperator::getOpcodeStr(e->getOpcode()));
    }
    void VisitCompoundAssignOperator(const clang::CompoundAssignOperator *e) {
        VisitBinaryOperator(e);
        set(F_OTHER).other = e->getComputationLHSType();
    }
    void VisitMemberExpr(const clang::MemberExpr *e) {
        const clang::ValueDecl *d = e->getMemberDecl();
        if (d && d->getDeclName()) named(d->getNameAsString());
        if (d) set(F_LABEL).label = id(d);
        if (e->isArrow()) set(F_ARROW);
    }
    void VisitCastExpr(const clang::CastExpr *e) { say(e->getCastKindName()); }
    void VisitUnaryExprOrTypeTraitExpr(const clang::UnaryExprOrTypeTraitExpr *e) {
        named(clang::getTraitSpelling(e->getKind()));
        if (e->isArgumentType()) set(F_OTHER).other = e->getArgumentType();
    }
    void VisitInitListExpr(const clang::InitListExpr *e) {
        if (const auto *f = e->getInitializedFieldInUnion()) set(F_DECL).decl = f;
    }
    void VisitConstantExpr(const clang::ConstantExpr *e) {
        if (e->getResultAPValueKind() == clang::APValue::None) return;
        std::string s;
        llvm::raw_string_ostream os(s);
        e->getAPValueResult().printPretty(os, ctx, e->getType());
        valued(s);
    }
    void VisitIntegerLiteral(const clang::IntegerLiteral *e) {
        llvm::SmallString<16> s;
        e->getValue().toString(s, 10, e->getType()->isSignedIntegerType());
        valued(s);
    }
    void VisitCharacterLiteral(const clang::CharacterLiteral *e) { set(F_CODE).code = e->getValue(); }
    void VisitFloatingLiteral(const clang::FloatingLiteral *e) {
        llvm::SmallString<16> s;
        e->getValue().toString(s);
        valued(s);
    }
    void VisitStringLiteral(const clang::StringLiteral *e) {
        std::string s;
        llvm::raw_string_ostream os(s);
        e->outputString(os);
        valued(s);
    }
    void VisitOffsetOfExpr(const clang::OffsetOfExpr *e) { // 取的是哪个字段：照写回来的样子，"struct A, z.y[2]"
        std::string s;
        llvm::raw_string_ostream os(s);
        e->printPretty(os, nullptr, policy);
        llvm::StringRef t(s);
        t.consume_front("__builtin_offsetof(");
        t.consume_back(")");
        valued(t);
    }
    void VisitChooseExpr(const clang::ChooseExpr *e) {
        set(F_CODE).code = e->isConditionTrue() ? 1 : 2; // 挑了哪一个
    }
    void VisitAtomicExpr(const clang::AtomicExpr *e) { named(e->getOpAsString()); }
    void VisitIfStmt(const clang::IfStmt *s) {
        if (s->hasElseStorage()) set(F_ELSE);
    }
    void VisitLabelStmt(const clang::LabelStmt *s) {
        named(s->getName());
        set(F_LABEL).label = id(s->getDecl());
    }
    void VisitGotoStmt(const clang::GotoStmt *s) { set(F_LABEL).label = id(s->getLabel()); }

    // ---------------------------------------------------------------- 写

    void put(Record &r, llvm::StringRef kind) {
        if (filler) r.mask |= F_FILLER;
        filler = false;
        out.num(out.word(kind) + 1);
        out.num(r.mask);
        if (r.mask & F_ID) out.num(r.id);
        if (r.mask & F_NAME) out.num(r.name);
        if (r.mask & F_TYPE) typed(r.type);
        if (r.mask & F_LOC) spot(r.loc, r.loc);
        if (r.mask & F_BEGIN) spot(r.begin, r.end);
        if (r.mask & F_VALUE) out.num(r.value);
        if (r.mask & F_CODE) out.num(r.code);
        if (r.mask & F_WORD) out.num(r.word);
        if (r.mask & F_OTHER) typed(r.other);
        if (r.mask & F_DECL) {
            const auto *v = llvm::dyn_cast<clang::ValueDecl>(r.decl);
            const auto *n = llvm::dyn_cast<clang::NamedDecl>(r.decl);
            out.num(id(r.decl));
            out.num(out.word((llvm::Twine(r.decl->getDeclKindName()) + "Decl").str()));
            out.num(out.word(n ? n->getDeclName().getAsString() : ""));
            typed(v ? v->getType() : clang::QualType());
        }
        if (r.mask & F_LABEL) out.num(r.label);
        cur = nullptr;
    }

private:
    clang::ASTContext &ctx;
    clang::SourceManager &sm;
    clang::PrintingPolicy policy;
    Record *cur = nullptr;
    bool filler = false;
    llvm::DenseMap<const void *, u32> seen_ids;
    llvm::DenseMap<const void *, std::pair<u32, u32>> seen_types;
    clang::FileID last_file;

    Record &set(Field f) {
        cur->mask |= f;
        return *cur;
    }
    void named(llvm::StringRef s) { set(F_NAME).name = out.word(s); }
    void valued(llvm::StringRef s) { set(F_VALUE).value = out.word(s); }
    void say(llvm::StringRef s) { set(F_WORD).word = out.word(s); }
    void bare(const char *kind) {
        Record r;
        put(r, kind);
    }

    u32 id(const void *p) {
        auto [at, fresh] = seen_ids.try_emplace(p, 0);
        if (fresh) at->second = out.word(("d" + llvm::Twine(seen_ids.size())).str());
        return at->second;
    }
    void ids(Record &r, const void *p) {
        r.mask |= F_ID;
        r.id = id(p);
    }
    void where(Record &r, clang::SourceRange range) {
        r.mask |= F_BEGIN;
        r.begin = range.getBegin();
        r.end = range.getEnd();
    }

    // 写着的样子、去掉别名的样子（一样时是 0）
    void typed(clang::QualType t) {
        auto [at, fresh] = seen_types.try_emplace(t.getAsOpaquePtr(), 0u, 0u);
        if (fresh) {
            const clang::SplitQualType s = t.split();
            const std::string shown = t.isNull() ? "" : clang::QualType::getAsString(s, policy);
            std::string real;
            if (!t.isNull()) {
                const clang::SplitQualType d = t.getSplitDesugaredType();
                if (d != s) real = clang::QualType::getAsString(d, policy);
                if (real == shown) real.clear();
            }
            const std::pair<u32, u32> got(out.word(shown), out.word(real));
            seen_types[t.getAsOpaquePtr()] = got;
            out.num(got.first);
            out.num(got.second);
            return;
        }
        out.num(at->second.first);
        out.num(at->second.second);
    }

    // 位置：0 是没有；1 + 2（是宏）+ 4（和上一个同一个文件）；宏的再写它的字在哪、是不是宏的参数、从头到尾是不是同一个宏
    void spot(clang::SourceLocation from, clang::SourceLocation to) {
        const clang::SourceLocation use = sm.getExpansionLoc(from), text = sm.getSpellingLoc(from);
        const clang::PresumedLoc seen = sm.getPresumedLoc(use);
        if (from.isInvalid() || seen.isInvalid()) return out.num(0);
        const bool macro = use != text;
        const auto [file, offset] = sm.getDecomposedLoc(use);
        const bool same = file == last_file;
        out.num(1 + (macro ? 2 : 0) + (same ? 4 : 0));
        if (!same) out.num(out.word(sm.getBufferName(use)));
        last_file = file;
        out.num(sm.getLineNumber(file, offset));
        out.num(seen.getColumn());
        out.num(offset);
        if (!macro) return;
        const bool arg = sm.isMacroArgExpansion(from);
        out.num(clang::Lexer::MeasureTokenLength(use, sm, ctx.getLangOpts()));
        out.num(out.word(sm.getBufferName(text)));
        out.num(sm.getDecomposedLoc(text).second);
        out.num((arg ? 1 : 0) + (to.isMacroID() && sm.getExpansionLoc(to) == use ? 2 : 0));
    }
};

class Walker : public clang::ASTNodeTraverser<Walker, Writer> {
public:
    explicit Walker(clang::ASTContext &c) : writer(c) {}
    Writer &doGetNodeDelegate() { return writer; }
    Writer writer;
};

class Consumer : public clang::ASTConsumer {
public:
    explicit Consumer(bs::AstRequest &r) : want(r) {}

    void HandleTranslationUnit(clang::ASTContext &c) override {
        Walker w(c);
        const clang::TranslationUnitDecl *unit = c.getTranslationUnitDecl();
        Record top;
        w.writer.put(top, "TranslationUnitDecl");
        for (const clang::Decl *d : unit->noload_decls())
            if (wanted(c, d)) w.Visit(d);
        w.writer.out.num(0);
        want.tree = w.writer.out.whole();
    }

private:
    bs::AstRequest &want;

    bool wanted(clang::ASTContext &c, const clang::Decl *d) const {
        const auto *n = llvm::dyn_cast<clang::NamedDecl>(d);
        if (!want.only.empty()) return n && n->getDeclName().isIdentifier() && n->getName().starts_with(want.only);
        if (!llvm::isa<clang::FunctionDecl, clang::VarDecl>(d) || d->isReferenced() || d->isUsed()) return true;
        const clang::SourceManager &sm = c.getSourceManager();
        return !sm.isInSystemHeader(sm.getExpansionLoc(d->getLocation()));
    }
};

class Action : public clang::ASTFrontendAction {
public:
    explicit Action(bs::AstRequest &r) : want(r) {}
    std::unique_ptr<clang::ASTConsumer> CreateASTConsumer(clang::CompilerInstance &, llvm::StringRef) override {
        return std::make_unique<Consumer>(want);
    }

private:
    bs::AstRequest &want;
};

} // namespace

bool bs::write_ast(clang::CompilerInstance &ci, AstRequest &want) {
    ci.setVerboseOutputStream(std::make_unique<llvm::raw_null_ostream>()); // “5 errors generated.” 不打到 stderr
    Action a(want);
    return ci.ExecuteAction(a);
}
#endif
