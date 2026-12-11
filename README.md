# basalt

一门贴近 C 的编程语言：编译器（C++）直接生成 LLVM IR，常驻进程里带着 clang / LLVM 管编译、测试、热重载、LSP；调试器里直接看 `.bsl` 源码。
行为显式（看代码能猜出等价的 C）、编译快、直接调 C、导出给 C（C++ 经 C 接口，C / C++ 库经钩子共用我们的内存、线程池、锁）；有泛型、接口、运算符重载、错误值、`defer` / `errdefer`、
查询写法（LINQ）、尾随块和 lambda 写 DSL、编译期求值和类型函数、无栈协程（LLVM 的协程 pass）、`#Vector` / `#Matrix`，热重载按函数打补丁。

- 写法和等价的 C：[docs/syntax.md](docs/syntax.md)
- 语言怎么贴着 LLVM 做：[docs/llvm.md](docs/llvm.md)
- 常驻进程和进程内的 clang / LLVM：[docs/daemon.md](docs/daemon.md)
- 模块、包、测试、构建：[docs/build.md](docs/build.md)
- 标准库和底层的 C 库：[docs/std.md](docs/std.md)
- 编译器工程（目录、构建、测试）：[docs/compiler.md](docs/compiler.md)
- 进度：[docs/plan.md](docs/plan.md)
- 项目约定：[AGENTS.md](AGENTS.md)

前身：生成 C 的版本存档在 `C:\code\basalt-c`（标签 `c-final`、`pre-reinit`），第一版实现（直接接 LLVM）在 `C:\code\basalt-llvm`（标签 `llvm-final`），
C++ 版的引擎和编辑器在 `C:\code\basalt-cpp`（标签 `cpp-final`）。

许可：Apache-2.0。
