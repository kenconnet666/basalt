//*
装模块（第十三批“自举”的 ③ 的检查器，第二块）：照 C++ 版的 compiler/build/package.cpp（包和依赖图）、driver.cpp 的 Loader 改写——
入口所在的包（往上找 package.jsonc，散文件是只有它自己的隐式包）和它（递归）的依赖、标准库（std.core）；从入口起读文件、解析，
顺着 import 读进用到的模块，每条 import 落到哪个模块（和它里面的哪个声明）；包里的模块还有同文件夹的兄弟和往上各层的 index.bsl。
模块的先后、前缀、import 的落点、兄弟、index 链、报错的编号和说法都同 C++ 版；包里的测试拿 C 接口的 bs_units 逐行对照。

和 C++ 版不同的（自己定的，记在 plan.md）：
- 文件的键是绝对路径去掉 . 和 ..（C++ 先用 real_path：顺着链接、取磁盘上的大小写；std 还没有 real_path，同一个文件经链接进来会读两次）；
- C 头文件模块要调用方给翻译 C 头文件的（c_headers：驱动给 cinterop 的 Reader，要 libclang），没给时同 C++ 不带工具链时报 C001（外部包的下载在 basalt.pkg，上层经 fetcher 给）；
- package.jsonc 写错的报错位置是文件开头（std 的 JSON 不记值的位置），说法同 C++。

    var p = Program.init(a);
    if (!p.load("app/main.bsl")) …       // p.units、p.packages、p.diags
    p.deinit();
*//

import builtin;
import std.core.mem;
import std.core.text.ascii;
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.json;
import basalt.platform.toolchain;
import basalt.platform.target as platform;
import std.core.collections.{List, HashMap, RawList, Set};
import std.thread.sync;
import basalt.syntax.lexer.{Diags, Fix};
import basalt.syntax.ast;
import basalt.syntax.parser;

pub const no_unit: u32 = ~(0 as u32);

// 一条报错：编号、哪个文件（显示的路径；没有是空）、字节范围、说法
pub const Diag = struct {
    code: []const u8,
    file: []const u8,
    begin: u32 = 0,
    end: u32 = 0,
    message: []const u8,
    fix: ?Fix = null, // 语法报的带改法（缺的 ';'）：basalt fix 改进文件
};

pub const Dep = struct {
    name: []const u8,
    index: u32,
};

// 包里起了名字的 C 头文件模块（"c": { "modules": { 名字: { "headers", "strip_prefix", "defines", "link" } } }）
pub const CModule = struct {
    name: []const u8,
    headers: [][]const u8 = &.{},
    strip_prefix: [][]const u8 = &.{},
    link: [][]const u8 = &.{},
    defines: [][]const u8 = &.{}, // NAME=value
};

// 包的 "c"：sources / include / lib_dirs 是规整过的绝对路径（相对包的目录）
pub const CConfig = struct {
    sources: [][]const u8 = &.{},
    include: [][]const u8 = &.{},
    libs: [][]const u8 = &.{},
    lib_dirs: [][]const u8 = &.{},
    defines: [][]const u8 = &.{},
};

// 外部包的下载（链接 + 哈希）：上层给（basalt.pkg 的 packages.fetcher，经 std.http、std.compress）：装模块这一层不碰网络；
// 没给时缺的依赖报 B002。fetch 给仓库里的哈希（成功）或 null、原因写进 why
pub const Fetch = struct {
    ctx: *anyopaque,
    fetch: *fn (*anyopaque, mem.Allocator, []const u8, []const u8, []const u8, *[]const u8) ?[]const u8,
};

// 外部包的仓库（全机器一份，pkgs/<哈希>/）
pub const hash_prefix = "sha256-";

// 外部包的仓库：BASALT_PKGS_DIR，不然是用户的数据目录（io.path.app_dir）下的 pkgs
pub fn store_dir(a: mem.Allocator) []const u8 {
    if (process.env_var(a, "BASALT_PKGS_DIR") catch null) |v| {
        if (v.len > 0) return v;
    }
    const d = io.path.app_dir(a, .data, "basalt") ?? return "basalt-pkgs";
    return io.path.join(a, d, "pkgs");
}

// 哈希 → 仓库里的目录；哈希的样子不对是空串
pub fn hash_dir(a: mem.Allocator, store: []const u8, hash: []const u8) []const u8 {
    if (!hash.starts_with(hash_prefix) or hash.len != hash_prefix.len + 64) return "";
    for c in hash[hash_prefix.len..] {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return "";
    }
    return io.path.join(a, store, hash[hash_prefix.len..]);
}

// 读 C 头文件模块：头文件翻成 basalt 源码。上层给（basalt.cinterop 的 Reader，要 libclang）：装模块这一层不依赖 libclang
pub const CHeaders = struct {
    ctx: *anyopaque,
    translate: *fn (*anyopaque, mem.Allocator, CRequest) CResult,
};

pub const CRequest = struct {
    headers: []const []const u8, // 模块写的头文件（和 #include 里的写法一样）
    flags: []const []const u8, // 包给的 -I / -D
    strip_prefix: []const []const u8,
};

pub const CResult = struct {
    source: []const u8 = "", // basalt 源码
    wrappers: []const u8 = "", // C 包装（static inline 的、字段读写的），和包里的 C 源文件一起编
    flags: []const []const u8 = &.{}, // 实际用的全部参数（编包装时照用）
    failure: ?[]const u8 = null,
    unavailable: bool = false, // 没有工具链 / libclang（failure 是原因），不是头文件本身的错
};

// C 头文件模块的 static inline / 字段读写的 C 包装：和包里的 C 源文件一起编
pub const CWrap = struct {
    name: []const u8,
    text: []const u8, // 先 #include 模块的头文件
    flags: [][]const u8,
};

// 裸机的内存（package.jsonc 的 "memory"，syntax.md 第 19.3 节）：一段的名字、起点、大小；链接脚本按它生成（driver/bare.bsl）
pub const MemRegion = struct { name: []const u8, origin: u64, length: u64 };

pub const Package = struct {
    name: []const u8,
    prefix: []const u8,
    dir: []const u8, // file_key 过的；隐式包是文件所在的目录
    implicit: bool = false,
    external: bool = false, // 下载的包
    source: []const u8 = "", // 来源：下载的是 url，本地的是目录
    deps: RawList(Dep) = .{},
    c_modules: RawList(CModule) = .{},
    c: CConfig = .{},
    hooks: bool = false, // "c": { "hooks": true }
    libc: bool = false, // "c": { "libc": true }：直接用系统的 C 库（调它的函数、f80 / f128 的数学函数）：不走 std.crt
    dlopen: bool = false, // "c": { "dlopen": true }：运行时载动态库（std.sys.Library）；Linux 的动态加载器是 C 库的一部分，那里不走 std.crt
    state: u8 = 0, // 读依赖图时用：1 在读、2 读完
    // "warnings"：每种警告的级别（下标同检查器的 warning_kinds）：0 照常、1 当错误、2 不报（build.md 第 4.5 节）
    warn: [warning_kind_names.len]u8 = #zero([warning_kind_names.len]u8),
};

// 警告的种类（同检查器的 sema.checker.warning_kinds；装模块这一层不依赖检查器）
pub const warning_kind_names = [_][]const u8{ "unused_result", "unused_import", "unused", "unreachable", "deprecated", "deinit", "naming", "doc", "style" };

// import 的路径落到哪：一个模块，最后一段也可以是它里面的一个声明
pub const ImportTarget = struct {
    unit: u32 = no_unit,
    member: []const u8 = "",
};

pub const ImportEntry = struct {
    decl: *ast.Import,
    target: ImportTarget,
};

pub const Unit = struct {
    path: []const u8, // 显示的路径（/ 分隔）
    key: []const u8,
    prefix: []const u8,
    package: u32,
    module: ast.Module,
    text: []const u8,
    is_index: bool = false,
    is_c: bool = false, // C 头文件翻出来的（名字照 C 的，不查命名的约定）
    lazy: bool = false, // 依赖包的
    imports: RawList(ImportEntry) = .{},
    siblings: RawList(u32) = .{},
    index_chain: RawList(u32) = .{},
    // 有人要它：import 到的、装模块时点名读的（入口、测试 / 基准的运行器、钩子……）。只是作为同文件夹的兄弟读进来的不算：
    // 依赖包里这样的模块的 export fn 不当根、用到了才生成（不然 std.core.diag 的运行器会编进每个程序，resolve.bsl）
    requested: bool = false,
    standalone: bool = false, // 宿主运行时的独立模块：只解析显式依赖，不引入同目录和上层 index
    has_variants: bool = false, // 按平台各写一份的模块（x.bsl 和 x.windows.bsl……）读进来的那份：pub 的签名各份要一样
    // 运行时的模块（裸机的 rt.bsl / builtins.bsl、f128 的 soft_f128_abi.bsl：LLVM 要调的函数在这里定义）：生成的函数带 "no-builtins"，
    // LLVM 不把里面的循环换成调 memcpy / strlen（换了就调回自己；同 Zig 的 compiler_rt 按 -fno-builtin 编）
    runtime: bool = false,
    native: bool = false, // 出本机的目标文件、不进 ThinLTO：后端才生成的引用（__main、_tls_index、strlen）要找得到它定义的符号（nocrt 的模块）
};

// 一个文件夹的内容（只列一遍）。按目标挑的变体（名字.windows.bsl 这些，build.md 第 1 节）在这里就换好了：
// files / bsl 里是逻辑名（名字.bsl），real 记着它实际是哪个文件；对不上目标的变体不在里面
const Dir = struct {
    files: RawList([]const u8) = .{},
    dirs: RawList([]const u8) = .{},
    bsl: RawList([]const u8) = .{}, // .bsl 文件（逻辑名），按名字排
    real: HashMap([]const u8, []const u8) = .{}, // 逻辑名 → 挑中的变体的文件名（evented.bsl → evented.windows.bsl）
    variants: RawList(Variants) = .{}, // 有变体的模块（接口检查：check_variants）
    folded: bool = false,
    runtime_root: bool = false, // 独立的宿主运行时目录只查本层，不沿 index 链把整个诊断包拉进来
    units: RawList(u32) = .{},
    chain: RawList(u32) = .{},
};

// 一个模块的几份按目标的实现：逻辑名和全部的文件名（不带标签的那份也算）；clash 是两份一样贴切时的另一份（报错用）
const Variants = struct {
    logical: []const u8,
    files: RawList([]const u8) = .{},
    clash: []const u8 = "",
};

// ---------------------------------------------------------------- 按目标挑的变体（build.md 第 1 节）

// std 的模块的名字对不对得上（编译器写的 "std.diag.runner" 这种）：一样，或者在同一个 std 包里（前两段一样）、最后一段一样——
// std 整理文件夹以后（std.diag.testing.runner）照旧认得，编译器和种子不用跟着改（自己定的，2026-12-17）
pub fn std_named(prefix: []const u8, module: []const u8) bool {
    if (prefix == module) return true;
    const first = module.index_of(".") ?? return false;
    const second = (module[first + 1 ..].index_of(".") ?? return false) + first + 1;
    const pkg = module[0 .. second + 1]; // "std.diag."
    const last = module[(module.last_index_of(".") ?? return false) + 1 ..];
    if (!prefix.starts_with(pkg) or !prefix.ends_with(last) or prefix.len <= last.len) return false;
    return prefix[prefix.len - last.len - 1] == '.';
}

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

