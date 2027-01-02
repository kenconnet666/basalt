//*
装模块：入口所在的包（往上找 package.jsonc，散文件是只有它自己的隐式包）和它（递归）的依赖、标准库（std.core）；从入口起读文件、解析，
顺着 import 读进用到的模块，每条 import 落到哪个模块（和它里面的哪个声明）；包里的模块还有同文件夹的兄弟和往上各层的 index.bsl。

- 文件的键是绝对路径去掉 . 和 ..（只按文字）；包的文件夹另按实际的位置认（packages.same_dir：经联接、符号链接进来的同一个包只读一次，
  用先见到的那种写法）。包里的单个文件不一个个问实际位置（每个文件一次系统调用）：同一个文件由两种写法各打开一次还是两个模块；
- C 头文件模块要调用方给翻译 C 头文件的（c_headers：驱动给 cinterop 的 Reader，要 libclang），没给时报 C001（外部包的下载在 basalt.pkg，上层经 fetcher 给）；
- package.jsonc 写错的报错位置是文件开头（std 的 JSON 不记值的位置）。

    var p = Program.init(a);
    if (!p.load("app/main.bsl")) …       // p.units、p.packages、p.diags
    p.deinit();
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.thread.tasks;
import std.core.json;
import basalt.platform.target as platform;
import std.core.collections.{List, HashMap, RawList, Set};
import std.core.text.{Nearest};
import basalt.syntax.lexer.{Diags, Fix};
import basalt.syntax.ast;
import basalt.syntax.parser;
import std.core.testing;
pub import .packages.*;
pub import .targets.*;
pub import .runtime.*;
pub import .files.*;
pub import .stamps.{Stamps, record_file, line_same};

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

// 翻出来的源码末尾的两张单子：没翻的（名字: 为什么）、在模块没写的头文件里的（名字: "头文件"）
pub const c_skipped_title = "\n// 跳过的（要用就在包里写几行 C 包成对得上的函数，syntax.md 第 17.2 节）：";
pub const c_outside_title = "\n// 在这个模块没写的头文件里（要用就把头文件加进 package.jsonc 的 \"headers\"）：";

/// C 头文件的模块里没有 name：照末尾的两张单子说为什么；单子里也没有的是 null。a 要是区
pub fn c_missing(a: mem.Allocator, source: []const u8, name: []const u8) ?[]const u8 {
    const others = source.index_of(c_outside_title) ?? source.len;
    const at = source.index_of(c_skipped_title) ?? others;
    var lines = source[at..].split("\n");
    var outside = false;
    while (lines.next()) |line| {
        if (line == c_outside_title[1..]) outside = true;
        if (!line.starts_with("//   ")) continue;
        const colon = line.index_of(": ") ?? continue;
        const own = line[5..colon];
        const cut = own.ends_with(name) and own.len > name.len and own[own.len - name.len - 1] == '_'; // 去掉了 strip_prefix 的
        if (own != name and !cut) continue;
        const rest = line[colon + 2 ..];
        return if (outside)
            fmt.alloc_print(
                a, $"it's in {rest}, a header this module doesn't list (add it to \"headers\" in package.jsonc)"
            )
            else fmt.alloc_print(
                a, $"C's '{own}' isn't translated ({rest}); wrap it in a small C function in the package"
            );
    }
    return null;
}

pub const CResult = struct {
    source: []const u8 = "", // basalt 源码
    wrappers: []const u8 = "", // C 包装（static inline 的、字段读写的），和包里的 C 源文件一起编
    flags: []const []const u8 = &.{}, // 实际用的全部参数（编包装时照用）
    headers: []const []const u8 = &.{}, // 读到的头文件（连带进来的）
    failure: ?[]const u8 = null,
    unavailable: bool = false, // 没有工具链 / libclang（failure 是原因），不是头文件本身的错
};

// C 头文件模块的 static inline / 字段读写的 C 包装：和包里的 C 源文件一起编
pub const CWrap = struct {
    name: []const u8,
    text: []const u8, // 先 #include 模块的头文件
    flags: [][]const u8,
};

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
    c_headers: []const []const u8 = &.{}, // 从哪些头文件翻的：跳到定义时去里面找（ide/c_home.bsl）
    c_prefixes: []const []const u8 = &.{}, // 名字去掉过哪些前缀
    lazy: bool = false, // 依赖包的
    imports: RawList(ImportEntry) = .{},
    siblings: RawList(u32) = .{},
    index_chain: RawList(u32) = .{},
    // 有人要它：装模块时点名读的（入口、测试 / 基准的运行器、钩子……）、这样的模块 import 到的。只是作为同文件夹的兄弟读进来的不算，
    // 它 import 的也不算——等真用到它里面的函数（awake，sema/reach.bsl 的 wake）。依赖包里没人要的模块的 export fn 不当根、
    // 用到了才生成（不然 std.diag 的运行器、整套原生的运行时会编进每个程序，resolve.bsl）
    requested: bool = false,
    awake: bool = false, // 没人点名要，但里面的函数用到了
    standalone: bool = false, // 宿主运行时的独立模块：只解析显式依赖，不引入同目录和上层 index
    called: bool = false, // 同文件夹别的文件用到了它的名字（不经 import）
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
    ahead: bool = false, // 里面的文件已经一起读过了（read_ahead）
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

// ---------------------------------------------------------------- 路径

pub const windows = builtin.os == .windows;

