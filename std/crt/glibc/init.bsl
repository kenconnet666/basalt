//! 链 glibc 的程序（x86_64 的 Linux，不管经 lld 还是自己的链接器）要 std 补的：启动时填 #cpu_supports 读的 __cpu_model（cpu_model.bsl）——
//! 登记在 .init_array 里，libc 在 main 以前调（同 libgcc 的 __cpu_indicator_init）。编译器在这样的构建里当运行时的叶子读进来；
//! 放在子目录里、不算 std.crt 这个包的模块（不链 C 库的构建读这个包时不编它：静态链接没有调 .init_array 的启动代码）

import builtin;
import ..cpu_model;

// 导出：只从全局常量的初值引用的私有函数 LLVM 那边不生成定义（同 std.cortex_m 的向量表指的都是导出的函数）
export fn bs_cpu_model_init() void {
    cpu_model.detect_cpu();
}

// 只有 x86_64 的 Linux 用得上；别的目标上（检查整个 std.crt 时）也写得出合法的节名：Mach-O 的构造函数表在 __DATA,__mod_init_func
@export("bs_cpu_model_ctor")
@section(if (builtin.os == .macos) "__DATA,__mod_init_func" else ".init_array")
const ctor: *fn () void = bs_cpu_model_init;
