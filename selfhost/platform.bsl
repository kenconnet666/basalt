//*
目标平台：CPU 架构 × 操作系统（AGENTS.md：目标按三元组参数化、只认某个架构的东西分开）。
编译器自己跑在哪（宿主）还是看 `builtin.os`；产物给哪个平台（目标）都看这里的 `Target`：检查（`builtin.os`、`builtin.arch`、`#lanes`）、
生成（三元组、CPU、C 的调用约定、调试信息的格式）、驱动（运行时、链接、缓存的目录）都从 `build.Options.target` 拿。
现在做了的：x86_64 的 Windows、Linux（两个主平台），aarch64 的 Linux（GitHub CI 上交叉编译、qemu 跑）；macOS（Apple Silicon）在
GitHub CI 的 macOS 机器上探路（苹果的 SDK 不能随工具链分发，不交叉编译；链接时用 Xcode 命令行工具的 SDK）。别的在 `parse` 里报不认。
*//

import builtin;

pub const Arch = enum { x86_64, aarch64 };
pub const Os = enum { windows, linux, macos, android }; // 次序同检查器里的 builtin.Os；android 是 Linux 内核 + Bionic

pub const Target = struct {
    arch: Arch,
    os: Os,

    // clang / LLVM 的三元组（Windows 只用 llvm-mingw：*-w64-windows-gnu）
    pub fn triple(self: Target) [*:0]const u8 {
        return switch (self.os) {
            .windows => if (self.arch == .x86_64) "x86_64-w64-windows-gnu" else "aarch64-w64-windows-gnu",
            .linux => if (self.arch == .x86_64) "x86_64-linux-gnu" else "aarch64-linux-gnu",
            .macos => if (self.arch == .x86_64) "x86_64-apple-macosx13.0" else "arm64-apple-macosx13.0", // 最低 macOS 13
            .android => if (self.arch == .x86_64) "x86_64-linux-android28" else "aarch64-linux-android28", // 最低 API 28（Android 9：posix_spawn、getrandom 从这一版起有）
        };
    }

    // 指令集的基线（函数的 target-cpu、clang 的 -march）：x86-64 是 Broadwell 的 AVX2（AGENTS.md）；
    // aarch64 先用 armv8-a（LLVM 的 generic：NEON 都有），以后按要支持的机器提（自己定的）
    pub fn cpu(self: Target) [*:0]const u8 {
        return switch (self.arch) {
            .x86_64 => "x86-64-v3",
            .aarch64 => if (self.os == .macos) "apple-m1" else "generic", // Apple Silicon 最老的是 M1
        };
    }

    pub fn march(self: Target) []const u8 {
        return switch (self.arch) {
            .x86_64 => "-march=x86-64-v3",
            .aarch64 => if (self.os == .macos) "-mcpu=apple-m1" else "-march=armv8-a",
        };
    }

    // 一个向量寄存器几位（#lanes、C 的调用约定里向量放不放寄存器）：AVX2 是 256，NEON 是 128
    pub fn vector_bits(self: Target) u32 {
        return switch (self.arch) {
            .x86_64 => 256,
            .aarch64 => 128,
        };
    }

    pub fn is_windows(self: Target) bool {
        return self.os == .windows;
    }

    pub fn exe_suffix(self: Target) []const u8 {
        return if (self.os == .windows) ".exe" else "";
    }

    pub fn dll_suffix(self: Target) []const u8 {
        return switch (self.os) {
            .windows => ".dll",
            .linux, .android => ".so",
            .macos => ".dylib",
        };
    }

    // 编译器的 C 接口库（native/ 的薄层）：Windows 上 LLVM 在 libLLVM 的 DLL 里、薄层另是 basalt.dll；
    // Linux、macOS 上 LLVM 静态链在薄层里，一个库
    pub fn basalt_lib(self: Target) []const u8 {
        return switch (self.os) {
            .windows => "basalt.dll",
            .linux, .android => "libbasalt.so",
            .macos => "libbasalt.dylib",
        };
    }

    // 目标文件带的调试信息 / 位置无关的开关（clang 编运行时这些 C 时用）：Windows 出 CodeView、Linux 出 PIC
    pub fn c_flag(self: Target) []const u8 {
        return if (self.os == .windows) "-gcodeview" else "-fPIC";
    }

    // 短名字：缓存、产物的目录用（x86_64-windows、aarch64-linux）
    pub fn name(self: Target) []const u8 {
        return switch (self.os) {
            .windows => if (self.arch == .x86_64) "x86_64-windows" else "aarch64-windows",
            .linux => if (self.arch == .x86_64) "x86_64-linux" else "aarch64-linux",
            .macos => if (self.arch == .x86_64) "x86_64-macos" else "aarch64-macos",
            .android => if (self.arch == .x86_64) "x86_64-android" else "aarch64-android",
        };
    }

    pub fn eql(self: Target, o: Target) bool {
        return self.arch == o.arch and self.os == o.os;
    }
};

