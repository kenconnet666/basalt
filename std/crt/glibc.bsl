//! 链 glibc 的程序（x86_64 的 Linux，不管经 lld 还是自己的链接器）要 std 补的：启动时填 #cpu_supports 读的 __cpu_model（cpu_model.bsl）——
//! 登记在 .init_array 里，libc 在 main 以前调（同 libgcc 的 __cpu_indicator_init）。编译器在这样的构建里当运行时的叶子读进来

import .cpu_model;

fn init() void {
    cpu_model.detect_cpu();
}

@export("bs_cpu_model_init")
@section(".init_array")
const ctor: *fn () void = init;