pub const Program = struct {
    arena: mem.Arena,
    packages: RawList(Package) = .{},
    units: RawList(Unit) = .{},
    giving: RawList(*const ast.Import) = .{}, // 正在找的那几条转出（given_out）
    diags: RawList(Diag) = .{},
    std_package: i32 = -1,
    std_root: []const u8 = "", // 工具链里 std 的文件夹（std.core 的上一级）：下面一个子目录一个 std. 包（std.md 第 0.3 节）
    home: []const u8 = "", // 根包所在的工作区（没有工作区的是根包自己）的文件夹，file_key 过的；散文件是空的
    hooks: bool = false,
    // 装之前由调用方设
    tests: bool = false, // 测试构建：根包的 .bsl 都读进来（build.md 第 3 节：测试块写在哪个文件里都跑）
    entry_only: bool = false, // 分析一个文件：根包里别的文件像依赖包那样用到才读、才查（语言服务打开文件时先出这一份）
    test_runner: bool = false, // 再读 std 的测试运行器 std.diag.runner（导出 bs_test_main）
    bench_runner: bool = false, // 再读 std 的基准运行器 std.diag.bench（导出 bs_bench_main）
    whole: bool = false, // 编的是完整的程序：用到的 extern fn 没人给时，在读进来的模块里找（sema/reach.bsl 的 supply）
    object_library: bool = false, // --objects 只导出库时，启动入口与整程序的符号化表交给最终链接方
    hosted_runtime: bool = false, // 宿主运行时的系统分配、错误返回追踪和 panic 消息；裸机由各包实现
    std_near_entry: bool = false, // 分析（语言服务、MCP）：std 先从入口文件往上找（std_dir_for）；构建照旧用编译器旁边的，和运行时同一份
    symbolizer: bool = false, // 再读 std.diag.sym.rt（导出 bs_sym_lookup_frames：panic 的调用栈 / 崩溃报告 / 泄漏位置按地址查函数、文件、行，运行时调；PE + PDB、ELF + DWARF 的目标上）
    hot: bool = false, // 再读 std.diag.hot（basalt run --hot 的构建，builtin.hot：热重载的线程，std.sys.startup 起）
    nocrt: bool = false, // 不链 C 运行时（Windows x86_64）：再读 std.crt（入口、TLS、memcpy、Linux 的小 C 库、libm/ 的数学函数）
    c_code: bool = false, // 有包带 C / C++（源码、库、C 头文件的模块、钩子）：要 clang 编、经 lld 链（只直接调 C 库的、载动态库的不算）
    demanded: u32 = 0, // 源码里用到才读的 std 模块读过哪些（runtime.bsl 的 Demand，一样一位）
    math_ops: u32 = no_unit, // 数学符号的标准库后备定义，类型或显式导入没有匹配时才查
    wide_div: u32 = no_unit, // 先读辅助入口的签名，检查过的函数体用到宽除法时才生成
    quad: u32 = no_unit, // 不链 C 库时 f128 的数学函数（std/crt/libm/quad.bsl）：同 wide_div，用到才生成（检查器的 quad_needed）
    soft_f128: bool = false, // 目标的 C 运行时没有 f128 的软件运算（platform.Target.soft_f128）：源码里有 f128 时读 std.core.math.soft_f128_abi
    soft_f16: bool = false,
    target: platform.Target = platform.host, // 按它挑 名字.标签.bsl 的变体（build.md 第 1 节）
    bare_runtime: []const u8 = "", // 裸机的目标代替 C 运行时的 std 包（platform.Target.bare_runtime：cortex_m），它的 rt.bsl、builtins.bsl 总读进来
    memory: RawList(MemRegion) = .{}, // 根包的 "memory"（裸机的链接脚本用）
    app: App = .{}, // 根包的 "app"：窗口程序、图标
    interrupts: RawList([]const u8) = .{}, // 根包的 "interrupts"：芯片的外设中断按编号排的名字（向量表、@interrupt(.名字)，syntax.md 第 19.3 节）
    c_headers: ?CHeaders = null, // 读 C 头文件模块；没有时 import 它报 C001
    fetcher: ?Fetch = null, // 下载外部包；没有时缺的依赖报 B002
    overlay: ?*const HashMap([]const u8, []u8) = null, // 编辑器里没存盘的文件（file_key → 文字）：有的不读磁盘（LSP）
    editable: bool = false, // 要在上面增量改（sema/update.bsl）、改完还要生成代码：自己的包（不是 std、下载的）的模块的文字、语法树是自己的一份，不借共用的
    shared: ?*SharedParses = null, // 解析结果借共用的（LSP 的会话给；没给时用 parse_cache）；借的在 deinit 时还
    borrowed: RawList(*SharedParses.Entry) = .{},
    ahead: HashMap([]const u8, *Ahead) = .{}, // 提前读好的文件（read_ahead）
    early: RawList(*Ahead) = .{}, // 其中装进来了的：语法树、文字在它自己的那块里，跟着 Program 一起放
    loading: bool = false, // 正在 load：只有这时候提前读
    c_wraps: RawList(CWrap) = .{},
    c_units: RawList(u32) = .{}, // C 头文件翻出来的模块
    // 装的时候用的
    entry_dir: []const u8 = "",
    disk: RawList([]const u8) = .{}, // 每个模块的路径（照入口的写法拼的）
    by_key: HashMap([]const u8, u32) = .{},
    dirs: HashMap([]const u8, *Dir) = .{},
    keys: HashMap([]const u8, []const u8) = .{},
    real_dirs: HashMap([]const u8, []const u8) = .{}, // 文件夹 → 它实际的位置（packages.real_dir）
    store: []const u8 = "",
    overrides: ?json.Value = null,
    overrides_dir: []const u8 = "",
    overrides_file: []const u8 = "",
    optimize: ?struct { v: json.Value, shown: []const u8, text: []const u8 } = null, // 根包的 "optimize"（packages.optimizes）
    // 根包是某个工作区的成员时，工作区写的 overrides（成员共用；根包自己写了同名的，用根包的）
    ws_overrides: ?json.Value = null,
    ws_overrides_dir: []const u8 = "",
    ws_overrides_file: []const u8 = "",
    failure: []const u8 = "", // load 是 false 时：入口为什么读不了（不进 diags）

    pub fn init(a: mem.Allocator) Program {
        return .{ .arena = mem.Arena.init(a) };
    }

    pub fn deinit(self: *Program) void {
        if (self.shared) |sp| {
            for e in self.borrowed.items { sp.release(e); }
        }
        for x in self.early.items { x.arena.deinit(); }
        self.arena.deinit(); // 全部从 Arena 分配
    }

    @arena
    pub fn al(self: *Program) mem.Allocator {
        return self.arena.allocator();
    }

    // 模糊测试块的语料：它所在的包的 fuzz/<名字>/（basalt test 拿里面的文件跑、basalt fuzz 把新找到的输入放进去）
    pub fn corpus_dir(self: *const Program, a: mem.Allocator, unit: u32, name: []const u8) []const u8 {
        const dir = self.packages.items[self.units.items[unit].package].dir;
        return fmt.alloc_print(a, $"{dir}/fuzz/{io.path.safe_name(a, name)}");
    }

    pub fn err(self: *Program, code: []const u8, file: []const u8, begin: u32, end: u32, message: []const u8) void {
        self.diags.push(self.al(), .{ .code, .file, .begin, .end, .message });
    }

    // 语法的诊断（连同改法）记下来
    fn parse_diags(self: *Program, shown: []const u8, diags: *const Diags) void {
        const a = self.al();
        for d in diags.list.items {
            self.err(d.code, shown, d.begin, d.end, mem.dupe(a, u8, d.message));
            if (d.fix) |f| {
                const ds = self.diags.items;
                ds[^1].fix = .{
                    .title = mem.dupe(a, u8, f.title),
                    .begin = f.begin,
                    .end = f.end,
                    .text = mem.dupe(a, u8, f.text),
                    .guess = f.guess
                };
            }
        }
    }

    // 单元 i 的文字换过了（增量检查）：它的语法错换成新的
    pub fn replace_parse_diags(self: *Program, i: usize, diags: *const Diags) void {
        const shown = self.units.items[i].path;
        var kept: usize = 0;
        for d in self.diags.items {
            if (d.file == shown and (d.code.starts_with("P") or d.code.starts_with("L"))) continue; // 词法、语法的；import 的（S004……）没变
            self.diags.items[kept] = d;
            kept += 1;
        }
        self.diags.items = self.diags.items[0..kept];
        self.parse_diags(shown, diags);
    }

    pub fn err_at(self: *Program, code: []const u8, from: Span, message: []const u8) void {
        self.err(code, from.file, from.begin, from.end, message);
    }

    // 读入口所在的包和它的依赖图、标准库，再从入口起读模块；入口读不了是 false（为什么在 diags 里）
    pub fn load(self: *Program, input: []const u8) bool {
        const a = self.al();
        // 测试构建（tests）可以给包的文件夹：根包的文件都读进来，入口取 index.bsl，没有就是第一个文件
        const folder = self.tests and is_dir(input);
        const typed = self.overlay != null and self.overlay.contains(self.key_of(input)); // 编辑器里新建、还没存盘的
        if (!folder and !typed and !is_file(input)) {
            self.failure = fmt.alloc_print(a, $"can't read {input}: no such file");
            return false;
        }
        self.loading = true;
        defer self.drop_ahead();
        const before = self.error_count();
        load_packages(self, input);
        if (self.error_count() > before) return false; // 包和依赖有错时不读代码
        var entry = input;
        if (folder) {
            if (self.packages.items[0].implicit) {
                self.failure = fmt.alloc_print(
                    a,
                    $"{input} isn't in a package (a folder with package.jsonc, or below one; 'basalt init' makes one)"
                );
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
        if (!self.run(entry)) return false;
        check_optimize(self);
        return true;
    }

    fn error_count(self: *const Program) usize {
        return self.diags.items.len;
    }

    // ------------------------------------------------------------ 读模块

    /// 模块 unit 的包依赖的那些包里（除了 not），哪些的 index.bsl 对外有 name：import 错了地方时说在哪。
    /// 没 import 过的包没装进来，读它的 index.bsl 看（只在报错时来这里）。依赖里没有、not 是 std 的：看 std 的别的包
    pub fn exporters(self: *Program, unit: u32, not: u32, name: []const u8) []const []const u8 {
        const a = self.al();
        var found: RawList([]const u8) = .{};
        for d in self.packages.items[self.units.items[unit].package].deps.items {
            if (d.index == not or !self.gives_out(io.path.join(a, self.packages.items[d.index].dir, "index.bsl"), name))
                continue;
            found.push(a, d.name);
        }
        const mistaken = self.packages.items[not].dir;
        if (found.items.len != 0 or !self.in_std(mistaken)) return found.items;
        for d in self.list_dir(self.std_root).dirs.items {
            const dir = io.path.join(a, self.std_root, d);
            if (dir == mistaken or !self.gives_out(io.path.join(a, dir, "index.bsl"), name)) continue;
            found.push(a, fmt.alloc_print(a, $"std.{d}"));
        }
        return found.items;
    }

    // 文件 path 里 pub 着 name（声明的、转出的；pub import .x.* 的跟着去看）
    fn gives_out(self: *Program, path: []const u8, name: []const u8) bool {
        const a = self.al();
        const text = io.read_file(io.blocking(), a, path) catch return false;
        var diags = Diags{ .a };
        const m = parser.parse(a, text, &diags);
        for x in m.decls {
            const has = switch (x.data) {
                .fn_decl => |f| f.is_pub and f.name == name,
                .var_decl => |v| v.is_pub and v.name == name,
                .import_decl => |im| im.is_pub
                    and (im.items.any(|it| => (if (it.alias.len != 0) it.alias else it.name) == name)
                        or im.glob and im.dots == 1 and im.path.len == 1 and self.gives_out(
                            io.path.join(a, io.path.parent(path), fmt.alloc_print(a, $"{im.path[0]}.bsl")), name
                        )),
                else => false,
            };
            if (has) return true;
        }
        return false;
    }

    /// 文件 unit 在拿来用的包里（下载的、std、工作区外面的），不是写程序的人正在写的
    pub fn in_library(self: *const Program, unit: u32) bool {
        const p = &self.packages.items[self.units.items[unit].package];
        return p.external or (self.home.len != 0 and !p.implicit and !io.path.inside(p.dir, self.home));
    }

    pub fn key_of(self: *Program, p: []const u8) []const u8 {
        if (self.keys.get(p)) |k| return k;
        const k = io.path.absolute(self.al(), p).!;
        self.keys.put(self.al(), mem.dupe(self.al(), u8, p), k);
        return k;
    }

    // 包里的全部 .bsl（按路径排；不进别的包、. 开头的目录、basalt-out，也不进名字是别的目标的标签的文件夹：
    // Windows 上测 std.crt 时不读 linux/ 那个小 C 库，不然它的 memcpy 和 crt.windows.bsl 的重复）
    pub fn package_files(self: *Program, dir: []const u8) [][]const u8 {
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

    pub fn list_dir(self: *Program, dir: []const u8) *Dir {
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
                if (d.files.items.contains(logical)) v.files.push(a, logical);
            }
            v.files.push(a, name);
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
        if (self.tests and !self.entry_only and !self.packages.items[0].implicit) {
            for f in self.package_files(self.packages.items[0].dir) { _ = self.module(f, .{}, 0, false); }
        }
        if (!fixed_modules(self)) return false;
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
                            self.units.items[i].imports.push(a, .{ .decl = imp, .target = t });
                            const from = &self.units.items[i];
                            if (from.requested or !from.lazy) self.want(t.unit); // 自己包里的都算
                        },
                        else => {},
                    }
                }
                const pkg = self.units.items[i].package;
                if (!self.units.items[i].standalone
                        and !self.packages.items[pkg].implicit
                        and self.disk.items[i].len > 0)
                    self.folder(i as u32);
                if (!used_modules(self, i)) return false;
            }
            if (crt_decided) break;
            crt_decided = true;
            if (!load_crt(self)) return false;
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
        if (!io.path.inside(key, base) or key.len == base.len)
            return fmt.alloc_print(a, $"{pk.prefix}.{name_part(a, logical_stem(io.path.stem(key)))}");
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
    pub fn wanted(self: *Program, file: []const u8, pkg: u32) u32 {
        const u = self.module(file, .{}, pkg, false);
        self.want(u);
        return u;
    }

    // 有人要这个模块：它 import 的（已经找到的那些；还没读到的等读到时）也是
    fn want(self: *Program, u: u32) void {
        if (u == no_unit or self.units.items[u].requested) return;
        self.units.items[u].requested = true;
        for x in self.units.items[u].imports.items { self.want(x.target.unit); }
    }

    // 读进包 pkg 的一个模块并解析（同一个文件只读一次）；读不了时报在 from 上、返回 no_unit
    fn module(self: *Program, file0: []const u8, from: Span, pkg: u32, entry: bool) u32 {
        const a = self.al();
        const file = self.variant_file(file0, from, entry) ?? return no_unit;
        const key = self.key_of(file);
        if (entry) self.entry_dir = io.path.parent(key);
        if (self.by_key.get(key)) |u| return u;
        // 没存盘的文字拷进程序自己的 arena：overlay 归给的人（LSP 的会话改了文档就放掉旧的），分析还要用好一阵
        const unsaved: ?[]const u8 = if (self.overlay) |o| (if (o.get(key)) |t| mem.dupe(a, u8, t) as []const u8
            else null)
            else null;
        if (self.shared == null) self.shared = parse_cache;
        const common = self.shared != null and !(self.editable and !self.packages.items[pkg].external); // 借共用的解析结果
        if (unsaved == null and !self.packages.items[pkg].implicit) self.read_ahead(file, common); // 散文件旁边的不归它
        const early = if (unsaved == null) self.ahead.get(key) else null;
        const text = if (unsaved != null) unsaved else if (early) |x| x.text else (read_source(a, file) catch |e| {
            if (!entry)
                self.err_at(
                    "S004", from, fmt.alloc_print(a, $"can't read {io.path.display(a, file)}: {#error_name(e)}")
                );
            if (entry) self.failure = fmt.alloc_print(a, $"can't read {file}: {#error_name(e)}");
            return no_unit;
        });
        const id = self.units.items.len as u32;
        self.by_key.put(a, key, id);
        const shown = io.path.display(a, file);
        var m: ast.Module = undefined;
        var unit_text = text;
        if (early) |x| {
            x.taken = true;
            self.early.push(a, x);
        }
        if (common and unsaved == null) { // 语法树指着条目自己的那份文字：单元的文字也用它
            const e = (if (early) |x| x.entry else null) ?? self.shared.!.acquire(key, text);
            self.borrowed.push(a, e);
            self.parse_diags(shown, &e.diags);
            m = e.module;
            unit_text = e.text;
        } else if (early) |x| {
            m = x.module;
            unit_text = x.text;
            self.parse_diags(shown, &x.diags);
        } else { // 没存盘的（编辑器里开着的）单独一份：增量检查要在上面换新的内容（sema/update.bsl）
            var diags = Diags{ .a };
            if (unsaved == null) unit_text = mem.dupe(a, u8, text); // text 可能归常驻进程的文件缓存
            m = parser.parse(a, unit_text, &diags);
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
            .lazy = pkg != 0 or (self.entry_only and !entry),
        });
        self.disk.push(a, file);
        return id;
    }

    // file 所在的文件夹里还没装的，几个线程一起读、一起解析：同文件夹的反正都要装（folder）。一个文件夹只做一次
    fn read_ahead(self: *Program, file: []const u8, common: bool) void {
        const pool = readers ?? return;
        if (!self.loading) return;
        const dir = io.path.parent(file);
        const here = self.list_dir(dir);
        if (here.ahead) return;
        here.ahead = true;
        const a = self.al();
        var jobs: RawList(*Ahead) = .{};
        defer jobs.deinit(a);
        for n in here.bsl.items {
            const path = io.path.join(a, dir, here.real.get(n) ?? n);
            const key = self.key_of(path);
            if (self.by_key.contains(key) or self.ahead.contains(key)) continue;
            if (self.overlay) |o| if (o.contains(key)) continue;
            const x = mem.create(a, Ahead);
            x.* = .{ .path, .key, .arena = mem.Arena.init(pool.a) };
            if (file_cache != null) x.text = read_source(a, path) catch "";
            jobs.push(a, x);
        }
        const shared = if (common) self.shared else null;
        const list = jobs.items;
        tasks.parallel_for(pool, list.len, .{}, |r| => { for x in list[r.start..r.end] { x.run(shared); } });
        for x in list { if (x.ok) self.ahead.put(a, x.key, x) else x.arena.deinit(); }
    }

    // 装完了：读好没用上的扔掉——语言服务里 Program 活很久，过后再装时它们已经过时
    fn drop_ahead(self: *Program) void {
        self.loading = false;
        var it = self.ahead.iter();
        while (it.next()) |x| {
            if (x.value.taken) continue;
            if (x.value.entry) |e| self.shared.!.release(e);
            x.value.arena.deinit();
        }
        self.ahead = .{};
    }

    // 按目标换成该读的那份（build.md 第 1 节）：逻辑名（evented.bsl）换成挑中的变体；直接点名一个对不上目标的变体、
    // 两份一样贴切时报错、给 null
    fn variant_file(self: *Program, file: []const u8, from: Span, entry: bool) ?[]const u8 {
        const a = self.al();
        const name = io.path.file_name(file);
        const d = self.list_dir(io.path.parent(file));
        for v in d.variants.items {
            if (v.logical == name and v.clash.len != 0) {
                const why = fmt.alloc_print(
                    a,
                    $"{d.real.get(name).!} and {v.clash} both fit {self.target.name()}: give one of them a more specific target ('linux-aarch64')"
                );
                if (entry) self.failure = why else self.err_at("B006", from, why);
                return null;
            }
        }
        if (d.real.get(name)) |r| return io.path.sibling(a, file, r);
        if (variant_tag(name)) |tag| {
            if (tag_score(tag, self.target) == null) {
                const why = fmt.alloc_print(
                    a,
                    $"{io.path.display(a, file)} is the '{tag}' variant: it isn't built for {self.target.name()} (import '{logical_stem(io.path.stem(name))}', or build with a --target= it fits)"
                );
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
                if (!seen.put(a, unit)) continue; // 查过了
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
                            if (!t.same(&s))
                                self.err_at(
                                    "B006", at,
                                    fmt.alloc_print(
                                        a,
                                        $"'{s.name}' is declared differently in {f}: '{s.sig}' here, '{t.sig}' there (the variants of {v.logical} are one interface)"
                                    )
                                );
                        } else {
                            self.err_at(
                                "B006", at,
                                fmt.alloc_print(
                                    a,
                                    $"'{s.name}' is missing from {f} (the variants of {v.logical} declare the same pub names)"
                                )
                            );
                        }
                    }
                    for t in theirs {
                        if (find_sig(mine, t.name) == null)
                            self.err_at(
                                "B006",
                                .{ .file = u.path },
                                fmt.alloc_print(
                                    a,
                                    $"{f} declares pub '{t.name}' that {chosen} doesn't (the variants of {v.logical} declare the same pub names)"
                                )
                            );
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
        const ci = ch.translate(ch.ctx, a, .{
            .headers = m.headers,
            .flags = flags.items,
            .strip_prefix = m.strip_prefix
        });
        if (ci.failure) |why| {
            self.err_at(
                "C001", span,
                if (ci.unavailable) why
                    else fmt.alloc_print(a, $"reading the headers of C module '{m.name}' failed:\n{why}")
            );
            return no_unit;
        }
        const id = self.units.items.len as u32;
        self.by_key.put(a, key, id);
        var diags = Diags{ .a };
        const shown = fmt.alloc_print(a, $"<c:{m.name}>");
        const parsed = parser.parse(a, ci.source, &diags);
        self.parse_diags(shown, &diags);
        self.units.push(a, .{
            .path = shown,
            .key,
            .prefix = fmt.alloc_print(a, $"{pk.prefix}.c.{m.name}"),
            .package = pkg,
            .module = parsed,
            .text = ci.source,
            .lazy = true, // 根包里的也按需：字段的读写、按值转交的包装，用到了才查、才生成（没用到的不能让程序链不上）
            .is_c = true, .c_headers = ci.headers, .c_prefixes = m.strip_prefix
        });
        self.disk.push(a, "");
        self.c_units.push(a, id);
        if (ci.wrappers.len != 0) {
            var text = List(u8).init(a);
            for h in m.headers { text.append_slice(fmt.alloc_print(a, $"#include \"{h}\"\n")); }
            text.append_slice(ci.wrappers);
            self.c_wraps.push(a, .{
                .name = m.name,
                .text = text.to_owned_slice(),
                .flags = mem.dupe(a, []const u8, ci.flags)
            });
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
    pub fn name_prefix(path: []const []const u8, name: []const u8) usize {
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

    /// 这个 import 是哪个依赖的：名字对得上的里面最长的（query 和 query.sqlite 都依赖了，query.sqlite.{…} 是后一个），占路径几段；没有是 0
    pub fn longest_dep(pk: *const Package, path: [][]const u8) struct { long: usize, index: u32 } {
        var long: usize = 0;
        var index = no_unit;
        for d in pk.deps.items {
            const n = name_prefix(path, d.name);
            if (n <= long) continue;
            long = n;
            index = d.index;
        }
        return .{ .long, .index };
    }

    // import engine.wire，deps 里只有 engine.model：同一家的另一个包，多半就在旁边的文件夹里——找得到就把该加的那一行写出来
    fn sister_package(self: *Program, pk: *const Package, imp: *const ast.Import) ?struct {
        how: []const u8,
        name: []const u8 = "",
        path: []const u8 = ""
    } {
        const a = self.al();
        if (imp.path.len < 2) return null;
        var family_of: []const u8 = ""; // 有同一家的（ui.dom、ui.style），只是没有这一个
        var has: []const u8 = "";
        for d in pk.deps.items {
            const dot = d.name.last_index_of(".") ?? continue;
            const family = d.name[0..dot];
            const n = name_prefix(imp.path, family);
            if (n == 0 or n >= imp.path.len) continue;
            const want = imp.path[n];
            const dir = self.packages.items[d.index].dir;
            const there = io.path.join(a, io.path.parent(dir), want);
            if (!is_file(io.path.join(a, there, "package.jsonc"))) {
                if (family_of.len != 0 and family_of != family) continue;
                family_of = family;
                has = fmt.alloc_print(a, $"{has}{if (has.len == 0) "" else ", "}'{d.name}'");
                continue;
            }
            const path = io.path.relative(a, pk.dir, there);
            return .{ .name = fmt.alloc_print(a, $"{family}.{want}"), .path, .how = fmt.alloc_print(
                a,
                $"'{family}.{want}' isn't in \"deps\" of package.jsonc (it has '{d.name}'): add \"{family}.{want}\": {{ \"path\": \"{path}\" }}"
            ) };
        }
        if (has.len != 0) return .{ .how = fmt.alloc_print(
            a,
            $"there's no package '{family_of}.{imp.path[name_prefix(imp.path, family_of)]}': \"deps\" of package.jsonc has {has}"
        ) };
        return null;
    }

    // 刚报的那条“没写依赖”带上改法：往 package.jsonc 里加一项
    fn offer_dep(self: *Program, pk: *const Package, name: []const u8, path: []const u8) void {
        if (pk.implicit) return;
        const a = self.al();
        const file = io.path.join(a, pk.dir, "package.jsonc");
        const text = read_source(a, file) catch return;
        const value = fmt.alloc_print(a, $"{{\"path\":{json.quote(a, path) catch return}}}");
        const c = json.change_at(a, text, &.{ "deps", name }, value) catch return; // 只动那一处的文字，注释、排版照旧
        self.diags.items[^1].fix = .{
            .title = fmt.alloc_print(a, $"add '{name}' to the deps of package.jsonc"), .file,
            .begin = c.begin as u32, .end = c.end as u32, .text = c.text
        };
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
            const dep = longest_dep(&pk, imp.path);
            if (dep.long > own) { // 依赖的包：只看得见它的 index.bsl 导出的
                _ = self.exports(dep.index, imp.path[dep.long..], span, &t);
                return t;
            }
            if (own > 0) { // 自己的包名：从包的根目录按文件走
                if (imp.path.len <= own) { // import app.{X}：自己的 index.bsl，和别的包看见的一样
                    const index = io.path.join(a, pk.dir, "index.bsl");
                    if (is_file(index)) return .{ .unit = self.module(index, span, pkg, false) };
                    self.err_at(
                        "S004", span,
                        fmt.alloc_print(a, $"import a module of the package, e.g. 'import {pk.name}.util;'")
                    );
                    return t;
                }
                _ = self.walk(pk.dir, imp, own, span, pkg, &t);
                return t;
            }
            if (head == "std" and imp.path.len >= 2 and imp.path[1] == "core") { // 标准库的核心包：只看得见 std/core/index.bsl 导出的
                if (self.std_package < 0) {
                    self.err_at(
                        "S004", span,
                        "can't find the standard library: set BASALT_STD to the folder of std.core (the one with index.bsl)"
                    );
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
            if (head == "std") {
                // 工具链里 std 的包不写 deps 也认（std.md 第 0.3 节）；std 自己的包只能往下依赖，要写在 deps 里（依赖图查得出环）
                const second = if (imp.path.len > 1) imp.path[1] else "";
                const own_std = self.in_std(pk.dir);
                const d = if (own_std) no_unit else std_package_of(self, second, span);
                if (d != no_unit) {
                    _ = self.exports(d, imp.path[2..], span, &t);
                    return t;
                }
                const why: StdHint = if (own_std) .{
                    .how = "a std package lists the std packages it uses in \"deps\" of package.jsonc, and only lower ones (docs/std.md 0.3)"
                }
                    else std_package_hint(self, imp.path);
                self.err_at("S004", span, fmt.alloc_print(a, $"unknown standard package 'std.{second}': {why.how}"));
                const inside = why.inside;
                if (why.to.len != 0 and imp.path.len == why.parts and imp.items.len == 0) {
                    self.diags.items[^1].fix = .{
                        .title = fmt.alloc_print(a, $"import '{why.to}'"), .begin = span.begin, .end = span.end,
                        .text = why.to
                    };
                } else if (inside.len != 0) { // std.mem → std.core.mem
                    const at = span.begin + "std.".len as u32;
                    self.diags.items[^1].fix = .{
                        .title = fmt.alloc_print(a, $"import 'std.{inside}.{second}'"), .begin = at, .end = at,
                        .text = fmt.alloc_print(a, $"{inside}.")
                    };
                }
                return t;
            }
            if (self.sister_package(&pk, imp)) |hint| {
                self.err_at("S004", span, hint.how);
                if (hint.name.len != 0) self.offer_dep(&pk, hint.name, hint.path);
                return t;
            }
            if (in_workspace(a, pk.dir, imp.path)) |x| { // 同一个仓库里就有：说该加哪一行
                const missing = if (pk.implicit) "there's no package.jsonc next to this file to ask for it in: make one ('basalt init'), then"
                    else "it isn't in \"deps\" of package.jsonc:";
                self.err_at("S004", span, fmt.alloc_print(
                    a,
                    $"package '{x.name}' is in this workspace, but {missing} run 'basalt add {x.path}', or write \"{x.name}\": {{ \"path\": \"{x.path}\" }} in \"deps\""
                ));
                self.offer_dep(&pk, x.name, x.path);
                return t;
            }
            if (!pk.implicit and io.is_file(io.blocking(), io.path.join(a, pk.dir, head, "package.jsonc"))) { // 就在旁边的文件夹里
                self.err_at("S004", span, fmt.alloc_print(
                    a,
                    $"the package in the folder '{head}' isn't in \"deps\" of package.jsonc yet: run 'basalt add {head}', or write \"{head}\": {{ \"path\": \"{head}\" }} in \"deps\""
                ));
                self.offer_dep(&pk, head, head);
                return t;
            }
            self.err_at(
                "S004", span,
                fmt.alloc_print(
                    a,
                    $"unknown package '{head}' (a module next to this file is 'import .{head};'; other packages go in \"deps\" of package.jsonc)"
                )
            );
            return t;
        }
        var dir = io.path.parent(self.disk.items[i]);
        if (imp.dots == 2) {
            const key = self.key_of(if (dir.len == 0) "." else dir);
            const up = io.path.parent(dir);
            dir = if (up.len == 0) io.path.parent(key) else up;
        }
        if (!pk.implicit and !io.path.inside(self.key_of(if (dir.len == 0) "." else dir), pk.dir)) {
            self.err_at(
                "S004", span, "this import goes outside the package (its top is the folder with package.jsonc)"
            );
            return t;
        }
        _ = self.walk(dir, imp, 0, span, pkg, &t);
        return t;
    }

    // 包 pkg 是工具链的 std 里的（std.core、std.io……；std.md 第 0.3 节）
    pub fn is_std(self: *const Program, pkg: u32) bool {
        return (self.std_package >= 0 and pkg == self.std_package as u32) or self.in_std(self.packages.items[pkg].dir);
    }

    // dir 在工具链的 std 里（std/ 下的包）
    pub fn in_std(self: *const Program, dir: []const u8) bool {
        return self.std_root.len > 0 and io.path.inside(dir, self.std_root) and dir.len > self.std_root.len;
    }

    // m 转出的模块里名字拿 part 开头的那个（三个字母起；不止一个不猜）
    pub fn starting(self: *Program, m: u32, part: []const u8) ?[]const u8 {
        if (part.len < 3) return null;
        var hit: ?[]const u8 = null;
        for n in self.units.items[m].module.decls {
            const imp = if (n.data is .import_decl x) x else continue;
            if (!imp.is_pub or imp.glob or imp.items.len != 0) continue;
            const name = if (imp.alias.len > 0) imp.alias else if (imp.path.len == 0) "" else imp.path[^1];
            if (!name.starts_with(part)) continue;
            if (hit != null) return null;
            hit = name;
        }
        return hit;
    }

    /// 标准库里没有 std.x 时说它在哪、最像哪个（path 是一段段的名字）
    pub fn std_hint(self: *Program, path: []const []const u8) []const u8 {
        return std_package_hint(self, path).how;
    }

    /// 标准库里有没有叫这个的模块（std.core.math）；报错时猜人想写哪个用
    pub fn std_has(self: *Program, name: []const u8) bool {
        const rest = name.strip_prefix("std.") ?? return false; // 只写了 std 的（正打着 std.）不是模块
        if (self.std_root.len == 0) return false;
        const at = io.path.join(self.al(), self.std_root, rest.replace(self.al(), ".", "/"));
        const d = self.list_dir(io.path.parent(at));
        const last = io.path.file_name(at);
        return d.dirs.items.contains(last) or d.files.items.contains(fmt.alloc_print(self.al(), $"{last}.bsl"));
    }

    // 模块 m 里 pub import 的、叫 name 的模块
    fn given_out(self: *Program, m: u32, name: []const u8) ?u32 {
        var hit: ?*ast.Import = null;
        for n in self.units.items[m].module.decls {
            const imp = if (n.data is .import_decl x) x else continue;
            const bound = if (imp.alias.len > 0) imp.alias else if (imp.path.len == 0) "" else imp.path[^1];
            if (imp.is_pub and !imp.glob and imp.items.len == 0 and bound == name) hit = imp;
        }
        const imp = hit ?? return null;
        // index.bsl 里的 pub import .写错的;：找它又找回 index.bsl 转出的这一条
        if (self.giving.items.contains(imp)) return null;
        self.giving.push(self.al(), imp);
        const t = self.resolve(m, imp, self.units.items[m].path);
        _ = self.giving.pop();
        return if (t.unit != no_unit and t.member.len == 0) t.unit else null;
    }

    // 别的包：从它的根 index.bsl 起，每一段是 index 导出的模块（pub import），最后一段也可以是导出的声明
    fn exports(self: *Program, pkg: u32, parts: [][]const u8, span: Span, out: *ImportTarget) bool {
        const a = self.al();
        const idx = io.path.join(a, self.packages.items[pkg].dir, "index.bsl");
        // 每条跨包的 import 都到这里：问记着的文件夹清单，不一次次问文件系统
        if (!self.list_dir(self.packages.items[pkg].dir).bsl.items.contains("index.bsl")) {
            self.err_at(
                "S004", span,
                fmt.alloc_print(a, $"package '{self.packages.items[pkg].name}' has no index.bsl to import from")
            );
            return false;
        }
        const top = self.module(idx, span, pkg, false);
        if (top == no_unit) return false;
        var m = top;
        for part, i in parts, [0..) {
            if (self.given_out(m, part)) |x| {
                m = x;
                continue;
            }
            if (i + 1 == parts.len) {
                out.* = .{ .unit = m, .member = part };
                return true;
            }
            // 名字写差了一点的（collection 对 collections）：说最像的那个转出的模块
            var near = Nearest.to(part);
            for n in self.units.items[m].module.decls {
                switch (n.data) {
                    .import_decl => |imp| {
                        if (!imp.is_pub or imp.glob or imp.items.len != 0) continue;
                        near.offer(if (imp.alias.len > 0) imp.alias else if (imp.path.len == 0) "" else imp.path[^1]);
                    },
                    else => {},
                }
            }
            // 写短了的（rand 对 random）：这一层转出的、包最上面转出的里面拿它开头的那个
            const own = near.found() ?? self.starting(m, part);
            const like: []const u8 = if (own) |x| fmt.alloc_print(a, $"; did you mean '{x}'?")
                else if (self.starting(top, part)) |x|
                fmt.alloc_print(a, $": it's 'import {self.packages.items[pkg].name}.{x}'")
                else "";
            self.err_at(
                "S004", span,
                fmt.alloc_print(
                    a,
                    $"'{self.units.items[m].prefix}' doesn't export a module '{part}' (other packages only see what its index.bsl exports){like}"
                )
            );
            return false;
        }
        out.* = .{ .unit = m };
        return true;
    }

    // 从 dir 起按文件走（imp 的路径从第 skip 段起）：一段段是文件夹、文件（.bsl 或者文件夹的 index.bsl）；文件后面最多还有一段，是它里面的声明；
    // 文件夹后面的最后一段不是文件、子文件夹时，是文件夹 index.bsl 里的声明
    fn walk(
        self: *Program, start_dir: []const u8, imp: *const ast.Import, skip: usize, span: Span, pkg: u32,
        out: *ImportTarget
    ) bool {
        const a = self.al();
        const parts = imp.path[skip..];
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
            // 这一段不是文件也不是文件夹，是 index.bsl 转出的模块（std.core 自己的文件里写 import std.core.random，它在 math 里）：
            // 同别的包看见的
            if (!exact_file and !exact_dir and i + 2 >= parts.len and here.files.items.contains("index.bsl")) {
                const m = self.module(index, span, pkg, false);
                if (if (m == no_unit) null else self.given_out(m, part)) |x| {
                    out.* = .{ .unit = x, .member = if (last) "" else parts[i + 1] };
                    return true;
                }
            }
            if (last and i + skip > 0 and !exact_file and !exact_dir and here.files.items.contains("index.bsl")) { // import .collections.List、import app.Config
                out.* = .{ .unit = self.module(index, span, pkg, false), .member = part };
                return out.unit != no_unit;
            }
            if (has_file and (last or i + 2 == parts.len or !has_dir)) {
                if (!exact_file) {
                    self.err_at(
                        "S004", span,
                        fmt.alloc_print(a, $"module '{part}' is spelled with different letter case on disk")
                    );
                    return false;
                }
                if (!last and i + 2 != parts.len) {
                    self.err_at(
                        "S004", span, fmt.alloc_print(a, $"'{part}' is a file: after it comes at most one name")
                    );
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
            if (exact_dir) {
                self.no_index(imp, sub, span);
                return false;
            }
            const alt = if (has_dir) "" else fmt.alloc_print(a, $" or {io.path.display(a, sub_index)}");
            self.err_at(
                "S004", span, fmt.alloc_print(a, $"can't find module '{part}': no {io.path.display(a, file)}{alt}")
            );
            return false;
        }
        return false;
    }

    // import 的是一个没有 index.bsl 的文件夹（dir）：它自己没有东西可以给，要写到里面的模块。点名的正好都是里面的模块就改成一条条的
    fn no_index(self: *Program, imp: *const ast.Import, dir: []const u8, span: Span) void {
        const a = self.al();
        const inside = self.list_dir(dir);
        const has: Fn([]const u8) bool = |name| => inside.dirs.items.contains(name)
            or inside.files.items.contains(fmt.alloc_print(a, $"{name}.bsl"));
        const dots = if (imp.dots == 0) "" else if (imp.dots == 1) "." else "..";
        const base = fmt.alloc_print(a, $"{dots}{imp.path.join(a, ".")}");
        var all = imp.items.len != 0;
        for x in imp.items { all = all and has(x.name); }
        const name = if (all) imp.items[0].name
            else if (inside.bsl.items.len != 0) inside.bsl.items[0].strip_suffix(".bsl") ?? "…"
            else "…";
        self.err_at(
            "S004", span,
            fmt.alloc_print(
                a,
                $"the folder '{imp.path[^1]}' has no index.bsl, so it has no names of its own; import its modules one by one: 'import {base}.{name};'"
            )
        );
        if (!all) return;
        var out = List(u8).init(a);
        for x, i in imp.items, [0..) {
            if (i != 0) out.append_slice(if (imp.is_pub) ";\npub import " else ";\nimport ");
            out.append_slice(fmt.alloc_print(a, $"{base}.{x.name}{if (x.alias.len == 0) "" else " as "}{x.alias}"));
        }
        const last = &self.diags.items[^1];
        last.fix = .{
            .title = "import the modules one by one",
            .begin = span.begin,
            .end = span.end,
            .text = out.items
        };
    }
};

// 一个 pub 声明：名字、签名的写法（空白合成一个空格）、位置
const PubSig = struct {
    name: []const u8, sig: []const u8, begin: u32, end: u32,
    shape: []const u8 = "", // 函数的：不算参数的名字

    fn same(self: *const PubSig, o: *const PubSig) bool {
        return self.sig == o.sig or (self.shape.len != 0 and self.shape == o.shape);
    }
};

// 模块里 pub 的函数、常量、变量、类型和转出的 import（接口检查比这些）
fn pub_sigs(a: mem.Allocator, m: ast.Module, text: []const u8) []PubSig {
    var out = List(PubSig).init(a);
    for n in m.decls {
        switch (n.data) {
            .fn_decl => |f| {
                if (!f.is_pub) continue;
                const end = if (f.body) |b| b.span.begin else n.span.end;
                out.push(.{
                    .name = f.name,
                    .sig = squash(a, fmt.alloc_print(a, $"fn {f.name}{text[f.name_span.end..end]}")),
                    .shape = fn_shape(a, f, text),
                    .begin = f.name_span.begin,
                    .end = f.name_span.end
                });
            },
            .var_decl => |v| {
                if (!v.is_pub) continue;
                const ty = if (v.ty) |t| text[t.span.begin..t.span.end] else "";
                const kind = if (v.is_ctor) "type constructor" else if (v.is_const) "const" else "var";
                out.push(.{
                    .name = v.name,
                    .sig = squash(a, fmt.alloc_print(a, $"{kind} {v.name}{if (ty.len != 0) ": " else ""}{ty}")),
                    .begin = v.name_span.begin,
                    .end = v.name_span.end
                });
            },
            else => {},
        }
    }
    return out.to_owned_slice();
}

// 一个函数的签名，参数的名字不算（有的平台上用不到，写 _）：各参数的类型和默认值、返回类型
fn fn_shape(a: mem.Allocator, f: *const ast.FnDecl, text: []const u8) []const u8 {
    var out = List(u8).init(a);
    defer out.deinit();
    for p in f.params {
        out.append_slice(if (p.is_comptime) "comptime " else "");
        out.append_slice(if (p.ty) |t| text[t.span.begin..t.span.end] else p.name);
        if (p.value) |v| { out.append_slice(" = "); out.append_slice(text[v.span.begin..v.span.end]); }
        out.append_slice(", ");
    }
    out.append_slice(") ");
    if (f.ret) |r| out.append_slice(text[r.span.begin..r.span.end]);
    return squash(a, out.items);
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

// ---------------------------------------------------------------- 对照的测试用的入口

test "C 头文件的模块里没有的名字：照生成的源码末尾的两张单子说为什么" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const source = fmt.alloc_print(
        a,
        $"pub const A: i32 = 1;\n{c_skipped_title}\n//   VK_MAX: a function-like macro\n{c_outside_title}\n//   Codec: \"video/codec.h\"\n"
    );
    try #expect(c_missing(
        a, source, "MAX"
    ) ?? "" == "C's 'VK_MAX' isn't translated (a function-like macro); wrap it in a small C function in the package");
    try #expect((c_missing(
        a, source, "Codec"
    ) ?? "").starts_with("it's in \"video/codec.h\", a header this module doesn't list"));
    try #expect(c_missing(a, source, "AX") == null);
    try #expect(c_missing(a, "pub const A: i32 = 1;\n", "A") == null);
}

