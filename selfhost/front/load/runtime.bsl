//*
编译器自己要的 std 的模块（源码里没写 import）：宿主和裸机的运行时、不链 C 库的 std.crt、用到才读的（断言、哈希、十进制、软浮点……）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{Set};
import std.io;
import std.io.process;
import std.core.text.{Nearest};
import basalt.syntax.ast;

// ---------------------------------------------------------------- 要哪些

// 读进 std/<pkg>/<file>；读不到时 failure 说清楚是干什么用的
fn need(self: *Program, pkg: []const u8, file: []const u8, what: []const u8) bool {
    if (std_module(self, pkg, file) != no_unit) return true;
    self.failure = fmt.alloc_print(self.al(), $"can't read std's {what} (std/{pkg}/{file})");
    return false;
}

// 同 need，另外标成运行时的模块（生成的代码、运行时的目标文件按名字找它导出的函数，没人 import 也留着）
fn need_runtime(self: *Program, pkg: []const u8, file: []const u8, what: []const u8) bool {
    if (!need(self, pkg, file, what)) return false;
    self.units.items[std_module(self, pkg, file)].runtime = true; // 读过的，给原来的那个
    return true;
}

// 看选项和目标就知道要的：读完入口的包以后、顺着 import 往下读以前
pub fn fixed_modules(self: *Program) bool {
    for p in self.packages.items { // 有包写了 "c": { "hooks": true }
        if (p.hooks) self.hooks = std_module(self, "hooks", "index.bsl") != no_unit;
    }
    if (self.bare_runtime.len != 0) { // 裸机：启动代码（rt.bsl）和 LLVM 要调的运行时函数（builtins.bsl：除法、软浮点、memcpy）
        for f in ([_][]const u8{ "rt.bsl", "builtins.bsl" }) {
            if (!need_runtime(self, self.bare_runtime, f, "runtime of this bare-metal target")) return false;
        }
        if (self.bare_runtime == "cortex_m" and !aeabi_runtime(self)) return false; // ARM 的 RTABI 那些：除法、64 位的乘和移位、软浮点
        if (self.target.is_wasm() and (!wide_int_runtime(self) or !libm(self))) return false; // Cortex-M 的 soft_aeabi 自己给 64 位的；wasm 的 128 位走 std 的
        if (self.target.crt_quad_math() and !quad_libm(self)) return false;
    }
    if (self.test_runner) { // 裸的 wasm 的测试运行器：单线程、没有 io（std/wasm/testing.bsl）
        if (self.bare_runtime == "wasm") {
            if (!need_runtime(self, "wasm", "testing.bsl", "bare wasm test runner")) return false;
        } else if (!need(self, "diag", "runner.bsl", "test runner")) return false;
    }
    if (self.bench_runner and !need(self, "diag", "bench.bsl", "bench runner")) return false;
    if (self.hosted_runtime and !hosted(self)) return false;
    if (self.symbolizer and !need(self, "diag", "sym/rt.bsl", "symbolizer")) return false;
    if (self.hot and !need(self, "diag", "hot.bsl", "hot reload")) return false;
    return true;
}

// 宿主的运行时：生成的代码和运行时目标文件都能引用这些符号，不能依靠链接器消去未用段
fn hosted(self: *Program) bool {
    if (!runtime_leaf(self, "core", "mem/system.bsl")) return false;
    // system.bsl 引用的两个（wasm 上线性内存里的堆、大块内存是谁要的；都只依赖 builtin）也独立加载，
    // 不然相对 import 会带上 std.core.mem 的 index（整个堆、分配器）
    for file in ([_][]const u8{ "mem/wasm_heap.bsl", "mem/owners.bsl" }) {
        if (!need(self, "core", file, "system allocator")) return false;
        self.units.items[std_module(self, "core", file)].standalone = true;
    }
    // 不链 C 库的那几个目标（同 driver 的 nocrt）：没有 compiler-rt / libgcc 的 __udivti3 这些
    if ((self.target.own_crt() or self.target.no_ti_builtins()) and !wide_int_runtime(self)) return false;
    if (self.target.os == .wasi and !runtime_leaf(self, "crt", "wasi/stubs.bsl")) return false; // wasi-libc 没有的 POSIX 函数的桩
    // startup 的相对依赖也要独立加载，否则沿 std.sys 的目录索引引入整个堆和测试运行器
    for file in ([_][]const u8{ "pages.bsl", "descriptors.bsl", "debugging.bsl", "startup.bsl", "cpu.bsl" }) {
        if (!runtime_leaf(self, "sys", file)) return false;
    }
    if (!need(self, "diag", "runtime/index.bsl", "runtime diagnostics")) return false;
    self.list_dir(io.path.parent(self.disk.items[std_module(self, "diag", "runtime/index.bsl")])).runtime_root = true;
    return true;
}

