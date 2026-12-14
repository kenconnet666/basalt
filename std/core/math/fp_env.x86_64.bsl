// 浮点环境（simd.bsl 的 set_flush_denormals 用）：x86-64 的 MXCSR（别的架构的在 fp_env.aarch64.bsl、fp_env.bsl）

const ftz_daz: u32 = 0x8040; // MXCSR 的 FTZ（第 15 位）、DAZ（第 6 位）

pub fn fp_set_flush(on: bool) void {
    const m = #read_mxcsr();
    #write_mxcsr(if (on) m | ftz_daz else m & ~ftz_daz);
}

pub fn fp_flush() bool {
    return #read_mxcsr() & ftz_daz == ftz_daz;
}
