// AES 的指令（aes.bsl 用）：别的架构（riscv64 的 RV64GC、loongarch64 这些）没有，用软件的（aes_soft.bsl）
// （x86-64、aarch64 的在 aes_cpu.x86_64.bsl、aes_cpu.aarch64.bsl）

// 没有 AES 的指令：aes.bsl 用 AES 内建的那几句在这些目标上不查、不生成（armv7 这种编译期就报不支持的也能编）
pub const aes_hw = false;
pub const aes_features = "";

pub fn aes_cpu_ready() bool { return false; }