test "没写依赖的包工作区里就有：说叫什么、从这里过去是哪条路" {
    const a = testing.allocator();
    const fs = io.blocking();
    var tmp = try io.TempDir.create(a, "basalt-workspace");
    defer tmp.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const top = tmp.path;
    for x in [_][2][]const u8{
        .{ "basalt.workspace.jsonc", "{ \"members\": [\"engine/game\", \"kit\", \"app\"] }" },
        .{ "engine/game/package.jsonc", "{ \"name\": \"engine.game\" }" },
        .{ "kit/package.jsonc", "{ \"name\": \"ui.kit\" }" },
        .{ "app/package.jsonc", "{ \"name\": \"app\" }" }
    } {
        const file = io.path.join(al, top, x[0]);
        try fs.make_path(io.path.parent(file));
        try io.write_file(fs, file, x[1]);
    }
    const app = io.path.join(al, top, "app");
    const game = in_workspace(al, app, &.{ "engine", "game", "land" }).!;
    try #expect(game.name == "engine.game" and game.path == "../engine/game");
    try #expect(in_workspace(al, app, &.{ "engine", "render" }) == null);
}

test "没写依赖的报错带改法：往 package.jsonc 里加一项，注释照旧；工作区的键写错了也报" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-offer");
    defer tmp.deinit();
    const manifest = "// 应用\n{\n    \"name\": \"app\" // 名字\n}\n";
    for x in [_][2][]const u8{
        .{ "basalt.workspace.jsonc", "{ \"members\": [\"kit\", \"app\"] }" },
        .{ "kit/package.jsonc", "{ \"name\": \"ui.kit\" }" },
        .{ "kit/index.bsl", "pub const k: i32 = 1;\n" }, .{ "app/package.jsonc", manifest },
        .{ "app/main.bsl", "import ui.kit;\npub fn main() void { _ = kit.k; }\n" }
    } {
        const file = io.path.join(a, tmp.path, x[0]);
        try fs.make_path(io.path.parent(file));
        try io.write_file(fs, file, x[1]);
    }
    const main = io.path.join(a, tmp.path, "app/main.bsl");
    var p = Program.init(testing.allocator());
    defer p.deinit();
    _ = p.load(main);
    try #expect(p.diags.items.len == 1);
    const f = p.diags.items[0].fix ?? return error.no_fix;
    try #expect(f.file.ends_with("package.jsonc"));
    const done = fmt.alloc_print(a, $"{manifest[0..f.begin as usize]}{f.text}{manifest[f.end as usize ..]}");
    try #expect(done == "// 应用\n{\n    \"name\": \"app\", // 名字\n    \"deps\": { \"ui.kit\": { \"path\": \"../kit\" } }\n}\n");

    try io.write_file(fs, io.path.join(a, tmp.path, "basalt.workspace.jsonc"), "{ \"packages\": [\"kit\", \"app\"] }");
    var q = Program.init(testing.allocator());
    defer q.deinit();
    _ = q.load(main);
    try #expect(q.diags.items.any(|d| => d.code == "B001" and d.message.contains("did you mean \"members\"?")));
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
    try #expect(!demanded(&p, .fuzz_input));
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
        try io.write_file(
            io.blocking(), source,
            if (library) "export fn f() i32 { return 1; } // pub fn main() void {}" else "pub fn main() void {}"
        );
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
        try io.write_file(
            io.blocking(), main,
            if (mode == 0) "pub fn main() void { _ = \"f16\"; } // f16"
                else "export fn widen(x: f16) f32 { return x as f32; }"
        );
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