// 照标签挑一个目标（LSP 打开 evented.linux.bsl 时按 Linux 查）：系统、架构没写的照 base
pub fn target_of_tag(tag: []const u8, base: platform.Target) platform.Target {
    var t = base;
    if (tag == "posix") {
        if (t.os == .windows or t.os == .none or t.os == .vulkan) t.os = .linux;
    } else if (family_named(tag)) {
        if (!in_family(tag, t.arch)) t.arch = if (tag == "x86") .x86_64 else .armv7;
    } else if (os_named(tag)) |o| {
        t.os = o;
    } else if (arch_named(tag)) |r| {
        t.arch = r;
    } else if (tag.index_of("-")) |dash| {
        t.os = os_named(tag[0..dash]) ?? t.os;
        t.arch = arch_named(tag[dash + 1 ..]) ?? t.arch;
    }
    return t;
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
fn logical_stem(stem: []const u8) []const u8 {
    const tag = stem_tag(stem) ?? return stem;
    return stem[0 .. stem.len - tag.len - 1];
}

// ---------------------------------------------------------------- 路径

const windows = builtin.os == .windows;

// 名字的一段：不是名字的字符换成 _，数字开头的前面加 _
pub fn name_part(a: mem.Allocator, s: []const u8) []const u8 {
    var out = List(u8).init(a);
    if (s.len == 0 or ascii.is_digit(s[0])) out.push('_');
    for c in s { out.push(if (ascii.is_alpha(c) or ascii.is_digit(c) or c == '_') c else '_'); }
    return out.to_owned_slice();
}

// 能当代码里的名字（字母、数字、_，不以数字开头）
fn good_name(s: []const u8) bool {
    if (s.len == 0 or ascii.is_digit(s[0])) return false;
    for c in s {
        if (!(ascii.is_alpha(c) or ascii.is_digit(c) or c == '_')) return false;
    }
    return true;
}

// 包名：一段或者几段名字用 . 连起来
fn good_package_name(s: []const u8) bool {
    var start: usize = 0;
    for i in [0 .. s.len + 1) {
        if (i < s.len and s[i] != '.') continue;
        if (!good_name(s[start..i])) return false;
        start = i + 1;
    }
    return true;
}

// 依赖的 "dir"：压缩包里的相对路径，不许往外走
pub fn good_subdir(s: []const u8) bool {
    if (s.len == 0 or io.path.is_absolute(s) or io.path.is_sep(s[0])) return false;
    var start: usize = 0;
    for i in [0 .. s.len + 1) {
        if (i < s.len and !io.path.is_sep(s[i])) continue;
        if (s[start..i] == "..") return false;
        start = i + 1;
    }
    return true;
}

// 不分 ASCII 大小写地在 list 里（不分大小写的文件系统上找文件）
fn contains_fold(list: []const []const u8, s: []const u8) bool {
    for x in list {
        if (ascii.eql_ignore_case(x, s)) return true;
    }
    return false;
}

// 标准库（std.core）的文件夹：BASALT_STD；不然 BASALT_HOME 的 std/core（同运行时，llvm/toolchain.bsl：种子编 selfhost/ 时指到仓库）；
// 不然从可执行文件往上找有 std/core/index.bsl 的那层；都没有是空
pub fn std_dir(a: mem.Allocator) []const u8 {
    return std_dir_for(a, "");
}

// 同 std_dir，在环境变量之后先从 entry（要查的文件）往上找：在一份 basalt 仓库（或工作树）里的文件用那份仓库自己的 std，
// 不用编译器旁边的——主目录编出来的语言服务、MCP 查工作树里的文件时，std 的改动要算数（自己定的，2026-12-17）。
// 只给分析用（Program.std_near_entry）：构建要的运行时还在编译器旁边，std 和它得是同一份
pub fn std_dir_for(a: mem.Allocator, entry: []const u8) []const u8 {
    if (process.env_var(a, "BASALT_STD") catch null) |v| {
        if (v.len > 0) return v;
    }
    if (process.env_var(a, "BASALT_HOME") catch null) |home| {
        if (is_file(io.path.join(a, home, "std/core/index.bsl"))) return io.path.join(a, home, "std/core");
    }
    if (entry.len > 0) {
        if (io.path.absolute(a, entry)) |abs| {
            if (std_above(a, io.path.parent(abs))) |s| return s;
        } else |_| {}
    }
    const exe = (process.exe_path(a) catch null) ?? return "";
    return std_above(a, io.path.parent(exe)) ?? "";
}

// 从 dir 往上找第一层有 std/core/index.bsl 的，给它的 std/core
fn std_above(a: mem.Allocator, dir: []const u8) ?[]const u8 {
    var d = dir;
    while (d.len > 0) {
        if (is_file(io.path.join(a, d, "std/core/index.bsl"))) return io.path.join(a, d, "std/core");
        const up = io.path.parent(d);
        if (up == d) break;
        d = up;
    }
    return null;
}

// 往上找第一个有 package.jsonc 的目录（start 是文件时从它所在的目录起）；没有是空串
pub fn package_dir_of(a: mem.Allocator, start: []const u8) []const u8 {
    var dir: []const u8 = io.path.absolute(a, start).!;
    if (!is_dir(dir)) dir = io.path.parent(dir);
    while (true) {
        if (is_file(io.path.join(a, dir, "package.jsonc"))) return dir;
        const up = io.path.parent(dir);
        if (up.len == 0 or up == dir) return "";
        dir = up;
    }
}

// entry 所在的包的 package.jsonc 里写的 "target"（syntax.md 第 19.2、19.3 节）：没写 --target= 时按它编、LSP 按它查。
// 没有包、没写、写的认不出（读包时报 B001）都是 null。目标在装模块以前就要定（C 头文件的读取器、运行时……），所以单独先读一遍
pub fn package_target(a: mem.Allocator, entry: []const u8) ?platform.Target {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = package_dir_of(al, entry);
    if (dir.len == 0) return null;
    const text = read_source(al, io.path.join(al, dir, "package.jsonc")) catch return null;
    const j = json.parse(json.Value, al, text, .{ .jsonc = true }) catch return null;
    const t = j.get("target") ?? return null;
    return if (t == .string) platform.parse(t.string) else null;
}

// ---------------------------------------------------------------- 程序（同 C++ 的 Frontend 里装模块的那部分）

// 常驻进程（driver/daemon/server.bsl）设上：没变的文件不再开（Windows 上开文件要等杀毒软件扫；没改的小程序读包的 65 ms 大半卡在这里）。
// 只在常驻进程处理请求的那个线程上用（同时一个请求）；给出去的内容归缓存，请求做完由它 sweep
pub var file_cache: ?*io.FileCache = null;

fn read_source(a: mem.Allocator, path: []const u8) ![]const u8 {
    if (file_cache) |fc| return fc.read(io.blocking(), path);
    return io.read_file(io.blocking(), a, path);
}

// 是文件 / 是文件夹 / 文件夹里的条目：常驻进程里经 file_cache（监视着的包里没有变化通知就不再问文件系统）
fn is_file(path: []const u8) bool {
    if (file_cache) |fc| return fc.is_file(io.blocking(), path);
    return io.is_file(io.blocking(), path);
}

fn is_dir(path: []const u8) bool {
    if (file_cache) |fc| return fc.is_dir(io.blocking(), path);
    return io.is_dir(io.blocking(), path);
}

fn read_dir(a: mem.Allocator, dir: []const u8) []const io.DirEntry {
    if (file_cache) |fc| return fc.read_dir(io.blocking(), dir) catch &.{};
    return io.blocking().read_dir(a, dir) catch &.{};
}

// 常驻进程设上：按文件缓存解析的结果——文字没变（file_cache 对没变的文件给回同一块内存）就用上次的语法树和解析时的诊断。
// 没改的小程序读包的大头是解析 std 的几十个模块（Linux 上也要 54 ms，2026-12-13 量的）。语法树解析完不再改（检查器另外生成 HIR），
// 所以能跨请求共用。只在常驻进程处理请求的那个线程上用；换下来的旧结果留到 sweep（请求做完）才放
pub var parse_cache: ?*ParseCache = null;

pub const ParseCache = struct {
    a: mem.Allocator,
    entries: HashMap([]const u8, *Parsed) = .{},
    retired: RawList(*Parsed) = .{},

    // 一个文件的解析结果：语法树和诊断从自己的 Arena 分配（语法树里的名字指着 text，text 归 file_cache）
    const Parsed = struct { arena: mem.Arena, text: []const u8, module: ast.Module, diags: Diags };

    pub fn init(a: mem.Allocator) ParseCache {
        return .{ .a };
    }

    // key 这个文件、文字是 text 的解析结果：同一块文字解析过就给上次的
    fn get(self: *ParseCache, key: []const u8, text: []const u8) *Parsed {
        const slot = self.entries.get_ptr(key);
        if (slot != null) {
            if (slot.*.text.ptr == text.ptr and slot.*.text.len == text.len) return slot.*;
        }
        const p = mem.create(self.a, Parsed);
        p.* = .{ .arena = mem.Arena.init(self.a), .text, .module = undefined, .diags = undefined };
        const al = p.arena.allocator();
        p.diags = Diags{ .a = al };
        p.module = parser.parse(al, text, &p.diags);
        if (slot != null) {
            self.retired.push(self.a, slot.*);
            slot.* = p;
        } else {
            self.entries.put(self.a, mem.dupe(self.a, u8, key), p);
        }
        return p;
    }

    // 放掉文件变了以后换下来的旧结果
    pub fn sweep(self: *ParseCache) void {
        for p in self.retired.items {
            p.arena.deinit();
            mem.destroy(self.a, p);
        }
        self.retired.clear();
    }
};

// LSP：几份分析（各自一个 Program）共用的解析结果（同 typescript-go 的 ParseCache：按文件和内容认，引用计数）。
// 每份分析原来把整个 std 各解析一遍；语法树解析完不再改（检查器另外生成 HIR），几个线程同时读没事。
// 查表、换条目拿锁，解析在锁外（几份分析同时查时不排队）；条目的文字是自己拷的一份（语法树里的名字指着它）。
// 文件改了换上新的条目，旧的等借着它的分析都放掉（refs 到 0）才放；没人借的现行条目留着给下一份分析
pub const SharedParses = struct {
    a: mem.Allocator,
    lock: sync.Mutex = .{},
    entries: HashMap([]const u8, *Entry) = .{}, // 文件的键 → 现行的那份

    pub const Entry = struct { arena: mem.Arena, text: []const u8, module: ast.Module, diags: Diags, refs: u32 = 1, current: bool = true };

    pub fn init(a: mem.Allocator) SharedParses {
        return .{ .a };
    }

    // 借着的分析都放掉以后调
    pub fn deinit(self: *SharedParses) void {
        var it = self.entries.iter();
        while (it.next()) |e| {
            mem.free(self.a, e.key);
            self.free_entry(e.value);
        }
        self.entries.deinit(self.a);
    }

    // key 这个文件、文字是 text 的解析结果：借一份（用完 release）
    pub fn acquire(self: *SharedParses, key: []const u8, text: []const u8) *Entry {
        if (self.borrow(key, text)) |e| return e;
        const p = mem.create(self.a, Entry);
        p.* = .{ .arena = mem.Arena.init(self.a), .text = "", .module = undefined, .diags = undefined };
        const al = p.arena.allocator();
        p.text = mem.dupe(al, u8, text);
        p.diags = Diags{ .a = al };
        p.module = parser.parse(al, p.text, &p.diags);
        var g = self.lock.lock();
        defer g.deinit();
        if (self.entries.get_ptr(key)) |slot| {
            const old = slot.*;
            if (old.text == text) { // 别的分析同时解析了同样的：用它的，这份丢掉
                old.refs += 1;
                self.free_entry(p);
                return old;
            }
            old.current = false;
            slot.* = p;
            if (old.refs == 0) self.free_entry(old);
        } else {
            self.entries.put(self.a, mem.dupe(self.a, u8, key), p);
        }
        return p;
    }

    // 现行的那份文字一样就借它
    fn borrow(self: *SharedParses, key: []const u8, text: []const u8) ?*Entry {
        var g = self.lock.lock();
        defer g.deinit();
        const e = self.entries.get(key) ?? return null;
        if (e.text != text) return null;
        e.refs += 1;
        return e;
    }

    pub fn release(self: *SharedParses, e: *Entry) void {
        var g = self.lock.lock();
        defer g.deinit();
        e.refs -= 1;
        if (e.refs == 0 and !e.current) self.free_entry(e);
    }

    fn free_entry(self: *SharedParses, e: *Entry) void {
        e.arena.deinit();
        mem.destroy(self.a, e);
    }
};

pub const Program = struct {
    arena: mem.Arena,
    packages: RawList(Package) = .{},
    units: RawList(Unit) = .{},
    diags: RawList(Diag) = .{},
    std_package: i32 = -1,
    std_root: []const u8 = "", // 工具链里 std 的文件夹（std.core 的上一级）：下面一个子目录一个 std. 包（std.md 第 0.3 节）
    hooks: bool = false,
    // 装之前由调用方设
    tests: bool = false, // 测试构建：根包的 .bsl 都读进来（build.md 第 3 节：测试块写在哪个文件里都跑）
    test_runner: bool = false, // 再读 std 的测试运行器 std.diag.runner（导出 bs_test_main）
    bench_runner: bool = false, // 再读 std 的基准运行器 std.diag.bench（导出 bs_bench_main）
    object_library: bool = false, // --objects 只导出库时，启动入口与整程序的符号化表交给最终链接方
    hosted_runtime: bool = false, // 宿主运行时的系统分配、错误返回追踪和 panic 消息；裸机由各包实现
    std_near_entry: bool = false, // 分析（语言服务、MCP）：std 先从入口文件往上找（std_dir_for）；构建照旧用编译器旁边的，和运行时同一份
    symbolizer: bool = false, // 再读 std.diag.sym.rt（导出 bs_sym_lookup_frames：panic 的调用栈 / 崩溃报告 / 泄漏位置按地址查函数、文件、行，运行时调；PE + PDB、ELF + DWARF 的目标上）
    hot: bool = false, // 再读 std.diag.hot（basalt run --hot 的构建，builtin.hot：热重载的线程，std.sys.startup 起）
    nocrt: bool = false, // 不链 C 运行时（Windows x86_64）：再读 std.crt（入口、TLS、memcpy、Linux 的小 C 库、libm/ 的数学函数）
    c_code: bool = false, // 有包带 C / C++（源码、库、C 头文件的模块、钩子）：要 clang 编、经 lld 链（只直接调 C 库的、载动态库的不算）
    decimals: bool = false, // 读过 std.core.decimal 了（源码里用到 d64 … d512 时读进来，见 run）
    fuzz_input: bool = false, // 读过 std.diag.fuzz 了（测试构建里有模糊测试块时读进来，见 run）
    math_ops: u32 = no_unit, // 数学符号的标准库后备定义，类型或显式导入没有匹配时才查
    generators: bool = false, // 读过 std.core.co 了（源码里有作为值的惰性查询时读进来：它是 co.generator 给的生成器，sema/query.bsl）
    wide_div: u32 = no_unit, // 先读辅助入口的签名，检查过的函数体用到宽除法时才生成
    quad: u32 = no_unit, // 不链 C 库时 f128 的数学函数（std/crt/libm/quad.bsl）：同 wide_div，用到才生成（检查器的 quad_needed）
    soft_f128: bool = false, // 目标的 C 运行时没有 f128 的软件运算（platform.Target.soft_f128）：源码里有 f128 时读 std.core.math.soft_f128_abi
    soft_f128_read: bool = false,
    soft_f16: bool = false,
    target: platform.Target = platform.host, // 按它挑 名字.标签.bsl 的变体（build.md 第 1 节）
    bare_runtime: []const u8 = "", // 裸机的目标代替 C 运行时的 std 包（platform.Target.bare_runtime：cortex_m），它的 rt.bsl、builtins.bsl 总读进来
    memory: RawList(MemRegion) = .{}, // 根包的 "memory"（裸机的链接脚本用）
    interrupts: RawList([]const u8) = .{}, // 根包的 "interrupts"：芯片的外设中断按编号排的名字（向量表、@interrupt(.名字)，syntax.md 第 19.3 节）
    c_headers: ?CHeaders = null, // 读 C 头文件模块；没有时 import 它报 C001
    fetcher: ?Fetch = null, // 下载外部包；没有时缺的依赖报 B002
    overlay: ?*const HashMap([]const u8, []u8) = null, // 编辑器里没存盘的文件（file_key → 文字）：有的不读磁盘（LSP）
    shared: ?*SharedParses = null, // LSP：解析结果借共用的（几份分析各解析一遍 std 太费）；借的在 deinit 时还
    borrowed: RawList(*SharedParses.Entry) = .{},
    c_wraps: RawList(CWrap) = .{},
    c_units: RawList(u32) = .{}, // C 头文件翻出来的模块
    // 装的时候用的
    entry_dir: []const u8 = "",
    disk: RawList([]const u8) = .{}, // 每个模块的路径（照入口的写法拼的）
    by_key: HashMap([]const u8, u32) = .{},
    dirs: HashMap([]const u8, *Dir) = .{},
    keys: HashMap([]const u8, []const u8) = .{},
    store: []const u8 = "",
    overrides: ?json.Value = null,
    overrides_dir: []const u8 = "",
    overrides_file: []const u8 = "",
    // 根包是某个工作区的成员时，工作区写的 overrides（成员共用；根包自己写了同名的，用根包的）
    ws_overrides: ?json.Value = null,
    ws_overrides_dir: []const u8 = "",
    ws_overrides_file: []const u8 = "",
    failure: []const u8 = "", // load 是 false 时：入口为什么读不了（不进 diags，同 C++ 写到 diag 流里的）

    pub fn init(a: mem.Allocator) Program {
        return .{ .arena = mem.Arena.init(a) };
    }

    pub fn deinit(self: *Program) void {
        if (self.shared) |sp| {
            for e in self.borrowed.items { sp.release(e); }
        }
        self.arena.deinit(); // 全部从 Arena 分配
    }

    fn al(self: *Program) mem.Allocator {
        return self.arena.allocator();
    }

    // 模糊测试块的语料：它所在的包的 fuzz/<名字>/（basalt test 拿里面的文件跑、basalt fuzz 把新找到的输入放进去；同 C++ 的驱动）
    pub fn corpus_dir(self: *const Program, a: mem.Allocator, unit: u32, name: []const u8) []const u8 {
        const dir = self.packages.items[self.units.items[unit].package].dir;
        return fmt.alloc_print(a, $"{dir}/fuzz/{io.path.safe_name(a, name)}");
    }

    fn err(self: *Program, code: []const u8, file: []const u8, begin: u32, end: u32, message: []const u8) void {
        self.diags.push(self.al(), .{ .code, .file, .begin, .end, .message });
    }

    // 语法的诊断（连同改法）记下来
    fn parse_diags(self: *Program, shown: []const u8, diags: *const Diags) void {
        const a = self.al();
        for d in diags.list.items {
            self.err(d.code, shown, d.begin, d.end, mem.dupe(a, u8, d.message));
            if (d.fix) |f| {
                const ds = self.diags.items;
                ds[^1].fix = .{ .title = mem.dupe(a, u8, f.title), .begin = f.begin, .end = f.end, .text = mem.dupe(a, u8, f.text) };
            }
        }
    }

    fn err_at(self: *Program, code: []const u8, from: Span, message: []const u8) void {
        self.err(code, from.file, from.begin, from.end, message);
    }

    // 读入口所在的包和它的依赖图、标准库，再从入口起读模块；入口读不了是 false（为什么在 diags 里）
    pub fn load(self: *Program, input: []const u8) bool {
        const a = self.al();
        // 测试构建（tests）可以给包的文件夹（同 C++ 版）：根包的文件都读进来，入口取 index.bsl，没有就是第一个文件
        const folder = self.tests and is_dir(input);
        if (!folder and !is_file(input)) {
            self.failure = fmt.alloc_print(a, $"can't read {input}: no such file");
            return false;
        }
        const before = self.error_count();
        self.load_packages(input);
        if (self.error_count() > before) return false; // 包和依赖有错时不读代码
        var entry = input;
        if (folder) {
            if (self.packages.items[0].implicit) {
                self.failure = fmt.alloc_print(a, $"{input} isn't in a package (a folder with package.jsonc, or below one)");
                return false;
            }
            entry = io.path.join(a, input, "index.bsl");
            if (!is_file(entry)) {
                const all = self.package_files(self.packages.items[0].dir);
                if (all.len == 0) {
                    self.failure = fmt.alloc_print(a, $"{input} has no .bsl files");
                    return false;
                }
                entry = all[0];
            }
        }
        return self.run(entry);
    }

    fn error_count(self: *const Program) usize {
        return self.diags.items.len;
    }

    // ------------------------------------------------------------ 依赖图

    fn load_packages(self: *Program, entry: []const u8) void {
        const a = self.al();
        self.store = store_dir(a);
        const sd = if (self.std_near_entry) std_dir_for(a, entry) else std_dir(a);
        if (sd.len > 0) self.std_root = io.path.parent(io.path.absolute(a, sd).!);
        const dir = package_dir_of(a, entry);
        if (dir.len > 0) {
            _ = self.load_package(dir, true, .{});
        } else { // 散文件：只有它自己的隐式包
            const n = name_part(a, io.path.stem(entry));
            self.packages.push(a, .{ .name = n, .prefix = n, .dir = io.path.parent(io.path.absolute(a, entry).!), .implicit = true });
        }
        if (sd.len > 0) {
            const id = self.load_package(io.path.absolute(a, sd).!, false, .{});
            if (id != no_unit) {
                self.std_package = id as i32;
                const p = &self.packages.items[id];
                if (id != 0) p.external = true;
                if (!(p.name == "std.core")) self.err("B001", "", 0, 0, "the standard library's package.jsonc must have \"name\": \"std.core\" (import std.core.… looks for that name)");
            }
        }
    }

    // dir 里的包；同一个目录只读一次。from：要它的那个依赖
    // 是不是同一个文件夹：规整成绝对路径再比，Windows 上不分大小写（测 std 里的包时，根包是命令行给的路径、
    // 按 std 的根拼出来的是 BASALT_HOME 那边的写法：同一个包不认出来就会读两份，std.crt 的 memcpy 这些重复定义）
    fn same_dir(a: mem.Allocator, x: []const u8, y: []const u8) bool {
        if (x == y) return true;
        const ax = io.path.absolute(a, x) catch return false;
        const ay = io.path.absolute(a, y) catch return false;
        return if (io.path.case_insensitive) ascii.eql_ignore_case(ax, ay) else ax == ay;
    }

    fn load_package(self: *Program, dir: []const u8, root: bool, from: Span) u32 {
        const a = self.al();
        for p, i in self.packages.items, [0..) {
            if (p.implicit or !same_dir(a, p.dir, dir)) continue;
            if (p.state == 1) {
                self.err_at("B003", from, fmt.alloc_print(a, $"packages depend on each other in a cycle (through {io.path.display(a, dir)})"));
                return no_unit;
            }
            return i as u32;
        }
        // 常驻进程监视包的目录（连子目录）：之后没改的构建不再一个个 stat 这里的文件
        if (file_cache) |fc| fc.watch(io.blocking(), dir);
        const config = io.path.join(a, dir, "package.jsonc");
        if (!is_file(config)) {
            self.err_at("B001", from, fmt.alloc_print(a, $"no package.jsonc in {io.path.display(a, dir)}"));
            return no_unit;
        }
        const n = name_part(a, io.path.file_name(dir)); // package.jsonc 读坏时用目录名
        self.packages.push(a, .{ .name = n, .prefix = n, .dir, .source = dir, .state = 1 });
        const id = (self.packages.items.len - 1) as u32;
        if (id != 0 and self.in_std(dir)) self.packages.items[id].external = true; // 工具链的 std 不是根包时同下载的包
        self.read_config(id, config, root);
        self.packages.items[id].state = 2;
        return id;
    }

    // "warnings": { "unused": "error", "naming": "off" }：只管这个包自己的代码；种类只认名字（不认 S101）
    fn warnings_config(self: *Program, id: u32, shown: []const u8, wv: json.Value) void {
        const a = self.al();
        if (!(wv == .object)) {
            self.err("B001", shown, 0, 0, "\"warnings\" must be an object");
            return;
        }
        for m in wv.object {
            var k: ?usize = null;
            for name, i in warning_kind_names, [0..) {
                if (name == m.key) k = i;
            }
            const level: ?u8 = if (!(m.value == .string)) null else if (m.value.string == "warn") 0 else if (m.value.string == "error") 1 else if (m.value.string == "off") 2 else null;
            if (k == null) {
                var kinds = List(u8).init(a);
                for name, i in warning_kind_names, [0..) {
                    if (i != 0) kinds.append_slice(", ");
                    kinds.append_slice(name);
                }
                self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"unknown kind of warning '{m.key}' ({kinds.items})"));
                kinds.deinit();
            } else if (level == null) {
                self.err("B001", shown, 0, 0, "a warning's level is \"warn\", \"error\" or \"off\"");
            } else {
                self.packages.items[id].warn[k] = level;
            }
        }
    }

    // package.jsonc：name、prefix、warnings、deps、c；根包还有 overrides、target、memory
    fn read_config(self: *Program, id: u32, config: []const u8, root: bool) void {
        const a = self.al();
        const shown = io.path.display(a, config);
        const text = read_source(a, config) catch |e| {
            self.err("B001", "", 0, 0, fmt.alloc_print(a, $"can't read {shown}: {#error_name(e)}"));
            return;
        };
        const j = json.parse(json.Value, a, text, .{ .jsonc = true }) catch |e| {
            self.err("B001", shown, 0, 1, fmt.alloc_print(a, $"package.jsonc: {#error_name(e)}"));
            return;
        };
        if (!(j == .object)) {
            self.err("B001", shown, 0, 0, "package.jsonc holds an object: { \"name\": \"…\" }");
            return;
        }
        const pk = &self.packages.items[id];
        const name = j.get("name");
        const prefix = j.get("prefix");
        const name_ok = if (name != null) (name == .string and good_package_name(name.string)) else false;
        if (!name_ok) {
            self.err("B001", shown, 0, 0, "\"name\" must be names usable in code joined by '.' (letters, digits and _, not starting with a digit)");
        } else {
            pk.name = name.!.string;
            pk.prefix = name.!.string;
        }
        if (prefix != null) {
            if (!(prefix == .string) or !good_name(prefix.string)) {
                self.err("B001", shown, 0, 0, "\"prefix\" must be a name usable in code (letters, digits and _, not starting with a digit)");
            } else {
                pk.prefix = prefix.string;
            }
        }
        for q, k in self.packages.items, [0..) { // 符号名靠前缀分开：两个包撞了就撞名
            if (k != id and q.prefix == pk.prefix) {
                self.err("B005", shown, 0, 0, fmt.alloc_print(a, $"this package and the one in {io.path.display(a, q.dir)} both use the prefix '{pk.prefix}'; set a different \"prefix\" in one's package.jsonc"));
            }
        }
        if (j.get("c")) |c| self.c_config(id, shown, c);
        if (j.get("warnings")) |wv| self.warnings_config(id, shown, wv);
        if (j.get("basalt")) |need| { // 要的最低工具链版本：旧编译器编新包时一句话说清楚，别报一堆名字没定义
            if (!(need == .string) or need.string.len == 0) {
                self.err("B001", shown, 0, 0, "\"basalt\" is the lowest toolchain version the package needs, like \"0.1\"");
            } else if (toolchain.version_less(toolchain.version, need.string)) {
                self.err("B007", shown, 0, 0, fmt.alloc_print(a, $"this package needs basalt {need.string} or newer; this is basalt {toolchain.version} (update the toolchain)"));
            }
        }
        if (root) {
            if (j.get("target")) |t| { // 没写 --target= 时按它（package_target 先读了；这里报写错的）
                if (!(t == .string) or platform.parse(t.string) == null) {
                    self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"\"target\" is a target basalt knows, like \"spirv-vulkan\" or \"thumbv7em-none-eabihf\" (known: {platform.known})"));
                }
            }
            if (j.get("memory")) |m| self.memory_config(shown, m);
            if (j.get("interrupts")) |v| self.interrupts_config(shown, v);
            if (j.get("overrides")) |ov| {
                if (!(ov == .object)) {
                    self.err("B001", shown, 0, 0, "\"overrides\" must be an object");
                } else {
                    self.overrides = ov;
                    self.overrides_dir = self.packages.items[id].dir;
                    self.overrides_file = shown;
                }
            }
            self.workspace_overrides(self.packages.items[id].dir);
        }
        const deps = j.get("deps") ?? return;
        if (!(deps == .object)) {
            self.err("B001", shown, 0, 0, "\"deps\" must be an object");
            return;
        }
        for m in deps.object {
            const ov: ?json.Value = if (self.overrides) |o| o.get(m.key) else null; // 根包选定的那个
            const wv: ?json.Value = if (self.ws_overrides) |o| o.get(m.key) else null; // 没有时工作区选定的那个
            const d = if (ov != null) self.dep(id, m.key, ov, self.overrides_dir, self.overrides_file) else if (wv != null) self.dep(id, m.key, wv, self.ws_overrides_dir, self.ws_overrides_file) else self.dep(id, m.key, m.value, self.packages.items[id].dir, shown);
            if (d != no_unit) self.packages.items[id].deps.push(a, .{ .name = m.key, .index = d });
        }
    }

    // 从根包往上找工作区（basalt.workspace.jsonc）：根包是它的成员时读它的 "overrides"（build.md 第 2 节；自己定的，2026-12-17，
    // 用户要求照推荐完善包管理：工作区几个成员各是根包，以前要各写一遍）
    fn workspace_overrides(self: *Program, root_dir: []const u8) void {
        const a = self.al();
        var dir: []const u8 = io.path.absolute(a, root_dir) catch return;
        while (true) {
            const file = io.path.join(a, dir, "basalt.workspace.jsonc");
            if (is_file(file)) {
                const text = read_source(a, file) catch return;
                const j = json.parse(json.Value, a, text, .{ .jsonc = true }) catch return; // 写错了由 basalt test 这些在工作区上报
                const ms = (if (j == .object) j.get("members") else null) ?? return;
                if (!(ms == .array)) return;
                var member = false;
                for m in ms.array {
                    if (m == .string and same_dir(a, io.path.join(a, dir, m.string), root_dir)) member = true;
                }
                if (!member) return;
                const ov = j.get("overrides") ?? return;
                if (!(ov == .object)) {
                    self.err("B001", io.path.display(a, file), 0, 0, "\"overrides\" must be an object");
                    return;
                }
                self.ws_overrides = ov;
                self.ws_overrides_dir = dir;
                self.ws_overrides_file = io.path.display(a, file);
                return;
            }
            const up = io.path.parent(dir);
            if (up.len == 0 or up == dir) return;
            dir = up;
        }
    }

    // "interrupts": ["WWDG", "PVD", …]：芯片的外设中断（IRQ0、IRQ1……）按编号排的名字（照芯片手册 / SVD，同 cortex-m-rt 的 device.x）；
    // 名字要能当符号用、不和内核的异常重名；空着的编号写 ""（向量表里那格指到 DefaultHandler）
    fn interrupts_config(self: *Program, shown: []const u8, v: json.Value) void {
        const a = self.al();
        if (!(v == .array)) {
            self.err("B001", shown, 0, 0, "\"interrupts\" lists the chip's interrupt names by number: [\"WWDG\", \"PVD\", …]");
            return;
        }
        if (v.array.len > 480) self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"\"interrupts\" has {v.array.len} entries; the NVIC has at most 480 (ARMv6-M 32)")); // 按架构的上限构建时查
        for x in v.array {
            const name = if (x == .string) x.string else "?";
            if (name.len != 0 and (!good_name(name) or platform.cortex_m_exceptions[0..].contains(name) or name == "DefaultHandler" or name == "Reset")) {
                self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"interrupt name '{name}' must be a name usable in code and not a core exception's (\"\" leaves a number unused)"));
                continue;
            }
            self.interrupts.push(a, name);
        }
    }

    // "memory": { "FLASH": { "origin": "0x0800_0000", "length": "256K" }, "RAM": { … } }（syntax.md 第 19.3 节）：起点、大小是数或者字符串
    // （0x 开头的十六进制、可以带 _、大小可以带 K / M）；要有 FLASH（代码、常量、.data 的初值）和 RAM（.data、.bss、栈）
    fn memory_config(self: *Program, shown: []const u8, m: json.Value) void {
        const a = self.al();
        const usage = "\"memory\" is { \"FLASH\": { \"origin\": \"0x0\", \"length\": \"256K\" }, \"RAM\": { \"origin\": \"0x2000_0000\", \"length\": \"64K\" } }";
        if (!(m == .object)) {
            self.err("B001", shown, 0, 0, usage);
            return;
        }
        for r in m.object {
            const origin = if (r.value == .object) (if (r.value.get("origin")) |v| mem_number(v) else null) else null;
            const length = if (r.value == .object) (if (r.value.get("length")) |v| mem_number(v) else null) else null;
            if (!good_name(r.key) or origin == null or length == null) {
                self.err("B001", shown, 0, 0, usage);
                return;
            }
            self.memory.push(a, .{ .name = r.key, .origin = origin, .length = length });
        }
        var flash = false;
        var ram = false;
        for r in self.memory.items {
            flash = flash or r.name == "FLASH";
            ram = ram or r.name == "RAM";
        }
        if (!flash or !ram) self.err("B001", shown, 0, 0, "\"memory\" needs a \"FLASH\" region (code, constants) and a \"RAM\" region (variables, the stack)");
    }

    // "c": { "sources": […], "include": […], "defines": { … }, "libs": […], "lib_dirs": […], "hooks": true, "libc": true, "dlopen": true, "modules": { … } }
    fn c_config(self: *Program, id: u32, shown: []const u8, c: json.Value) void {
        const a = self.al();
        if (!(c == .object)) {
            self.err("B001", shown, 0, 0, "\"c\" must be an object");
            return;
        }
        const dir = self.packages.items[id].dir;
        var cc = &self.packages.items[id].c;
        cc.sources = self.c_strings(shown, c, "sources", dir);
        cc.include = self.c_strings(shown, c, "include", dir);
        cc.libs = self.c_strings(shown, c, "libs", "");
        cc.lib_dirs = self.c_strings(shown, c, "lib_dirs", dir);
        cc.defines = self.c_defines(shown, c);
        if (c.get("hooks")) |h| {
            if (!(h == .boolean)) self.err("B001", shown, 0, 0, "\"hooks\" must be true or false") else self.packages.items[id].hooks = h.boolean;
        }
        if (c.get("libc")) |h| {
            if (!(h == .boolean)) self.err("B001", shown, 0, 0, "\"libc\" must be true or false") else self.packages.items[id].libc = h.boolean;
        }
        if (c.get("dlopen")) |h| {
            if (!(h == .boolean)) self.err("B001", shown, 0, 0, "\"dlopen\" must be true or false") else self.packages.items[id].dlopen = h.boolean;
        }
        const ms = c.get("modules") ?? return;
        if (!(ms == .object)) {
            self.err("B001", shown, 0, 0, "\"modules\" must be an object: { \"name\": { \"headers\": […] } }");
            return;
        }
        for m in ms.object {
            if (!(m.value == .object) or !good_name(m.key)) {
                self.err("B001", shown, 0, 0, "a C module is \"name\": { \"headers\": […] } with a name usable in code");
                continue;
            }
            self.packages.items[id].c_modules.push(a, .{
                .name = m.key,
                .headers = self.c_strings(shown, m.value, "headers", ""),
                .strip_prefix = self.c_strings(shown, m.value, "strip_prefix", ""),
                .link = self.c_strings(shown, m.value, "link", ""),
                .defines = self.c_defines(shown, m.value),
            });
        }
    }

    // "c" 里的一串字符串；dir 不空时是相对它的路径（规整成键）
    fn c_strings(self: *Program, shown: []const u8, obj: json.Value, k: []const u8, dir: []const u8) [][]const u8 {
        const a = self.al();
        const v = obj.get(k) ?? return &.{};
        var out = List([]const u8).init(a);
        if (!(v == .array)) {
            self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"\"{k}\" must be a list of strings"));
            return &.{};
        }
        for x in v.array {
            if (!(x == .string)) {
                self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"\"{k}\" must be a list of strings"));
                continue;
            }
            out.push(if (dir.len != 0) io.path.absolute(a, io.path.join(a, dir, x.string)).! else x.string);
        }
        return out.to_owned_slice();
    }

    // "defines": { "NAME": "value" | 数 | true / false } → NAME=value
    fn c_defines(self: *Program, shown: []const u8, obj: json.Value) [][]const u8 {
        const a = self.al();
        const d = obj.get("defines") ?? return &.{};
        if (!(d == .object)) {
            self.err("B001", shown, 0, 0, "\"defines\" must be an object: { \"NAME\": \"value\" }");
            return &.{};
        }
        var out = List([]const u8).init(a);
        for e in d.object {
            const val = switch (e.value) {
                .string => |x| x,
                .boolean => |x| if (x) "1" else "0",
                .integer => |x| fmt.alloc_print(a, $"{x}"),
                .float => |x| fmt.alloc_print(a, $"{x}"),
                else => "",
            };
            out.push(fmt.alloc_print(a, $"{e.key}={val}"));
        }
        return out.to_owned_slice();
    }

    // 一个依赖：本地的 {"path"}，或者外部包的 {"url", "hash"}（可以再带 "dir"）
    fn dep(self: *Program, owner: u32, dname: []const u8, spec: json.Value, base: []const u8, file: []const u8) u32 {
        const a = self.al();
        const p = spec.get("path");
        const url = spec.get("url");
        const hash = spec.get("hash");
        const sub = spec.get("dir");
        const shape_ok = spec == .object and (p != null) != (url != null) and (if (p != null) p == .string else true) and (if (url != null) url == .string else true);
        if (!shape_ok) {
            self.err("B001", file, 0, 0, fmt.alloc_print(a, $"dependency '{dname}' needs either \"path\" or \"url\" and \"hash\""));
            return no_unit;
        }
        if (url != null and (hash == null or !(hash == .string))) {
            self.err("B001", file, 0, 0, fmt.alloc_print(a, $"dependency '{dname}' has a \"url\" but no \"hash\" (basalt add writes both)"));
            return no_unit;
        }
        if (sub != null) {
            if (url == null or !(sub == .string) or !good_subdir(sub.string)) {
                self.err("B001", file, 0, 0, fmt.alloc_print(a, $"dependency '{dname}': \"dir\" goes with \"url\" and names a folder inside the downloaded package (relative, no ..)"));
                return no_unit;
            }
        }
        const source: []const u8 = if (url != null) (if (sub != null) fmt.alloc_print(a, $"{url.string}#{sub.string}") else url.string) else "";
        var ddir: []const u8 = if (p != null) io.path.absolute(a, io.path.join(a, base, p.string)).! else "";
        for q in self.packages.items {
            for qd in q.deps.items {
                const d = &self.packages.items[qd.index];
                const same_one = if (url != null) (d.external and d.source == source) else d.dir == ddir;
                if (!(qd.name == dname) or same_one) continue;
                const want = if (url != null) source else io.path.display(a, ddir);
                self.err("B004", file, 0, 0, fmt.alloc_print(a, $"package '{dname}' is required in two versions: '{q.name}' wants {io.path.display(a, d.source)}, '{self.packages.items[owner].name}' wants {want}; pick one in the root package's \"overrides\""));
                return qd.index;
            }
        }
        if (url != null) {
            ddir = hash_dir(a, self.store, hash.!.string);
            if (ddir.len == 0 or !is_dir(ddir)) { // 仓库里还没有：下载（上层给的 fetcher）
                const fetcher = self.fetcher ?? {
                    self.err("B002", file, 0, 0, fmt.alloc_print(a, $"dependency '{dname}' isn't in the package store yet (run 'basalt build' to download it)"));
                    return no_unit;
                };
                io.eprintln($"basalt: fetching '{dname}' from {url.string}");
                io.blocking().make_path(self.store) catch {};
                var why: []const u8 = "";
                const got = fetcher.fetch(fetcher.ctx, a, self.store, url.string, hash.!.string, &why);
                if (got == null) {
                    self.err("B002", file, 0, 0, fmt.alloc_print(a, $"dependency '{dname}': {why}"));
                    return no_unit;
                }
                ddir = hash_dir(a, self.store, got);
            }
            if (sub != null) ddir = io.path.join(a, ddir, sub.string);
        }
        const d = self.load_package(ddir, false, .{ .file });
        if (d != no_unit and url != null) {
            self.packages.items[d].external = true;
            self.packages.items[d].source = source;
        }
        return d;
    }

    // ------------------------------------------------------------ 读模块

    fn key_of(self: *Program, p: []const u8) []const u8 {
        if (self.keys.get(p)) |k| return k;
        const k = io.path.absolute(self.al(), p).!;
        self.keys.put(self.al(), mem.dupe(self.al(), u8, p), k);
        return k;
    }

    // 包里的全部 .bsl（按路径排；不进别的包、. 开头的目录、basalt-out，也不进名字是别的目标的标签的文件夹：
    // Windows 上测 std.crt 时不读 linux/ 那个小 C 库，不然它的 memcpy 和 crt.windows.bsl 的重复）
    fn package_files(self: *Program, dir: []const u8) [][]const u8 {
        const a = self.al();
        var out: RawList([]const u8) = .{};
        var todo = List([]const u8).init(a);
        defer todo.deinit();
        todo.push(dir);
        while (todo.pop()) |d| {
            const here = self.list_dir(d); // 逻辑名：对不上目标的变体不在里面，module() 换成挑中的那份
            for n in here.bsl.items { out.push(a, io.path.join(a, d, n)); }
            for n in here.dirs.items {
                const p = io.path.join(a, d, n);
                if (n.starts_with(".") or n == "basalt-out" or is_file(io.path.join(a, p, "package.jsonc"))) continue;
                if (is_tag(n) and tag_score(n, self.target) == null) continue;
                todo.push(p);
            }
        }
        std_sort(a, out.items);
        return out.to_owned_slice(a);
    }

    fn list_dir(self: *Program, dir: []const u8) *Dir {
        if (self.dirs.get(dir)) |d| return d;
        const a = self.al();
        const d = mem.create(a, Dir);
        d.* = .{};
        const entries = read_dir(a, if (dir.len == 0) "." else dir);
        var tagged = List([]const u8).init(a);
        for e in entries {
            if (e.is_dir) {
                d.dirs.push(a, e.name);
            } else if (variant_tag(e.name) != null) {
                tagged.push(e.name); // 下面按逻辑名分组挑
            } else {
                d.files.push(a, e.name);
            }
        }
        // 名字.标签.bsl：按逻辑名（名字.bsl）分组，每组留对目标最贴切的；不带标签的那份是别的目标都用的
        for name in tagged.items {
            const tag = variant_tag(name).!;
            const logical = fmt.alloc_print(a, $"{name[0 .. name.len - tag.len - 5]}.bsl");
            var v: ?*Variants = null;
            for *x in d.variants.items {
                if (x.logical == logical) v = x;
            }
            if (v == null) {
                d.variants.push(a, .{ .logical });
                v = &d.variants.items[^1];
                if (d.files.items.contains(logical)) v.!.files.push(a, logical);
            }
            v.!.files.push(a, name);
        }
        for *v in d.variants.items {
            var best: []const u8 = "";
            var best_score: u8 = 0;
            for f in v.files.items {
                const tag = variant_tag(f) ?? continue;
                const s = tag_score(tag, self.target) ?? continue;
                if (s > best_score) {
                    best = f;
                    best_score = s;
                    v.clash = "";
                } else if (s == best_score) {
                    v.clash = f; // 两份一样贴切（linux 和 x86_64 都对得上）：读的时候报
                }
            }
            if (best.len == 0) continue; // 没有对得上的：用不带标签的那份（没有就是这个目标上没有这个模块）
            d.real.put(a, v.logical, best);
            if (!d.files.items.contains(v.logical)) d.files.push(a, v.logical);
        }
        for f in d.files.items {
            // 数值 ABI 由目标选择。普通目录导入不能把运行时入口带入库或其他架构。
            if (self.std_package >= 0 and (f == "soft_int_abi.bsl" or f == "soft_f128_abi.bsl" or f == "soft_f80_abi.bsl" or f == "soft_f16_abi.bsl" or f == "soft_aeabi.bsl")) {
                const core = self.packages.items[self.std_package as usize].source;
                if (self.key_of(dir) == self.key_of(io.path.join(a, core, "math"))) continue;
            }
            if (io.path.extension(f) == ".bsl") d.bsl.push(a, f);
        }
        std_sort(a, d.bsl.items);
        self.dirs.put(a, mem.dupe(a, u8, dir), d);
        tagged.deinit();
        return d;
    }

    fn run(self: *Program, input: []const u8) bool {
        const a = self.al();
        const entry = self.module(input, .{}, 0, true);
        if (entry == no_unit) return false;
        self.units.items[entry].requested = true;
        if (self.object_library) {
            // 和语义检查的 find_main 一样只看入口模块。带 main 的交叉自举仍要完整运行时。
            for decl in self.units.items[entry].module.decls {
                if (decl.data == .fn_decl and !decl.data.fn_decl.is_test and decl.data.fn_decl.name == "main") {
                    self.object_library = false;
                    break;
                }
            }
            if (self.object_library) {
                self.hosted_runtime = false;
                self.symbolizer = false;
                self.hot = false;
                self.nocrt = false;
            }
        }
        if (self.tests and !self.packages.items[0].implicit) {
            for f in self.package_files(self.packages.items[0].dir) { _ = self.module(f, .{}, 0, false); }
        }
        // 有包写了 "c": { "hooks": true }：把 std.hooks 读进来
        var any_hooks = false;
        for p in self.packages.items { any_hooks = any_hooks or p.hooks; }
        if (any_hooks) self.hooks = self.std_module("hooks", "index.bsl") != no_unit;
        if (self.bare_runtime.len != 0) { // 裸机：启动代码（rt.bsl）和 LLVM 要调的运行时函数（builtins.bsl：除法、软浮点、memcpy）
            for f in ([_][]const u8{ "rt.bsl", "builtins.bsl" }) {
                const u = self.std_module(self.bare_runtime, f);
                if (u == no_unit) {
                    self.failure = fmt.alloc_print(a, $"can't read std.{self.bare_runtime}'s {f} (the runtime of this bare-metal target)");
                    return false;
                }
                self.units.items[u].runtime = true;
            }
            if (self.bare_runtime == "cortex_m" and !self.aeabi_runtime()) return false; // ARM 的 RTABI 那些：除法、64 位的乘和移位、软浮点
            if (self.target.is_wasm() and !self.wide_int_runtime()) return false; // Cortex-M 的 soft_aeabi 自己给 64 位的；wasm 的 128 位走 std 的
        }
        if (self.test_runner and self.bare_runtime == "wasm") { // 裸的 wasm 的测试运行器：单线程、没有 io（std/wasm/testing.bsl）
            const u = self.std_module("wasm", "testing.bsl");
            if (u == no_unit) {
                self.failure = "can't read std's bare wasm test runner (std.wasm.testing)";
                return false;
            }
            self.units.items[u].runtime = true;
        } else if (self.test_runner and self.std_module("diag", "runner.bsl") == no_unit) {
            self.failure = "can't read std's test runner (std.diag.runner)";
            return false;
        }
        if (self.bench_runner and self.std_module("diag", "bench.bsl") == no_unit) {
            self.failure = "can't read std's bench runner (std.diag.bench)";
            return false;
        }
        if (self.hosted_runtime) {
            // 生成的代码和运行时目标文件都能引用这些符号，不能依靠链接器消去未用段。
            if (!self.runtime_leaf("core", "mem/system.bsl")) return false;
            // system.bsl 在 wasm 上走线性内存里的堆（mem/wasm_heap.bsl，只依赖 builtin）：它也独立加载，不然相对 import 会带上 std.core.mem 的 index（整个堆、分配器）
            const heap_unit = self.std_module("core", "mem/wasm_heap.bsl");
            if (heap_unit == no_unit) {
                self.failure = "can't read hosted runtime module std/core/mem/wasm_heap.bsl";
                return false;
            }
            self.units.items[heap_unit].standalone = true;
            // 不链 C 库的那几个目标（同 driver 的 nocrt）：没有 compiler-rt / libgcc 的 __udivti3 这些
            if (self.target.own_crt() or self.target.no_ti_builtins()) {
                if (!self.wide_int_runtime()) return false;
            }
            if (self.target.os == .wasi and !self.runtime_leaf("crt", "wasi/stubs.bsl")) return false; // wasi-libc 没有的 POSIX 函数的桩
            // startup 的相对依赖也要独立加载，否则沿 std.sys 的目录索引引入整个堆和测试运行器。
            for file in ([_][]const u8{ "pages.bsl", "descriptors.bsl", "debugging.bsl", "startup.bsl", "cpu.bsl" }) {
                if (!self.runtime_leaf("sys", file)) return false;
            }
            const u = self.std_module("diag", "runtime/index.bsl");
            if (u == no_unit) {
                self.failure = "can't read std's runtime diagnostics (std.diag.runtime)";
                return false;
            }
            self.list_dir(io.path.parent(self.disk.items[u])).runtime_root = true;
        }
        if (self.symbolizer and self.std_module("diag", "sym/rt.bsl") == no_unit) {
            self.failure = "can't read std's symbolizer (std.diag.sym.rt)";
            return false;
        }
        if (self.hot and self.std_module("diag", "hot.bsl") == no_unit) {
            self.failure = "can't read std's hot reload (std.diag.hot)";
            return false;
        }
        var half_loaded = !self.soft_f16 or self.std_package < 0;
        var assertions_loaded = !self.hosted_runtime;
        var snapshots_loaded = self.test_runner;
        var contains_loaded = self.std_package < 0;
        var hash_loaded = self.std_package < 0 or self.target.is_gpu() or self.target.is_bare();
        // 一层层往下读：units 会变长，按下标走。读完以后包都知道了（只经 import 用到的 std 包也在里面），再定 std.crt 读不读；
        // 读的话它的模块接着按同一个循环往下读
        var crt_decided = !self.nocrt;
        var i: usize = 0;
        while (true) {
            while (i < self.units.items.len) : (i += 1) {
                const decls = self.units.items[i].module.decls;
                for n in decls {
                    switch (n.data) {
                        .import_decl => |imp| {
                            const t = self.resolve(i as u32, imp, self.units.items[i].path);
                            if (t.unit != no_unit) self.units.items[t.unit].requested = true;
                            self.units.items[i].imports.push(a, .{ .decl = imp, .target = t });
                        },
                        else => {},
                    }
                }
                const pkg = self.units.items[i].package;
                if (!self.units.items[i].standalone and !self.packages.items[pkg].implicit and self.disk.items[i].len > 0) self.folder(i as u32);
                const needs = self.units.items[i].module.needs;
                const test_assertions = self.tests and !self.units.items[i].lazy and needs.test_assertions;
                // check 和 LSP 要检查快照的实际函数签名，但不需要生成测试入口。
                if (!snapshots_loaded and self.tests and !self.hosted_runtime and !self.units.items[i].lazy and needs.test_snapshots) {
                    if (self.std_module("diag", "runner.bsl") == no_unit) {
                        self.failure = "can't read std's snapshot support (std.diag.runner)";
                        return false;
                    }
                    snapshots_loaded = true;
                }
                if (!assertions_loaded and (test_assertions or needs.assertions)) {
                    assertions_loaded = true;
                    if (self.std_module("diag", "expect.bsl") == no_unit) {
                        self.failure = "can't read std's assertion runtime (std.diag.expect)";
                        return false;
                    }
                }
                // 只在非区间成员判断时引入切片和子串查找。str 已经导入 collections.slice。
                if (!contains_loaded and needs.contains) {
                    contains_loaded = true;
                    _ = self.std_module("core", "text/str.bsl");
                }
                if (self.math_ops == no_unit and self.std_package >= 0 and needs.math_ops) {
                    self.math_ops = self.std_module("core", "math/operators.bsl");
                }
                // #hash 和 @derive(.hash) 都可能调用 bs_hash_bytes。散文件没有显式 import 也要找到标准库的导出。
                if (!hash_loaded and needs.hash) {
                    hash_loaded = true;
                    if (self.std_module("core", "hash/rapid.bsl") == no_unit) {
                        self.failure = "can't read std's byte hash (std.core.hash.rapid)";
                        return false;
                    }
                }
                // 源码里有 d64 … d512：把 std.core.decimal 读进来（十进制的运算符换成调它，sema/decimals.bsl；没 import std 的也要）
                if (!self.decimals and self.std_package >= 0 and mentions_decimal(self.units.items[i].text)) {
                    self.decimals = true;
                    const sp = &self.packages.items[self.std_package as usize];
                    _ = self.wanted(io.path.join(a, io.path.join(a, sp.source, "math"), "decimal.bsl"), self.std_package as u32);
                }
                if (!half_loaded and needs.half_float) {
                    const u = self.std_module("core", "math/soft_f16_abi.bsl");
                    if (u == no_unit) {
                        self.failure = "can't read std's half-precision conversions (std.core.math.soft_f16_abi)";
                        return false;
                    }
                    self.units.items[u].runtime = true;
                    half_loaded = true;
                }
                // 目标要 f128 的软件运算、源码里有 f128：把 std.core.math.soft_f128_abi 读进来（导出 __addtf3 这些，LLVM 生成的调用找它）
                if (self.soft_f128 and !self.soft_f128_read and self.std_package >= 0 and self.units.items[i].text.index_of("f128") != null) {
                    self.soft_f128_read = true;
                    const u = self.std_module("core", "math/soft_f128_abi.bsl");
                    if (u != no_unit) self.units.items[u].runtime = true;
                    if (self.target.x87_long_double()) { // f80 ↔ f128 的两个转换（f80 只在 x86 上有）
                        const x = self.std_module("core", "math/soft_f80_abi.bsl");
                        if (x != no_unit) self.units.items[x].runtime = true;
                    }
                    if (self.target.arch == .powerpc64le) { // PowerPC 上的名字是 __addkf3 这些：转给 tf 的
                        const k = self.std_module("core", "math/soft_f128_kf.bsl");
                        if (k != no_unit) self.units.items[k].runtime = true;
                    }
                }
                // 测试构建里有模糊测试块：把 std.diag.fuzz 读进来（带类型的输入从字节切出值，sema/body.bsl 的 fuzz_inputs）
                if (self.tests and !self.fuzz_input and needs.fuzz_input) {
                    self.fuzz_input = true;
                    _ = self.std_module("diag", "fuzz.bsl");
                }
                // 作为值的惰性查询：把 std.core.co 读进来（它是有栈的生成器）
                if (!self.generators and needs.generators) {
                    self.generators = true;
                    _ = self.std_module("core", "co.bsl");
                }
            }
            if (crt_decided) break;
            crt_decided = true;
            if (!self.load_crt()) return false;
        }
        self.check_variants();
        return true;
    }

    // 符号名前缀：包的 prefix + 包里的路径（index.bsl 是它的文件夹）；散文件是 入口的文件名 + 相对它的路径
    fn prefix_of(self: *Program, key: []const u8, pkg: u32, entry: bool) []const u8 {
        const a = self.al();
        const pk = &self.packages.items[pkg];
        if (pk.implicit and entry) return pk.prefix;
        const base = if (pk.implicit) self.entry_dir else pk.dir;
        if (!io.path.inside(key, base) or key.len == base.len) return fmt.alloc_print(a, $"{pk.prefix}.{name_part(a, logical_stem(io.path.stem(key)))}");
        const skip = if (io.path.is_sep(base[^1])) base.len else base.len + 1;
        const rel = key[skip..];
        var parts: RawList([]const u8) = .{};
        var start: usize = 0;
        for k in [0 .. rel.len + 1) {
            if (k < rel.len and !io.path.is_sep(rel[k])) continue;
            if (k > start) parts.push(a, rel[start..k]);
            start = k + 1;
        }
        if (parts.items.len > 0 and parts.items[^1] == "index.bsl") {
            parts.items = parts.items[0..^1];
        } else if (parts.items.len > 0) {
            const ps = parts.items;
            ps[^1] = logical_stem(io.path.stem(ps[^1])); // evented.windows.bsl 也是模块 evented
        }
        var out = List(u8).init(a);
        out.append_slice(pk.prefix);
        for s in parts.items {
            out.push('.');
            out.append_slice(name_part(a, s));
        }
        parts.deinit(a);
        return out.to_owned_slice();
    }

    // 点名读一个模块（不是 import 来的：测试运行器、钩子这些），记下有人要它
    fn wanted(self: *Program, file: []const u8, pkg: u32) u32 {
        const u = self.module(file, .{}, pkg, false);
        if (u != no_unit) self.units.items[u].requested = true;
        return u;
    }

    // 读进包 pkg 的一个模块并解析（同一个文件只读一次）；读不了时报在 from 上、返回 no_unit
    fn module(self: *Program, file0: []const u8, from: Span, pkg: u32, entry: bool) u32 {
        const a = self.al();
        const file = self.variant_file(file0, from, entry) ?? return no_unit;
        const key = self.key_of(file);
        if (entry) self.entry_dir = io.path.parent(key);
        if (self.by_key.get(key)) |u| return u;
        // 没存盘的文字拷进程序自己的 arena：overlay 归给的人（LSP 的会话改了文档就放掉旧的），分析还要用好一阵
        const unsaved: ?[]const u8 = if (self.overlay) |o| (if (o.get(key)) |t| mem.dupe(a, u8, t) as []const u8 else null) else null;
        const text = if (unsaved != null) unsaved else (read_source(a, file) catch |e| {
            if (!entry) self.err_at("S004", from, fmt.alloc_print(a, $"can't read {io.path.display(a, file)}: {#error_name(e)}"));
            if (entry) self.failure = fmt.alloc_print(a, $"can't read {file}: {#error_name(e)}");
            return no_unit;
        });
        const id = self.units.items.len as u32;
        self.by_key.put(a, key, id);
        const shown = io.path.display(a, file);
        var m: ast.Module = undefined;
        var unit_text = text;
        if (self.shared) |sp| { // 语法树指着条目自己的那份文字：单元的文字也用它
            const e = sp.acquire(key, text);
            self.borrowed.push(a, e);
            self.parse_diags(shown, &e.diags);
            m = e.module;
            unit_text = e.text;
        } else if (parse_cache != null and unsaved == null) {
            const p = parse_cache.!.get(key, text);
            self.parse_diags(shown, &p.diags);
            m = p.module;
        } else {
            var diags = Diags{ .a };
            m = parser.parse(a, text, &diags);
            self.parse_diags(shown, &diags);
            diags.deinit();
        }
        self.units.push(a, .{
            .path = shown,
            .key,
            .prefix = self.prefix_of(key, pkg, entry),
            .package = pkg,
            .module = m,
            .text = unit_text,
            .is_index = io.path.file_name(file) == "index.bsl",
            .lazy = pkg != 0,
        });
        self.disk.push(a, file);
        return id;
    }

    // 按目标换成该读的那份（build.md 第 1 节）：逻辑名（evented.bsl）换成挑中的变体；直接点名一个对不上目标的变体、
    // 两份一样贴切时报错、给 null
    fn variant_file(self: *Program, file: []const u8, from: Span, entry: bool) ?[]const u8 {
        const a = self.al();
        const name = io.path.file_name(file);
        const d = self.list_dir(io.path.parent(file));
        for v in d.variants.items {
            if (v.logical == name and v.clash.len != 0) {
                const why = fmt.alloc_print(a, $"{d.real.get(name).!} and {v.clash} both fit {self.target.name()}: give one of them a more specific target ('linux-aarch64')");
                if (entry) self.failure = why else self.err_at("B006", from, why);
                return null;
            }
        }
        if (d.real.get(name)) |r| return io.path.sibling(a, file, r);
        if (variant_tag(name)) |tag| {
            if (tag_score(tag, self.target) == null) {
                const why = fmt.alloc_print(a, $"{io.path.display(a, file)} is the '{tag}' variant: it isn't built for {self.target.name()} (import '{logical_stem(io.path.stem(name))}', or build with a --target= it fits)");
                if (entry) self.failure = why else self.err_at("B006", from, why);
                return null;
            }
        }
        return file;
    }

    // 有变体的模块：读进来的那份和别的变体的 pub 声明（名字、种类、签名的写法）要一样——在哪个平台上编都能发现
    // 别的平台少实现了、写得不一样的（build.md 第 1 节）。别的变体只解析，不查
    fn check_variants(self: *Program) void {
        const a = self.al();
        var seen: Set(u32) = .{}; // 同一个目录可能按不同的写法列过几次：一个模块只查一遍
        var it = self.dirs.iter();
        while (it.next()) |e| {
            const dir = e.key;
            for v in e.value.variants.items {
                const chosen = e.value.real.get(v.logical) ?? v.logical;
                const unit = self.by_key.get(self.key_of(io.path.join(a, dir, chosen)));
                if (unit == null) continue; // 没读进来：不查
                if (seen.put(a, unit)) continue; // 查过了
                const u = &self.units.items[unit];
                u.has_variants = true;
                const mine = pub_sigs(a, u.module, u.text);
                for f in v.files.items {
                    if (f == chosen) continue;
                    const text = read_source(a, io.path.join(a, dir, f)) catch continue;
                    var diags = Diags{ .a };
                    const m = parser.parse(a, text, &diags);
                    if (diags.list.items.len != 0) { diags.deinit(); continue; }; // 别的变体自己有语法错：在它的平台上报
                    const theirs = pub_sigs(a, m, text);
                    for s in mine {
                        const at = Span{ .file = u.path, .begin = s.begin, .end = s.end };
                        if (find_sig(theirs, s.name)) |t| {
                            if (!(t.sig == s.sig)) self.err_at("B006", at, fmt.alloc_print(a, $"'{s.name}' is declared differently in {f}: '{s.sig}' here, '{t.sig}' there (the variants of {v.logical} are one interface)"));
                        } else {
                            self.err_at("B006", at, fmt.alloc_print(a, $"'{s.name}' is missing from {f} (the variants of {v.logical} declare the same pub names)"));
                        }
                    }
                    for t in theirs {
                        if (find_sig(mine, t.name) == null) self.err_at("B006", .{ .file = u.path }, fmt.alloc_print(a, $"{f} declares pub '{t.name}' that {chosen} doesn't (the variants of {v.logical} declare the same pub names)"));
                    }
                    diags.deinit();
                }
            }
        }
        seen.deinit(a);
    }

    // 包里起了名字的 C 头文件模块：头文件翻成 basalt 源码（cinterop/cimport.bsl），当一个模块读进来（同一个只翻一次）；
    // static inline 的包装记进 c_wraps（生成时和包里的 C 源文件一起编）
    fn c_module(self: *Program, pkg: u32, m: CModule, span: Span) u32 {
        const a = self.al();
        const pk = self.packages.items[pkg];
        const key = fmt.alloc_print(a, $"<c>{pk.dir}/{m.name}");
        if (self.by_key.get(key)) |u| return u;
        const ch = self.c_headers ?? {
            self.err_at("C001", span, "reading C headers needs the toolchain (this command doesn't set it up)");
            return no_unit;
        };
        var flags = List([]const u8).init(a);
        defer flags.deinit(); // translate 给的 flags 是自己的一份
        flags.push(fmt.alloc_print(a, $"-I{pk.dir}"));
        for x in pk.c.include { flags.push(fmt.alloc_print(a, $"-I{x}")); }
        for x in pk.c.defines { flags.push(fmt.alloc_print(a, $"-D{x}")); }
        for x in m.defines { flags.push(fmt.alloc_print(a, $"-D{x}")); }
        const ci = ch.translate(ch.ctx, a, .{ .headers = m.headers, .flags = flags.items, .strip_prefix = m.strip_prefix });
        if (ci.failure) |why| {
            self.err_at("C001", span, if (ci.unavailable) why else fmt.alloc_print(a, $"reading the headers of C module '{m.name}' failed:\n{why}"));
            return no_unit;
        }
        const id = self.units.items.len as u32;
        self.by_key.put(a, key, id);
        var diags = Diags{ .a };
        const shown = fmt.alloc_print(a, $"<c:{m.name}>");
        const parsed = parser.parse(a, ci.source, &diags);
        self.parse_diags(shown, &diags);
        self.units.push(a, .{ .path = shown, .key, .prefix = fmt.alloc_print(a, $"{pk.prefix}.c.{m.name}"), .package = pkg, .module = parsed, .text = ci.source, .lazy = pkg != 0, .is_c = true });
        self.disk.push(a, "");
        self.c_units.push(a, id);
        if (ci.wrappers.len != 0) {
            var text = List(u8).init(a);
            for h in m.headers { text.append_slice(fmt.alloc_print(a, $"#include \"{h}\"\n")); }
            text.append_slice(ci.wrappers);
            self.c_wraps.push(a, .{ .name = m.name, .text = text.to_owned_slice(), .flags = mem.dupe(a, []const u8, ci.flags) });
        }
        diags.deinit();
        return id;
    }

    // 包里的模块：同文件夹的别的 .bsl（按名字排）、这个文件夹往上到包根各层的 index.bsl（近的先）
    fn folder(self: *Program, i: u32) void {
        const a = self.al();
        const pkg = self.units.items[i].package;
        const pkg_dir = self.packages.items[pkg].dir;
        const dir = io.path.parent(self.disk.items[i]);
        const here = self.list_dir(dir);
        if (!here.folded) {
            here.folded = true;
            var units: RawList(u32) = .{};
            var chain: RawList(u32) = .{};
            const names = mem.dupe(a, []const u8, here.bsl.items); // module() 里可能再列别的文件夹
            for n in names {
                const u = self.module(io.path.join(a, dir, n), .{}, pkg, false);
                if (u == no_unit) continue;
                if (here.runtime_root) self.units.items[u].runtime = true;
                units.push(a, u);
            }
            var d = dir;
            while (true) {
                if (self.list_dir(d).files.items.contains("index.bsl")) {
                    const u = self.module(io.path.join(a, d, "index.bsl"), .{}, pkg, false);
                    if (u != no_unit) chain.push(a, u);
                }
                const key = self.key_of(if (d.len == 0) "." else d);
                if (here.runtime_root or key == pkg_dir or !io.path.inside(key, pkg_dir)) break;
                const up = io.path.parent(d);
                d = if (up.len == 0) io.path.parent(key) else up;
            }
            here.units = units;
            here.chain = chain;
        }
        var sibs: RawList(u32) = .{};
        for u in here.units.items {
            if (u != i) sibs.push(a, u);
        }
        self.units.items[i].siblings = sibs;
        self.units.items[i].index_chain.append_slice(a, here.chain.items);
    }

    // 包名（可以是 std.core 这样几段）是不是 import 路径开头的几段：是就给出段数，不是给 0
    fn name_prefix(path: [][]const u8, name: []const u8) usize {
        var n: usize = 0;
        var start: usize = 0;
        for k in [0 .. name.len + 1) {
            if (k < name.len and name[k] != '.') continue;
            if (n >= path.len or !(path[n] == name[start..k])) return 0;
            n += 1;
            start = k + 1;
        }
        return n;
    }

    // import 的路径 → 模块（和最后一段的声明）
    fn resolve(self: *Program, i: u32, imp: *ast.Import, file: []const u8) ImportTarget {
        const a = self.al();
        const pkg = self.units.items[i].package;
        const pk = self.packages.items[pkg];
        var t = ImportTarget{};
        if (imp.path.len == 0 or imp.path[^1].len == 0) return t; // 语法错，报过了
        const span = Span{ .file, .begin = imp.path_span.begin, .end = imp.path_span.end };
        if (imp.dots == 0) {
            const head = imp.path[0];
            if (head == "builtin" and imp.path.len == 1) return t; // 编译器给的
            const own = if (pk.implicit) 0 else name_prefix(imp.path, pk.name);
            if (own > 0) { // 自己的包名：从包的根目录按文件走
                if (imp.path.len <= own) {
                    self.err_at("S004", span, fmt.alloc_print(a, $"import a module of the package, e.g. 'import {pk.name}.util;'"));
                    return t;
                }
                _ = self.walk(pk.dir, imp.path[own..], span, pkg, &t);
                return t;
            }
            if (head == "std" and imp.path.len >= 2 and imp.path[1] == "core") { // 标准库的核心包：只看得见 std/core/index.bsl 导出的
                if (self.std_package < 0) {
                    self.err_at("S004", span, "can't find the standard library: set BASALT_STD to the folder of std.core (the one with index.bsl)");
                } else if (imp.path.len < 3 and imp.items.len == 0 and !imp.glob) {
                    self.err_at("S004", span, "import a module of std.core, e.g. 'import std.io;'");
                } else {
                    _ = self.exports(self.std_package as u32, imp.path[2..], span, &t);
                }
                return t;
            }
            for cm in pk.c_modules.items { // 包里起了名字的 C 头文件模块
                if (!(head == cm.name)) continue;
                if (imp.path.len > 1) {
                    self.err_at("S004", span, fmt.alloc_print(a, $"a C module is imported whole: 'import {head};'"));
                } else {
                    t.unit = self.c_module(pkg, cm, span);
                }
                return t;
            }
            for d in pk.deps.items { // 依赖的包：只看得见它的 index.bsl 导出的
                const n = name_prefix(imp.path, d.name);
                if (n > 0) {
                    _ = self.exports(d.index, imp.path[n..], span, &t);
                    return t;
                }
            }
            if (head == "std") {
                // 工具链里 std 的包不写 deps 也认（std.md 第 0.3 节）；std 自己的包只能往下依赖，要写在 deps 里（依赖图查得出环）
                const second = if (imp.path.len > 1) imp.path[1] else "";
                const own_std = self.in_std(pk.dir);
                const d = if (own_std) no_unit else self.std_package_of(second, span);
                if (d != no_unit) {
                    _ = self.exports(d, imp.path[2..], span, &t);
                    return t;
                }
                const why: []const u8 = if (own_std) "a std package lists the std packages it uses in \"deps\" of package.jsonc, and only lower ones (docs/std.md 0.3)" else "not a package of the toolchain's std";
                self.err_at("S004", span, fmt.alloc_print(a, $"unknown standard package 'std.{second}': {why}"));
                return t;
            }
            self.err_at("S004", span, fmt.alloc_print(a, $"unknown package '{head}' (a module next to this file is 'import .{head};'; other packages go in \"deps\" of package.jsonc)"));
            return t;
        }
        var dir = io.path.parent(self.disk.items[i]);
        if (imp.dots == 2) {
            const key = self.key_of(if (dir.len == 0) "." else dir);
            const up = io.path.parent(dir);
            dir = if (up.len == 0) io.path.parent(key) else up;
        }
        if (!pk.implicit and !io.path.inside(self.key_of(if (dir.len == 0) "." else dir), pk.dir)) {
            self.err_at("S004", span, "this import goes outside the package (its top is the folder with package.jsonc)");
            return t;
        }
        _ = self.walk(dir, imp.path, span, pkg, &t);
        return t;
    }

    // 包 pkg 是工具链的 std 里的（std.core、std.io……；std.md 第 0.3 节）
    pub fn is_std(self: *const Program, pkg: u32) bool {
        return (self.std_package >= 0 and pkg == self.std_package as u32) or self.in_std(self.packages.items[pkg].dir);
    }

    // dir 在工具链的 std 里（std/ 下的包）
    fn in_std(self: *const Program, dir: []const u8) bool {
        return self.std_root.len > 0 and io.path.inside(dir, self.std_root) and dir.len > self.std_root.len;
    }

    // 工具链里 std 的包 std.<name>（std/<name>，没读过就读）；没有是 no_unit
    fn std_package_of(self: *Program, name: []const u8, from: Span) u32 {
        if (self.std_root.len == 0 or !good_name(name)) return no_unit;
        const a = self.al();
        const dir = io.path.join(a, self.std_root, name);
        if (!is_file(io.path.join(a, dir, "package.jsonc"))) return no_unit;
        const id = self.load_package(dir, false, from);
        if (id != no_unit and !(self.packages.items[id].name == fmt.alloc_print(a, $"std.{name}"))) {
            self.err_at("B001", from, fmt.alloc_print(a, $"{io.path.display(a, dir)}/package.jsonc must have \"name\": \"std.{name}\""));
            return no_unit;
        }
        return id;
    }

    // 不链 C 库（std.crt）：包里有 C / C++（源码、库、C 头文件的模块、钩子）、直接用 C 库的（"libc"）、Linux 上运行时载动态库的（"dlopen"）
    // 照旧链 C 运行时；不然读 std.crt（连同 libm/）
    fn load_crt(self: *Program) bool {
        for pk in self.packages.items {
            if (pk.c.sources.len != 0 or pk.c.libs.len != 0 or pk.c_modules.items.len != 0 or pk.hooks) self.c_code = true;
            if (self.c_code or pk.libc) self.nocrt = false;
            if (pk.dlopen and self.target.os != .windows) self.nocrt = false; // Windows 的 LoadLibrary 在 kernel32 里
        }
        if (!self.nocrt) {
            // 链 glibc 的 x86_64 Linux：#cpu_supports 读的 __cpu_model 和启动时填它的构造函数（以前靠 libgcc.a：自己的链接器不链它）
            if (self.hosted_runtime and self.target.arch == .x86_64 and self.target.os == .linux and !self.target.is_musl()) {
                if (!self.native_leaf("crt", "cpu/cpu_model.bsl") or !self.native_leaf("crt", "cpu/glibc_init.bsl")) return false;
            }
            return true;
        }
        if (!self.native_leaf("crt", "start/start.bsl")) return false; // 进程入口：按目标挑 start.windows.bsl 这些
        if (!self.native_leaf("crt", "libc/common.bsl")) return false;
        if (!self.native_leaf("crt", "libc/memory.bsl")) return false; // 按目标挑 memory.linux-x86_64.bsl 这些
        if (self.target.os == .windows and !self.native_leaf("crt", "start/arch.bsl")) return false; // arch.windows-<架构>.bsl
        if (!self.native_leaf("crt", "cpu/cpu_model.bsl")) return false;
        if (self.target.os == .linux and !self.nocrt_folder("linux")) return false;
        if (self.target.os == .wasi and !self.nocrt_folder("wasi")) return false;
        if (self.target.arch == .armv7 and !self.aeabi_runtime()) return false; // ARMv7-A 没有整数除法、VFP 没有 64 位整数和浮点互转：libgcc 的那些
        for f in ([_][]const u8{ "trig.bsl", "exp_log.bsl", "inverse.bsl", "pow.bsl", "rounding.bsl" }) {
            if (!self.native_leaf("crt", fmt.alloc_print(self.al(), $"libm/{f}"))) return false; // vectors.bsl 是测试数据，不读
        }
        // f128 的 sinf128 / sinl 这些（和 f80 的 fmal 用的 bs_fma80）：名字不和系统的撞的目标上（platform.Target.crt_quad_math）。
        // 用到才生成（同 wide_div）：空程序不拖进 f128 的数学函数
        if (self.target.crt_quad_math()) {
            for f in ([_][]const u8{ "quad_tables.bsl", "quad.bsl" }) {
                if (!self.native_leaf("crt", fmt.alloc_print(self.al(), $"libm/{f}"))) return false;
            }
            self.quad = self.std_module("crt", "libm/quad.bsl");
            const u = &self.units.items[self.quad];
            if (u.package != 0) { // 测 std.crt 自己（它是根包）时照常查、跑它的测试
                u.lazy = true;
                u.requested = false;
            }
        }
        // long double 是 x87 的 80 位的（x86_64、i686）：sinl、powl 这些用 x87 的指令算（libm/x87_core.x86.bsl，按系统的调用约定接进来的 x87.<系统>-<架构>.bsl；名字带架构：别的架构上查、测整个 crt 时不编它们）
        if (self.target.is_x86()) {
            for f in ([_][]const u8{ "x87_core.bsl", "x87.bsl" }) {
                if (!self.native_leaf("crt", fmt.alloc_print(self.al(), $"libm/{f}"))) return false;
            }
        }
        return true;
    }

    // 不链 C 库时按系统读的那个小 C 库：std/crt/<name>/ 下的全部文件（basalt 写的 read、mmap、pthread_create……）
    fn nocrt_folder(self: *Program, name: []const u8) bool {
        const a = self.al();
        const id = self.std_package_of("crt", .{});
        if (id == no_unit) return false;
        const dir = io.path.join(a, self.packages.items[id].source, name);
        for f in self.list_dir(dir).bsl.items {
            if (!self.native_leaf("crt", fmt.alloc_print(a, $"{name}/{f}"))) return false;
        }
        return true;
    }

    // 不链 C 运行时的模块（入口、TLS、memcpy、数学函数）：同 runtime_leaf，另外不进 ThinLTO
    fn native_leaf(self: *Program, pkg: []const u8, file: []const u8) bool {
        if (!self.runtime_leaf(pkg, file)) return false;
        self.units.items[self.std_module(pkg, file)].native = true; // 已经读进来的，std_module 给原来的那个
        return true;
    }

    // 宽整数的运行时：128 位的除法、和浮点互转（soft_int_abi：用到才生成）、soft_int；wasm 上还有 128 位的乘、移位（soft_ti：
    // wasi 的 sysroot 不带 compiler-rt，裸的更没有）
    fn wide_int_runtime(self: *Program) bool {
        if (!self.runtime_leaf("core", "math/soft_int.bsl")) return false;
        if (self.target.is_wasm() and !self.runtime_leaf("core", "math/soft_ti.bsl")) return false;
        self.wide_div = self.std_module("core", "math/soft_int_abi.bsl");
        if (self.wide_div == no_unit) {
            self.failure = "can't read std's wide integer runtime (std.core.math.soft_int_abi)";
            return false;
        }
        const abi = &self.units.items[self.wide_div];
        abi.runtime = true;
        abi.standalone = true;
        abi.lazy = true;
        abi.requested = false;
        return true;
    }

    // ARM 的运行时 ABI（std.core.math.soft_aeabi：__aeabi_* 的除法、软浮点、转换）：Cortex-M 的裸机、32 位 ARM 的 Linux 不链 C 库时
    fn aeabi_runtime(self: *Program) bool {
        const u = self.std_module("core", "math/soft_aeabi.bsl");
        if (u == no_unit) {
            self.failure = "can't read std's ARM runtime helpers (std.core.math.soft_aeabi)";
            return false;
        }
        self.units.items[u].runtime = true;
        return true;
    }

    fn runtime_leaf(self: *Program, pkg: []const u8, file: []const u8) bool {
        const id = self.std_module(pkg, file);
        if (id == no_unit) {
            self.failure = fmt.alloc_print(self.al(), $"can't read hosted runtime module std/{pkg}/{file}");
            return false;
        }
        self.units.items[id].standalone = true;
        self.units.items[id].runtime = true;
        return true;
    }

    // 编译器自己要的 std 的模块（测试的运行器、钩子、协程的帧……）：std.<pkg> 包里的 file；读不到是 no_unit
    fn std_module(self: *Program, pkg: []const u8, file: []const u8) u32 {
        const id = if (pkg == "core") (if (self.std_package >= 0) self.std_package as u32 else no_unit) else self.std_package_of(pkg, .{});
        if (id == no_unit) return no_unit;
        var path: []const u8 = io.path.join(self.al(), self.packages.items[id].source, file);
        if (!self.list_dir(io.path.parent(path)).bsl.items.contains(io.path.file_name(path))) {
            if (self.moved_runtime(id, file)) |p| path = p;
        }
        return self.wanted(path, id);
    }

    // 编译器按路径要的 std 的模块，std 整理文件夹挪了位置时照文件名在包里找：同名的文件（runner.bsl），或者同名的文件夹的
    // index.bsl（co.bsl → co/index.bsl）；只有一个才认（自己定的，2026-12-17：编译器写的路径不用跟着 std 改，种子也不用跟着换）
    fn moved_runtime(self: *Program, pkg: u32, file: []const u8) ?[]const u8 {
        const base = io.path.file_name(file);
        const stem = base[0 .. base.len - 4];
        var found: ?[]const u8 = null;
        for f in self.package_files(self.packages.items[pkg].source) {
            const name = io.path.file_name(f);
            const hit = name == base or (name == "index.bsl" and io.path.file_name(io.path.parent(f)) == stem);
            if (!hit) continue;
            if (found != null) return null; // 有两个：不猜
            found = f;
        }
        return found;
    }

    // 别的包：从它的根 index.bsl 起，每一段是 index 导出的模块（pub import），最后一段也可以是导出的声明
    fn exports(self: *Program, pkg: u32, parts: [][]const u8, span: Span, out: *ImportTarget) bool {
        const a = self.al();
        const idx = io.path.join(a, self.packages.items[pkg].dir, "index.bsl");
        if (!is_file(idx)) {
            self.err_at("S004", span, fmt.alloc_print(a, $"package '{self.packages.items[pkg].name}' has no index.bsl to import from"));
            return false;
        }
        var m = self.module(idx, span, pkg, false);
        if (m == no_unit) return false;
        for part, i in parts, [0..) {
            var hit: ?*ast.Import = null;
            for n in self.units.items[m].module.decls {
                switch (n.data) {
                    .import_decl => |imp| {
                        const bound = if (imp.alias.len > 0) imp.alias else if (imp.path.len == 0) "" else imp.path[^1];
                        if (imp.is_pub and !imp.glob and imp.items.len == 0 and bound == part) hit = imp;
                    },
                    else => {},
                }
            }
            if (hit) |h| {
                const t = self.resolve(m, h, self.units.items[m].path);
                if (t.unit != no_unit and t.member.len == 0) {
                    m = t.unit;
                    continue;
                }
            }
            if (i + 1 == parts.len) {
                out.* = .{ .unit = m, .member = part };
                return true;
            }
            self.err_at("S004", span, fmt.alloc_print(a, $"'{self.units.items[m].prefix}' doesn't export a module '{part}' (other packages only see what its index.bsl exports)"));
            return false;
        }
        out.* = .{ .unit = m };
        return true;
    }

    // 从 dir 起按文件走：一段段是文件夹、文件（.bsl 或者文件夹的 index.bsl）；文件后面最多还有一段，是它里面的声明；
    // 文件夹后面的最后一段不是文件、子文件夹时，是文件夹 index.bsl 里的声明
    fn walk(self: *Program, start_dir: []const u8, parts: [][]const u8, span: Span, pkg: u32, out: *ImportTarget) bool {
        const a = self.al();
        var dir = start_dir;
        for part, i in parts, [0..) {
            const name = fmt.alloc_print(a, $"{part}.bsl");
            const file = io.path.join(a, dir, name);
            const sub = io.path.join(a, dir, part);
            const last = i + 1 == parts.len;
            const here = self.list_dir(dir);
            const exact_file = here.files.items.contains(name);
            const exact_dir = here.dirs.items.contains(part);
            const has_file = exact_file or (windows and contains_fold(here.files.items, name)); // 不分大小写的文件系统
            const has_dir = exact_dir or (windows and contains_fold(here.dirs.items, part));
            const index = io.path.join(a, dir, "index.bsl");
            if (last and i > 0 and !exact_file and !exact_dir and here.files.items.contains("index.bsl")) { // import .collections.List
                out.* = .{ .unit = self.module(index, span, pkg, false), .member = part };
                return out.unit != no_unit;
            }
            if (has_file and (last or i + 2 == parts.len or !has_dir)) {
                if (!exact_file) {
                    self.err_at("S004", span, fmt.alloc_print(a, $"module '{part}' is spelled with different letter case on disk"));
                    return false;
                }
                if (!last and i + 2 != parts.len) {
                    self.err_at("S004", span, fmt.alloc_print(a, $"'{part}' is a file: after it comes at most one name"));
                    return false;
                }
                out.* = .{ .unit = self.module(file, span, pkg, false), .member = if (last) "" else parts[i + 1] };
                return out.unit != no_unit;
            }
            const sub_index = io.path.join(a, sub, "index.bsl");
            if (last and exact_dir and self.list_dir(sub).files.items.contains("index.bsl")) { // 文件夹：它的 index.bsl
                out.* = .{ .unit = self.module(sub_index, span, pkg, false) };
                return out.unit != no_unit;
            }
            if (!last and exact_dir) {
                dir = sub;
                continue;
            }
            const alt = if (has_dir) "" else fmt.alloc_print(a, $" or {io.path.display(a, sub_index)}");
            self.err_at("S004", span, fmt.alloc_print(a, $"can't find module '{part}': no {io.path.display(a, file)}{alt}"));
            return false;
        }
        return false;
    }
};

