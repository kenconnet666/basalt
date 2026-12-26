<p align="center"><img src="assets/logo-wide.svg" alt="basalt" width="360"></p>

# basalt

basalt 是一门贴近 LLVM IR 的现代高性能编程语言。每个写法对着一段确定的 IR，看代码就能知道机器会做什么，性能和手写的底层代码同级；
同时写起来简洁，泛型、接口、编译期求值、协程、SIMD 都现成，一套工具包办编译、测试、调试、剖析、格式化和编辑器支持。编译器是 basalt 自己写的。

```zig run
import std.io;
import std.core.co;

const Shape = union(enum) {
    circle: f32,
    rect: struct { w: f32, h: f32 },

    pub fn area(self: Shape) f32 {
        return switch (self) {
            .circle => |r| 3.14159 * r * r,
            .rect => |r| r.w * r.h,
        };
    }
};

// 生成器：跑在自己的栈上，交出一个值就停下，等下次来取
fn squares(y: *co.Yielder(u32), n: u32) !void {
    for i in [0..n) { try y.put(i * i); }
}

pub fn main() void {
    const shapes = [_]Shape{ .{ .circle = 1.0 }, .{ .rect = .{ .w = 2, .h = 3 } } };
    var total: f32 = 0;
    for s in shapes { total += s.area(); }
    io.println($"total area {total:.3}");
    var sum: u32 = 0;
    for x in co.generator(u32, .{}, squares, .{5 as u32}) { sum += x; }
    io.println($"sum of squares {sum}");
}
```

```text
total area 9.142
sum of squares 30
```

**从 [入门](docs/tour.md) 看起**：半小时，从一个文件讲到带测试、并发和 C 库的项目，每段代码都能直接跑。

## 特色

- **贴近 IR、行为显式**：没有会丢信息的隐式转换，没有隐藏的分配和异常；整数溢出、越界在 debug 档就停在那一行。
- **性能**：直接生成 LLVM IR，默认目标 x86-64-v3（AVX2）。`#Vector` / `#Matrix` 上的运算符原样就是 SIMD 运算；`@target` 多版本按这台机器的 CPU 特性自动挑；
  `@layout(.std430)` 的结构体和 GPU 缓冲的布局一致，计算核也能用 basalt 写（编成 SPIR-V）。
- **错误处理**：`return error.名字`（不用声明），返回类型写 `!T`；调用方用 `try` 交给上层、`catch` 就地处理或给后备值；会出哪几种由编译器推断。
  出错时打得出是从哪几行一路交上来的，发布版也有。资源用 `defer` / `errdefer`。
- **回调**统一写成 `|n| => n.xx` 或 `|n| => { … }`；循环写 `for n in items { … }`，`seq` 的一节节合成一个循环、不分配。
- **编译期**：编译期求值、类型函数、`#Struct` 这类反射、泛型和 `where` 约束。
- **接口**：按有没有那些方法算满足，同一个接口既能静态分派也能当值动态分派；`@derive(.eq, .hash, .format)`、运算符重载。
- **并发**：线程、任务池、有栈协程；函数不分同步和异步，等 IO 的函数收一个 `Io`，在事件循环上就是让出协程。
- **无缝调 C**：直接 import C 头文件，`export fn` 给 C 调；C / C++ 库经钩子和 basalt 共用内存、线程池、锁。
- **编译期能查的不留到运行时**：局部变量的地址逃出函数、资源漏放或者按值复制出来放两次，这类在编译期报（[docs/safety.md](docs/safety.md)）。
- **工具**：自己的调试器（断点、时间花在哪、内存谁占着、卡住的程序停在哪，发布版的程序也行）；按函数热重载；内建测试（表测试、模糊测试、基准）；
  报错说得出该怎么写，多半带一键套用的改法；VS Code、JetBrains 插件，给代理用的 MCP。只装 basalt 的工具链就能编，不用另装 C 编译器。

## 和别的语言比

- **比 Zig**：有接口（静态、动态分派都行）、运算符重载、有栈协程；局部地址逃逸、资源漏放在编译期就报；自带调试器、剖析、LSP 和按函数的热重载。
- **比 Rust**：不用借用检查器、写法和 C 一样直接，编译快；和 C 互通不用写绑定层，直接 import 头文件；编译期求值就是普通的代码。
- **比 C#**：没有 GC 和运行时，值类型、内存布局、SIMD 都由写的人定，性能和 C 同级；协程、按一节节处理数据、接口照样有。
- **比 C3**：多了接口、协程、编译期的安全检查、`@target` 多版本和 GPU 布局，工具链里带着测试运行器、LSP、热重载。

平台：Windows x64、Linux x86_64；别的系统和 CPU 架构在做，放在 GitHub 的 CI 上验证。

## 文档

- 入门：[docs/tour.md](docs/tour.md)
- 写法：[docs/syntax.md](docs/syntax.md)
- 标准库：[docs/std.md](docs/std.md)
- 模块、包、测试、构建、调试：[docs/build.md](docs/build.md)
- 编译期的安全检查：[docs/safety.md](docs/safety.md)
- 语言怎么贴着 LLVM 做：[docs/llvm.md](docs/llvm.md)
- 常驻进程（编译、测试、LSP 一个进程）：[docs/daemon.md](docs/daemon.md)
- 参与开发（目录、构建、测试）：[docs/compiler.md](docs/compiler.md)、进度 [docs/plan.md](docs/plan.md)、约定 [AGENTS.md](AGENTS.md)

许可：Apache-2.0。
