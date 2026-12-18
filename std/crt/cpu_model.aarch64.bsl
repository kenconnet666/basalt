//! #cpu_supports 在 aarch64 上不读 __cpu_model（那是 x86 的 cpuid 结果，cpu_model.bsl）：进程入口照样调 detect_cpu，这里什么都不做
pub fn detect_cpu() void {}