// 源码里用到才读的：一次构建里每样至多读一次（Program.demanded 记着）
pub const Demand = enum {
    snapshots, assertions, contains, slices, math_ops, hash, decimals, soft_f16, soft_f128, f80_f128, kf128, fuzz_input,
    fuzz_run,
    panic_text
};

pub fn demanded(self: *const Program, d: Demand) bool {
    return (self.demanded >> (d as u5)) & 1 != 0;
}

const OnUse = struct {
    demand: Demand,
    when: bool, // 这个模块的源码用到了、这个目标和构建要
    pkg: []const u8 = "core",
    file: []const u8,
    what: []const u8 = "", // 读不到时说它是什么；空的是可有可无（没有时用到的地方自己报）
    runtime: bool = false,
};

// 第 i 个模块的源码用到了哪些（解析时顺手记下的 needs、十进制和 f128 看文字）
pub fn used_modules(self: *Program, i: usize) bool {
    const u = &self.units.items[i];
    const needs = u.module.needs;
    const own_tests = self.tests and !u.lazy; // 依赖包的测试块不跑
    const has_std = self.std_package >= 0;
    const f128 = has_std and self.soft_f128 and !demanded(self, .soft_f128) and u.text.index_of("f128") != null;
    const rows = [_]OnUse{
        // check 和 LSP 要检查快照的实际函数签名，但不需要生成测试入口
        .{
            .demand = .snapshots,
            .when = own_tests and !self.hosted_runtime and !self.test_runner and needs.test_snapshots,
            .pkg = "diag",
            .file = "runner.bsl",
            .what = "snapshot support"
        },
        .{
            .demand = .assertions,
            .when = self.hosted_runtime and (needs.assertions or (own_tests and needs.test_assertions)),
            .pkg = "diag",
            .file = "expect.bsl",
            .what = "assertion runtime"
        },
        // 只在非区间成员判断时引入切片和子串查找。str 已经导入 collections.slice
        .{ .demand = .contains, .when = has_std and needs.contains, .file = "text/str.bsl" },
        // @derive(.eq / .hash / .order) 的切片字段逐个元素比；不带子串查找（它要 fmt）
        .{ .demand = .slices, .when = has_std and needs.slices, .file = "collections/slice.bsl" },
        .{ .demand = .math_ops, .when = has_std and needs.math_ops, .file = "math/operators.bsl" },
        .{
            .demand = .panic_text,
            .when = has_std and !self.target.is_gpu() and needs.panic_text,
            .file = "fmt/print.bsl"
        },
        // #hash 和 @derive(.hash) 都可能调用 bs_hash_bytes。散文件没有显式 import 也要找到标准库的导出
        .{
            .demand = .hash,
            .when = has_std
                and !self.target.is_gpu()
                and (!self.target.is_bare() or self.target.is_wasm())
                and needs.hash,
            .file = "hash/rapid.bsl",
            .what = "byte hash"
        },
        // d64 … d512：十进制的运算符换成调 std.core.math.decimal（sema/decimals.bsl；没 import std 的也要）
        .{
            .demand = .decimals,
            .when = has_std and !demanded(self, .decimals) and mentions_decimal(u.text),
            .file = "math/decimal.bsl"
        },
        .{
            .demand = .soft_f16,
            .when = has_std and self.soft_f16 and needs.half_float,
            .file = "math/soft_f16_abi.bsl",
            .what = "half-precision conversions",
            .runtime = true
        },
        // 目标没有 f128 的软件运算、源码里有 f128：导出 __addtf3 这些，LLVM 生成的调用找它
        .{ .demand = .soft_f128, .when = f128, .file = "math/soft_f128_abi.bsl", .runtime = true },
        .{
            .demand = .f80_f128,
            .when = f128 and self.target.x87_long_double(),
            .file = "math/soft_f80_abi.bsl",
            .runtime = true
        }, // f80 ↔ f128 的两个转换（f80 只在 x86 上有：文件是 soft_f80_abi.x86.bsl）
        .{
            .demand = .kf128,
            .when = f128 and self.target.arch == .powerpc64le,
            .file = "math/soft_f128_kf.bsl",
            .runtime = true
        }, // PowerPC 上的名字是 __addkf3 这些：转给 tf 的
        // 测试构建里有模糊测试块：带类型的输入从字节切出值（sema/body.bsl 的 fuzz_inputs）。只看要测的那些模块：用到的标准库里
        // 有一个，不能让每个程序都带上它（连着整个 std.io，2026-12-31 std.core.toml 有了 fuzz 块时撞到的）
        .{ .demand = .fuzz_input, .when = own_tests and needs.fuzz_input, .pkg = "diag", .file = "fuzz.bsl" },
        // 给 libFuzzer 起头的要有系统的运行时：没有系统的目标上只跑得了 basalt test
        .{
            .demand = .fuzz_run,
            .when = own_tests and self.hosted_runtime and needs.fuzz_input,
            .pkg = "diag",
            .file = "fuzz_run.bsl"
        },
    };
    for r in rows {
        if (!r.when or demanded(self, r.demand)) continue;
        self.demanded |= (1 as u32) << (r.demand as u5);
        const id = std_module(self, r.pkg, r.file);
        if (id == no_unit) {
            if (r.what.len == 0) continue;
            return need(self, r.pkg, r.file, r.what);
        }
        if (r.runtime) self.units.items[id].runtime = true;
        if (r.demand == .math_ops) self.math_ops = id;
    }
    return true;
}

