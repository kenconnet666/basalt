# BIR 与机器码后端的源码参考

从 [自主工具链路线](toolchain.md) 第三、四阶段进入这里。用户要求参考 .NET、JVM、JavaScript 和其他能生成机器码的语言。
下面是本地 `C:\code\refs` 中检查过的源码快照。修订号标识观察点，源码目录只读，不参与 Basalt 构建。每行最后一列是自己的实验建议，不是上游承诺的性能结果。

## 1. 先选问题，再找实现

| 实现与修订 | 相对仓库根的源码 | 给 Basalt 的对照实验 |
|---|---|---|
| [.NET RyuJIT](https://github.com/dotnet/runtime/blob/main/docs/design/coreclr/jit/ryujit-overview.md) `dotnet-runtime@46c992c6f252` | `src/coreclr/jit/lower.cpp`、`lsra.cpp` | 在寄存器分配前列出定寄存器、调用破坏集、临时寄存器。用同时有除法、移位和 C 调用的函数验证 |
| .NET NativeAOT 同上 | `src/coreclr/tools/aot/ILCompiler.RyuJit/Compiler/RyuJitCompilation.cs` 的 `CompileMethod` 和 `EmitObject` 调用点 | 单个函数只交付代码、数据、符号引用和元数据；独立测试 JIT 装载和离线对象写出是否能共用结果 |
| [OpenJDK HotSpot](https://github.com/openjdk/jdk/tree/master/src/hotspot/share) `jdk@186489b55b5d` | `src/hotspot/share/c1/c1_LinearScan.cpp`、`opto/matcher.cpp`、`opto/chaitin.cpp` | 用同一控制流分别统计快速分配所需时间、溢出到栈的次数和代码体积；C2 的匹配与分配作为后续优化参照 |
| [V8](https://v8.dev/blog/maglev) `v8@77a0656d009c` | `src/baseline/baseline-compiler.cc`、`src/maglev/maglev-regalloc.cc`、`src/compiler/backend/instruction-selector.cc` | 从直接生成、合流处的 `MergeRegisterValues` 到指令选择，比较菱形分支和循环回边的寄存器搬移 |
| [JavaScriptCore](https://webkit.org/docs/b3/assembly-intermediate-representation.html) `WebKit@a6331649580b` | `Source/JavaScriptCore/b3/B3LowerToAir.cpp`、`air/AirAllocateRegistersByGreedy.cpp` | 研究带类型的值何时变成目标操作数。用同一条寻址表达式验证可折叠内存操作和必须单独装载两种情况 |
| [SpiderMonkey](https://firefox-source-docs.mozilla.org/js/MIR-optimizations/index.html) `firefox@6d6f414f5eda` | `js/src/jit/Lowering.cpp`、`BacktrackingAllocator.cpp`、`BaselineCodeGen.cpp` | 对高寄存器压力的循环比较整段溢出和拆分活跃区间的代价，并检查拆分后调试变量位置 |
| [Wasmtime](https://docs.wasmtime.dev/api/wasmtime/enum.Strategy.html) `wasmtime@f9a5de658c27` | `cranelift/codegen/src/machinst/lower.rs`、`buffer.rs`、`winch/codegen/src/codegen/mod.rs` | 让代码缓冲区负责标签、分支距离与修补。测短跳转变长时行表、重定位和展开范围是否仍正确 |
| [Go](https://github.com/golang/go/tree/master/src/cmd/compile/internal/ssa) `go@51b09dc77e63` | `src/cmd/compile/internal/ssa/regalloc.go`、`compile.go`、`src/cmd/link/internal/ld/pe.go` | 对循环、回边与块边界寄存器状态做小用例；PE 写出另用系统加载器核对 |
| [Zig](https://codeberg.org/ziglang/zig) `zig@7d78b5fb5a8a` | `src/codegen/x86_64/Lower.zig`、`Encoding.zig`、`Emit.zig` | 先逐指令比较编码和修补，再测函数编译吞吐；`lib/std/Io/Threaded.zig` 另供[系统 API 选层](std.md)参考 |
| [Rust](https://github.com/rust-lang/rust/tree/master/compiler/rustc_codegen_ssa) `rust@063219d04d8b` | `compiler/rustc_codegen_ssa/src/traits/builder.rs`、`traits/mod.rs` | 审查接口中是否泄漏了特定后端的句柄和布局；用实际第二实现验证抽象边界 |
| [LLVM](https://github.com/llvm/llvm-project) `llvm-project@6532c21545b7` | `llvm/lib/DebugInfo/CodeView`、`llvm/lib/DebugInfo/PDB/Native`、`lld/COFF`、`lld/ELF` | 保留现有编译结果作为参照，比较记录、重定位、实际执行和调试器行为 |

## 2. 其他生成机器码的路线

| 实现与修订 | 本地源码 | 适合检验的问题 |
|---|---|---|
| [LuaJIT](https://github.com/LuaJIT/LuaJIT) `luajit@b82d612fe6d4` | `src/lj_asm.c` 中的 `ra_spill`、`ra_evict` 和 `src/lj_asm_x86.h` | 小型后端怎样处理寄存器不足；用重复使用的值检验重载次数 |
| [Luau](https://github.com/luau-lang/luau/tree/master/CodeGen) `luau@d87dca357ec3` | `CodeGen/src/IrRegAllocX64.cpp`、`IrLoweringX64.cpp` | 将最晚再次使用的值移到栈上，与简单按顺序分配比较 |
| [CPython](https://github.com/python/cpython/tree/main/Tools/jit) `cpython@3decad03b0e9` | `Tools/jit/_stencils.py`、`jit_infra.md` | 模板预编译和填槽适用于哪些高频、固定形状的代码；比较生成耗时和模板体积 |
| [Ruby YJIT](https://github.com/ruby/ruby/tree/master/yjit/src) `ruby@2d696073dae3` | `yjit/src/virtualmem.rs`、`codegen.rs` | 比较按页提交、代码生命周期与回收；检查旧热重载帧仍在执行的情况 |
| [Erlang/OTP BeamAsm](https://github.com/erlang/otp/tree/master/erts/emulator/beam/jit) `otp@ab174e87f84f` | `erts/emulator/beam/jit/beam_jit_register_cache.hpp`、`beam_jit_metadata.cpp` | 验证调用后需要失效的寄存器缓存，以及地址到源函数的映射 |
| [PHP OPcache](https://github.com/php/php-src/tree/master/ext/opcache/jit) `php-src@ad957e5454ab` | `ext/opcache/jit/zend_jit_ir.c`、`zend_jit_trace.c` | 把运行时辅助调用与 IR 构造分开，检查调用约定和异常路径 |
| [Dart](https://github.com/dart-lang/sdk/tree/main/runtime/vm/compiler/backend) `dart-sdk@ed1902fe5a16` | `runtime/vm/compiler/backend/flow_graph_compiler.cc`、`flow_graph_compiler_arm64.cc` | 追踪一个源码位置在调用、跳转和异常路径中的机器码范围 |

## 3. 采用前的取舍

- BIR 面向静态类型和显式行为，先解决有类型的值、控制流和内存操作。JS 引擎的形状守卫、类型反馈、去优化，托管环境的 GC 栈图、对象布局、解释器切换，都需要独立的 Basalt 用例才能引入。
- 最先比较三个程序。其一是带溢出检查的整数循环，其二是跨 C 调用传结构体并返回，其三是异常或提前返回时执行清理。每个程序都在同一目标、相同调试档和缓存状态下比较。
- 记录编译耗时、峰值内存、机器码大小、运行耗时、寄存器溢出和变量可见性。先验证结果、ABI、调试和展开，再选优化。源码参考不等于性能实测。
- 新算法遵守上游许可并保留署名。先从当前工程的约束写出数据流和测试，再决定是否需要共享抽象；本地参考仓库不作为源码或二进制依赖。
