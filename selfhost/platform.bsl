//*
目标平台：CPU 架构 × 操作系统（AGENTS.md：目标按三元组参数化、只认某个架构的东西分开）。
编译器自己跑在哪（宿主）还是看 `builtin.os`；产物给哪个平台（目标）都看这里的 `Target`：检查（`builtin.os`、`builtin.arch`、`#lanes`）、
生成（三元组、CPU、C 的调用约定、调试信息的格式）、驱动（运行时、链接、缓存的目录）都从 `build.Options.target` 拿。
现在做了的：x86_64 的 Windows、Linux（两个主平台），aarch64 的 Linux（GitHub CI 上交叉编译、qemu 跑）；别的在 `parse` 里报不认。
*//

import builtin;

pub const Arch = enum { x86_64, aarch64 };
pub const Os = enum { windows, linux }; // 次序同检查器里的 builtin.Os

pub const Target = struct {
    arch: Arch,
    os: Os,

    // clang / LLVM 的三元组（Windows 只用 llvm-mingw：*-w64-windows-gnu）
    pub fn triple(self: Target) [*:0]const u8 {
        return switch (self.arch) {
            .x86_64 => if (self.os == .windows) "x86_64-w64-windows-gnu" else "x86_64-linux-gnu",
            .aarch64 => if (self.os == .windows) "aarch64-w64-windows-gnu" else "aarch64-linux-gnu",
        };
    }

    // 指令集的基线（函数的 target-cpu、clang 的 -march）：x86-64 是 Broadwell 的 AVX2（AGENTS.md）；
    // aarch64 先用 armv8-a（LLVM 的 generic：NEON 都有），以后按要支持的机器提（自己定的）
    pub fn cpu(self: Target) [*:0]const u8 {
        return switch (self.arch) {
            .x86_64 => "x86-64-v3",
            .aarch64 => "generic",
        };
    }

    pub fn march(self: Target) []const u8 {
        return switch (self.arch) {
            .x86_64 => "-march=x86-64-v3",
            .aarch64 => "-march=armv8-a",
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
        return if (self.os == .windows) ".dll" else ".so";
    }

    // 目标文件带的调试信息 / 位置无关的开关（clang 编运行时这些 C 时用）：Windows 出 CodeView、Linux 出 PIC
    pub fn c_flag(self: Target) []const u8 {
        return if (self.os == .windows) "-gcodeview" else "-fPIC";
    }

    // 短名字：缓存、产物的目录用（x86_64-windows、aarch64-linux）
    pub fn name(self: Target) []const u8 {
        return switch (self.arch) {
            .x86_64 => if (self.os == .windows) "x86_64-windows" else "x86_64-linux",
            .aarch64 => if (self.os == .windows) "aarch64-windows" else "aarch64-linux",
        };
    }

    pub fn eql(self: Target, o: Target) bool {
        return self.arch == o.arch and self.os == o.os;
    }
};

// 编译器自己跑的平台：不写 --target 时的目标
pub const host = Target{ .arch = if (builtin.arch == "aarch64") .aarch64 else .x86_64, .os = if (builtin.os == .windows) .windows else .linux };

// --target= 的写法：三元组（x86_64-w64-windows-gnu、aarch64-linux-gnu……）或者短名字（aarch64-linux）；
// 第一段是架构（arm64 / amd64 也认），后面哪段是 windows / linux 就是那个系统。不认的返回 null
pub fn parse(s: []const u8) ?Target {
    var parts = s.split("-");
    const first = parts.next() orelse return null;
    const arch: Arch = if (first == "x86_64" or first == "amd64") .x86_64 else if (first == "aarch64" or first == "arm64") .aarch64 else return null;
    while (parts.next()) |p| {
        if (p == "windows") return .{ .arch, .os = .windows };
        if (p == "linux") return .{ .arch, .os = .linux };
    }
    return null;
}

test "平台：--target 的写法" {
    try #expect(parse("x86_64-w64-windows-gnu").?.eql(.{ .arch = .x86_64, .os = .windows }));
    try #expect(parse("aarch64-linux-gnu").?.eql(.{ .arch = .aarch64, .os = .linux }));
    try #expect(parse("arm64-linux").?.eql(.{ .arch = .aarch64, .os = .linux }));
    try #expect(parse("x86_64-linux").?.name() == "x86_64-linux");
    try #expect(parse("riscv64-linux-gnu") == null);
    try #expect(parse("x86_64-apple-darwin") == null);
    try #expect(parse(host.name()).?.eql(host));
}