// 源码里有没有 d64 / d128 / d256 / d512 这几个名字（前后不连着字母、数字、_）
fn mentions_decimal(text: []const u8) bool {
    for w in ([_][]const u8{ "d64", "d128", "d256", "d512" }) {
        if (text.contains_word(w)) return true;
    }
    return false;
}

// 单元 i 的文字换成 text（解析出来是 fresh）以后还要不要再读别的模块：用到了原来没用到的（编译器按用处读的那些）。
// 增量检查（sema/update.bsl）不装模块，要的话得整个重查
pub fn needs_more(self: *const Program, i: usize, text: []const u8, fresh: *const ast.Module) bool {
    const was = self.units.items[i].module.needs;
    for f in #fields(ast.ModuleNeeds) {
        if (#field(fresh.needs, f.name) and !#field(was, f.name)) return true;
    }
    return !demanded(self, .decimals) and mentions_decimal(text);
}

// ---------------------------------------------------------------- std 在哪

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

// path 在哪一份 basalt 仓库的检出里（有 std/core 和 selfhost 的那层）；不在是 null。从 a 分配
pub fn checkout_of(a: mem.Allocator, path: []const u8) ?[]u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var d: []const u8 = io.path.absolute(al, path) catch return null;
    while (d.len > 0) {
        if (is_file(io.path.join(al, d, "std/core/index.bsl")) and is_file(io.path.join(al, d, "selfhost/main.bsl")))
            return mem.dupe(a, u8, d);
        const up = io.path.parent(d);
        if (up == d) return null;
        d = up;
    }
    return null;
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

// 工具链里 std 的包 std.<name>（std/<name>，没读过就读）；没有是 no_unit
pub fn std_package_of(self: *Program, name: []const u8, from: Span) u32 {
    if (self.std_root.len == 0 or !good_name(name)) return no_unit;
    const a = self.al();
    const dir = io.path.join(a, self.std_root, name);
    if (!is_file(io.path.join(a, dir, "package.jsonc"))) return no_unit;
    const id = load_package(self, dir, false, from);
    if (id != no_unit and !(self.packages.items[id].name == fmt.alloc_print(a, $"std.{name}"))) {
        self.err_at(
            "B001", from,
            fmt.alloc_print(a, $"{io.path.display(a, dir)}/package.jsonc must have \"name\": \"std.{name}\"")
        );
        return no_unit;
    }
    return id;
}