test "按目标挑的变体：名字.windows.bsl / 名字.posix.bsl / 不带标签的那份，模块名去掉标签；pub 声明对不上报 B006" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-variants-test");
    defer tmp.deinit();
    const blk = io.blocking();
    try io.write_file(blk, tmp.file(al, "package.jsonc"), "{ \"name\": \"vt\" }\n");
    try io.write_file(
        blk, tmp.file(al, "main.bsl"), "import .backend;\n\npub fn main() void {\n    _ = backend.name();\n}\n"
    );
    try io.write_file(
        blk, tmp.file(al, "backend.windows.bsl"), "pub fn name() []const u8 {\n    return \"iocp\";\n}\n"
    );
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
    // 标签和这台机器凑不成一个真有的目标：wasm32 的是网页里的，不是“wasm32 的 Windows”
    for x in [_].{ []const u8, []const u8 }{
        .{ "window.wasm32.bsl", "wasm32-none" },
        .{ "os.none.bsl", "wasm32-none" },
        .{ "ops.vulkan.bsl", "spirv-vulkan" },
        .{ "abi.arm.bsl", "armv7-linux" },
        .{ "os.macos.bsl", "aarch64-macos" },
        .{ "simd.aarch64.bsl", "aarch64-windows" }
    } {
        try #expect(target_of_file(al, tmp.file(al, x.0), win).eql(platform.parse(x.1).!));
    }
    try #expect(target_of_file(al, main, win).os == .windows);
    // 别的变体的签名不一样、多一个 pub：在 Windows 上编也报出来
    try io.write_file(
        blk, tmp.file(al, "backend.posix.bsl"),
        "pub fn name(x: u32) []const u8 {\n    _ = x;\n    return \"uring\";\n}\n\npub const extra: u32 = 1;\n"
    );
    var p = Program.init(a);
    defer p.deinit();
    p.target = platform.parse("x86_64-windows").!;
    _ = p.load(main);
    var b006: usize = 0;
    for d in p.diags.items {
        if (d.code == "B006") b006 += 1;
    }
    try #expect(b006 == 2);
    // 只有参数的名字不一样（这边用不到，写 _）：算一样
    const other = "pub fn name(_: u32, b: []const u8 = \"\") []const u8 {\n    return b;\n}\n";
    try io.write_file(blk, tmp.file(al, "backend.posix.bsl"), other);
    try io.write_file(blk, tmp.file(al, "backend.bsl"), other);
    try io.write_file(
        blk, tmp.file(al, "backend.windows.bsl"),
        "pub fn name(n: u32, b: []const u8 = \"\") []const u8 {\n    _ = n;\n    return b;\n}\n"
    );
    try io.write_file(blk, main, "import .backend;\n\npub fn main() void {\n    _ = backend.name(1);\n}\n");
    var q = Program.init(a);
    defer q.deinit();
    q.target = platform.parse("x86_64-windows").!;
    try #expect(q.load(main) and q.diags.items.len == 0);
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

