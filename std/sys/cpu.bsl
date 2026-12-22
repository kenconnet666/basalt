// aarch64 的 CPU 特性（#cpu_supports、simd.has、@target 的版本挑选都落到生成的代码调 bs_cpu_has_arm）：
// id 是 selfhost/front/sema/builtins.bsl 的 arm_features 的下标，下面三张表的次序要和它一样。
// 宿主运行时的一部分（load 单独读进来，同 startup）：只依赖 builtin 和系统的接口
import builtin;

export fn bs_cpu_has_arm(id: i32) i32 {
    if (builtin.arch != "aarch64" or id < 0) return 0;
    const i = id as usize;
    if (builtin.os == .macos) {
        if (i >= sysctl_names.len or sysctl_names[i][0] == 0) return 0;
        var v: i32 = 0;
        var len: usize = #size_of(i32);
        return if (sysctlbyname(sysctl_names[i], &v, &len, null, 0) == 0 and v != 0) 1 else 0;
    } else if (builtin.os == .windows) {
        if (i >= windows_pf.len or windows_pf[i] == 0) return 0;
        return if (IsProcessorFeaturePresent(windows_pf[i]) != 0) 1 else 0;
    } else if (builtin.os == .linux or builtin.os == .android) {
        if (i >= hwcap.len) return 0;
        const word = getauxval(if (hwcap[i][0] == 2) 26 else 16); // AT_HWCAP2、AT_HWCAP
        return ((word >> hwcap[i][1]) & 1) as i32;
    }
    return 0; // 别的系统（FreeBSD……）还没接：都当没有，走默认的版本
}

// macOS 的 sysctl 名字；空的是它不报的（sm4、sve、sve2、rng、mte）
const sysctl_names = [_][*:0]const u8{
    "hw.optional.floatingpoint", "hw.optional.AdvSIMD",         "hw.optional.arm.FEAT_AES",   "hw.optional.arm.FEAT_PMULL",
    "hw.optional.arm.FEAT_SHA1", "hw.optional.arm.FEAT_SHA256", "hw.optional.armv8_crc32",    "hw.optional.arm.FEAT_LSE",
    "hw.optional.arm.FEAT_FP16", "hw.optional.arm.FEAT_RDM",    "hw.optional.arm.FEAT_JSCVT", "hw.optional.arm.FEAT_FCMA",
    "hw.optional.arm.FEAT_LRCPC", "hw.optional.arm.FEAT_SHA3",  "",                           "hw.optional.arm.FEAT_DotProd",
    "",                          "hw.optional.arm.FEAT_DIT",    "hw.optional.arm.FEAT_SB",    "",
    "hw.optional.arm.FEAT_I8MM", "hw.optional.arm.FEAT_BF16",   "",                           "hw.optional.arm.FEAT_BTI",
    "",                          "hw.optional.arm.FEAT_SME",
};

// Windows 的 IsProcessorFeaturePresent（winnt.h 的 PF_ARM_*）；0 是 Windows 不报的特性（rdm、fcma、sm4、dit、sb、rng、bti、mte），当没有
const windows_pf = [_]u32{
    29, 19, 30, 30, 30, 30, 31, 34, 67, 0, 44, 0, 45, 64, 0, 43, 46, 0, 0, 47, 66, 68, 0, 0, 0, 70
};

// 内核的 arch/arm64/include/uapi/asm/hwcap.h（安卓同）：{ 1 是 AT_HWCAP、2 是 AT_HWCAP2，第几位 }
const hwcap = [_][2]u6{
    .{ 1, 0 },  .{ 1, 1 },  .{ 1, 3 },  .{ 1, 4 },  .{ 1, 5 },  .{ 1, 6 },  .{ 1, 7 },  .{ 1, 8 },  .{ 1, 9 },
    .{ 1, 12 }, .{ 1, 13 }, .{ 1, 14 }, .{ 1, 15 }, .{ 1, 17 }, .{ 1, 19 }, .{ 1, 20 }, .{ 1, 22 }, .{ 1, 24 },
    .{ 1, 29 }, .{ 2, 1 },  .{ 2, 13 }, .{ 2, 14 }, .{ 2, 16 }, .{ 2, 17 }, .{ 2, 18 }, .{ 2, 23 },
};

extern fn sysctlbyname(name: [*:0]const u8, out: *i32, len: *usize, new: ?*anyopaque, new_len: usize) i32;
extern fn IsProcessorFeaturePresent(feature: u32) i32;
extern fn getauxval(kind: usize) usize;