// 别的语言标准库里的包名：这里在哪、怎么用。to 是那个模块（改法把 import 换成它），没有对应的模块就是空的
const StdElsewhere = struct { names: []const []const u8, how: []const u8, to: []const u8 = "" };
const std_elsewhere = [_]StdElsewhere{
    .{
        .names = &.{ "os", "env", "args", "argv", "exec", "subprocess", "child_process", "environ", "platform" },
        .how = "arguments, environment variables, exit codes and child processes are in 'std.io.process' (process.args(a), process.env_var(a, \"HOME\"), process.exit(1)); files are in 'std.io'",
        .to = "std.io.process"
    },
    .{
        .names = &.{
            "file", "files", "dir", "stdio", "stdin", "stdout", "console", "print", "bufio",
            "iostream"
        },
        .how = "the console and files are in 'std.io': io.println($\"…\"), io.read_file(io.blocking(), a, path)",
        .to = "std.io"
    },
    .{
        .names = &.{ "socket", "sockets", "tcp", "udp" },
        .how = "sockets are in 'std.io': io.TcpStream, io.TcpListener, io.UdpSocket", .to = "std.io"
    },
    .{ .names = &.{ "filepath", "pathlib" }, .how = "paths are in 'std.io.path'", .to = "std.io.path" },
    .{
        .names = &.{ "string", "strings", "unicode", "utf8", "unicodedata" },
        .how = "text is '[]const u8' and has its methods with no import (s.split(\",\"), s.trim(), s.index_of(x)); Unicode is in 'std.core.text', text that grows is a 'List(u8)'",
        .to = "std.core.text"
    },
    .{
        .names = &.{ "url", "uri", "urllib" },
        .how = "URLs are in 'std.core.text': text.url.parse(s)",
        .to = "std.core.text"
    },
    .{ .names = &.{"rand"}, .how = "random numbers are in 'std.core.random'", .to = "std.core.random" },
    .{
        .names = &.{ "date", "datetime", "chrono", "calendar", "clock" },
        .how = "dates, times and durations are in 'std.core.time'", .to = "std.core.time"
    },
    .{
        .names = &.{
            "list", "map", "set", "vector", "vec", "array", "arraylist", "hashmap", "hashset", "dict", "queue", "deque",
            "stack",
            "heapq", "containers", "linked_list"
        },
        .how = "containers are in 'std.core.collections': import std.core.collections.{List, HashMap, Set, Deque}; (an array is '[4]u32', part of the language)",
        .to = "std.core.collections"
    },
    .{
        .names = &.{"buffer"}, .how = "bytes that grow are a 'List(u8)', of 'std.core.collections'",
        .to = "std.core.collections"
    },
    .{
        .names = &.{ "iter", "itertools", "functional", "functools", "algorithm", "algorithms", "linq" },
        .how = "chains over slices (seq.items(xs).filter(…).map(…)) are in 'std.core.seq'", .to = "std.core.seq"
    },
    .{
        .names = &.{ "memory", "alloc", "allocator", "allocators", "arena" },
        .how = "allocators and arenas are in 'std.core.mem', the general-purpose one is 'heap.gpa()' of 'std.heap'",
        .to = "std.core.mem"
    },
    .{
        .names = &.{ "mutex", "rwlock", "condvar", "semaphore" },
        .how = "locks between threads are in 'std.thread.sync' (sync.Mutex)", .to = "std.thread.sync"
    },
    .{
        .names = &.{ "channel", "channels", "mpsc", "threads", "threading", "concurrency", "concurrent" },
        .how = "threads and channels are in 'std.thread' (thread.spawn, thread.Channel(T)), locks in 'std.thread.sync', a pool of workers in 'std.thread.tasks'",
        .to = "std.thread"
    },
    .{
        .names = &.{ "async", "asyncio", "coroutine", "coroutines", "future", "futures" },
        .how = "coroutines are in 'std.core.co' (co.spawn); waiting for several things at once is 'io.Group' of 'std.io'",
        .to = "std.core.co"
    },
    .{
        .names = &.{ "logging", "logger", "slog" }, .how = "logging is in 'std.diag.log': log.info($\"…\")",
        .to = "std.diag.log"
    },
    .{ .names = &.{ "format", "printf" }, .how = "formatting is in 'std.core.fmt'", .to = "std.core.fmt" },
    .{
        .names = &.{ "hashing", "hashlib" },
        .how = "fast hashes are in 'std.core.hash', cryptographic ones in 'std.crypto'",
        .to = "std.core.hash"
    },
    .{
        .names = &.{ "sha256", "sha1", "md5", "hmac", "aes", "secrets" },
        .how = "it's in 'std.crypto' (crypto.Sha256.hash(data))", .to = "std.crypto"
    },
    .{
        .names = &.{ "gzip", "zlib", "zip", "tar", "zstd", "archive" },
        .how = "it's in 'std.compress' (compress.compress(a, data, .{ .container = .gzip }), compress.decompress(…))",
        .to = "std.compress"
    },
    .{
        .names = &.{ "complex", "bigint", "big", "rational" },
        .how = "it's in 'std.core.math': math.Complex(f64), math.IntBig, math.RatBig, math.DecimalBig",
        .to = "std.core.math"
    },
    .{
        .names = &.{ "email", "smtp", "smtplib", "mime", "sendmail", "nodemailer", "lettre" },
        .how = "mail is read and sent by 'std.mail': 'try mail.send(fs, a, server, draft);', 'mail.parse(a, bytes)'",
        .to = "std.mail"
    },
    .{
        .names = &.{
            "png", "pillow", "PIL", "imageio", "lodepng", "libpng", "stb_image", "stbi", "zigimg", "bitmap", "graphics"
        },
        .how = "pictures are in 'std.image': 'const img = try image.png.decode(a, bytes, .{});', 'try image.png.encode(a, &img, .{})'",
        .to = "std.image"
    },
    .{
        .names = &.{
            "openpyxl", "xlsxwriter", "excelize", "calamine", "excel", "xlrd", "xls", "exceljs", "sheetjs", "poi",
            "epplus"
        },
        .how = "Excel files are read and written by 'std.xlsx': 'const orders = try xlsx.parse(Order, a, bytes);', 'try xlsx.to_bytes(a, \"sheet\", orders)'",
        .to = "std.xlsx"
    },
    .{
        .names = &.{
            "bs4", "beautifulsoup", "lxml", "html5lib", "selectolax", "cheerio", "jsdom", "goquery", "scraper", "jsoup"
        },
        .how = "web pages are read by 'std.html': 'const doc = html.parse(a, bytes);', 'doc.find(\"h1\")', 'for x in doc.all(\"a[href]\") { … }'",
        .to = "std.html"
    },
    .{
        .names = &.{ "iconv", "codecs", "encodings", "charset", "chardet", "encoding_rs" },
        .how = "GBK, Big5, Shift_JIS, windows-1252 and the like are in 'std.core.text.charset': charset.decode(a, bytes, .gbk), charset.to_utf8(a, bytes)",
        .to = "std.core.text.charset"
    },
    .{
        .names = &.{"uuid"},
        .how = "a new UUID is 'crypto.uuid_v4()' or 'crypto.uuid_v7()' of 'std.crypto'",
        .to = "std.crypto"
    },
    .{
        .names = &.{
            "argparse", "flag", "flags", "getopt", "clap", "cli", "commander", "yargs", "optparse", "click", "docopt",
            "cobra", "picocli"
        },
        .how = "the command line is read into a struct by 'std.io.process.cli': its fields are the options, 'const args = cli.parse(Args);'",
        .to = "std.io.process.cli"
    },
    .{
        .names = &.{
            "term", "terminal", "tty", "curses", "ncurses", "crossterm", "termion", "readline", "tui", "ansi",
            "colorama",
            "chalk", "termcolor", "colors"
        },
        .how = "colors, keys one by one and full screens are in 'std.io.terminal': terminal.paint(\"ok\", .{ .fg = .green }), terminal.open(.{})",
        .to = "std.io.terminal"
    },
    .{
        .names = &.{ "signal", "signals" },
        .how = "Ctrl+C and being asked to stop are 'process.catch_stop()' of 'std.io.process': an event to wait for",
        .to = "std.io.process"
    },
    .{
        .names = &.{ "hex", "binascii" },
        .how = "hexadecimal is in 'std.core.hex' (hex.encode(buf, bytes), hex.decode(buf, text)); just to print bytes: $\"{bytes:x}\"",
        .to = "std.core.hex"
    },
    .{
        .names = &.{ "option", "optional", "result", "error", "errors", "expected" },
        .how = "there's nothing to import: a value that may be missing is '?T', a result that can fail is '!T', an error is written 'error.not_found'"
    },
    .{
        .names = &.{ "reflect", "reflection", "meta", "traits", "types", "typing", "type_traits", "inspect" },
        .how = "there's nothing to import: types are looked at with builtins ('#TypeOf(x)', '#fields(T)', '#type_name(T)'); a '$T' parameter takes any type"
    },
    .{
        .names = &.{ "rc", "arc", "smart_ptr", "shared_ptr", "smart" },
        .how = "there are no counted pointers: one owner frees it ('defer x.deinit()'), and what lives and dies together goes in one arena ('std.core.mem')"
    },
    .{
        .names = &.{ "test", "tests", "unittest", "bench", "benchmark" },
        .how = "there's nothing to import: a test is 'test \"what it checks\" { … }' in the file it tests, run with 'basalt test'"
    },
    .{
        .names = &.{ "debug", "dbg", "pdb" },
        .how = "to look at a value while debugging: io.eprintln($\"{x}\") of 'std.io'; a check that stops the program is 'if (x == 0) #panic(…)'"
    },
    .{
        .names = &.{ "template", "ini" },
        .how = "the standard library has no module for it; what it reads and writes is JSON ('std.core.json'), TOML ('std.core.toml'), YAML ('std.core.yaml'), XML ('std.core.xml') and CSV ('std.core.csv')"
    },
    .{
        .names = &.{ "db", "sql", "sqlite", "sqlite3", "database", "postgres", "mysql" },
        .how = "databases aren't part of the standard library: a driver is a package of its own, listed in \"deps\" of package.jsonc"
    }
};

