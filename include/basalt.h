/* basalt 编译器的 C 接口（docs/plan.md 第十三批“自举”的 ①）：把一个程序查一遍、按 LSP 的位置查（结果是 LSP 的 JSON）、格式化。
   给用 basalt 写的常驻进程 / LSP / MCP 外壳调；C、C++ 和别的语言也能用。库是 basalt.dll（Windows）/ libbasalt.so（Linux），
   在 basalt 可执行文件旁边。

   - 返回的 char * 都是新分配的，用 bs_free 放；const char * 归库管，不要放
   - 一个会话（bs_session）同一时间只给一个线程用；分析的结果（bs_analysis）查完以前不会变，几个线程能同时查
   - 位置是 LSP 的：行、列都从 0 数，列按 UTF-16 的码元
   - 路径照文件系统的写法（不是 file:// 的 URI），里面怎么拼的都行（会规范化） */
#ifndef BASALT_H
#define BASALT_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#  if defined(BASALT_BUILDING_LIB)
#    define BASALT_API __declspec(dllexport)
#  else
#    define BASALT_API __declspec(dllimport)
#  endif
#else
#  define BASALT_API __attribute__((visibility("default")))
#endif

typedef struct bs_session bs_session;
typedef struct bs_analysis bs_analysis;

/* 版本（"0.9" 这样） */
BASALT_API const char *bs_version(void);

/* 开一个会话。home 是 basalt 的目录（有 runtime/ 的那个）；NULL 时看环境变量 BASALT_HOME，再从这个库所在的目录往上找。
   工具链找不到时照样给会话（分析、格式化能用，生成不行），bs_session_error 说明 */
BASALT_API bs_session *bs_session_new(const char *home);
BASALT_API const char *bs_session_error(const bs_session *s); /* 没问题是 NULL */
BASALT_API void bs_session_free(bs_session *s);

/* 编辑器里打开着、没存盘的文件的内容（分析、补全时代替磁盘上的）；text 是 NULL 时去掉 */
BASALT_API void bs_session_set_file(bs_session *s, const char *path, const char *text);

/* 把 path 当入口把整个程序查一遍（读不了也给结果，诊断里说明）；查的时候顺手记索引，后面的查询都用它 */
BASALT_API bs_analysis *bs_analyze(bs_session *s, const char *path);
BASALT_API void bs_analysis_free(bs_analysis *a);

/* 诊断：{"路径": [LSP 的 Diagnostic…], …}，查到的每个文件都列上（没有诊断的是空数组） */
BASALT_API char *bs_diagnostics(const bs_analysis *a);
/* 下面几个给 LSP 对应请求的结果（Hover、Location[]、DocumentSymbol[]、SemanticTokens）；文件不在这次分析里、那里没有东西是 "null" */
BASALT_API char *bs_hover(const bs_analysis *a, const char *path, int line, int character);
BASALT_API char *bs_definition(const bs_analysis *a, const char *path, int line, int character);
BASALT_API char *bs_references(const bs_analysis *a, const char *path, int line, int character, int include_declaration);
BASALT_API char *bs_document_symbols(const bs_analysis *a, const char *path);
BASALT_API char *bs_semantic_tokens(const bs_analysis *a, const char *path);
/* 推出来的类型（没写类型的变量、捕获）：第 first_line～last_line 行（从 0 数，含两头）的 LSP InlayHint[] */
BASALT_API char *bs_inlay_hints(const bs_analysis *a, const char *path, int first_line, int last_line);
/* 下面几个给命令行一类的外壳（MCP 的工具）：位置是 1 起的行、按码点数的列（同 basalt check 的输出），路径是分析里的样子 */
/* 诊断按报出来的先后：{"errors": 错误数, "items": [{path, line, column, severity: "error"|"warning"|"hint", code, message,
   notes: [{path, line, column, message}], fixes: ["改法的说明"]}]} */
BASALT_API char *bs_check(const bs_analysis *a);
/* 光标上的名字的声明：{path, line, column, detail（悬停显示的那行）, source（声明那一行，去掉两头空白）, doc}；不是认出来的名字是 null */
BASALT_API char *bs_declaration(const bs_analysis *a, const char *path, int line, int character);
/* 光标上的名字的声明和用到它的地方（同一处一次）：{declaration: {path, line, column, source}, uses: [{path, line, column, source}]}；
   不是认出来的名字是 null */
BASALT_API char *bs_uses(const bs_analysis *a, const char *path, int line, int character);
/* 第 first_line～last_line 行（1 起，含两头）推出来的类型和名字：{hints: [{line, text: "x: u32"}], refs: [{line, detail}]}（索引里的先后） */
BASALT_API char *bs_line_names(const bs_analysis *a, const char *path, int first_line, int last_line);
/* 改名要改的地方（声明在前，按文件分好）：{edits: [{path, line, column, source, begin, end, text}]}，begin / end 是字节偏移；
   改不了是 {"error": "为什么"} */
