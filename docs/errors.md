# 空值、异常和清理

用户 2026-12-16 定的写法。**还没实现**：编译器和现有源码仍是 [syntax.md](syntax.md) 第 9、10 节那一套，实现时按这里改写那两节，这篇随之并进去。进度记在 [plan.md](plan.md)。

## 1. 用户定的

- 可空类型写 `?T`。
- 出错走异常：用户自己定义异常枚举，`throw` 抛出，`try` / `catch` 处理；**函数签名上不声明**会抛什么。
- 清理用 `defer` / `errdefer`（照 Zig），不要 `finally`，也不要 `try (… using …)`。
- 取消 `orelse` 和后备值的写法。取舍标准是语法优雅，不是字数少。
- 抛出以后要能指出层层调用的位置。
- 删掉 `|v|` 捕获，改用判空后缩小类型和 `is T name`；可选链 `?.` 保留。
- 删掉 `.?`，断定非空只用 `.!`。
- 异常可以带数据，任何类型都能抛。限制：数据里不许有指向局部变量的指针或切片；大小有上限，超了编译报错。
- `.!` 保留，失败时结束程序（panic），不抛异常；要能接住的失败写 `throw`。
- 随之删掉签名里的 `!E`、`E!T`、`error{…}`、`anyerror`。

```zig
const FsError = enum { not_found, denied };

fn load(a: mem.Allocator, path: []const u8) Model {
    var m = Model.init(a);
    errdefer m.deinit(a);       // 出错离开才释放，成功则交给调用方
    m.read(path);               // 抛出时自动传给上层
    return m;
}

fn start(a: mem.Allocator, path: []const u8) void {
    try {
        var m = load(a, path);
        defer m.deinit(a);
        run(m);
    } catch (FsError e) {
        report(e);
    } catch (e) {
        fatal(#error_name(e));
    }
}
```

## 2. 自己定的做法（实现时照这个，发现不合适再提）

- **实现不用异常展开**：编译器按整个程序推断哪些函数会抛出，抛出经一个专用寄存器返回，调用后检查；不会抛的调用没有开销。
  理由：2026-12-16 用 llvm-mingw 的 clang 量过 10 层调用的 C++ 版，成功路径异常展开 18 ns、返回值检查 28 ns，抛出时 5200 ns 对 28 ns（只说明量级）；
  裸机、协程、JIT 和自研后端都不用展开器。
- 自己定的上限数值先取 64 字节，实现时量过再调；异常经寄存器和固定缓冲传递，不在堆上分配。
- 函数指针、接口调用看不到目标，按“可能抛出”处理。导出给 C 的函数可能抛出时编译报错。
- `panic` 仍表示程序的 bug，不能被 `catch`。
- `.!` 用在 `?T` 上，Debug 和 Release 都检查。任务池在任务边界拦住单个任务的 panic 还没设计。
- `defer` 在离开所在块时执行，顺序与声明相反；里面不许 `throw`、`return`、`break`。
- 只在真正抛出时记录调用位置，Debug 默认开，Release 加开关；跨协程和线程在 `await`、`join` 处接着记。
- 协程里抛出的在 `await` 处重新抛出，线程里的在 `join` 处抛出，没人 `join` 的按 panic 处理。

## 3. 还没定的

- `catch (类型 名字)` 的确切语法，一个分支能否列多个类型。
- 普通联合 `A | B` 和 `switch` 按类型分支保持不变；`?T` 和 `T | null` 合成一个类型的细节。

## 4. 代价

- 源码里看不出哪一行可能退出；靠编辑器提示补。
- 不再强制处理错误，新增一种异常时调用方不会收到编译错误。
- 某个函数从不抛变成会抛时调用约定改变，热重载要重新构建。
