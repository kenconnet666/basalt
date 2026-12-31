//*
#cpu_supports 读的 __cpu_model 是 x86 的 cpuid 结果（cpu_model.x86_64.bsl）；别的架构上进程入口照样调 detect_cpu，这里什么都不做
*//
pub fn detect_cpu() void {}
