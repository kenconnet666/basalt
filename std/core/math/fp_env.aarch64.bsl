// 浮点环境（simd.bsl 的 set_flush_denormals 用）：aarch64 的 FPCR（别的架构的在 fp_env.x86_64.bsl、fp_env.bsl）

const fpcr_fz: u64 = 1 << 24; // FPCR 的 FZ：输入、输出的非规格化都当 0

pub fn fp_set_flush(on: bool) void {
    const r = #read_fpcr();
    #write_fpcr(if (on) r | fpcr_fz else r & ~fpcr_fz);
}

pub fn fp_flush() bool {
    return #read_fpcr() & fpcr_fz != 0;
}