/// 没有这个包的那句提示。inside：它是哪个包里的模块（std.mem → std.core.mem，改法插一段）；to：改成 import 哪个
/// parts：写的那条路径正好几段时 to 才当改法
pub const StdHint = struct { how: []const u8, inside: []const u8 = "", to: []const u8 = "", parts: usize = 2 };

// import std.x 而 std 里没有 x 这个包：x 是别的包转出的模块（import std.mem → std.core.mem）说在哪个包里，
// 只是名字写差了一点（std.cor）说最像的那个包。inside 填所在的包（改法用）。看的是各包 index.bsl 里 pub import 的那几行，不为了一句提示把包都装进来
pub fn std_package_hint(self: *Program, path: []const []const u8) StdHint {
    const a = self.al();
    const plain: []const u8 = "not a package of the toolchain's std";
    const name = if (path.len > 1) path[1] else "";
    if (self.std_root.len == 0 or name.len == 0) return .{ .how = plain };
    // std.net.http（Go 的 net/http）：后面那一段自己就是一个包
    if (path.len > 2 and is_file(io.path.join(a, io.path.join(a, self.std_root, path[2]), "package.jsonc")))
        return .{
            .how = fmt.alloc_print(a, $"'{path[2]}' is a package of its own, import 'std.{path[2]}'"),
            .to = fmt.alloc_print(a, $"std.{path[2]}"),
            .parts = 3
        };
    var near = Nearest.to(name);
    const tail = fmt.alloc_print(a, $".{name};");
    const whole = fmt.alloc_print(a, $"pub import .{name};");
    for pkg in self.list_dir(self.std_root).dirs.items {
        const dir = io.path.join(a, self.std_root, pkg);
        if (!is_file(io.path.join(a, dir, "package.jsonc"))) continue;
        near.offer(pkg);
        const how = fmt.alloc_print(a, $"'{name}' is a module of the package std.{pkg}, import 'std.{pkg}.{name}'");
        if (is_file(io.path.join(a, io.path.join(a, dir, name), "index.bsl"))) return .{ .how, .inside = pkg }; // std.net → std.io.net
        const text = io.read_file(io.blocking(), a, io.path.join(a, dir, "index.bsl")) catch continue;
        var lines = text.lines();
        while (lines.next()) |raw| {
            const line = raw.trim();
            if (line == whole or (line.starts_with("pub import .") and line.ends_with(tail)))
                return .{ .how, .inside = pkg };
        }
    }
    for x in std_elsewhere { if (x.names.contains(name)) return .{ .how = x.how, .to = x.to }; }
    if (near.found()) |x|
        return .{
            .how = fmt.alloc_print(a, $"{plain}; did you mean 'std.{x}'?"),
            .to = fmt.alloc_print(a, $"std.{x}")
        };
    if (path.len > 2) { // std.encoding.json：前面那段是别的语言的，最后那段在这里是谁的模块
        const last = std_package_hint(self, &.{ path[0], path[^1] });
        if (last.inside.len != 0) return .{ .how = last.how };
    }
    return .{ .how = plain };
}

