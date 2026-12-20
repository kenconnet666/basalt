<p align="center"><img src="assets/logo-wide.svg" alt="basalt" width="360"></p>

# basalt

basalt 是一门贴近 LLVM IR 的现代高性能编程语言。每个写法对着一段确定的 IR，看代码就能知道机器会做什么，性能和手写的底层代码同级；
同时写起来简洁，泛型、接口、编译期求值、协程、SIMD 都是语言本身的一部分，一个常驻进程包办编译、测试、格式化和编辑器支持。

```zig
import std.io;
import std.core.co;

const Shape = union(enum) {
    circle: f32,
    rect: struct { w: f32, h: f32 },

    pub fn area(self: Shape) f32 => switch (self) {
        .circle => |r| 3.14159 * r * r,
        .rect => |r| r.w * r.h,
    };
};

// 生成器：调用不跑体，for 一个个取
async fn squares(n: u32) co.Gen(u32) {
    for i in [0..n) { yield (i * i) as u32; }
}

pub fn main() void {
    const shapes = [_]Shape{ .{ .circle = 1.0 }, .{ .rect = .{ .w = 2, .h = 3 } } };
    var total: f32 = 0;
    for s in shapes { total += s.area(); }
    io.println($"total area {total}");
    var sum: u32 = 0;
    for x in squares(5) { sum += x; }
    io.println($"sum of squares {sum}");
}
```

## 特色

- **贴近 IR、行为显式**：没有会丢信息的隐式转换，没有隐藏的分配和异常；整数溢出 debug 档就停在那一行、release 档当成不会发生。
- **性能**：直接生成 LLVM IR，默认目标 x86-64-v3（AVX2）。`#Vector` / `#Matrix` 上的运算符原样就是 SIMD 运算；`@target` 多版本按这台机器的 CPU 特性自动挑；
  `@layout(.std430)` 的结构体和 GPU 缓冲的布局一致。无栈协程由编译器生成状态机。
- **错误处理**照 Zig：`return error.名字`（不用声明），返回类型写 `!T`；调用方用 `try` 交给上层、`catch` 就地处理或给后备值；对接住的错误 `switch` 时，会出哪几种由编译器推断。资源用 `defer` / `errdefer`，也可以用普通回调配对。
- **回调**统一写成 `|n| => n.xx` 或 `|n| => { … }`，无参数用 `|| => …`。循环写 `for n in items { … }`。
- **编译期**：编译期求值、类型函数、`#Struct` 这类反射、泛型和 `where` 约束。
- **接口**：同一个接口既能静态分派也能当接口值动态分派；`@derive(.eq, .hash, .format)`、运算符重载。
- **写 DSL** 用括号内的 lambda、查询和普通方法组合界面、事务与表格测试。
- **协程** 用 `async fn` 声明，`await` 等结果，`yield` 逐个交出值。支持 `await_all`、`await_any`、`await_sleep` 和 `await_timeout`。见[等待用例](tests/cases/run/await_forms.bsl)。
- **无缝调 C**：直接 import C 头文件，`export fn` 给 C 调；C / C++ 库经钩子和 basalt 共用内存、线程池、锁。
- **编译期能查的不留到运行时**：局部变量的地址逃出函数、资源漏放或者按值复制出来放两次，这类在编译期报（[docs/safety.md](docs/safety.md)）。
- **工具**：一个常驻进程管编译、测试、格式化、lint 和 LSP；并行编译；按函数热重载；内建测试（表测试、模糊测试、基准）；
  调试器里直接看 `.bsl`（Windows 的 CodeView、Linux 的 DWARF）；VS Code、JetBrains 插件。只装 basalt 的工具链就能编，不用另装 C 编译器。

## 和别的语言比

- **比 Zig**：有接口（静态、动态分派都行）、运算符重载、async / await 协程、查询写法；局部地址逃逸、资源漏放在编译期就报；常驻进程带 LSP 和按函数的热重载。
- **比 Rust**：不用借用检查器、写法和 C 一样直接，编译快；和 C 互通不用写绑定层，直接 import 头文件；编译期求值就是普通的代码。
- **比 C#**：没有 GC 和运行时，值类型、内存布局、SIMD 都由写的人定，性能和 C 同级；协程、查询写法、接口照样有。
- **比 C3**：多了接口、协程、编译期的安全检查、`@target` 多版本和 GPU 布局，工具链里带着测试运行器、LSP、热重载。

平台：Windows x64、Linux x86_64；别的系统和 CPU 架构在做，放在 GitHub 的 CI 上验证。

## 文档

- 写法：[docs/syntax.md](docs/syntax.md)
- 语言怎么贴着 LLVM 做：[docs/llvm.md](docs/llvm.md)
- 模块、包、测试、构建：[docs/build.md](docs/build.md)
- 标准库：[docs/std.md](docs/std.md)
- 编译期的安全检查：[docs/safety.md](docs/safety.md)
- 常驻进程（编译、测试、LSP 一个进程）：[docs/daemon.md](docs/daemon.md)
- 参与开发（目录、构建、测试）：[docs/compiler.md](docs/compiler.md)、进度 [docs/plan.md](docs/plan.md)、约定 [AGENTS.md](AGENTS.md)

许可：Apache-2.0。