// 一个 pub 声明：名字、签名的写法（空白合成一个空格）、位置
const PubSig = struct { name: []const u8, sig: []const u8, begin: u32, end: u32 };

// 模块里 pub 的函数、常量、变量、类型和转出的 import（接口检查比这些）
fn pub_sigs(a: mem.Allocator, m: ast.Module, text: []const u8) []PubSig {
    var out = List(PubSig).init(a);
    for n in m.decls {
        switch (n.data) {
            .fn_decl => |f| {
                if (!f.is_pub) continue;
                const end = if (f.body) |b| b.span.begin else n.span.end;
                out.push(.{ .name = f.name, .sig = squash(a, fmt.alloc_print(a, $"fn {f.name}{text[f.name_span.end..end]}")), .begin = f.name_span.begin, .end = f.name_span.end });
            },
            .var_decl => |v| {
                if (!v.is_pub) continue;
                const ty = if (v.ty) |t| text[t.span.begin..t.span.end] else "";
                const kind = if (v.is_ctor) "type constructor" else if (v.is_const) "const" else "var";
                out.push(.{ .name = v.name, .sig = squash(a, fmt.alloc_print(a, $"{kind} {v.name}{if (ty.len != 0) ": " else ""}{ty}")), .begin = v.name_span.begin, .end = v.name_span.end });
            },
            else => {},
        }
    }
    return out.to_owned_slice();
}

