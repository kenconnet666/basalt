// 各架构的 CPU 特性名（LLVM 的叫法）：#cpu_supports、@target(.{ … }) 认的，运行时的表里是第几位

import .target as platform;

// wasm 的特性（LLVM 的 WebAssembly 后端认的名字；运行时 #cpu_supports 查不了：wasm 里没有 cpuid，按编的时候定）
const wasm_features = [_][]const u8{
    "simd128", "relaxed-simd", "bulk-memory", "sign-ext", "nontrapping-fptoint", "multivalue", "reference-types",
    "mutable-globals", "tail-call", "extended-const", "atomics", "exception-handling", "multimemory"
};

// #cpu_supports、@target(.{ … }) 认的特性名：按架构
pub fn cpu_feature_known(arch: platform.Arch, name: []const u8) bool {
    return switch (arch) {
        .x86_64, .i686 => cpu_features[0..].contains(name),
        .aarch64 => arm_features[0..].contains(name),
        .riscv64 => riscv_features[0..].contains(name),
        .loongarch64 => loongarch_features[0..].contains(name),
        .powerpc64le => ppc_features[0..].contains(name),
        .s390x => s390x_features[0..].contains(name),
        .mips64el => mips_features[0..].contains(name),
        .armv7 => armv7_features[0..].contains(name),
        .wasm32, .wasm64 => wasm_features[0..].contains(name),
        .spirv, .amdgcn => false,
        .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m => cortex_m_features[0..].contains(name),
    };
}

// riscv64 的特性名（LLVM 的扩展名）：RV64GC 的检查时就折成 true（CPU 档里有）；别的跑的时候先当没有——
// 运行时还没问 Linux 的 riscv_hwprobe（移植中，plan.md“其他操作系统和 CPU 架构”一行记着）
pub const riscv_features = [_][]const u8{
    "64bit", "m", "a", "f", "d", "c", "zicsr", "zifencei", "v", "zba", "zbb", "zbs", "zfh", "zicond"
};

// loongarch64 的特性名（LLVM 的）：LA64 的基线检查时折成 true；别的（LSX、LASX……）跑的时候先当没有（同 riscv64，运行时还没读 HWCAP）
// powerpc64le 的特性名（LLVM 的）：POWER8 的检查时折成 true；更新的（POWER9 / 10）跑的时候先当没有（同 riscv64）
pub const ppc_features = [_][]const u8{
    "64bit", "altivec", "vsx", "power8-vector", "power8-altivec", "crypto", "direct-move", "htm", "quadword-atomics",
    "power9-vector", "power9-altivec", "power10-vector", "mma", "paired-vector-memops"
};

// s390x 的特性名（LLVM 的）：z13 的检查时折成 true；更新的（z14 起）跑的时候先当没有（同 riscv64）
pub const s390x_features = [_][]const u8{
    "distinct-ops", "fp-extension", "high-word", "interlocked-access1", "load-store-on-cond", "population-count",
    "load-and-trap", "miscellaneous-extensions", "transactional-execution", "load-store-on-cond-2",
    "load-and-zero-rightmost-byte", "vector", "vector-enhancements-1", "vector-packed-decimal",
    "miscellaneous-extensions-2", "guarded-storage", "vector-enhancements-2", "miscellaneous-extensions-3",
    "deflate-conversion", "enhanced-sort", "nnp-assist", "miscellaneous-extensions-4", "vector-enhancements-3"
};

// mips64el 的特性名（LLVM 的）：mips64r2 的检查时折成 true；别的跑的时候先当没有（同 riscv64）
// armv7 的特性名（LLVM 的）：Debian armhf 的基线（v7、vfp3、thumb2）检查时折成 true；NEON 这些跑的时候先当没有（同 riscv64，运行时还没读 HWCAP）
pub const armv7_features = [_][]const u8{
    "v7", "vfp3", "thumb2", "vfp4", "d32", "neon", "fp16", "crc", "aes", "sha2", "mp", "virtualization"
};

// Cortex-M：Thumb-2、DSP、浮点、ARMv8-M、Helium（M55 的 MVE）
const cortex_m_features = [_][]const u8{ "thumb2", "dsp", "vfp4", "fp-armv8", "v8m", "mve", "mve.fp" };

