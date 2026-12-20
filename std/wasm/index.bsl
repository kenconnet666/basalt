//*
裸的 WebAssembly（--target=wasm64-none：memory64，自己定的 2026-12-18；WASI 没有 64 位的 C 库，所以不经 WASI）。
没有系统：输出、退出经宿主给的两个导入（模块 env 的 basalt_write、basalt_exit；tools/ci/wasm_run.mjs 在 Node 里给）。
编译器总把这个包的 rt.bsl（入口 _start、panic 和错误的报告）、builtins.bsl（memcpy 这几个）读进来，不用 import；
写程序时 import 它用输出、退出：

    import std.wasm;

    pub fn main() void {
        wasm.print("hello from wasm64\n");
    }

堆：std.core.mem 的系统分配器（c_allocator）在这个目标上是线性内存里的堆（memory.grow 多要页，std/core/mem/wasm_heap.bsl）。
还没有的（plan.md 的 WebAssembly 一行）：浏览器里的宿主。
*//

import .host;

// 宿主的输出、退出（host.bsl）
pub const print = host.print;
pub const eprint = host.eprint;
pub const exit = host.exit;
