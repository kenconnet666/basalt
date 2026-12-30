//*
按目标挑的变体（build.md 第 1 节）：文件名 名字.标签.bsl 的标签认不认、对目标多贴切、照标签挑目标。
*//

import std.core.mem;
import std.io;
import basalt.platform.target as platform;
import std.core.collections.{List};

// 文件名 名字.标签.bsl 里的标签：系统（windows、linux、macos、android、vulkan、none；posix 是 linux / macos / android）、
// 架构（x86_64、aarch64……，platform.Arch 的名字）或者 系统-架构（linux-aarch64）。别的（a.b.bsl）不算标签
pub fn variant_tag(name: []const u8) ?[]const u8 {
    if (!name.ends_with(".bsl")) return null;
    return stem_tag(name[0..^4]);
}

// 去掉 .bsl 的文件名里的标签
fn stem_tag(stem: []const u8) ?[]const u8 {
    const dot = stem.last_index_of(".") ?? return null;
    const tag = stem[dot + 1 ..];
    return if (is_tag(tag)) tag else null;
}

// 是不是平台的标签（系统、架构、系统-架构、架构的家族、posix）：文件名里的（名字.标签.bsl），也是文件夹名（std/crt/linux/：整个文件夹只给这个目标）
pub fn is_tag(tag: []const u8) bool {
    if (tag == "posix" or family_named(tag) or os_named(tag) != null or arch_named(tag) != null) return true;
    const dash = tag.index_of("-") ?? return false;
    return os_named(tag[0..dash]) != null and arch_named(tag[dash + 1 ..]) != null;
}

// 标签对目标多贴切：对不上是 null；系统-架构 4，系统或者架构 3，架构的家族 2，posix 1（不带标签的那份算 0）
pub fn tag_score(tag: []const u8, t: platform.Target) ?u8 {
    if (tag == "posix") return if (t.os == .linux or t.os == .macos or t.os == .android or t.os == .wasi) 1 else null; // wasi：wasi-libc 给 POSIX 的那些（没有的另写 名字.wasi.bsl）
    if (family_named(tag)) return if (in_family(tag, t.arch)) 2 else null;
    if (os_named(tag)) |o| return if (t.os == o) 3 else null;
    if (arch_named(tag)) |r| return if (t.arch == r) 3 else null;
    const dash = tag.index_of("-") ?? return null;
    const o = os_named(tag[0..dash]) ?? return null;
    const r = arch_named(tag[dash + 1 ..]) ?? return null;
    return if (t.os == o and t.arch == r) 4 else null;
}

// 架构的家族（一份代码给几个架构用）：arm 是 32 位的 ARM——armv7 和 Cortex-M 的几档（std/core/math/soft/soft_aeabi.arm.bsl）；
// x86 是 x86_64 和 i686（std/crt/libm/x87_core.x86.bsl）
fn family_named(tag: []const u8) bool {
    return tag == "arm" or tag == "x86";
}

fn in_family(tag: []const u8, a: platform.Arch) bool {
    if (tag == "x86") return a == .x86_64 or a == .i686;
    return a == .armv7 or a == .thumbv6m or a == .thumbv7m or a == .thumbv7em or a == .thumbv8m;
}

// 照标签挑一个目标（LSP 打开 evented.linux.bsl 时按 Linux 查）：系统、架构没写的照 base，凑不成一个真有的目标时换一个（real_target）
pub fn target_of_tag(tag: []const u8, base: platform.Target) platform.Target {
    var t = base;
    if (tag == "posix") {
        if (t.os == .windows or t.os == .none or t.os == .vulkan) t.os = .linux;
    } else if (family_named(tag)) {
        if (!in_family(tag, t.arch)) t.arch = if (tag == "x86") .x86_64 else .armv7;
        return real_target(t, true);
    } else if (os_named(tag)) |o| {
        t.os = o;
        return real_target(t, false);
    } else if (arch_named(tag)) |r| {
        t.arch = r;
        return real_target(t, true);
    } else if (tag.index_of("-")) |dash| {
        t.os = os_named(tag[0..dash]) ?? t.os;
        t.arch = arch_named(tag[dash + 1 ..]) ?? t.arch;
    }
    return t;
}

// Windows 上打开 window.wasm32.bsl：没有“wasm32 的 Windows”，是网页里的那个。t 不在 platform.known 里时，换成里面第一个架构
// （by_arch）、系统和它一样的；一个架构有好几个系统的话先要裸的（wasm32 有网页、WASI 两个）
fn real_target(t: platform.Target, by_arch: bool) platform.Target {
    var found: ?platform.Target = null;
    var names = platform.known.split(", ");
    while (names.next()) |n| {
        const k = platform.parse(n) ?? continue;
        if (k.os == t.os and k.arch == t.arch) return t;
        if (if (by_arch) k.arch != t.arch else k.os != t.os) continue;
        if (found == null or k.os == .none and (by_arch or k.arch == .wasm32)) found = k; // 裸的里拿网页的查：单片机没有堆、没有打印
    }
    return found ?? t;
}

// LSP 打开的文件该按哪个目标查：带标签的变体（evented.linux.bsl）照标签；不带标签、在 base 上被同名的变体盖住的那份
// （Windows 上的 roots_system.bsl：读进来的是 roots_system.windows.bsl，打开的这份没人查，没有语义着色、悬停）
// 换一个用它的目标：platform.known 里第一个哪个同名变体都对不上的（GPU 的目标只在包本来就是时算：别的都盖住了时是裸机）
pub fn target_of_file(a: mem.Allocator, path: []const u8, base: platform.Target) platform.Target {
    const name = io.path.file_name(path);
    if (variant_tag(name)) |tag| return target_of_tag(tag, base);
    if (!name.ends_with(".bsl")) return base;
    const prefix = name[0..^3]; // 名字.
    var tags = List([]const u8).init(a);
    defer tags.deinit();
    const dir = io.path.parent(path);
    for e in read_dir(a, if (dir.len == 0) "." else dir) {
        if (e.is_dir or !e.name.starts_with(prefix)) continue;
        const tag = variant_tag(e.name) ?? continue;
        if (e.name.len == prefix.len + tag.len + 4) tags.push(tag); // 名字.标签.bsl（不是 名字.别的.标签.bsl）
    }
    if (uses_untagged(tags.items, base)) return base;
    var names = platform.known.split(", ");
    while (names.next()) |n| {
        const t = platform.parse(n) ?? continue;
        if (t.is_gpu() and !base.is_gpu()) continue; // GPU 的目标（Vulkan、AMD 的 HSA）不当主机代码的默认
        if (uses_untagged(tags.items, t)) return t;
    }
    return base;
}

// 目标 t 上不带标签的那份生效：哪个变体的标签都对不上它
fn uses_untagged(tags: []const []const u8, t: platform.Target) bool {
    for tag in tags {
        if (tag_score(tag, t) != null) return false;
    }
    return true;
}

fn os_named(s: []const u8) ?platform.Os {
    for f in #fields(platform.Os) {
        if (s == f.name) return #field(platform.Os, f.name);
    }
    return null;
}

fn arch_named(s: []const u8) ?platform.Arch {
    for f in #fields(platform.Arch) {
        if (s == f.name) return #field(platform.Arch, f.name);
    }
    return null;
}

// 文件名去掉目标标签以后的名字（evented.windows → evented）：模块名、符号名的前缀按它
pub fn logical_stem(stem: []const u8) []const u8 {
    const tag = stem_tag(stem) ?? return stem;
    return stem[0 .. stem.len - tag.len - 1];
}