// 建一个指到 target 的链接（Windows 是联接，不要管理员权限）；建不了的是 false
test fn link_dir(a: mem.Allocator, link: []const u8, target: []const u8) bool {
    const argv: []const []const u8 = if (windows) &.{ "cmd", "/c", "mklink", "/J", link, target }
        else &.{ "ln", "-s", target, link };
    var out = process.run(io.blocking(), a, .{ .argv }) catch return false;
    defer out.deinit(a);
    return out.code == 0;
}

test "同一个包一条路经联接（符号链接）、一条路是原来的路径：只读一次，不报两个版本" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-linked");
    defer tmp.deinit();
    const blk = io.blocking();
    const dirs = [_][]const u8{ "real/lib", "real/mid", "app" };
    for d in dirs { try blk.make_path(tmp.file(al, d)); }
    try io.write_file(blk, tmp.file(al, "real/lib/package.jsonc"), "{ \"name\": \"lib\" }\n");
    try io.write_file(blk, tmp.file(al, "real/lib/index.bsl"), "pub fn one() u32 {\n    return 1;\n}\n");
    try io.write_file(
        blk, tmp.file(al, "real/mid/package.jsonc"),
        "{ \"name\": \"mid\", \"deps\": { \"lib\": { \"path\": \"../lib\" } } }\n"
    );
    try io.write_file(
        blk, tmp.file(al, "real/mid/index.bsl"), "import lib;\n\npub fn two() u32 {\n    return lib.one() + 1;\n}\n"
    );
    try io.write_file(
        blk, tmp.file(al, "app/package.jsonc"),
        "{ \"name\": \"app\", \"deps\": { \"lib\": { \"path\": \"../real/lib\" }, \"mid\": { \"path\": \"../link/mid\" } } }\n"
    );
    try io.write_file(
        blk, tmp.file(al, "app/main.bsl"),
        "import lib;\nimport mid;\n\npub fn main() void {\n    _ = lib.one() + mid.two();\n}\n"
    );
    // 分隔符照系统的：mklink 不认 /
    const link = tmp.file(al, "link");
    const target = tmp.file(al, "real");
    if (windows) {
        for *c in link { if (c.* == '/') c.* = '\\'; }
        for *c in target { if (c.* == '/') c.* = '\\'; }
    }
    if (!link_dir(al, link, target)) return error.skip;
    // 实际的位置一样，写法不一样
    const direct = try blk.real_path(al, tmp.file(al, "real/lib"));
    const linked = try blk.real_path(al, tmp.file(al, "link/lib"));
    try #expect(direct == linked);
    try #expect_error(error.not_found, blk.real_path(al, tmp.file(al, "nowhere")));

    var p = Program.init(a);
    defer p.deinit();
    try #expect(p.load(tmp.file(al, "app/main.bsl")));
    for d in p.diags.items { io.println($"{d.code} {d.message}"); }
    try #expect(p.diags.items.len == 0);
    var libs: usize = 0;
    for k in p.packages.items { if (k.name == "lib") libs += 1; }
    try #expect(libs == 1);
}

