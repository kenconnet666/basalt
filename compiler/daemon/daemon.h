// 常驻的那一组（docs/daemon.md，第九批）：编辑器的语言服务器（basalt lsp）和给 AI 代理的 MCP（basalt mcp），
// JSON-RPC 走标准输入输出（llvm::json），共用一套分析和查询。
// 编辑器里打开的文件放内存（Sources 的 overlay，没存盘的也算）；改了就在后台线程把它当入口整个程序重新查一遍
// （检查时顺手记 CodeIndex），发诊断；悬停、跳转、引用、改名、语义着色、大纲、格式化查最近一次的结果；
// 补全把光标处的半个名字换成探针当场再查一遍（CompletionProbe）。
//   protocol.cpp：位置（行、UTF-16 的列）、URI、标准输入输出上的消息
//   queries.cpp：分析和各个查询
//   lsp.cpp：语言服务器——文档、后台线程、按方法分派（单元测试也在这）
#pragma once

#include "build/driver.h"

#include <llvm/Support/JSON.h>

#include <functional>
#include <memory>
#include <optional>

namespace bs::daemon {

namespace json = llvm::json;

// ---------------------------------------------------------------- protocol.cpp

// LSP 的位置是（行, UTF-16 的列），都从 0 数
json::Value position(const SourceFile &f, u32 offset);
json::Value range(const SourceFile &f, Span s);
u32 offset_of(const SourceFile &f, int64_t line, int64_t character);
std::string uri_to_path(StringRef uri);
std::string path_to_uri(StringRef path);
// 标准输入读一条消息（Content-Length 头 + 正文）；读完了 / 坏了是 nullopt
std::optional<json::Value> read_message();
void write_message(const json::Value &msg); // 线程安全

// ---------------------------------------------------------------- queries.cpp

// 一次分析：一个入口文件（编辑器里打开的）的整个程序查一遍
struct Analysis {
    std::unique_ptr<Frontend> fe; // 源文件、诊断、语法树
    CodeIndex index;
    bool loaded = false;          // 入口读进来了（读不了的没有别的内容）
    bool crashed = false;         // 分析时编译器崩了（断言、空指针）：结果不全，诊断里给入口文件一条说明
    std::string path;             // 分析的入口
    const SourceFile *file(StringRef path) const; // 按 canonical_path 找这次分析里的源文件
};

// overlay：编辑器里打开着的文件（canonical_path → 文字）；probe：补全的探针（给了就不记索引）
std::unique_ptr<Analysis> analyze(const Toolchain *tc, const std::string &path, const std::map<std::string, std::string> &overlay,
                                  CompletionProbe *probe = nullptr);
// 每个源文件的诊断（LSP 的 Diagnostic 数组），键是 canonical_path；没有诊断的文件也列上（发空的清掉旧的）
struct FileDiagnostics {
    std::string path; // 读进来时的路径（拼 URI 用）
    json::Array items;
};
std::map<std::string, FileDiagnostics> diagnostics(const Analysis &a);
std::optional<json::Value> hover(const Analysis &a, const SourceFile &f, u32 offset);
// 声明的文档（Markdown，没有是空的）：声明上面紧贴着的注释；参数的是它所在函数的 @param
std::string doc_of(const Analysis &a, Span decl, SymbolKind kind, StringRef name);
const FnDecl *fn_of_param(const Analysis &a, Span decl);
const FnDecl *fn_named_at(const Analysis &a, Span decl);
// 函数在源码里的签名（pub fn area(w: u32, h: u32) u32，空白合成一个）；params 不为空时记下每个参数在签名里的 [起, 止)
std::string fn_signature(const Analysis &a, const FnDecl *fd, std::vector<std::pair<u32, u32>> *params);
// textDocument/signatureHelp：cur 是文档现在的文字（offset 在它里面），analyzed 是最近一次分析的（文字一样时按位置找被调的，不一样按名字）
json::Value signature_help(const Analysis &a, const SourceFile *analyzed, const SourceFile &cur, u32 offset);
// 光标处最里面的那个名字的引用；光标处的名字指的声明（在用到的地方是它的声明，在声明上就是这个声明）
const CodeIndex::Ref *ref_at(const Analysis &a, const SourceFile &f, u32 offset);
std::optional<Span> decl_at(const Analysis &a, const SourceFile &f, u32 offset);
// 跳到声明 / 所有用到它的地方（include_decl：带上声明本身）；uri 按 path_to_uri
json::Value definition(const Analysis &a, const SourceFile &f, u32 offset);
json::Value references(const Analysis &a, const SourceFile &f, u32 offset, bool include_decl);
json::Value document_symbols(const Analysis &a, const SourceFile &f);
json::Value formatting(const SourceFile &f);
// 补全：f 是文档现在的文字（不等后台的分析），overlay 是打开的文档；返回 CompletionList
json::Value completion(const Toolchain *tc, const SourceFile &f, u32 offset, const std::map<std::string, std::string> &overlay);
// 改名：局部变量和参数、函数和方法、全局变量和常量、类型、字段、枚举成员和联合变体。分析时读进来的是整个包，
// 包里的用处都改到；不改的：std 和下载的包里的、散文件里 pub 的（别的散文件可能 import 着）、接口里的方法（实现它的类型会对不上）、模块。
// 别的包用了这个包 pub 的，要去那个包里自己改。改不了是 null，why 写原因
json::Value prepare_rename(const Analysis &a, const SourceFile &f, u32 offset, std::string *why);
json::Value rename(const Analysis &a, const SourceFile &f, u32 offset, StringRef new_name, std::string *why);
// 同上，给出要改的地方和换成的文字（声明在前，同一处只一次；解构的简写 .x 换成 .新名 = x 或 .x = 新名）；MCP 直接改文件用
struct RenameEdit {
    Span at;
    std::string text;
};
std::optional<std::vector<RenameEdit>> rename_edits(const Analysis &a, const SourceFile &f, u32 offset, StringRef new_name, std::string *why);
// 语义着色：索引里这个文件的名字（用到的地方和声明），legend 在 semantic_legend()
json::Value semantic_tokens(const Analysis &a, const SourceFile &f);
json::Value semantic_legend();
// 行内提示：[begin, end] 里没写类型的变量和捕获推出来的类型、调用处的参数名
json::Value inlay_hints(const Analysis &a, const SourceFile &f, u32 begin, u32 end);
// 快速修复：[begin, end] 里的诊断带的改法（Diag::fixes，basalt fix 用的同一份）
json::Value code_actions(const Analysis &a, const SourceFile &f, u32 begin, u32 end);
// 优化备注：release 档生成并优化一遍（不出目标文件、不链接，读磁盘上的文件），备注按文件分好成 Hint 级的诊断；编不过是空的
std::map<std::string, FileDiagnostics> remark_diagnostics(const Toolchain &tc, const std::string &path);

// ---------------------------------------------------------------- lsp.cpp

class LspServer {
public:
    using Send = std::function<void(const json::Value &)>;
    // threaded：改了的文件在后台线程分析（标准输入输出上用）；单元测试里同步分析
    LspServer(const Toolchain *tc, Send send, bool threaded);
    ~LspServer();
    void handle(const json::Value &msg);
    bool exited() const { return exited_; }

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
    bool exited_ = false;
};

// basalt lsp：在标准输入输出上跑到编辑器发 exit
int run_lsp(const Toolchain *tc);

// ---------------------------------------------------------------- mcp.cpp

// MCP（Model Context Protocol）：一行一条 JSON-RPC 消息。handle 返回要回的消息（通知不回）；cwd 是显示路径时相对的目录
class McpServer {
public:
    McpServer(const Toolchain *tc, std::string cwd);
    std::optional<json::Value> handle(const json::Value &msg);

private:
    const Toolchain *tc_;
    std::string cwd_;
};

// basalt mcp：在标准输入输出上跑到输入关掉
int run_mcp(const Toolchain *tc);

} // namespace bs::daemon