// 不链 C 库（std.crt）：包里有 C / C++（源码、库、C 头文件的模块、钩子）、直接用 C 库的（"libc"）、Linux 上运行时载动态库的（"dlopen"）
// 照旧链 C 运行时；不然读 std.crt（连同 libm/）
pub fn load_crt(self: *Program) bool {
    for pk in self.packages.items {
        if (pk.c.sources.len != 0 or pk.c.libs.len != 0 or pk.c_modules.items.len != 0 or pk.hooks) self.c_code = true;
        if (self.c_code or pk.libc) self.nocrt = false;
        if (pk.dlopen and self.target.os != .windows) self.nocrt = false; // Windows 的 LoadLibrary 在 kernel32 里
    }
    if (self.nocrt and self.target.os == .linux and wants_c_library(self)) self.nocrt = false;
    if (!self.nocrt) {
        // 链 glibc 的 x86_64 Linux：#cpu_supports 读的 __cpu_model 和启动时填它的构造函数（以前靠 libgcc.a：自己的链接器不链它）
        if (self.hosted_runtime
                and self.target.arch == .x86_64
                and self.target.os == .linux
                and !self.target.is_musl()) {
            if (!native_leaf(self, "crt", "cpu/cpu_model.bsl") or !native_leaf(self, "crt", "cpu/glibc_init.bsl"))
                return false;
        }
        return true;
    }
    if (!native_leaf(self, "crt", "start/start.bsl")) return false; // 进程入口：按目标挑 start.windows.bsl 这些
    if (!native_leaf(self, "crt", "libc/common.bsl")) return false;
    if (!native_leaf(self, "crt", "libc/memory.bsl")) return false; // 按目标挑 memory.linux-x86_64.bsl 这些
    if (self.target.os == .windows and !native_leaf(self, "crt", "start/arch.bsl")) return false; // arch.windows-<架构>.bsl
    if (!native_leaf(self, "crt", "cpu/cpu_model.bsl")) return false;
    if (self.target.os == .linux and !nocrt_folder(self, "linux")) return false;
    if (self.target.os == .wasi and !nocrt_folder(self, "wasi")) return false;
    if (self.target.arch == .armv7 and !aeabi_runtime(self)) return false; // ARMv7-A 没有整数除法、VFP 没有 64 位整数和浮点互转：libgcc 的那些
    if (!libm(self)) return false;
    // f128 的 sinf128 / sinl 这些（和 f80 的 fmal 用的 bs_fma80）：名字不和系统的撞的目标上（platform.Target.crt_quad_math）。
    // 用到才生成（同 wide_div）：空程序不拖进 f128 的数学函数
    if (self.target.crt_quad_math() and !quad_libm(self)) return false;
    // long double 是 x87 的 80 位的（x86_64、i686）：sinl、powl 这些用 x87 的指令算（libm/x87_core.x86.bsl，按系统的调用约定接进来的 x87.<系统>-<架构>.bsl；名字带架构：别的架构上查、测整个 crt 时不编它们）
    if (self.target.is_x86()) {
        for f in ([_][]const u8{ "x87_core.bsl", "x87.bsl" }) {
            if (!native_leaf(self, "crt", fmt.alloc_print(self.al(), $"libm/{f}"))) return false;
        }
    }
    return true;
}