fn find_sig(xs: []const PubSig, name: []const u8) ?PubSig {
    for x in xs {
        if (x.name == name) return x;
    }
    return null;
}

// 连着的空白合成一个空格、去掉两头的（比签名时不管换行、缩进）
fn squash(a: mem.Allocator, s: []const u8) []const u8 {
    var out = List(u8).init(a);
    var space = false;
    for c in s.trim() {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            space = true;
            continue;
        }
        if (space and out.items.len != 0) out.push(' ');
        space = false;
        out.push(c);
    }
    return out.to_owned_slice();
}

// 报错的位置：哪个文件（显示的路径）的哪段
pub const Span = struct {
    file: []const u8 = "",
    begin: u32 = 0,
    end: u32 = 0,
};

fn std_sort(a: mem.Allocator, items: [][]const u8) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const x = items[i];
        var j = i;
        while (j > 0 and mem.less(x, items[j - 1])) : (j -= 1) items[j] = items[j - 1];
        items[j] = x;
    }
    _ = a;
}

// ---------------------------------------------------------------- 转储（同 C 接口的 bs_units）

fn put_list(a: mem.Allocator, out: *RawList(u8), what: []const u8, xs: []const u32) void {
    if (xs.len == 0) return;
    out.append_slice(a, "  ");
    out.append_slice(a, what);
    for x in xs { (out.append_slice(a, fmt.alloc_print(a, $" {x}"))); }
    out.append_slice(a, "\n");
}

