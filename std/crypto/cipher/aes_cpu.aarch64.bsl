// AES、GHASH 要的指令（aes.bsl 用）：ARMv8 的加密扩展，AESE / AESMC 和 PMULL（Apple M1 起、Neoverse 都有）
// （别的架构的在 aes_cpu.x86_64.bsl、aes_cpu.bsl）

// 这个架构有 AES 的指令（见 aes_cpu.x86_64.bsl 的 aes_hw）
pub const aes_hw = true;

// 编译时要的特性：用到这些指令的函数都标上，互相才能内联
pub const aes_features = "aes";

// 现在这台机器真的有（关掉了 AES-NI 的虚拟机没有：用 aes_soft.bsl）
pub fn aes_cpu_ready() bool {
    return #cpu_supports("aes") and #cpu_supports("pmull");
}
