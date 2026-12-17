# 空值、错误和清理

用户 2026-12-16 定的写法。**还没实现**：编译器和现有源码仍是 [syntax.md](syntax.md) 第 9、10 节那一套，实现时按这里改写那两节，这篇随之并进去。进度记在 [plan.md](plan.md)。

## 1. 用户定的

**空值**

- 可空类型写 `?T`。
- 可选链 `?.` 保留。
- `a ?? b`：`a` 没有值时取 `b`。`b` 可以是值，也可以是离开语句（`return`、`break`、`continue`、`throw`）。（用户 2026-12-16 看过实际迁移后定，取代“删掉后备值”的决定。）
- 删掉 `orelse` 这个词、`|v|` 捕获和 `.?`。改用 `??`、判空后缩小类型、`is T name`。
- 判空缩小对 `const`、形参和 `var` 都生效，`and`、`or` 两边也算。`var` 赋了可能为空的值以后失效；对它取过地址、闭包里给它赋值、或经闭包读外层的 `var`，不缩小。字段不缩小。

**错误**（照 Zig：错误是返回值，调用处写明怎么办）

- 返回类型写 `!T`，错误种类由编译器推断；要写全时写 `T | !E1 | !E2`。
- 又可能出错又可能没有值写 `!?T`（先 `try`，再 `??`）；`?!T` 编译报错。
- `try f()` 把错误传给上层，`catch |e|` 就地处理。漏处理编译报错。
- `throw x` 产生错误。任何类型都能抛，可以带数据。
- 接住以后用 `e is 枚举 名` 认出是哪一种并取回枚举值（已实现：普通枚举；带数据的类型还没有）。
- `catch` 不给后备值。需要成功值时分支必须离开（`return`、`break`、`continue`、`throw`）；`!void` 的调用没有值要给，记下错误后可以接着往下走。要换一个值时对整个结果写 `switch`。
- 删掉 `E!T`、`error{…}`、`anyerror`。
- 要能指出错误层层经过的调用位置。

**清理和停止**

- `defer` / `errdefer`（照 Zig），不要 `finally`，也不要 `try (… using …)`。
- `.!` 保留，失败时结束程序（panic），不能接住；要能接住的失败写 `throw`。

取舍标准是语法优雅，不是字数少。

```zig
const FsError = enum { not_found, denied };
const BadDigit = struct { at: usize, found: u8 };

fn load(a: mem.Allocator, path: []const u8) !Model {
    var m = try Model.init(a);
    errdefer m.deinit(a);          // 出错离开才释放，成功则交给调用方
    if (path.len == 0) throw FsError.not_found;
    try m.read(path);
    return m;
}

fn start(a: mem.Allocator, path: []const u8) void {
    var m = load(a, path) catch |e| {
        switch (e) {
            FsError f => report(f),
            BadDigit d => print($"第 {d.at} 个字符不对"),
        }
        return;
    };
    defer m.deinit(a);
    run(&m);
}
```

## 2. 自己定的做法（实现时照这个，发现不合适再提）

- 带数据的错误不许含指向局部变量的指针或切片；大小有上限，超了编译报错。上限先取 64 字节，实现时量过再调。传递时不在堆上分配。
- `defer` 在离开所在块时执行，顺序与声明相反；里面不许 `throw`、`return`、`break`。
- `.!` 用在 `?T` 上，Debug 和 Release 都检查。
- 错误返回追踪沿用现有做法（Debug 记录），跨协程和线程在 `await`、`join` 处接着记。

## 3. 推断不了和跨边界的情况（用户 2026-12-16 定）

- 函数指针、接口方法、递归函数推断不了错误种类：这些位置的 `!T` 表示任意错误，对它 `switch` 必须有 `else`；要收窄时写全 `T | !E1 | !E2`。
- 泛型回调：按每个实例推断回调抛的种类，源码里不用写。
- 导出给 C 的函数（`export fn`）不能返回错误，编译报错；函数里自己 `catch`，转成返回码或出参。
- 任务池不在任务边界拦 panic，整个进程结束；要能接住的失败写 `throw`。
