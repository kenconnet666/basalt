// AES-GCM 要的指令（aes.bsl 用）：x86-64 的 AES-NI 和 PCLMULQDQ（别的架构的在 aes_cpu.aarch64.bsl、aes_cpu.bsl）

// 这个架构有 AES 的指令（编译期的常量：没有的架构上 aes.bsl 用 AES 内建的那几句不查、不生成，TLS 只协商 ChaCha20-Poly1305）
pub const aes_hw = true;

// 编译时要的特性：用到这些指令的函数都标上，互相才能内联
pub const aes_features = "aes,pclmul";

pub fn aes_require_cpu() void {
    if (!#cpu_supports("aes") or !#cpu_supports("pclmul"))
        #panic("std.crypto: AES-GCM needs the AES-NI and PCLMULQDQ instructions");
}