test "依赖的名字一个是另一个的开头（query 和 query.sqlite）：认最长的那个，写在前面还是后面都一样；短的照样认" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-longest");
    defer tmp.deinit();
    const blk = io.blocking();
    for name, dir in [_][]const u8{ "q", "q.lite" }, [_][]const u8{ "q", "lite" } {
        try blk.make_path(tmp.file(al, dir));
        try io.write_file(
            blk, tmp.file(al, fmt.alloc_print(al, $"{dir}/package.jsonc")),
            fmt.alloc_print(al, $"{{ \"name\": \"{name}\" }}\n")
        );
        try io.write_file(
            blk, tmp.file(al, fmt.alloc_print(al, $"{dir}/index.bsl")),
            fmt.alloc_print(al, $"pub const in_{dir}: u32 = 1;\n")
        );
    }
    for deps in [_][]const u8{
        "\"q\": { \"path\": \"../q\" }, \"q.lite\": { \"path\": \"../lite\" }",
        "\"q.lite\": { \"path\": \"../lite\" }, \"q\": { \"path\": \"../q\" }"
    } {
        try blk.make_path(tmp.file(al, "app"));
        try io.write_file(
            blk, tmp.file(al, "app/package.jsonc"),
            fmt.alloc_print(al, $"{{ \"name\": \"app\", \"deps\": {{ {deps} }} }}\n")
        );
        try io.write_file(
            blk, tmp.file(al, "app/main.bsl"),
            "import q.{in_q};\nimport q.lite.{in_lite};\n\npub fn main() void { _ = in_q + in_lite; }\n"
        );
        var p = Program.init(testing.allocator());
        defer p.deinit();
        _ = p.load(tmp.file(al, "app/main.bsl"));
        for d in p.diags.items { io.eprintln(d.message); }
        try #expect(p.diags.items.len == 0);
    }
}