pub const mips_features = [_][]const u8{
    "mips64r2", "mips64r5", "mips64r6", "msa", "fp64", "dsp", "dspr2", "dspr3", "crc", "virt", "ginv", "eva", "mt"
};

pub const loongarch_features = [_][]const u8{
    "64bit", "f", "d", "ual", "lsx", "lasx", "lbt", "lvz", "frecipe", "lam-bh", "lamcas", "ld-seq-sa", "div32", "scq"
};

// aarch64 的特性在运行时的表里是第几个（std/sys/cpu.bsl 的 bs_cpu_has_arm 照同一个次序：Linux 读 AT_HWCAP、macOS 问 sysctl）
pub fn arm_feature_index(name: []const u8) ?u32 {
    for f, i in arm_features, [0..) {
        if (f == name) return i as u32;
    }
    return null;
}

// aarch64 的特性名（LLVM 函数多版本的叫法）；次序同运行时的表，改的时候两边一起改
pub const arm_features = [_][]const u8{
    "fp", "neon", "aes", "pmull", "sha1", "sha2", "crc", "lse", "fp16", "rdm", "jscvt", "fcma", "rcpc", "sha3", "sm4",
    "dotprod", "sve", "dit", "sb",
    "sve2", "i8mm", "bf16", "rng", "bti", "mte", "sme",
};

// 特性写进函数的 target-features（@target 的版本）时 LLVM 的叫法：aarch64 有几个不一样
pub fn llvm_feature(arch: platform.Arch, name: []const u8) []const u8 {
    if (arch != .aarch64) return name;
    if (name == "fp") return "fp-armv8";
    if (name == "fp16") return "fullfp16";
    if (name == "jscvt") return "jsconv";
    if (name == "fcma") return "complxnum";
    if (name == "pmull") return "aes";
    if (name == "sha1") return "sha2";
    return name;
}

// 特性在 __cpu_model / __cpu_features2 里是第几位（表的顺序就是 LLVM 的 ProcessorFeatures，同 getCpuSupportsMask）
pub fn cpu_feature_bit(name: []const u8) ?u32 {
    for f, i in cpu_features, [0..) {
        if (f == name) return i as u32;
    }
    return null;
}

// compiler-rt / libgcc 启动时填的 __cpu_model 认的特性名和 x86-64-v2 这些级别（LLVM 的 X86TargetParser.def）
const cpu_features = [_][]const u8{
    "cmov", "mmx", "popcnt", "sse", "sse2", "sse3", "ssse3", "sse4.1", "sse4.2", "avx", "avx2", "sse4a", "fma4", "xop",
    "fma", "avx512f", "bmi",
    "bmi2", "aes", "pclmul", "avx512vl", "avx512bw", "avx512dq", "avx512cd", "avx512vbmi", "avx512ifma",
    "avx512vpopcntdq", "avx512vbmi2", "gfni",
    "vpclmulqdq", "avx512vnni", "avx512bitalg", "avx512bf16", "avx512vp2intersect", "adx", "cldemote", "clflushopt",
    "clwb", "clzero", "cx16",
    "enqcmd", "f16c", "fsgsbase", "sahf", "64bit", "lwp", "lzcnt", "movbe", "movdir64b", "movdiri", "mwaitx", "pconfig",
    "pku", "prfchw", "ptwrite",
    "rdpid", "rdrnd", "rdseed", "rtm", "serialize", "sgx", "sha", "shstk", "tbm", "tsxldtrk", "vaes", "waitpkg",
    "wbnoinvd", "xsave", "xsavec",
    "xsaveopt", "xsaves", "amx-tile", "amx-int8", "amx-bf16", "uintr", "hreset", "kl", "widekl", "avxvnni",
    "avx512fp16", "x86-64", "x86-64-v2",
    "x86-64-v3", "x86-64-v4", "avxifma", "avxvnniint8", "avxneconvert", "cmpccxadd", "amx-fp16", "prefetchi", "raoint",
    "amx-complex", "avxvnniint16",
    "sm3", "sha512", "sm4", "apxf", "usermsr", "avx10.1", "avx10.2", "amx-avx512", "amx-fp8", "movrs", "amx-movrs",
    "avx512bmm",
};