// 装 path 的程序，转储成 bs_units 的写法；结果从 a 分配
pub fn dump(a: mem.Allocator, path: []const u8) []u8 {
    var p = Program.init(a);
    defer p.deinit();
    const al = p.al();
    var out: RawList(u8) = .{};
    defer out.deinit(al);
    if (!p.load(path)) (out.append_slice(al, "failed\n"));
    for pk, i in p.packages.items, [0..) {
        out.append_slice(al, fmt.alloc_print(al, $"package {i} {pk.name} prefix={pk.prefix}"));
        if (pk.implicit) (out.append_slice(al, " implicit"));
        if (pk.external) (out.append_slice(al, " external"));
        for d in pk.deps.items { (out.append_slice(al, fmt.alloc_print(al, $" dep={d.name}:{d.index}"))); }
        out.append_slice(al, "\n");
    }
    for u, i in p.units.items, [0..) {
        out.append_slice(al, fmt.alloc_print(al, $"unit {i} {u.prefix} pkg={u.package}"));
        if (u.is_index) (out.append_slice(al, " index"));
        if (u.lazy) (out.append_slice(al, " lazy"));
        out.append_slice(al, fmt.alloc_print(al, $" {u.path}\n"));
        for imp in u.imports.items {
            var at: u32 = 0;
            for n in u.module.decls { // import 语句的起点（ImportEntry 只记了声明）
                switch (n.data) {
                    .import_decl => |d| {
                        if (d == imp.decl) at = n.span.begin;
                    },
                    else => {},
                }
            }
            const target = if (imp.target.unit == no_unit) "-" else fmt.alloc_print(al, $"{imp.target.unit}");
            const member = if (imp.target.member.len == 0) "" else fmt.alloc_print(al, $" {imp.target.member}");
            out.append_slice(al, fmt.alloc_print(al, $"  import {at} {target}{member}\n"));
        }
        put_list(al, &out, "siblings", u.siblings.items);
        put_list(al, &out, "chain", u.index_chain.items);
    }
    for d in p.diags.items { (out.append_slice(al, fmt.alloc_print(al, $"! {d.code} {d.begin} {d.end} {d.message}\n"))); }
    return mem.dupe(a, u8, out.items);
}