// 四精度的数学函数，和没有融合乘加指令时的 fma / fmaf：用到才生成
fn quad_libm(self: *Program) bool {
    for f in ([_][]const u8{ "quad_tables.bsl", "quad.bsl" }) {
        if (!native_leaf(self, "crt", fmt.alloc_print(self.al(), $"libm/{f}"))) return false;
    }
    self.quad = std_module(self, "crt", "libm/quad.bsl");
    const u = &self.units.items[self.quad];
    if (u.package != 0) { // 测 std.crt 自己（它是根包）时照常查、跑它的测试
        u.lazy = true;
        u.requested = false;
    }
    return true;
}

// 自己写的数学函数（sin、exp、pow……）：不链 C 库的、裸的 wasm（网页不用再给）
fn libm(self: *Program) bool {
    for f in ([_][]const u8{ "trig.bsl", "exp_log.bsl", "inverse.bsl", "pow.bsl", "rounding.bsl" }) {
        if (!native_leaf(self, "crt", fmt.alloc_print(self.al(), $"libm/{f}"))) return false; // vectors.bsl 是测试数据，不读
    }
    return true;
}

// 程序自己写的 extern fn（extern fn printf(…)）里有 std.crt 没有的：要系统的 C 库。以前得在包里写 "libc": true，
// 单个文件的程序没处写，报“链接失败：没有 printf”（2026-12-30，C 翻成 basalt 的程序全是这样的）
fn wants_c_library(self: *Program) bool {
    var ours: Set([]const u8) = .{};
    defer ours.deinit(self.al());
    var read = false;
    for u in self.units.items {
        if (self.is_std(u.package)) continue;
        for n in u.module.decls {
            const f = if (n.data is .fn_decl x) x else continue;
            if (!f.is_extern or f.body != null or f.name.starts_with("bs_")) continue;
            var name = f.name;
            var elsewhere = false; // 网页给的
            for a in f.attrs {
                if (a.name == "wasm_import") elsewhere = true;
                if (a.name == "link_name" and a.args.len == 1) if (a.args[0].data is .string_lit s) name = s;
            }
            if (elsewhere) continue;
            if (!read) {
                crt_exports(self, &ours);
                read = true;
            }
            if (!ours.contains(name)) return true;
        }
    }
    return false;
}

