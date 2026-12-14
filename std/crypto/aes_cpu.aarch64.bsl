// AES-GCM 要的指令（aes.bsl 用）：ARMv8 的加密扩展，AESE / AESMC 和 PMULL（Apple M1 起、Neoverse 都有）
// （别的架构的在 aes_cpu.x86_64.bsl、aes_cpu.bsl）

pub fn aes_require_cpu() void {
    if (!#cpu_supports("aes") or !#cpu_supports("pmull")) #panic("std.crypto: AES-GCM needs the ARMv8 AES and PMULL instructions");
}
