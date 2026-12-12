// 和 C 互通（syntax.md 第 17 节）：进程内跑 clang（clang.cpp）、extern / export 的函数按 C 的调用约定传参（abi.cpp）。
// 读 C 头文件、生成 C 头文件跟着放在这里（第五批）。
#pragma once

#include "codegen/codegen.h"
#include "syntax/source.h"

#include <clang/Frontend/FrontendAction.h>

namespace bs {

// 进程内跑一次 clang 的前端动作：args 是 driver 的参数（不含 clang 自己和源文件，driver 找 sysroot、资源目录）；
// 源文件是磁盘上的 src，或者 text 不为空时是内存里的这段（名字仍叫 src）。out 不为空时输出（目标文件）写进它；
// 失败时 error 是 clang 的报错
bool run_clang(const Toolchain &tc, const std::vector<std::string> &args, const std::string &src, const std::string *text, clang::FrontendAction &act,
               llvm::SmallVectorImpl<char> *out, std::string *error, std::vector<std::string> *deps = nullptr);

// C 源文件进程内编成目标文件
// deps 不空时收集编的时候读到的头文件（绝对路径，不含系统头文件和源文件自己）
bool compile_c(const Toolchain &tc, const std::string &src, const std::vector<std::string> &flags, llvm::SmallVectorImpl<char> &out, std::string *error,
               std::vector<std::string> *deps = nullptr);
// 同上，按内容缓存在 cache_dir/c（键：clang 的位置、参数、源文件和它用到的头文件的内容）；obj 是目标文件的路径
// 按读到的头文件缓存一个产物（同 ccache 的 direct 模式；编包里的 C 源文件、读 C 头文件共用）：key 是输入（clang 的位置、参数、源码……）算的一级键，
// 指到一份清单——上次实际读到的头文件；二级键再加上清单里每个头文件的路径和内容，指到产物（dir/stem-二级键.ext）。
// 改了哪个用到的头文件二级键就变；系统头文件不在清单里（跟工具链走，工具链的位置该算进 key）
uint64_t cache_mix(uint64_t key, llvm::StringRef s);
// 清单里的头文件都没变：产物的路径；没缓存是空
std::string cache_lookup(const std::string &dir, llvm::StringRef stem, uint64_t key, const char *ext);
// 存产物和这次读到的头文件，path 是产物的路径
bool cache_store(const std::string &dir, llvm::StringRef stem, uint64_t key, std::vector<std::string> headers, llvm::ArrayRef<char> data, const char *ext,
                 std::string &path);
bool compile_cached(const Toolchain &tc, const std::string &src, const std::vector<std::string> &flags, const std::string &cache_dir, std::string &obj,
                    std::string *error);
// 进程内跑 clang 的驱动（args 不含 clang 自己）：算出要起的程序（链接时就是 ld.lld）直接起它，不再起一个 clang.exe
//（它要加载 libclang / libLLVM 两个大 DLL，一次链接多 200 ms 上下）。命令行太长时自动用响应文件。返回退出码，起不来是 -1（error 里是原因）
int run_driver(const Toolchain &tc, const std::vector<std::string> &args, llvm::ArrayRef<std::optional<llvm::StringRef>> redirects, std::string *error);
// 先写临时文件再改名：几个构建同时跑也不会读到半个文件
bool write_file_atomic(const std::string &path, llvm::ArrayRef<char> data);
// 按内容命名的缓存文件：已经有了就不换（别人写的内容一样）；没有时原子地放上去、不盖掉别人同时放上的（clang.cpp）
bool write_cache_file(const std::string &path, llvm::ArrayRef<char> data);

// 读一个 C 头文件模块（package.jsonc 的 "c" 的 "modules"，syntax.md 第 17.1、17.2 节，cimport.cpp）：clang 读头文件，
// 声明翻成一段 basalt 源码（之后和别的模块一样检查、生成）；static inline 的函数要的 C 包装放在 wrappers（编进程序）；
// 翻不了的记进 skipped（也写在生成的源码末尾）。flags 是 -I / -D；头文件读不了时返回 false、error 是 clang 的报错
struct CImport {
    std::string source, wrappers;
    std::vector<std::string> skipped; // "名字: 原因"
};
// headers_read 不为空时收下 clang 读到的头文件（不含系统头文件；给缓存用）
bool import_c_module(const Toolchain &tc, const std::vector<std::string> &headers, const std::vector<std::string> &flags, const std::vector<std::string> &strip_prefix,
                     CImport &out, std::string *error, std::vector<std::string> *headers_read = nullptr);

// 检查完、生成前：extern / export 的函数按 C 的调用约定传参——签名翻成一段 C 原型交给 clang，照它算的记下每个参数怎么传
// （Function::c_plan）；签名里有 C 里没有的类型时报 S030。没有这样的函数时什么也不做
bool plan_c_calls(const Toolchain &tc, hir::Program &P, Diags &D);

// export 的函数给 C / C++ 用的头文件（syntax.md 第 17.6 节）：原型、用到的结构体这些的定义（名字照 basalt 的符号名，std 的叫 bs_ 加名字，
// 每个类型一层 #ifndef）、错误的编号；带 extern "C"，C++ 直接 include。pick 挑写进这个头文件的函数；一个都没有时是空的
std::string export_header(const hir::Program &P, const std::string &name, llvm::function_ref<bool(const hir::Function &)> pick);

} // namespace bs