// std.crt 给得出的 C 函数，和程序自己 export 的
fn crt_exports(self: *Program, out: *Set([]const u8)) void {
    const a = self.al();
    const id = std_package_of(self, "crt", .{});
    if (id != no_unit) {
        for folder in [_][]const u8{ "libc", "linux", "libm", "start", "cpu" } {
            const dir = io.path.join(a, self.packages.items[id].source, folder);
            for file in self.list_dir(dir).bsl.items {
                const text = io.read_file(io.blocking(), a, io.path.join(a, dir, file)) catch continue;
                for line in text.lines() {
                    const i = line.index_of("export fn ") ?? continue;
                    const rest = line[i + "export fn ".len ..];
                    _ = out.put(a, rest[0 .. rest.index_of("(") ?? continue]);
                }
            }
        }
    }
    for u in self.units.items {
        for n in u.module.decls { if (n.data is .fn_decl f) if (f.is_export) _ = out.put(a, f.name); }
    }
}

// 不链 C 库时按系统读的那个小 C 库：std/crt/<name>/ 下的全部文件（basalt 写的 read、mmap、pthread_create……）
fn nocrt_folder(self: *Program, name: []const u8) bool {
    const a = self.al();
    const id = std_package_of(self, "crt", .{});
    if (id == no_unit) return false;
    const dir = io.path.join(a, self.packages.items[id].source, name);
    for f in self.list_dir(dir).bsl.items {
        if (!native_leaf(self, "crt", fmt.alloc_print(a, $"{name}/{f}"))) return false;
    }
    return true;
}

// 不链 C 运行时的模块（入口、TLS、memcpy、数学函数）：同 runtime_leaf，另外不进 ThinLTO
fn native_leaf(self: *Program, pkg: []const u8, file: []const u8) bool {
    if (!runtime_leaf(self, pkg, file)) return false;
    self.units.items[std_module(self, pkg, file)].native = true; // 已经读进来的，std_module 给原来的那个
    return true;
}

// 宽整数的运行时：128 位的除法、和浮点互转（soft_int_abi：用到才生成）、soft_int；wasm 上还有 128 位的乘、移位（soft_ti：
// wasi 的 sysroot 不带 compiler-rt，裸的更没有）
pub fn wide_int_runtime(self: *Program) bool {
    if (!runtime_leaf(self, "core", "math/soft_int.bsl")) return false;
    if (self.target.is_wasm() and !runtime_leaf(self, "core", "math/soft_ti.bsl")) return false;
    if (!need_runtime(self, "core", "math/soft_int_abi.bsl", "wide integer runtime")) return false;
    self.wide_div = std_module(self, "core", "math/soft_int_abi.bsl");
    const abi = &self.units.items[self.wide_div];
    abi.standalone = true;
    abi.lazy = true;
    abi.requested = false;
    return true;
}

// ARM 的运行时 ABI（std.core.math.soft_aeabi：__aeabi_* 的除法、软浮点、转换）：Cortex-M 的裸机、32 位 ARM 的 Linux 不链 C 库时
pub fn aeabi_runtime(self: *Program) bool {
    return need_runtime(self, "core", "math/soft_aeabi.bsl", "ARM runtime helpers");
}

pub fn runtime_leaf(self: *Program, pkg: []const u8, file: []const u8) bool {
    if (!need_runtime(self, pkg, file, "runtime")) return false;
    self.units.items[std_module(self, pkg, file)].standalone = true;
    return true;
}

// 编译器自己要的 std 的模块（测试的运行器、钩子、协程的帧……）：std.<pkg> 包里的 file；读不到是 no_unit
pub fn std_module(self: *Program, pkg: []const u8, file: []const u8) u32 {
    const id = if (pkg == "core") (if (self.std_package >= 0) self.std_package as u32 else no_unit)
        else std_package_of(self, pkg, .{});
    if (id == no_unit) return no_unit;
    var path: []const u8 = io.path.join(self.al(), self.packages.items[id].source, file);
    if (!self.list_dir(io.path.parent(path)).bsl.items.contains(io.path.file_name(path))) {
        if (moved_runtime(self, id, file)) |p| path = p;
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