// ---------------------------------------------------------------- 对照的测试用的入口

// 源码里有没有 d64 / d128 / d256 / d512 这几个名字（前后不连着字母、数字、_）
fn mentions_decimal(text: []const u8) bool {
    for w in ([_][]const u8{ "d64", "d128", "d256", "d512" }) {
        if (text.contains_word(w)) return true;
    }
    return false;
}

// // #only: 写的不是这个平台
pub fn other_platform(a: mem.Allocator, path: []const u8) bool {
    const which = header_marker(a, path, "// #only:") ?? return false;
    return !which.trim().starts_with(if (builtin.os == .windows) "windows" else "linux");
}

// 用例开头的注释里以 marker 开头的那一行剩下的部分
fn header_marker(a: mem.Allocator, path: []const u8, marker: []const u8) ?[]const u8 {
    const text = io.read_file(io.blocking(), a, path) catch return null;
    var it = text.lines();
    while (it.next()) |line| {
        if (!line.starts_with("//")) return null;
        if (line.starts_with(marker)) return line[marker.len..];
    }
    return null;
}

// ---------------------------------------------------------------- 测试

// "memory" 里的数：JSON 的数，或者字符串 "0x2000_0000"、"64K"、"1M"、"4096"
fn mem_number(v: json.Value) ?u64 {
    if (v == .integer) return if (v.integer >= 0) v.integer as u64 else null;
    if (!(v == .string)) return null;
    var t = v.string;
    var unit: u64 = 1;
    if (t.ends_with("K") or t.ends_with("k")) {
        unit = 1024;
        t = t[0..^1];
    } else if (t.ends_with("M") or t.ends_with("m")) {
        unit = 1024 * 1024;
        t = t[0..^1];
    }
    const hex = t.starts_with("0x") or t.starts_with("0X");
    const n = fmt.parse_int(u64, if (hex) t[2..] else t, if (hex) 16 else 10) catch return null;
    return n * unit;
}

