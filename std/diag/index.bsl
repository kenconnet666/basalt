// std.diag（std.md 第 0.3 节）：日志（log）、测试的标签（test_tags）；测试的运行器、基准、模糊测试（runner、bench、fuzz）
// 由编译器在测试 / 基准 / 模糊测试的构建里读进来

pub import .log;
pub import .runtime.coro.{CoroHeader};
pub import .test_tags;
pub import .sym;
pub import .minidump;
pub import .debugger;
pub import .debugger_cli;
