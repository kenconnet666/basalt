//*
裸的 WebAssembly：--target=wasm32-none（网页里跑，2026-12-28）、wasm64-none（memory64，2026-12-18；WASI 没有 64 位的 C 库，所以不经 WASI）。
没有系统：输出、退出、钟、随机数经宿主给的几个导入（模块 env 的 basalt_*；网页里是编出来放在旁边的那份 .js，也就是这里的 page.js，
测试时 tools/ci/wasm_run.mjs 在 Node 里给）。std.io 的打印也走它，平时 import std.io 就行。
编译器总把这个包的 rt.bsl（入口 _start、panic 和错误的报告）、builtins.bsl（memcpy 这几个）读进来，不用 import；
写程序时 import 它用输出、退出：

    import std.wasm;

    pub fn main() void {
        wasm.print("hello from wasm64\n");
    }

堆：std.core.mem 的系统分配器（c_allocator）在这个目标上是线性内存里的堆（memory.grow 多要页，std/core/mem/wasm_heap.bsl）。
*//

import .host;

// 宿主的输出、退出（host.bsl）
pub const print = host.print;
pub const eprint = host.eprint;
pub const exit = host.exit;