test "隐式依赖按语法判断，宿主诊断文本不引入堆和测试模块" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var tmp = try io.TempDir.create(a, "basalt-needs");
    defer tmp.deinit();
    const main = tmp.file(arena.allocator(), "main.bsl");
    try io.write_file(io.blocking(), main,
        \\// async fn f() void, fuzz "text", #hash(data)
        \\pub fn main() void { _ = "async stack"; }
        \\
    );
    var p = Program.init(a);
    defer p.deinit();
    p.tests = true;
    p.hosted_runtime = true;
    try #expect(p.load(main) and p.diags.items.len == 0);
    try #expect(!p.generators and !p.fuzz_input);
    var allocators: usize = 0;
    var startups: usize = 0;
    var mapping: usize = 0;
    for u in p.units.items {
        if (std_named(u.prefix, "std.core.mem.system") and u.requested) allocators += 1;
        if (std_named(u.prefix, "std.sys.startup") and u.requested) startups += 1;
        if (std_named(u.prefix, "std.sys.pages") and u.requested) mapping += 1;
        if (std_named(u.prefix, "std.sys.debugging") or std_named(u.prefix, "std.sys.descriptors")) {
            try #expect(u.requested and u.standalone and u.runtime);
        }
        try #expect(u.prefix != "std.sys" and u.prefix != "std.sys.posix");
        try #expect(u.prefix != "std.core.mem" and !u.prefix.starts_with("std.heap"));
        try #expect(u.prefix != "std.diag.runner" and u.prefix != "std.core.hash.rapid");
    }
    try #expect(allocators == 1 and startups == 1 and mapping == 1);
}