test "同一家的包没写进 deps：指出旁边的那个包和该加的那一行（依赖的号是第几个包，不是第几个文件）" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-family");
    defer tmp.deinit();
    const blk = io.blocking();
    // 五个包，app 先装它们：包比文件先登记，号拿错了就越界
    for n in [_][]const u8{ "one", "two", "three", "four", "five" } {
        try blk.make_path(tmp.file(al, fmt.alloc_print(al, $"kin/{n}")));
        try io.write_file(
            blk, tmp.file(al, fmt.alloc_print(al, $"kin/{n}/package.jsonc")),
            fmt.alloc_print(al, $"{{ \"name\": \"kin.{n}\" }}\n")
        );
        try io.write_file(blk, tmp.file(al, fmt.alloc_print(al, $"kin/{n}/index.bsl")), "pub const here = true;\n");
    }
    try blk.make_path(tmp.file(al, "app"));
    try io.write_file(
        blk, tmp.file(al, "app/package.jsonc"),
        "{ \"name\": \"app\", \"deps\": { \"kin.one\": { \"path\": \"../kin/one\" }, \"kin.two\": { \"path\": \"../kin/two\" }, \"kin.three\": { \"path\": \"../kin/three\" }, \"kin.four\": { \"path\": \"../kin/four\" } } }\n"
    );
    try io.write_file(blk, tmp.file(al, "app/main.bsl"), "import kin.five;\n\npub fn main() void {}\n");
    var p = Program.init(a);
    defer p.deinit();
    _ = p.load(tmp.file(al, "app/main.bsl"));
    try #expect(p.diags.items.len == 1);
    try #expect(p.diags.items[0].message.contains("add \"kin.five\": { \"path\": \"../kin/five\" }"));
}