BASALT_API char *bs_rename_edits(const bs_analysis *a, const char *path, int line, int character, const char *new_name);
/* 优化备注：把 path 当入口按 release 档编一遍（读磁盘上的文件，测试块也算），向量化了、没做成的优化记成提示：
   {路径: Diagnostic[]}（只有带备注的文件）；要会话的工具链，没有时是 {}。慢（整个程序的 O2），存盘时在后台调 */
BASALT_API char *bs_remarks(bs_session *s, const char *path);
/* 语义着色的图例（LSP 的 SemanticTokensLegend；bs_semantic_tokens 的编号照它），initialize 时放进能力里 */
BASALT_API char *bs_semantic_legend(void);
/* 调用的参数提示（LSP SignatureHelp）：text 是文档现在的文字（可能比分析新，按它找调用），NULL 用分析时的 */
BASALT_API char *bs_signature_help(const bs_analysis *a, const char *path, const char *text, int line, int character);
/* 选中的范围里能做的代码动作（LSP CodeAction[]：快速修复、抽出、改写） */
BASALT_API char *bs_code_actions(const bs_analysis *a, const char *path, int start_line, int start_character, int end_line, int end_character);
/* 光标上的名字能不能改：能是 {"range", "placeholder"}，不能是 {"error": "为什么"} */
BASALT_API char *bs_prepare_rename(const bs_analysis *a, const char *path, int line, int character);
/* 把光标上的名字改成 new_name：LSP 的 WorkspaceEdit（{"changes": {URI: [TextEdit…]}}）；改不了时是 {"error": "为什么"} */
BASALT_API char *bs_rename(const bs_analysis *a, const char *path, int line, int character, const char *new_name);
/* 补全（CompletionItem[]）：当场把光标处的半个名字换成探针再查一遍，不用先 bs_analyze */
BASALT_API char *bs_completion(bs_session *s, const char *path, int line, int character);

/* 格式化一段源码（basalt fmt 的写法）；有语法错是 NULL */
BASALT_API char *bs_format(const char *text);
/* 切记号（text 的 len 个字节）：一行一个记号 "种类 起 止"（种类同 basalt dump tokens，前面有换行的末尾加 " nl"），
   然后一行一条诊断 "! 编号 起 止 说明"；位置是字节。用 basalt 写的词法拿它逐个对照 */
BASALT_API char *bs_lex(const char *text, size_t len);
/* 切记号、分析语法（text 的 len 个字节）：语法树一行一个节点 "角色 种类 起-止 字段……"、子节点缩进两格（同 basalt dump ast），
   一行上下文关键字的位置，然后词法和语法的诊断 "! 编号 起 止 说明"、改法 "  fix \"标题\" 起-止 \"新文字\""。用 basalt 写的语法拿它逐行对照 */
BASALT_API char *bs_parse(const char *text, size_t len);
/* 文档注释（text 的 len 个字节，有语法错照样给）：模块的说明，每个函数、变量、字段的文档（概要、正文、标签、悬停用的 Markdown），
   函数另带签名。用 basalt 写的文档注释拿它逐行对照 */
BASALT_API char *bs_docs(const char *text, size_t len);
/* 装模块（入口 path 所在的包、依赖图、标准库，顺着 import 读进来的模块）：一行一个包 "package 下标 名字 prefix=… [implicit] [external] [dep=名字:下标]…"，
   一行一个模块 "unit 下标 前缀 pkg=包 [index] [lazy] 路径"、它的每条 import "  import 起点 模块|- [声明]"、"  siblings …"、"  chain …"，
   最后一行一条诊断 "! 编号 起 止 说明"。用 basalt 写的装模块（selfhost/load.bsl）拿它逐行对照 */
BASALT_API char *bs_units(const char *path);
/* 装好 path 的程序以后只收名字：每个模块一行 "unit 下标 前缀"，它的符号按收的先后一行一个
   "  名字 种类 [pub] [auto] [import] [generic] [done] [unit=…] [member=…] 起-止"、"  glob …"、"  comptime 个数"，
   然后这一步报的诊断 "! 级别 编号 起 止 说明"、"  note 起 止 说明"。用 basalt 写的检查器（selfhost/sema/module.bsl）拿它对照 */
BASALT_API char *bs_names(const char *path);

/* 装好 path 的程序以后只解析声明（不查函数体、初值、默认值、枚举成员写的值）：每个模块一行 "unit 下标 前缀"，
   它的声明按收的先后："  type 名字 = 类型"（本模块的结构体、枚举、联合下面带 "    field 名字: 类型"、"    tag 类型 [flags]"、
   "    member 名字"、"    variant 名字: 类型"、按名字排的 "    method 名字: 签名"）、"  fn 名字: 签名" / "  fn 名字 generic"、
   "  var|const 名字: 类型"（没写类型的是 -）、"  alias 名字 ok|-"、"  ctor 名字"；然后诊断（同 bs_names，
   只是位置前面多了模块的下标："! error S001 u3 10 14 说法"、"  note u0 5 9 说法"，找不到模块的是 u-）。
   用 basalt 写的检查器（selfhost/sema/resolve.bsl）拿它对照 */
BASALT_API char *bs_decls(const char *path);

BASALT_API void bs_free(char *p);

