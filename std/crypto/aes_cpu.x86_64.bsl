// AES-GCM 要的指令（aes.bsl 用）：x86-64 的 AES-NI 和 PCLMULQDQ（别的架构的在 aes_cpu.aarch64.bsl、aes_cpu.bsl）

pub fn aes_require_cpu() void {
    if (!#cpu_supports("aes") or !#cpu_supports("pclmul")) #panic("std.crypto: AES-GCM needs the AES-NI and PCLMULQDQ instructions");
}