test "未链接的库对象不自带宿主入口，带 main 的自举保留运行时" {
    const a = testing.allocator();
    var tmp = try io.TempDir.create(a, "basalt-object");
    defer tmp.deinit();
    const source = tmp.file(a, "object.bsl");
    defer mem.free(a, source);
    for library in ([_]bool{ true, false }) {
        try io.write_file(io.blocking(), source, if (library) "export fn f() i32 { return 1; } // pub fn main() void {}" else "pub fn main() void {}");
        var p = Program.init(a);
        defer p.deinit();
        p.hosted_runtime = true;
        p.symbolizer = true;
        p.object_library = true;
        try #expect(p.load(source) and p.diags.items.len == 0);
        try #expect(p.object_library == library and p.hosted_runtime != library and p.symbolizer != library);
        if (library) (try #expect(p.units.items.len == 1));
    }
}

test "半精度转换运行时只在匹配目标和类型时加载一次" {
    const a = testing.allocator();
    var tmp = try io.TempDir.create(a, "basalt-half");
    defer tmp.deinit();
    const main = tmp.file(a, "main.bsl");
    defer mem.free(a, main);
    for mode in [0..3) {
        try io.write_file(io.blocking(), main, if (mode == 0) "pub fn main() void { _ = \"f16\"; } // f16" else "export fn widen(x: f16) f32 { return x as f32; }");
        var p = Program.init(a);
        defer p.deinit();
        p.target = .{ .os = .linux, .arch = if (mode == 2) .x86_64 else .s390x };
        p.soft_f16 = p.target.soft_f16();
        try #expect(p.load(main) and p.diags.items.len == 0);
        var count: usize = 0;
        for u in p.units.items {
            if (std_named(u.prefix, "std.core.math.soft_f16_abi")) {
                try #expect(u.runtime);
                count += 1;
            }
        }
        try #expect(count == (if (mode == 1) 1 else 0));
    }
}

test "普通构建和基准不把测试运行器的导出当成根" {
    const a = testing.allocator();
    var tmp = try io.TempDir.create(a, "basalt-runners");
    defer tmp.deinit();
    const main = tmp.file(a, "main.bsl");
    defer mem.free(a, main);
    try io.write_file(io.blocking(), main, "pub fn main() void {}");
    for mode in [0..3) {
        var p = Program.init(a);
        defer p.deinit();
        p.hosted_runtime = true;
        p.symbolizer = true;
        p.tests = mode != 0;
        p.test_runner = mode == 1;
        p.bench_runner = mode == 2;
        try #expect(p.load(main) and p.diags.items.len == 0);
        var runner = false;
        var bench = false;
        for u in p.units.items {
            if (std_named(u.prefix, "std.diag.runner")) runner = u.requested;
            if (std_named(u.prefix, "std.diag.bench")) bench = u.requested;
        }
        try #expect(runner == p.test_runner and bench == p.bench_runner);
    }
}

test "快照检查只在活动测试里引入运行器，普通断言和注释不引入" {
    const a = testing.allocator();
    var tmp = try io.TempDir.create(a, "basalt-check-snapshot");
    defer tmp.deinit();
    const main = tmp.file(a, "main.bsl");
    defer mem.free(a, main);
    return check_snapshot_import(a, main);
}

fn check_snapshot_import(a: mem.Allocator, path: []const u8) !void {
    const text = "test \"case\" { #expect_snapshot(42) catch unreachable; }";
    const regular = "test \"case\" { #expect(true) catch unreachable; } // #expect_snapshot(42)";
    for mode in [0..3) {
        try io.write_file(io.blocking(), path, if (mode == 1) regular else text);
        var p = Program.init(a);
        p.tests = mode != 0;
        const ok = p.load(path) and p.diags.items.len == 0;
        var runner = false;
        for u in p.units.items {
            if (std_named(u.prefix, "std.diag.runner")) runner = u.requested;
        }
        p.deinit();
        try #expect(ok and runner == (mode == 2));
    }
}

test "断言运行时只由有效的单参数断言和错误断言引入" {
    const a = testing.allocator();
    var tmp = try io.TempDir.create(a, "basalt-assertion-import");
    defer tmp.deinit();
    const main = tmp.file(a, "main.bsl");
    defer mem.free(a, main);
    const sources = [_][]const u8{
        "fn hint(x: bool) bool { return #expect(x, true); }",
        "test \"case\" { #expect(true) catch |err| return err; }",
        "test \"case\" { #expect(true) catch |err| return err; }",
        "fn f() !void { #expect(true) catch |err| return err; }",
        "fn f() !void { #expect_error(error.bad, g()) catch |err| return err; }",
    };
    for src, i in sources, [0..) {
        try io.write_file(io.blocking(), main, src);
        var p = Program.init(a);
        defer p.deinit();
        p.hosted_runtime = true;
        p.tests = i == 2;
        try #expect(p.load(main) and p.diags.items.len == 0);
        var requested = false;
        for u in p.units.items {
            if (std_named(u.prefix, "std.diag.expect")) requested = u.requested;
        }
        try #expect(requested == (i >= 2));
    }
}

test "只有作为值的惰性查询才隐式引入 std.core.co" {
    const a = testing.allocator();
    var tmp = try io.TempDir.create(a, "basalt-query-frames");
    defer tmp.deinit();
    const main = tmp.file(a, "main.bsl");
    defer mem.free(a, main);
    const sources = [_][]const u8{
        "fn f(xs: []u32) void { for v in (from x in xs select x) { _ = v; } }",
        "fn f(xs: []u32) void { _ = from x in xs select x collect count; }",
        "fn f(xs: []u32) void { var g = from x in xs select x; g.deinit(); }",
    };
    for src, i in sources, [0..) {
        try io.write_file(io.blocking(), main, src);
        var p = Program.init(a);
        defer p.deinit();
        try #expect(p.load(main) and p.diags.items.len == 0);
        try #expect(p.generators == (i == 2));
    }
}

test "裸机的内存：数和带单位的字符串" {
    try #expect(mem_number(.{ .string = "0x2000_0000" }).! == 0x2000_0000);
    try #expect(mem_number(.{ .string = "64K" }).! == 65536 and mem_number(.{ .string = "1M" }).! == 1048576);
    try #expect(mem_number(.{ .integer = 4096 }).! == 4096 and mem_number(.{ .string = "x" }) == null);
}

import std.core.testing;

test "按目标挑的变体：名字.windows.bsl / 名字.posix.bsl / 不带标签的那份，模块名去掉标签；pub 声明对不上报 B006" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-variants-test");
    defer tmp.deinit();
    const blk = io.blocking();
    try io.write_file(blk, tmp.file(al, "package.jsonc"), "{ \"name\": \"vt\" }\n");
    try io.write_file(blk, tmp.file(al, "main.bsl"), "import .backend;\n\npub fn main() void {\n    _ = backend.name();\n}\n");
    try io.write_file(blk, tmp.file(al, "backend.windows.bsl"), "pub fn name() []const u8 {\n    return \"iocp\";\n}\n");
    try io.write_file(blk, tmp.file(al, "backend.posix.bsl"), "pub fn name() []const u8 {\n    return \"uring\";\n}\n");
    try io.write_file(blk, tmp.file(al, "backend.bsl"), "pub fn name() []const u8 {\n    return \"none\";\n}\n");
    const main = tmp.file(al, "main.bsl");
    const targets = [_][]const u8{ "x86_64-windows", "aarch64-linux", "aarch64-macos", "thumbv7m-none" };
    const picked = [_][]const u8{ "backend.windows.bsl", "backend.posix.bsl", "backend.posix.bsl", "backend.bsl" };
    for t, i in targets, [0..) {
        var p = Program.init(a);
        defer p.deinit();
        p.target = platform.parse(t).!;
        try #expect(p.load(main) and p.diags.items.len == 0);
        var backends: usize = 0;
        for u in p.units.items {
            if (!io.path.file_name(u.path).starts_with("backend")) continue;
            backends += 1;
            try #expect(io.path.file_name(u.path) == picked[i] and u.prefix == "vt.backend");
        }
        try #expect(backends == 1);
    }
    // LSP 打开的文件按哪个目标查：变体照标签；被变体盖住的默认那份换一个用它的目标（只有 .windows 时是 Linux，.windows、.posix 都有时是裸机）
    try io.write_file(blk, tmp.file(al, "roots.bsl"), "pub const n: u32 = 1;\n");
    try io.write_file(blk, tmp.file(al, "roots.windows.bsl"), "pub const n: u32 = 2;\n");
    const win = platform.parse("x86_64-windows").!;
    const lin = platform.parse("x86_64-linux").!;
    const roots = target_of_file(al, tmp.file(al, "roots.bsl"), win);
    try #expect(roots.os == .linux and roots.arch == .x86_64);
    try #expect(target_of_file(al, tmp.file(al, "roots.bsl"), lin).os == .linux);
    try #expect(target_of_file(al, tmp.file(al, "backend.bsl"), win).os == .none);
    try #expect(target_of_file(al, tmp.file(al, "backend.posix.bsl"), win).os == .linux);
    try #expect(target_of_file(al, tmp.file(al, "roots.windows.bsl"), lin).os == .windows);
    try #expect(target_of_file(al, main, win).os == .windows);
    // 别的变体的签名不一样、多一个 pub：在 Windows 上编也报出来
    try io.write_file(blk, tmp.file(al, "backend.posix.bsl"), "pub fn name(x: u32) []const u8 {\n    _ = x;\n    return \"uring\";\n}\n\npub const extra: u32 = 1;\n");
    var p = Program.init(a);
    defer p.deinit();
    p.target = platform.parse("x86_64-windows").!;
    _ = p.load(main);
    var b006: usize = 0;
    for d in p.diags.items {
        if (d.code == "B006") b006 += 1;
    }
    try #expect(b006 == 2);
}

test "分析用的 std：从要查的文件往上找到那份仓库自己的 std/core（环境变量指定了的照环境变量）" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (process.env_var(al, "BASALT_STD") catch null) |v| if (v.len > 0) return;
    if ((process.env_var(al, "BASALT_HOME") catch null) != null) return;
    var tmp = try io.TempDir.create(a, "basalt-std-near");
    defer tmp.deinit();
    const blk = io.blocking();
    try blk.make_path(tmp.file(al, "std/core"));
    try blk.make_path(tmp.file(al, "app/src"));
    try io.write_file(blk, tmp.file(al, "std/core/index.bsl"), "");
    const found = std_dir_for(al, tmp.file(al, "app/src/main.bsl"));
    try #expect(found == tmp.file(al, "std/core"));
}

test "std 的模块按名字认：一样的、同一个 std 包里挪进了子文件夹的；别的包、别的名字不认" {
    try #expect(std_named("std.diag.runner", "std.diag.runner"));
    try #expect(std_named("std.diag.testing.runner", "std.diag.runner"));
    try #expect(std_named("std.core.math.soft.soft_f16_abi", "std.core.math.soft_f16_abi"));
    try #expect(!std_named("std.io.runner", "std.diag.runner")); // 别的包
    try #expect(!std_named("std.diag.testing.xrunner", "std.diag.runner")); // 最后一段要整段一样
    try #expect(!std_named("std.diag", "std.diag.runner"));
}