/* ---------------------------------------------------------------- LLVM 的补充
   用 basalt 写的后端（selfhost/codegen）经 llvm-c 生成，llvm-c 没有的这几样在这里（实现在 compiler/capi/llvm.cpp，和 C++ 版的后端同一份做法）。
   module 是 LLVMModuleRef，返回的 void * 是 LLVMMemoryBufferRef（用 LLVMDisposeMemoryBuffer 放）；进程里的 LLVM 和库链的是同一份
   （Windows 上 libLLVM-<版本>.dll，Linux 上静态链在 libbasalt.so 里） */

/* ThinLTO 的“目标文件”：带模块摘要（和模块哈希）的 bitcode，同 clang -flto=thin -c；模块先跑过 thinlto-pre-link 的管线 */
BASALT_API void *bs_llvm_thin_bitcode(void *module);
/* basalt fuzz：给模块加 libFuzzer 要的 SanitizerCoverage（边的 8 位计数、PC 表、间接调用、比较的两边，Linux 上记栈深；同 clang 的 -fsanitize=fuzzer）；
   放在优化管线的后面跑 */
BASALT_API void bs_llvm_fuzzer_coverage(void *module);

/* --coverage：一个区域（行、列从 1 数；file 是 files 的下标）；false_counter 不是 0xffffffff 时是分支区域：counter 数条件为真、false_counter 数为假 */
typedef struct bs_cov_region {
    unsigned counter, false_counter, file, line1, col1, line2, col2;
} bs_cov_region;
/* 插了计数的一个函数：name 是计数认的名字（LLVM 的函数名），hash 和 llvm.instrprof.increment 里给的一样 */
typedef struct bs_cov_function {
    const char *name;
    size_t name_len;
    unsigned long long hash;
    unsigned file;
    const bs_cov_region *regions;
    size_t region_count;
} bs_cov_function;
/* 生成完、优化以前：函数写成覆盖映射（每个函数一条 __llvm_covfun、模块一条 __llvm_covmap），llvm.instrprof.increment 降成计数器，
   程序退出时写进 profraw（绝对路径）；没有函数时只降计数 */
BASALT_API void bs_llvm_coverage(void *module, const bs_cov_function *fns, size_t n, const char *const *files, size_t file_count, const char *profraw);
/* 跑完插了计数的程序：合并 profraw（旁边留 .profdata）、读 exe 里的映射，按行报告 files 的覆盖、没跑到的行和分支，旁边写 .lcov；
   返回报告（bs_free 放）；出错时返回 null，*error 是说明（bs_free 放） */
BASALT_API char *bs_coverage_report(const char *exe, const char *profraw, const char *const *files, size_t n, char **error);

/* 优化备注（LSP 收、@vectorize(.require) 查没做成的）：给模块的 context 装上收备注的处理，之后优化这个模块时一条调一次 sink
   （只收对写代码的人有用的几个 pass：没做的 inline、loop-vectorize、slp-vectorizer、loop-unroll；同 C++ 版的后端）。
   kind：0 做了、1 没做、2 分析；file 是调试信息里的路径，行列从 1 数；字符串只在调用里有效。sink 为 null 时换回默认的处理。
   几个模块在几个线程里优化：各自的 context 各装各的，sink 自己加锁 */
typedef void (*bs_remark_sink)(void *user, int kind, const char *pass, const char *file, unsigned line, unsigned col, const char *message);
BASALT_API void bs_llvm_remarks(void *module, bs_remark_sink sink, void *user);

/* --time-trace（同 clang 的 -ftime-trace）：LLVM 的 time trace 只有 C++ 接口，包在这里。每个要记的线程先调 time_trace_begin
   （granularity 微秒：短于它的段不记），scope_begin / scope_end 成对地记一段（detail 可以是 null；优化管线里的每个 pass 自己会记），
   工作线程退出前调 time_trace_thread_end；最后在主线程上 time_trace_write 把所有线程的写成 Chrome / Perfetto 看的 JSON（0 是成功）并收尾 */
BASALT_API int bs_time_trace_begin(unsigned granularity_us, const char *process); /* 1：这个线程是这次开始记的（它要调 thread_end） */
BASALT_API void bs_time_trace_scope_begin(const char *name, const char *detail);
BASALT_API void bs_time_trace_scope_end(void);
BASALT_API void bs_time_trace_thread_end(void);
BASALT_API int bs_time_trace_write(const char *path);

/* run --hot（按函数打补丁的热重载）：模块优化完先 prepare（Windows 上线程局部变量的取地址函数、私有常量按内容起名）；
   fingerprints 给每个外部可见函数的指纹和模块的样子（一行一个 "fn\t名字\t指纹"、"var\t名字\t样子"、"struct\t名字\t样子"，bs_free 放）；
   make_patch 把模块改成补丁：留下 keep 里的函数（一行一个名字），别的函数、可变的全局变量引用 exe 里的，常量抄一份 */
BASALT_API void bs_hot_prepare(void *module);
BASALT_API char *bs_hot_fingerprints(void *module);
BASALT_API void bs_hot_make_patch(void *module, const char *keep);

#ifdef __cplusplus
}
#endif

#endif /* BASALT_H */
