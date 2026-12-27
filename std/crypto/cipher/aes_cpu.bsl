// AES-GCM 要的指令（aes.bsl 用）：别的架构（riscv64 的 RV64GC、loongarch64 这些）没有 AES 的指令，软件的 AES 还没做
// （x86-64、aarch64 的在 aes_cpu.x86_64.bsl、aes_cpu.aarch64.bsl）

// 没有 AES 的指令：aes.bsl 用 AES 内建的那几句在这些目标上不查、不生成（armv7 这种编译期就报不支持的也能编），TLS 只协商 ChaCha20-Poly1305
pub const aes_hw = false;
pub const aes_features = "";

pub fn aes_require_cpu() void {
    #panic("std.crypto: AES-GCM needs AES instructions (x86 AES-NI or the ARMv8 crypto extension); this architecture has none and software AES isn't written yet");
}
