//! wasm32-wasi 上不链 C 库（toolchain.md 第 3 节的 ④）：进程入口 _start、exit。std 用到的 C 库函数在 wasi/（WASI 的导入写的一个
//! 小 C 库：文件经 preopen 的目录、memory.grow 的堆、时钟、随机数……），不要 wasi-libc。和别的系统共用的（atexit、strlen）在 libc.bsl。

import ..libc.common as libc; // 单独读进来的运行时模块：名字要显式导入
import ..wasi.wasi;
import ..wasi.sys;
import ..wasi.file;

@link_name("__main_argc_argv") extern fn main(argc: i32, argv: ?[*]?[*:0]u8) i32; // 编译器生成的 C 的 main（调 bs_rt_init、程序的 main）：wasm 上同 clang 叫这个名字
extern fn __wasm_call_ctors() void; // wasm-ld 合成的：跑 .init_array 的那些

export fn _start() void {
    __wasm_call_ctors();
    sys.init_args();
    sys.init_preopens();
    file.init_stdio();
    exit(main(#bit_cast(i32, sys.argc), sys.argv));
}

// C 库的 exit：倒着跑 atexit 登记的，结束进程（标准输出没有攒着的）
export fn exit(code: i32) noreturn {
    libc.run_atexit();
    wasi.proc_exit(#bit_cast(u32, code));
}

export fn _exit(code: i32) noreturn {
    wasi.proc_exit(#bit_cast(u32, code));
}
