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
    // 依赖包（不是根包）的模块：按需检查，只查从根走得到的函数的体（sema/check/reach.cpp，build.md 第 1 节）
    bool lazy = false;
};

// 名字是什么（LSP 的语义着色、补全的图标）
enum class SymbolKind : u8 { local, param, constant, variable, function, method, field, struct_, enum_, union_, interface, type, enum_member, module, type_param };

// LSP 用的索引（CheckOptions::index 不为空时检查顺手记，不开不花钱）：表达式的类型、名字用到的地方 → 声明的地方。
// 泛型实例、贴进来的 inline fn 里同一处代码会记几次（查的时候取第一个）
struct CodeIndex {
    struct ExprType {
        Span span;
        std::string type; // 类型的名字
    };
    struct Ref {
        Span use;           // 名字写在哪（字段、方法是 . 后面的名字）
        Span decl;          // 声明（它的名字）在哪
        std::string detail; // 悬停时显示的：x: u32、fn add(i32, i32) i32、field x: f32
        SymbolKind kind = SymbolKind::local;
        bool is_mut = false;    // var 的局部 / 全局变量（着色时别的是 readonly）
        bool shorthand = false; // 解构的简写 .x：既是字段名又是绑定的同名局部变量（改名时拆成 .x = 名字）
    };
    struct Hint {
        Span at;           // 显示在哪（名字后面）
        std::string label; // ": u32"
    };
    // 一个声明（它的名字）：语义着色用，没用到的也着色（refs 只有用到的；不进 refs，免得找引用、改名多出一份）
    struct Decl {
        Span name;
        SymbolKind kind = SymbolKind::local;
        bool is_mut = false;
    };
    std::vector<ExprType> types;
    std::vector<Ref> refs;
    std::vector<Decl> decls;
    std::vector<Hint> hints; // 行内提示：没写类型的 const / var 推出来的类型
};

// 补全的探针：LSP 把光标处打了一半的名字换成 name 再查一遍，检查器第一次碰到它时记下那里能写的名字
//（照存档 basalt-llvm 的 LSP；打到一半的代码常常解析不过，探针让解析和检查照常走）
struct CompletionProbe {
    struct Item {
        std::string label;
        SymbolKind kind;
        std::string detail; // 类型、签名
        Span decl{};        // 声明在哪（补全里显示它的文档；内建的、编译器造的没有）
    };
    std::string name;
    bool hit = false;
    bool member = false; // 在 . 后面（x.探针、T.探针、模块.探针、按期望类型的 .探针）：只给成员
    bool types_only = false; // 类型的位置（x: 探针）
    std::vector<Item> items; // 里层的先；同名的只留第一个
};

struct CheckOptions {
    bool tests = false;   // 测试构建：查 test / bench 块、登记进 Program::tests，不找 main（普通构建里跳过它们）
    bool release = false; // release 档（builtin.mode）
    Sanitizer sanitize = Sanitizer::none; // builtin.sanitize
    bool profile = false;                 // builtin.profile：--profile，std.core.prof 接 Tracy
    CodeIndex *index = nullptr;           // LSP：顺手记索引
    CompletionProbe *probe = nullptr;     // LSP 的补全：记下探针处能写的名字
    // 测试构建里哪些模块的 test 块算数（按 units 的下标；空的是都算）：只跑根包的，依赖的包（std 也是）的测试块不查不跑（build.md 第 3 节）
    std::vector<bool> test_modules;
    // 只解析声明（自举的对照转储 dump_decls 用）：类型、函数签名、全局变量写了的类型；不查函数体、全局变量的初值、
    // 字段和参数的默认值、枚举成员写的值（当成接着上一个的）、测试块和 comptime 块——这些要表达式，是自举的下一步；
    // 也不处理类型、函数、全局变量的属性（@derive、@delegate、@layout、@inline……，再后一步）；要编译期求值才知道的类型
    // （类型函数、#TypeOf、值当类型、编译期 if 选类型）给 <error> 不报
    bool decls_only = false;
};

// 编译器认的属性（@inline、@derive……，syntax.md 第 4.1 节；LSP 的补全也用）
llvm::ArrayRef<StringRef> attribute_names();

// 警告的种类：package.jsonc 的 "warnings" 和 @allow(.种类) 用的名字（build.md 第 4.5 节）
inline constexpr const char *kWarningKinds[] = {"unused_result", "unused_import", "unused", "unreachable", "deprecated", "deinit", "naming", "doc", "style"};
inline constexpr size_t kWarningKindCount = sizeof(kWarningKinds) / sizeof(kWarningKinds[0]);
// 警告（和弱警告）的编号 → 种类的下标：几个编号能是同一种（资源的 S106、S110～S113 都是 deinit）；S109（建议 scope）随 scope 去掉了
inline constexpr std::pair<const char *, int> kWarningCodes[] = {
    {"S101", 0}, {"S102", 1}, {"S103", 2}, {"S104", 3}, {"S105", 4}, {"S106", 5}, {"S107", 6},
    {"S108", 7}, {"S110", 5}, {"S111", 5}, {"S112", 5}, {"S113", 5}, {"S114", 8},
};
// 警告编号（"S103"）或者种类的名字（"unused"）→ 种类的下标；都不是给 -1
inline int warning_kind(StringRef code_or_name) {
    for (size_t i = 0; i < kWarningKindCount; i++)
        if (code_or_name == kWarningKinds[i]) return (int)i;
    for (const auto &[code, kind] : kWarningCodes)
        if (code_or_name == code) return kind;
    return -1;
}
// 编译器认的内建（#名字，syntax.md 第 11 节；LSP 的补全用）。加了新内建也加进这里：单元测试查表里的检查器都认得
llvm::ArrayRef<StringRef> builtin_names();

// 检查一个程序：units[0] 是入口（main 在它里面），模块之间按名字互相引用、可以互相 import。
// 出错时 diags 里有错误，返回的 Program 不完整，不能拿去生成。
std::unique_ptr<hir::Program> check(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags, const CheckOptions &opts = {});

// 只收名字（不解析、不查函数体），转储每个模块的符号表和这一步报的诊断（C 接口的 bs_names；selfhost/sema/module.bsl 拿它逐行对照）
std::string dump_collected(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags);
// 解析完声明的转储（自举的对照，C 接口 bs_decls）：每个模块的每个声明解析出的类型（结构体的字段、枚举的成员和标签、联合的变体、
// 类型的方法的签名，函数的签名，全局变量写了的类型），加上诊断
std::string dump_decls(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags);

// 只有一个文件的程序（单元测试用）
std::unique_ptr<hir::Program> check(const Module &root, StringRef prefix, TypeTable &types, Diags &diags);


} // namespace bs
