// basalt.driver：构建、热重载、模糊测试、工作区，命令（test-cases、docgen、explain、rewrite），常驻进程。别的包经这里 import（basalt.driver.<模块>）

pub import .bare;
pub import .build;
pub import .commands.cases;
pub import .commands.debug;
pub import .commands.inspect;
pub import .commands.docgen;
pub import .commands.explain;
pub import .commands.program;
pub import .commands.rewrite;
pub import .commands.wasm_test;
pub import .daemon.client;
pub import .daemon.protocol;
pub import .daemon.server;
pub import .fuzz;
pub import .hot;
pub import .workspace;
