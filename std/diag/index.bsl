// std.diag（std.md 第 0.3 节）：日志（log）、测试的标签（test_tags）；测试的运行器、基准、模糊测试（runner、bench、fuzz）
// 由编译器在测试 / 基准 / 模糊测试的构建里读进来

pub import .log;
pub import .safe_point; // 热重载：程序自己定什么时候装补丁
pub import .testing.test_tags;
pub import .sym;
pub import .minidump;
pub import .debugger;
pub import .debugger.cli as debugger_cli;
