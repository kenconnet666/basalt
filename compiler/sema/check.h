// 语义检查：语法树 → HIR。名字和类型、整数规则（syntax.md 第 2.1、2.2 节）、结构体和方法、for 拆成 while。
#pragma once

#include "sema/hir.h"
#include "syntax/ast.h"

#include <llvm/ADT/DenseMap.h>

namespace bs {

constexpr unsigned kNoUnit = ~0u;

// import 的路径落到哪：一个模块，最后一段也可以是它里面的一个声明（import .geo.Vec2;、文件夹 index.bsl 里的）
struct ImportTarget {
    unsigned unit = kNoUnit; // 找不到的（加载时报过了）、std 的是 kNoUnit
    std::string member;      // 为空：就是模块
};

// 一个模块（一个 .bsl 文件）的输入：语法树、符号名前缀、它的 import 各指向哪里、不写 import 也看得见的（build.md 第 1 节）
struct ModuleUnit {
    Module ast;
    std::string prefix; // 包里的是 包名.路径（app.shapes.circle，index.bsl 是它的文件夹）；散文件是 文件名.路径（hello、hello.geo）
    llvm::DenseMap<const ImportDecl *, ImportTarget> imports{}; // 每条 import 的路径；std 的和找不到的 unit 是 kNoUnit
    bool is_index = false;                                      // 文件夹的 index.bsl：能写 auto import
    std::vector<unsigned> siblings{};    // 同文件夹的别的模块（只在包里）：它们 pub 的不写 import 就能用
    std::vector<unsigned> index_chain{}; // 这个文件夹往上到包根各层的 index.bsl（近的先）：它们的 auto import 能用
};

// LSP 用的索引（CheckOptions::index 不为空时检查顺手记，不开不花钱）：表达式的类型、名字用到的地方 → 声明的地方。
// 泛型实例、贴进来的 inline fn 里同一处代码会记几次（查的时候取第一个）
struct CodeIndex {
    struct ExprType {
        Span span;
        std::string type; // 类型的名字
    };
    struct Ref {
        Span use;           // 名字写在哪（字段、方法是 . 后面的名字）
        Span decl;          // 声明在哪
        std::string detail; // 悬停时显示的：x: u32、fn add(i32, i32) i32、field x: f32
    };
    std::vector<ExprType> types;
    std::vector<Ref> refs;
};

struct CheckOptions {
    bool tests = false;   // 测试构建：查 test / bench 块、登记进 Program::tests，不找 main（普通构建里跳过它们）
    bool release = false; // release 档（builtin.mode）
    Sanitizer sanitize = Sanitizer::none; // builtin.sanitize
    bool profile = false;                 // builtin.profile：--profile，std.prof 接 Tracy
    CodeIndex *index = nullptr;           // LSP：顺手记索引
};

// 检查一个程序：units[0] 是入口（main 在它里面），模块之间按名字互相引用、可以互相 import。
// 出错时 diags 里有错误，返回的 Program 不完整，不能拿去生成。
std::unique_ptr<hir::Program> check(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags, const CheckOptions &opts = {});

// 只有一个文件的程序（单元测试用）
std::unique_ptr<hir::Program> check(const Module &root, StringRef prefix, TypeTable &types, Diags &diags);

// 检查器内部（handover.cpp）：一个有 scope 变量的函数查完以后，按路径查交出去的变量，
// 分支汇合时只有一部分路交了的在没交的路上补释放（改 HIR）
void check_handover(hir::Program &prog, hir::Function &fn, Diags &diags);

} // namespace bs