// 编译器自己跑的平台：不写 --target 时的目标
// 系统按名字比：种子的 builtin.Os 还没有 macos（同 std/core/posix.bsl 的临时写法）
pub const host = Target{ .arch = if (builtin.arch == "aarch64") .aarch64 else .x86_64, .os = if (builtin.os == .windows) .windows else if (#tag_name(builtin.os) == "macos") .macos else .linux };

// --target= 的写法：三元组（x86_64-w64-windows-gnu、aarch64-linux-gnu……）或者短名字（aarch64-linux）；
// 第一段是架构（arm64 / amd64 也认），后面哪段是 windows / linux / macos（darwin、macosx13.0、apple 也认）就是那个系统。不认的返回 null
pub fn parse(s: []const u8) ?Target {
    if (s.index_of("android") != null) { // aarch64-linux-android24 / aarch64-android：linux 那段不算
        const a = s[0 .. s.index_of("-") orelse s.len];
        if (a == "x86_64" or a == "amd64") return .{ .arch = .x86_64, .os = .android };
        if (a == "aarch64" or a == "arm64") return .{ .arch = .aarch64, .os = .android };
        return null;
    }
    var parts = s.split("-");
    const first = parts.next() orelse return null;
    const arch: Arch = if (first == "x86_64" or first == "amd64") .x86_64 else if (first == "aarch64" or first == "arm64") .aarch64 else return null;
    while (parts.next()) |p| {
        if (p == "windows") return .{ .arch, .os = .windows };
        if (p == "linux") return .{ .arch, .os = .linux };
        if (p == "macos" or p == "darwin" or p == "apple" or p.starts_with("macosx")) return .{ .arch, .os = .macos };
    }
    return null;
}

test "平台：--target 的写法" {
    try #expect(parse("x86_64-w64-windows-gnu").?.eql(.{ .arch = .x86_64, .os = .windows }));
    try #expect(parse("aarch64-linux-gnu").?.eql(.{ .arch = .aarch64, .os = .linux }));
    try #expect(parse("arm64-linux").?.eql(.{ .arch = .aarch64, .os = .linux }));
    try #expect(parse("x86_64-linux").?.name() == "x86_64-linux");
    try #expect(parse("riscv64-linux-gnu") == null);
    try #expect(parse("x86_64-apple-darwin").?.eql(.{ .arch = .x86_64, .os = .macos }));
    try #expect(parse("arm64-apple-macosx13.0").?.name() == "aarch64-macos");
    try #expect(parse("x86_64-freebsd") == null);
    try #expect(parse("aarch64-linux-android28").?.eql(.{ .arch = .aarch64, .os = .android }));
    try #expect(parse("x86_64-android").?.name() == "x86_64-android");
    try #expect(parse(host.name()).?.eql(host));
}