test "index.bsl 转出一个没有的模块（写错了、正打着）：说找不到；找它又会找回这一条转出，不绕圈" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-nowhere");
    defer tmp.deinit();
    const blk = io.blocking();
    try io.write_file(blk, tmp.file(al, "package.jsonc"), "{ \"name\": \"app\" }\n");
    try io.write_file(blk, tmp.file(al, "index.bsl"), "pub import .nowhere;\npub import .main.{main};\n");
    try io.write_file(blk, tmp.file(al, "main.bsl"), "pub fn main() void {}\n");
    var p = Program.init(a);
    defer p.deinit();
    _ = p.load(tmp.file(al, "index.bsl"));
    try #expect(p.diags.items.len != 0 and p.diags.items.all(|d| => d.message.contains("can't find module 'nowhere'")));
}

test "几个线程提前读、解析：装出来的和一个个读的一样，语法错照报、报一次；没存盘的、装完以后的不提前读" {
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-read-ahead");
    defer tmp.deinit();
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const fs = io.blocking();
    try fs.make_path(tmp.file(al, "app"));
    try io.write_file(fs, tmp.file(al, "app/package.jsonc"), "{ \"name\": \"app\" }");
    for i in [0..12) {
        try io.write_file(
            fs, tmp.file(al, fmt.alloc_print(al, $"app/m{i}.bsl")), fmt.alloc_print(al, $"pub const n{i}: u32 = {i};\n")
        );
    }
    try io.write_file(fs, tmp.file(al, "app/bad.bsl"), "pub const x = ;\n");
    try io.write_file(fs, tmp.file(al, "app/main.bsl"), "import .m3.{n3};\npub fn main() void { _ = n3; }\n");
    const told: Fn(bool, ?*const HashMap([]const u8, []u8)) []const u8 = |ahead, overlay| => {
        var p = Program.init(testing.allocator());
        defer p.deinit();
        p.overlay = overlay;
        p.loading = false;
        if (ahead) start_readers();
        _ = p.load(tmp.file(al, "app/main.bsl"));
        var out: RawList(u8) = .{};
        for u in p.units.items {
            if (u.package == 0)
                out.append_slice(
                    al, fmt.alloc_print(al, $"{io.path.file_name(u.path)} {u.text.len} {u.module.decls.len}\n")
                );
        }
        for d in p.diags.items {
            out.append_slice(al, fmt.alloc_print(al, $"{d.code} {io.path.file_name(d.file)}:{d.begin}\n"));
        }
        if (p.ahead.len() != 0) out.append_slice(al, "left over\n");
        return out.items;
    };
    const plain = told(false, null);
    try #expect(plain.count("P001 bad.bsl") == 1 and plain.contains("m11.bsl 25 1"));
    try #expect(told(true, null) == plain);
    var unsaved: HashMap([]const u8, []u8) = .{};
    defer unsaved.deinit(al);
    unsaved.put(al, io.path.absolute(al, tmp.file(al, "app/bad.bsl")).!, mem.dupe(al, u8, "pub const x = 1;\n"));
    const fixed = told(true, &unsaved);
    try #expect(!fixed.contains("P001") and fixed.contains("bad.bsl 17 1"));
}
