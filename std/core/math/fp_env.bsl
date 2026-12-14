// 浮点环境（simd.bsl 的 set_flush_denormals 用）：riscv64 的 fcsr、loongarch64 的 fcsr0 这些没有把非规格化数当 0 的模式，
// 一直按 IEEE 算（x86-64、aarch64 的在 fp_env.x86_64.bsl、fp_env.aarch64.bsl）

pub fn fp_set_flush(on: bool) void {
    _ = on;
}

pub fn fp_flush() bool {
    return false;
}
