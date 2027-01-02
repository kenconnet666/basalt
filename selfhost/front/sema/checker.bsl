//*
检查器共用的部分：整个程序的状态（`World`：装好的模块、类型表、诊断、`@allow` 管的范围）、每个模块一个的检查器（`Checker`：符号表、
`import x.*`、顶层的 comptime 块和测试块）、符号、诊断和警告的种类。

查的各步写在这个文件夹的别的文件里，都是收 `*Checker` 的函数（自己定的：basalt 的方法要写在类型的声明里，一个类型拆不到几个文件）。
*//

import std.core.mem;
import std.core.text.{LineIndex, ascii};
import std.core.fmt;
import std.core.collections.{RawList, HashMap, Set};
import .lent;
import .attributes;
import .spilled;
import ..load;
import basalt.platform.target as platform;
import .code_index;
import .eval;
import .guesses;
import basalt.syntax.ast;
import basalt.syntax.doc;
import basalt.syntax.foreign.{type_word};
import basalt.syntax.lexer.{find_word};
import .types;
import .hir;
import .regions;
import .dangling;

pub const no_unit = load.no_unit;

// ---------------------------------------------------------------- 诊断

pub const Severity = enum { error_, warning, note, hint };

// 位置：哪个模块（一个模块一个文件）、字节范围
@derive(.eq)
pub const Span = struct {
    unit: u32 = no_unit,
    begin: u32 = 0,
    end: u32 = 0,
};

pub const Note = struct {
    span: Span,
    message: []const u8,
};

/// 体里报了错的函数，和它报的是第几号到第几号（World.failed）。记号、不记下标：连带的错、重复的错删掉以后，
/// 后面的诊断会往前挪（2027-01-02 记下标时越过界）
const Failed = struct { func: *hir.Function, from: u32, to: u32 };

// 一行的开头和缩进（Checker.next_line）
pub const LineAt = struct { at: u32, indent: []const u8 };

// 改法的一处改动：把 span 换成 text（span 空的是插入）
pub const Edit = struct {
    span: Span,
    text: []const u8,
};

// 诊断带的改法（basalt fix 改进文件、编辑器的代码动作）：只给改了不会变意思的
pub const Fix = struct {
    title: []const u8,
    edits: []const Edit,
    guess: bool = false, // 猜的（拼错的名字换成最像的）：编辑器里给人挑，basalt fix 不自己套用（--guesses 才套；同 rustc 的 MaybeIncorrect）
};

const Repeated = struct { first: usize, more: u32 };

pub const Diag = struct {
    severity: Severity,
    code: []const u8,
    span: Span,
    message: []const u8,
    notes: RawList(Note) = .{},
    fixes: RawList(Fix) = .{},
    serial: u32 = 0, // 第几号（World.next_serial）：一条一个，删了别的也不变
    firm: bool = false, // 声明自己的（World.keep_from）：试查退回去时不丢
    whole: bool = false, // 沿着整个包的调用算出来的：改了哪里都重算（update.bsl）
    from_instance: bool = false, // 泛型的实例里报的：造它的那一处改了以后，它还在不在说不准（update.bsl）
};

// 警告的种类（@allow(.种类)、package.jsonc 的 "warnings"）和编号 → 种类
pub const warning_kinds = [_][]const u8{
    "unused_result", "unused_import", "unused", "unreachable", "deprecated", "deinit", "naming", "doc", "style",
    "loop_capture", "shared_arena", "big_local", "padding", "recursion", "dangling", "unset", "freed",
    "unfinished"
};

const CodeKind = struct {
    code: []const u8,
    kind: u32,
};

const warning_codes = [_]CodeKind{
    .{ .code = "S101", .kind = 0 },
    .{ .code = "S102", .kind = 1 },
    .{ .code = "S103", .kind = 2 },
    .{ .code = "S104", .kind = 3 },
    .{ .code = "S105", .kind = 4 },
    .{ .code = "S106", .kind = 5 },
    .{ .code = "S107", .kind = 6 },
    .{ .code = "S108", .kind = 7 },
    .{ .code = "S110", .kind = 5 }, .{ .code = "S112", .kind = 5 }, .{ .code = "S113", .kind = 5 },
    .{ .code = "S114", .kind = 8 }, .{ .code = "S116", .kind = 8 }, .{ .code = "S117", .kind = 8 },
    .{ .code = "S118", .kind = 8 }, .{ .code = "S119", .kind = 9 }, .{ .code = "S120", .kind = 8 },
    .{ .code = "S121", .kind = 10 }, .{ .code = "S122", .kind = 11 }, .{ .code = "S123", .kind = 8 },
    .{ .code = "S124", .kind = 8 }, .{ .code = "S125", .kind = 8 }, .{ .code = "S126", .kind = 2 },
    .{ .code = "S127", .kind = 12 }, .{ .code = "S128", .kind = 5 }, .{ .code = "S129", .kind = 13 },
    .{ .code = "S130", .kind = 14 }, .{ .code = "S131", .kind = 15 },
    .{ .code = "S132", .kind = 16 }, .{ .code = "S133", .kind = 17 },
};

// 警告编号（"S103"）或者种类的名字（"unused"）→ 种类的下标；都不是给 null
pub fn warning_kind(code_or_name: []const u8) ?u32 {
    for k, i in warning_kinds, [0..) {
        if (k == code_or_name) return i as u32;
    }
    for c in warning_codes {
        if (c.code == code_or_name) return c.kind;
    }
    return null;
}

// 编译器认的属性
pub const attribute_names = [_][]const u8{
    "allow",  "arena", "checked", "inline",     "cold",   "hot",       "export", "section", "deprecated", "align", "layout",
    "unchecked",
    "releases", "finishes", "runs_later", "keeps", "until_next_call", "discardable", "also_called", "instead", "target",
    "float_mode", "unroll",
    "vectorize",
    "derive",
    "delegate",
    "flags", "tag",
    "kernel", "vertex",
    "fragment", "group", "binding", "shared", "interrupt", "naked", "wasm_import",
};

// 警告的种类的名字（@allow(.unused)）→ 下标；不是种类是 null
pub fn kind_index(name: []const u8) ?u32 {
    for k, i in warning_kinds, [0..) {
        if (k == name) return i as u32;
    }
    return null;
}

// ---------------------------------------------------------------- 符号

// 读不懂的一段文字里像不像声明着 name：前面是 const、var、fn、as、|，后面是冒号，或者单独是一项（枚举的成员、import 的名字）
pub fn declares(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (find_word(text, name, from)) |i| {
        from = i + name.len;
        const before = text[0..i].trim_end();
        const after = text[from..].trim_start();
        if (before.count("(") > before.count(")")) continue; // 参数：只在那个函数里有
        for w in [_][]const u8{ "const", "var", "fn", "as", "|" } { if (before.ends_with(w)) return true; }
        if (after.starts_with(":")) return true;
        const opens = before.len == 0 or before[^1] == '{' or before[^1] == ',' or before[^1] == ';';
        const ends = after.len == 0 or after[0] == ',' or after[0] == '}' or after[0] == '=';
        if (opens and ends) return true;
        // C 的声明：int *p = …、char name[16];、int add(…) {
        var word = before.len;
        while (word > 0 and ascii.is_ident(before[word - 1])) word -= 1;
        const typed = before.ends_with("*") or type_word(before[word..]) or before.ends_with("_t");
        if (typed and after.len != 0 and after[0] in .{ '=', ';', '[', ',', '(' }) return true;
    }
    return false;
}

/// 一条诊断和同一个文件里说法一样的别的几处（World.said_once）
pub const Said = struct {
    diag: *const Diag,
    more: RawList(Span) = .{},

    /// 附在后面的那句：the same on lines 161, 168 and 9 more。each 是 more 各在第几行：查的先后不是行的先后，一行上还会有好几处，
    /// 排好、去掉重的再说
    pub fn also(a: mem.Allocator, each: []const usize) []const u8 {
        const sorted = mem.dupe(a, usize, each);
        sorted.sort();
        var n: usize = 0;
        for l in sorted {
            if (n > 0 and sorted[n - 1] == l) continue;
            sorted[n] = l;
            n += 1;
        }
        const lines = sorted[0..n];
        const shown = lines[0..#min(lines.len, 8)];
        @allow(.deinit) // 在区里
        var out: RawList(u8) = .{};
        out.append_slice(a, if (lines.len == 1) "the same on line " else "the same on lines ");
        for l, i in shown, [0..) { out.append_slice(a, fmt.alloc_print(a, $"{if (i == 0) "" else ", "}{l}")); }
        if (lines.len > shown.len) out.append_slice(a, fmt.alloc_print(a, $" and {lines.len - shown.len} more"));
        return out.items;
    }
};

pub const SymbolKind = enum { type, fn_, global, builtin_module, module, alias, ctor };
pub const SymbolState = enum { unresolved, resolving, done };

// 模块里的一个名字：声明、import 绑的模块或别名、builtin
pub const Symbol = struct {
    name: []const u8,
    kind: SymbolKind,
    decl: ?*ast.Node = null,
    is_pub: bool = false,
    module: []const u8 = "", // builtin_module："builtin"
    state: SymbolState = .unresolved,
    unit: u32 = no_unit, // module / alias：哪个模块（找不到的是 no_unit，用到时不再报）
    member: []const u8 = "", // alias：那个模块里的名字（import .geo.{Vec2}、import .geo.Vec2）
    span: Span = .{}, // 名字写在哪（import 的那一项：S102 指到这里）
    is_import: bool = false, // import 绑的名字（S102 查用到过没有）
    used: bool = false,
    generic: bool = false, // fn：泛型函数的模板（用到时按实参展开，自己不生成）
    owner: u32 = no_unit, // 哪个模块的
    is_auto: bool = false, // index.bsl 的 auto import 绑的（这个文件夹和子文件夹的文件不写 import 就有）
    op: bool = false, // 模块里写的运算符函数、import 进来的运算符（syntax.md 第 6.4 节）：不进名字表，登记在 Checker.ops
    // 解析出的（resolve.bsl）：类型 / 类型的别名给 ty，函数给 func，全局变量给 global，import 的别名给 target（指不到的是 null）
    ty: ?*types.Type = null,
    func: ?*hir.Function = null,
    global: ?*hir.Global = null,
    target: ?*Symbol = null,
};

// import x.*
pub const Glob = struct {
    unit: u32,
    decl: *ast.Import,
    used: bool = false,
};

// @allow(.种类) 管的范围（声明连同上面的属性和文档注释）和种类的位
pub const Allow = struct {
    begin: u32,
    end: u32,
    kinds: u32,
};

pub const Options = struct {
    tests: bool = false, // 测试构建：test 块、test const / test fn 才有
    release: bool = false, // builtin.mode：发布档
    sanitize: u8 = 0, // builtin.sanitize：0 不查、1 address、2 thread
    profile: bool = false, // builtin.profile：带剖析
    hot: bool = false, // builtin.hot：basalt run --hot 的开发档（运行时起热重载的线程）
    counters: bool = false, // builtin.counters：编进了 LLVM 的计数（--coverage、--pgo-gen；运行时结束前写出计数）
    ct_profile: bool = false, // --comptime-profile：记编译期求值的步数（World.ct_stats）
    nocrt: bool = false, // 不链 C 库（load.Program.nocrt）：builtin.libc 是 "none"
    target: platform.Target = platform.host, // 目标平台：builtin.os / builtin.arch、#lanes、f128 的数学函数
    cpu: ?platform.Cpu = null, // --cpu= 的档（空的是目标的默认档）：#lanes 的宽度、#cpu_supports 在检查时就知道的那些
    index: ?*code_index.CodeIndex = null, // LSP：顺手记索引（sema/code_index.bsl）
    probe: ?*code_index.Probe = null, // LSP 的补全：记下探针处能写的名字
    unused_generics: bool = false, // basalt check：没人实例化的泛型也查一遍，报跟类型参数无关的错（guesses.bsl；LSP 总查）
    // LSP：别的线程置上时尽早停下（文档又改了：这份分析作废，用的人看 World.cancelled 别装它）。同 rust-analyzer 的取消
    cancel: ?*const bool = null,
    test_modules: []const bool = &.{}, // 测试构建里要哪些模块的 test 块（空的是全部）
    // #gpu_module("k.bsl") 的计算核模块怎么编（syntax.md 第 19.2 节）：驱动给的钩子按 spirv-vulkan 另起一次构建、给 .spv 的字节；
    // 没有钩子（LSP、basalt check）时不编，值是空的
    gpu_build: ?GpuHook = null,
};

// #gpu_module 的钩子：(ctx, 计算核模块的路径, 目标的名字, 结果的分配器) → .spv / .hsaco 的字节；编不过的是 null（构建自己打出诊断）
pub const GpuHook = struct {
    ctx: *anyopaque,
    f: *fn (*anyopaque, []const u8, []const u8, mem.Allocator) ?[]const u8,
};

// ---------------------------------------------------------------- 整个程序

// 类型里的 comptime { … }（自己定的，同 Zig 容器里的 comptime 块）：类型解析完时排上，函数体都查完以后在类型里跑——泛型的每个实例跑一次
//（std.core.fsm 的 Machine 在这里查转移表、报 #compile_error）。跑的时候造的实例接着排、接着跑
pub fn run_type_blocks(w: *World) void {
    while (w.type_blocks_run < w.type_blocks.items.len) {
        const tb = w.type_blocks.items[w.type_blocks_run];
        w.type_blocks_run += 1;
        const nd = tb.ty.named().!;
        const x = Ctx.in_type(w, tb.ty);
        const site: ?Span = if (nd.ctor != null and nd.site.end > nd.site.begin) nd.site else null;
        run_comptime_block(x, tb.node, fmt.alloc_print(x.c.al(), $"{nd.name}.comptime.{tb.index + 1}"), site);
        drain(w);
    }
}

// 自己的包里几个文件导出了同一个名字（一个文件一个插件，都 export fn plugin()）：只因为在同一个文件夹才读进来、
// 没人用的那个不导出，当普通的函数（2026-12-31；原来编哪个都把旁边的带上，链接器说重名）；两个都有人要的是真重名
fn settle_exports(w: *World) void {
    const units = w.prog.units.items;
    for f in w.functions.items {
        if (!f.is_export or f.on_gpu or units[f.unit].lazy) continue;
        const given = w.exports.get(f.symbol) ?? continue;
        if (given == f or units[given.unit].lazy) continue;
        if (!units[f.unit].requested and !units[f.unit].called) {
            f.is_export = false;
            f.symbol = fmt.alloc_print(w.a, $"{units[f.unit].prefix}.{f.symbol}");
            continue;
        }
        const near = if (f.unit < given.unit) f else given; // 离入口近的那个
        const far = if (near == f) given else f;
        const c = &w.mods[near.unit];
        c.err("S003", c.at(near.decl.name_span), fmt.alloc_print(
            w.a,
            $"'{f.symbol}' is exported by another file too: one program has one symbol of a name, '@export(\"…\")' gives it another"
        ));
        c.note(w.mods[far.unit].at(far.decl.name_span), "the other one is here");
    }
}

// 整个程序：收名字、解析声明、查排着的函数体（查的时候会排上新的，排到没有为止）
pub fn check_world(w: *World) void {
    defer eval.drop_spare_stack();
    for *m in w.mods { collect_names(m); }
    if (probe_first(w)) return;
    for *m in w.mods { resolve_decls(m); }
    settle_pending(w); // 当泛型实参只建了对象的类型（一般外层的声明解析完就补上了）
    drain(w);
    if (w.cancelled()) return;
    settle_exports(w);
    for *m in w.mods { // 顶层的 comptime { … }：函数体都查完以后跑（跑的时候造的实例接着查）
        for n, i in m.ct_decls.items, [0..) {
            run_comptime_block(.{ .c = m }, n, fmt.alloc_print(m.al(), $"{m.src().prefix}.comptime.{i + 1}"), null);
        }
    }
    drain(w);
    run_type_blocks(w);
    reach_globals(w); // 生成时全局变量都写出来：初值里用到的函数也要有体（按需检查）
    drain(w);
    run_type_blocks(w); // 上一步造的实例
    if (w.wide_div_needed and w.prog.wide_div != no_unit) {
        // LLVM 隐式引用的辅助函数（__udivti3 这些）不在源码调用图里。先收完泛型、全局初值和编译期展开带来的需求（空程序不拖进宽除法）
        for f in w.functions.items {
            if (f.unit == w.prog.wide_div and f.is_export) want(w, f);
        }
        drain(w);
    }
    if (w.prog.quad != no_unit) {
        // f128 的数学函数用到了才要（LLVM 换成调 sinf128 这些）；x86 上 bs_fma80 总要：x87 的 fmal 的汇编里引用它（只用整数）
        for f in w.functions.items {
            if (f.unit != w.prog.quad or !f.is_export) continue;
            const fma = w.fma_needed and (f.symbol == "fma" or f.symbol == "fmaf");
            if (w.quad_needed or fma or (f.symbol == "bs_fma80" and w.prog.target.is_x86())) want(w, f);
        }
        drain(w);
    }
    if (w.cancelled()) return;
    lent.settle(w); // 经函数转一手的 S031：可能现查几个依赖包里的函数体
    report_escapes(w); // S031：只报运行时走得到的函数里的
    check_error_switches(w);
    regions.check_shared(w);
    dangling.settle(w);
    spilled.settle(w);
    attributes.check_stages(w);
    check_lost_writes(w);
    // 有错误（语法的也算）时不查：坏掉的函数体里“没有会出错的地方”是假的，沿着调用还会带到别的函数；
    // 这条警告带改法（去掉 !），basalt fix 会照着把对的签名改坏
    if (w.errors == 0 and w.prog.diags.items.len == 0) check_infallible(w);
    // LSP、basalt check：没人实例化的泛型按占位的类型参数再查一遍（code_index.bsl 的 instantiate_unused），要索引和跟类型参数无关的错
    //（guesses.bsl 挑），别的错丢掉。一轮造的实例里可能又有没人调的泛型方法，再来一轮；每个泛型最多造一次，轮数有限
    if (w.opts.index != null or w.opts.probe != null or w.opts.unused_generics) {
        const mark = w.mark();
        for *m in w.mods { code_index.resolve_unused_members(m); } // 类型里没人用到的 const / var 也解析（声明处着色、悬停）
        drain(w);
        var made = true;
        var rounds: u32 = 0;
        w.guessing = true;
        defer w.guessing = false;
        w.guesses_left = 20000 + 2 * w.functions.items.len; // 查体的预算：真的那些的两倍，再多就是没完没了，停下来不猜了
        defer w.guesses_left = null;
        while (made and !w.cancelled() and !w.out_of_guesses() and rounds < 64) { // 64 轮兜底：每个泛型最多造一次，正常几轮就停（12-21 有过永远说“造了”的错，LSP 卡死）
            rounds += 1;
            made = false;
            for *m in w.mods {
                if (code_index.instantiate_unused(m)) made = true;
            }
            drain(w);
        }
        guesses.keep_names(w, mark.diags);
        code_index.index_impls(w); // 接口的实现（LSP 的“转到实现”）：这里报的错都丢掉
        if (w.opts.index) |ix| ix.settle_tentative(); // 占位实例里推不出类型的暂定登记：位置上还空着的补上
        w.rewind(mark);
    }
    guesses.report(w);
    for *m in w.mods { finish_module(m); } // 没用到的 import、文档注释的标签、删掉的写法
    if (w.mods.len != 0) {
        if (!w.opts.tests) find_main(&w.mods[0])
        else if (w.opts.unused_generics or w.opts.index != null) check_mains(w);
    }
    if (w.opts.target.is_gpu()) gpu_live(w);
}

// 补全为了探针把整个程序查一遍时（Probe.stop_at_hit；光标在函数体外、在泛型的体里时走这条）：只查探针所在的文件——
// 它的声明、类型里的成员、函数体、顶层的 comptime 块，再给它没人实例化的泛型造占位实例——别的文件只解析它用到的那些。
// 界面库的组件包整个查一遍要两三秒，一个文件是几十毫秒；光标在起名字的地方（参数名、成员名）探不到，以前每次都白查整个程序。
// 自己定的取舍：没探到也到此为止，不再查别的文件——只有别的文件带出来的实例才走到的编译期分支里补不出语义的名字
// （占位实例按两种样子的类型参数各查一遍，走不到的很少）
fn probe_first(w: *World) bool {
    const p = w.opts.probe ?? return false;
    if (!p.stop_at_hit) return false;
    const m = &w.mods[p.unit ?? return false];
    resolve_decls(m);
    settle_pending(w);
    code_index.resolve_unused_members(m);
    check_bodies(m); // 探到了就停（World.cancelled）
    for n, i in m.ct_decls.items, [0..) {
        if (p.hit) return true;
        run_comptime_block(.{ .c = m }, n, fmt.alloc_print(m.al(), $"{m.src().prefix}.comptime.{i + 1}"), null);
    }
    check_bodies(m);
    w.guessing = true; // 占位实例里报的错不算数（这份分析只给补全用，诊断没人看）
    defer w.guessing = false;
    var rounds: u32 = 0;
    while (!p.hit and rounds < 64 and code_index.instantiate_unused(m)) : (rounds += 1) { check_bodies(m); }
    return true;
}

// basalt check、编辑器里（查整个包，不知道入口是哪个文件）：指名的那个文件、叫 main.bsl 的，main 写得不对也说，
// 不等到 basalt run 才知道
fn check_mains(w: *World) void {
    const units = w.prog.units.items;
    for *m, i in w.mods, [0..) {
        if (i >= units.len or units[i].is_c or units[i].package != units[0].package) continue;
        if (i == 0 or units[i].path == "main.bsl" or units[i].path.ends_with("/main.bsl")) find_main(m);
    }
    w.main = null;
}

fn find_main(c: *Checker) void {
    const s = hide_symbol(c, "main") ?? return;
    if (s.kind != .fn_) return;
    const f = s.func ?? return;
    const t = (f.ty ?? return).data.function;
    const ok_ret = switch (t.ret.data) {
        .void_, .noreturn, .error_ => true,
        .error_union => |u| u.payload.data == .void_ or u.payload == c.w.types.builtin("u8"),
        else => t.ret == c.w.types.builtin("u8"), // 退出码
    };
    if (t.params.len != 0 or !ok_ret) {
        // 照 C / Rust / Go 写了参数、返回退出码的：说这里从哪拿
        const how = if (t.params.any(|p| => types.type_name(c.w.a, p).ends_with("Allocator")))
            ": there's no allocator to be given, take one: 'const a = mem.c_allocator();' (import std.core.mem)"
            else if (t.params.any(|p| => types.type_name(c.w.a, p).ends_with("Io")))
            ": files and the network go through 'io.blocking()', an event loop is 'io.run(|fs| => …)' (import std.io)"
            else if (t.params.len != 0)
            ": the command line is read into a struct with 'cli.parse(Args)' (import std.io.process.cli), or comes as it is from 'process.args(a)' (import std.io.process; '.list[0]' is the program)"
            else if (t.ret.data == .int or (t.ret.data == .error_union and t.ret.data.error_union.payload.data == .int))
            ": an exit code is a 'u8' (0 to 255)"
            else "";
        c.w.add(
            .error_, "S002", c.at(f.decl.name_span),
            fmt.alloc_print(
                c.w.a,
                $"main must be 'pub fn main() void', or return its exit code, 'pub fn main() u8' ('!void' and '!u8' when it can fail){how}"
            )
        );
        return;
    }
    c.w.main = f;
}

pub fn drain(w: *World) void {
    var more = true;
    while (more and !w.cancelled() and !w.out_of_guesses()) {
        more = false;
        for *m in w.mods {
            if (m.next_body < m.bodies.items.len) {
                more = true;
                check_bodies(m);
            }
        }
    }
}

// ---------------------------------------------------------------- 检查器

// 一个模块的检查器
pub const Checker = struct {
    w: *World,
    unit: u32,
    symbols: RawList(Symbol) = .{}, // 收的先后
    syms: HashMap([]const u8, u32) = .{}, // 这个模块的声明和 import → symbols 的下标
    auto_syms: HashMap([]const u8, u32) = .{}, // index.bsl 的 auto import → symbols 的下标
    globs: RawList(Glob) = .{},
    test_spans: RawList(ast.Span) = .{}, // 测试构建里这个文件的测试代码（测试块、test fn / const / var）的范围：S034 查普通代码用了只给测试用的
    test_misuse: Set(u32) = .{}, // 报过 S034 的位置（同一处的名字会解析好几遍）
    ops: HashMap([]const u8, RawList(u32)) = .{}, // 模块里写的、import 进来的运算符（operator∪ → symbols 的下标；同一个运算符能有几份，几个模块的能一起 import）
    ct_decls: RawList(*ast.Node) = .{}, // 顶层的 comptime { … }
    left_out: RawList(LeftOut) = .{}, // 函数体里的 struct 提到了、抄不进去的局部变量（constants.bsl）
    test_decls: RawList(*ast.TestDecl) = .{}, // 测试构建里这个模块的 test / bench 块
    bodies: RawList(*hir.Function) = .{}, // 要查体的函数（签名都定了再查）
    next_body: usize = 0,
    held: RawList(*hir.Function) = .{}, // 还没人要的依赖模块里的 export fn：有人要它了再当根（reach.bsl 的 wake）
    instances: HashMap([]const u8, *types.Type) = .{}, // 这个模块的类型构造器造过的实例：键是声明的地址和实参的 type_key
    made_types: RawList(*types.Type) = .{}, // 上面这些按造的先后（哈希表的先后每次不一样：键里有地址）
    fn_instances: HashMap([]const u8, *hir.Function) = .{}, // 这个模块的泛型函数造过的实例：键是声明、所属的类型和绑定
    lambda_count: u32 = 0, // 这个模块的 lambda 编号（函数名.l序号）
    pointer_thunks: HashMap(*Type, *hir.Function) = .{}, // 函数指针交给 Fn 时的转接函数：一种签名一份
    thunks: HashMap(*hir.Function, *hir.Function) = .{}, // 具名函数交给 Fn 时的转接函数（每个模块一份）
    defaults: HashMap([]const u8, *hir.Function) = .{}, // 接口的默认实现按具体的类型展开的（键是方法的声明和类型）
    ambiguous: Set([]const u8) = .{}, // 报过歧义的名字（S003 只报一次）
    fallback_depth: u32 = 0, // LSP：出错的调用再试查实参套了几层（exprs.bsl 的 check；限三层）
    placeholders: u32 = 0, // LSP：造过几个占位的类型（code_index.bsl 的 instantiate_unused；名字里带序号）
    placeholder_done: Set(u64) = .{}, // 造过占位实例的泛型（声明的地址；每个最多一次）
    exporting_globs: bool = false, // 正在经 pub import x.* 找（两个模块互相转出时不绕圈）

    pub fn src(self: *const Checker) *load.Unit {
        return &self.w.prog.units.items[self.unit];
    }

    // 这个模块在外部包里（依赖、用户程序里的 std）：它的警告最后都丢掉（World.settle_diags），只产警告的查不用做
    pub fn external(self: *const Checker) bool {
        return self.w.prog.packages.items[self.src().package].external;
    }

    @arena
    pub fn al(self: *const Checker) mem.Allocator {
        return self.w.a;
    }

    // 这个模块里的位置
    pub fn at(self: *const Checker, s: ast.Span) Span {
        return .{ .unit = self.unit, .begin = s.begin, .end = s.end };
    }

    // 别的模块里的位置
    pub fn at_unit(self: *const Checker, unit: u32, s: ast.Span) Span {
        _ = self;
        return .{ .unit, .begin = s.begin, .end = s.end };
    }

    // 报错、报警告都是少走的路（冷）：调它们的分支（rep 贴进来的拼文字）跟着当冷的，不带 PGO 编的编译器也把查对了的路排在一起
    @cold
    pub fn err(self: *Checker, code: []const u8, span: Span, message: []const u8) void {
        self.w.add(.error_, code, span, message);
    }

    // 警告：@allow 管着的、外部包里的不报（这时跟着的附注、改法也不加：没有“刚报的那条”）
    @cold
    pub fn warn(self: *Checker, code: []const u8, span: Span, message: []const u8) void {
        if (self.external() or self.w.allowed(code, span)) {
            self.w.last = null;
            return;
        }
        self.w.add(.warning, code, span, message);
    }

    // 弱警告（编辑器里是提示）：同 warn
    pub fn hint(self: *Checker, code: []const u8, span: Span, message: []const u8) void {
        if (self.external() or self.w.allowed(code, span)) {
            self.w.last = null;
            return;
        }
        self.w.add(.hint, code, span, message);
    }

    // 给刚报的那条加一条附注
    pub fn note(self: *Checker, span: Span, message: []const u8) void {
        self.w.note(span, message);
    }

    // 给刚报的那条加一个改法（一处改动：span 换成 text）
    pub fn fix(self: *Checker, title: []const u8, span: Span, text: []const u8) void {
        self.w.fix(title, &.{.{ .span, .text }});
    }

    // 猜的改法：不一定对，给人挑
    pub fn guess(self: *Checker, title: []const u8, span: Span, text: []const u8) void {
        self.guess_all(title, &.{.{ .span, .text }});
    }

    // 猜的改法，几处一起改
    pub fn guess_all(self: *Checker, title: []const u8, edits: []const Edit) void {
        const i = self.w.last ?? return;
        self.w.fix(title, edits);
        const fixes = self.w.diags.items[i].fixes.items;
        fixes[fixes.len - 1].guess = true;
    }

    // ---- 改法用的位置

    // 位置的源码（哪个模块的都行）
    pub fn span_text(self: *const Checker, s: Span) []const u8 {
        if (s.unit >= self.w.prog.units.items.len) return "";
        const t = self.w.prog.units.items[s.unit].text;
        return t[#min(s.begin as usize, t.len)..#min(s.end as usize, t.len)];
    }

    // s 所在的整几行（前后只有空白时连行一起；同一行还有别的就是 s 自己）：删一条声明用
    pub fn whole_lines(self: *const Checker, s: Span) Span {
        if (s.unit != self.unit) return s;
        const t = self.src().text;
        var b = s.begin as usize;
        var e = s.end as usize;
        while (b > 0 and (t[b - 1] == ' ' or t[b - 1] == '\t')) b -= 1;
        while (e < t.len and (t[e] == ' ' or t[e] == '\t' or t[e] == '\r')) e += 1;
        if ((b > 0 and t[b - 1] != '\n') or (e < t.len and t[e] != '\n')) return s;
        return .{ .unit = s.unit, .begin = b as u32, .end = (if (e < t.len) e + 1 else e) as u32 };
    }

    // s 下一行的开头和 s 那一行的缩进（把一句挪到声明后面用）；不在这个模块里是 null
    pub fn next_line(self: *const Checker, s: Span) ?LineAt {
        if (s.unit != self.unit) return null;
        const t = self.src().text;
        const nl = t[s.end as usize ..].index_of("\n");
        const at = if (nl != null) s.end as usize + nl + 1 else t.len;
        var bol = s.begin as usize;
        while (bol > 0 and t[bol - 1] != '\n') bol -= 1;
        var e = bol;
        while (e < t.len and (t[e] == ' ' or t[e] == '\t')) e += 1;
        return .{ .at = at as u32, .indent = t[bol..e] };
    }

    // s 前面（跳过空白）紧挨着 what 时它的位置
    pub fn text_before(self: *const Checker, s: Span, what: []const u8) ?Span {
        if (s.unit >= self.w.prog.units.items.len) return null;
        const t = self.w.prog.units.items[s.unit].text;
        var i = #min(s.begin as usize, t.len);
        while (i > 0 and (t[i - 1] == ' ' or t[i - 1] == '\t' or t[i - 1] == '\n' or t[i - 1] == '\r')) i -= 1;
        if (i < what.len or t[i - what.len .. i] != what) return null;
        return .{ .unit = s.unit, .begin = (i - what.len) as u32, .end = i as u32 };
    }

    // 报 S005：还不支持的写法
    pub fn unsupported(self: *Checker, span: Span, message: []const u8) void {
        self.err("S005", span, message);
    }
};

// 类型里的一个 comptime { … }，和它在那个类型里是第几个（符号名用）
pub const TypeBlock = struct { ty: *Type, node: *ast.Node, index: usize };

/// 嵌进程序的一份：#embed_file 读的文件；#gpu_module 的计算核（gpu 是给哪个目标编的，data 是编出来的，path 是它的源文件）
/// failed：读不了、编不过，报了错——以后文件有了、改好了，留着的构建要从头来（live.bsl）
pub const Embedded = struct { path: []const u8, data: []const u8 = "", gpu: []const u8 = "", failed: bool = false };

// 整个程序：都从 a 分配（调用方给 Arena，检查完一起放）
pub const World = struct {
    a: mem.Allocator,
    prog: *load.Program,
    types: *types.TypeTable,
    opts: Options = .{},
    diags: RawList(Diag) = .{},
    last: ?usize = null, // 刚报的那条（附注、改法加给它）；刚报的警告被 @allow 消掉了是 null
    allows: []RawList(Allow) = &.{}, // 每个模块（文件）的
    mods: []Checker = &.{},
    functions: RawList(*hir.Function) = .{}, // 要生成的函数（定了签名的）
    exports: HashMap([]const u8, *hir.Function) = .{}, // 符号名 → 定义它的 export fn（reach.bsl 的 supply：用到 extern fn 时找谁给）
    globals: RawList(*hir.Global) = .{},
    named_errors: Set([]const u8) = .{}, // 查过命名约定的错误名（error.x 的名字整个程序只查一次）
    error_names: Set([]const u8) = .{}, // 整个程序用到的错误名：编号是按名字排好序从 1 起（numbered_errors）
    errors: u32 = 0, // 报了几个错误（警告不算）
    stale_adds: RawList(hir.StaleAdd) = .{}, // x.f += 调用(x)（lost_writes.bsl）
    parallel_fields: RawList(hir.FieldUse) = .{}, // 几个线程一起跑的 lambda 里拿外面哪个字段的分配器要内存（regions.bsl）
    at_once: RawList(hir.AtOnce) = .{}, // 几个线程一起跑的函数（regions.bsl）
    keeps_args: bool = false, // 哪个模块里有参数标了 @keeps
    handed: RawList(hir.Handed) = .{}, // 沿着调用交出去的地址（dangling.settle）
    parallel_params: RawList(hir.ParamUse) = .{}, // 同上，拿的是外面那个函数收来的分配器
    error_switches: RawList(PendingSwitch) = .{}, // 对任意错误的 switch：函数体都查完以后按推断的种类核对（errsets.bsl）
    attrs_seen: Set(*const ast.FnDecl) = .{}, // 属性已经在模板上查过的（泛型函数、泛型类型的方法，每个实例都经过）
    first_call: HashMap(*hir.Function, Span) = .{}, // 泛型类型实例的方法第一次在哪里调（方法体里报错时附注指到这里）
    main: ?*hir.Function = null, // 入口模块的 main（测试构建里没有：main 是生成的）
    wide_div_needed: bool = false, // reach 中由已定型的整数运算标记：LLVM 的宽除法（__udivti3 这些）
    quad_needed: bool = false, // 用了 f128 的数学函数（builtins.float_math）：不链 C 库时要 std/crt/libm/quad.bsl 导出的 sinf128 这些
    fma_needed: bool = false, // 用了 #fma：没有融合乘加指令的目标上 LLVM 调 quad.bsl 导出的 fma / fmaf
    // 增量构建（prog.editable，driver/build/live.bsl）：模块 → 体里有它的代码的别的函数；改过、还没重新生成的模块
    foreign: HashMap(u32, RawList(*hir.Function)) = .{},
    moved: Set(u32) = .{},
    signing: ?*const hir.Function = null, // 正在定谁的签名：类型里写了它运行时的参数时说得出要 comptime
    reached: Set(*hir.Function) = .{}, // 查完、走过 HIR 的函数（reach.bsl）
    // ifaces.std_module 问过的：名字 → 第几个模块，没有的记 no_std（没 import 的每次都把所有模块比两遍）；
    // std_mods_at 是记的时候有几个模块，变了（增量检查加了模块）就清掉重来
    std_mods: HashMap([]const u8, u32) = .{},
    std_mods_at: usize = 0,
    walk_stack: RawList(*ast.Node) = .{}, // body.mark_used_in 走语法树用的两张表（留着反复用）
    walk_kids: RawList(*ast.Node) = .{},
    gpu_live: Set(*hir.Function) = .{}, // GPU 的模块：从 @kernel 走得到的函数，只生成这些（reach.bsl 的 gpu_live）
    // #fields 给的记录里 .attrs 的编号 → 那个字段 / 成员上库定义的属性的值（下标 0 不用：没有属性）；记录里只放编号，编译期求值时照整数传
    attr_sets: RawList([]*hir.Expr) = .{},
    also_sets: RawList([]const *ast.Node) = .{}, // 和 attr_sets 一格对一格：那个字段上 @also_called 的几段字（照它造的类型里写错名字也认得）
    doc_lines: HashMap(u32, LineIndex) = .{}, // #doc / #decls / #params 读文档注释：模块的行表（用到才建）
    reached_globals: Set(*hir.Global) = .{}, // 走过初值的全局变量
    escapes: RawList(Escape) = .{}, // 记下的局部地址逃逸（S031，查完所有函数体以后报）
    escapes_reported: bool = false,
    given: RawList(hir.Given) = .{}, // 各个分配器参数收到过什么（spilled.settle）
    failed: RawList(Failed) = .{}, // 体里报了错的函数：倒回时用
    next_serial: u32 = 0, // 下一条诊断的号
    spills: RawList(spilled.Spill) = .{}, // 出错的路上漏放、分配器是参数收来的：给的是一份份放的才说
    leaks: RawList(hir.Leak) = .{}, // 经函数转了一手交出去的（lent.settle）
    ct_stats: CtStats = .{}, // --comptime-profile（opts.ct_profile）：编译期求值花在哪（eval.bsl）
    error_decls: HashMap([]const u8, Span) = .{}, // LSP：错误名第一次写在哪个错误集里（error.x 跳过去）
    vectorize_required: RawList(Span) = .{}, // @vectorize(.require) 的循环：release 档生成时查向量化了没有（S032，driver/build/）
    embedded: RawList(Embedded) = .{}, // 嵌进程序的文件（整个程序没变的那条快路要连它们一起比，driver/build/）
    gpu_failed: bool = false, // 有一个 #gpu_module 编不过了：同一个文件夹里的几个多半是同一处错，只说一次
    hot_moves: HashMap([]const u8, bool) = .{}, // #hot_moves(T) 标过的类型：布局变了程序自己搬，热重载照样装补丁
    resolving_types: u32 = 0, // 正在解析几层类型
    late_defaults: RawList(LateDefault) = .{}, // 等最外层的类型解析完再查的字段默认值（resolve.bsl 的 run_late_defaults）
    late_defaults_run: usize = 0, // 前面这么多个查过了
    name_origins: HashMap(*const hir.Expr, Span) = .{}, // LSP：#fields 给出的名字是哪个字段的（#Struct 造字段时认回来，StructField.origin）
    late_signatures: RawList(*hir.Function) = .{}, // 同样等着的方法签名（用到时当场定）
    settling: bool = false, // 正在算排队的默认值
    settling_sigs: bool = false, // 正在定排队的方法签名
    initing: u32 = 0, // 正在查几个全局的初值（套着的）
    type_blocks: RawList(TypeBlock) = .{}, // 类型里的 comptime { … }：类型（泛型的每个实例）解析完时排上，函数体查完以后跑
    type_blocks_run: usize = 0, // 前面这么多个跑过了
    // 泛型的类型实参（实例按名字分）、指针指着的只要类型对象：解析它们时碰到还没解析的类型只建对象、排在这里，最外层的声明解析完再解析它们的字段
    //（const Env = HashMap(K, Value) 写在前面、Value 经 *Expr 指回 ?*Env 时不再误报 S015）
    pending_named: RawList(*Type) = .{},
    carried_types: RawList(*Type) = .{}, // 查询的视图里写的类型：贴到别的模块里时名字换成 _#t<第几个>（query_fns.bsl 的 carry_type）
    unknown_t: ?*Type = null, // 占位实例里算不出来的类型实参（code_index.bsl 的 unknown_type）
    guessing: bool = false, // 在给没人用的泛型造占位实例的那几轮里（这时造的函数报的错，guesses.bsl 挑过的才留）
    guess_names: Set([]const u8) = .{}, // 造过的占位类型显示成什么（T、K、?）：报错里提到它们的不算数
    sure: RawList(Diag) = .{}, // 上面挑出来的，等着报
    shadowing: u32 = 0, // 正试查走不到的分支（body.shadow_as），套了几层
    guesses_left: ?usize = null, // 那几轮里还能查几个函数体；用完就不猜了（兜底：别拖垮编辑器所在的机器）
    edits: u32 = 0, // 增量检查改过几次（update.bsl）
    doubtful: bool = false, // 就地改过以后，留下来的诊断里有泛型实例里报的：那个实例可能已经没人用了，要准就整个重查
    borrowed: Set(u64) = .{}, // 体被调的地方读过的函数（声明的地址）：贴进去的、内联的、翻成 SQL 的——改了它，调的地方也要重查
    instancing: u32 = 0, // 正在解析第几层套着的泛型实例（type_instance；太深是泛型实例化自己没完）
    shallow_args: u32 = 0, // 正在解析只要类型对象的（resolve.pointee；大于 0 时 type_decl 只建对象）
    settling_named: bool = false, // 正在解析 pending_named 里的
    resolve_depth: u32 = 0, // resolve_symbol 套了几层（回到 0 时解析排着的）
    consts: mem.Arena = undefined, // 没定类型的小数常量（math.RatBig）和算它们的中间值：从 a 来，跟着 World 一起放（setup 里建）

    // 字段 / 成员的属性和别处的叫法记一格，给编号；都没有是 0
    pub fn note_attrs(self: *World, udas: []*hir.Expr, also: []const *ast.Node) usize {
        if (udas.len == 0 and also.len == 0) return 0;
        if (self.attr_sets.items.len == 0) { // 下标 0 留给“没有”
            self.attr_sets.push(self.a, &.{});
            self.also_sets.push(self.a, &.{});
        }
        self.attr_sets.push(self.a, udas);
        self.also_sets.push(self.a, also);
        return self.attr_sets.items.len - 1;
    }

    // 声明前面紧挨着的文档注释：unit 是声明所在的模块，begin 是声明里的一个位置
    pub fn doc_at(self: *World, a: mem.Allocator, unit: u32, begin: u32) ?doc.DocComment {
        if (unit >= self.prog.units.items.len) return null;
        if (!self.doc_lines.contains(unit))
            self.doc_lines.put(self.a, unit, LineIndex.init(self.a, self.prog.units.items[unit].text));
        return doc.doc_before(a, self.doc_lines.get_ptr(unit).!, begin);
    }

    // 每个模块一个检查器（self 的地址之后不能变：检查器指着它）
    pub fn setup(self: *World) void {
        self.types.layout = self.opts.target.layout(); // usize 的宽度、#size_of 按目标
        self.consts = mem.Arena.init(self.a);
        const n = self.prog.units.items.len;
        self.allows = mem.alloc(self.a, RawList(Allow), n);
        self.mods = mem.alloc(self.a, Checker, n);
        for i in [0..n) {
            self.allows[i] = .{};
            self.mods[i] = .{ .w = self, .unit = i as u32 };
            if (self.prog.units.items[i].module.keeps_param) self.keeps_args = true;
        }
        if (self.opts.index) |ix| {
            const skip = mem.alloc(self.a, bool, n);
            for *s, u in skip, self.prog.units.items { s.* = self.prog.packages.items[u.package].external; }
            ix.skip = skip;
        }
    }

    // 调的地方要看 f 的体（贴进去、内联、翻成 SQL）：看以前调它
    pub fn borrow(self: *World, f: *const ast.FnDecl) void {
        self.borrowed.put(self.a, #int_from_ptr(f));
    }

    // 记下用到的错误名（error.x、错误集里列的、switch 的分支、#expect 的 expect_failed）
    pub fn note_error(self: *World, name: []const u8) void {
        self.error_names.put(self.a, name);
    }

    // 按编号排的错误名：用到的名字排好序从 1 起（[0] 空着，0 是没错）。两个后端生成时各取一份
    pub fn numbered_errors(self: *const World, a: mem.Allocator) [][]const u8 {
        var names = RawList([]const u8){};
        defer names.deinit(a);
        var it = self.error_names.iter();
        while (it.next()) |n| names.push(a, n);
        names.items.sort_by(|x, y| => mem.less(x.*, y.*));
        const list = mem.alloc(a, []const u8, names.items.len + 1);
        list[0] = "";
        for n, i in names.items, [0..) { list[i + 1] = n; }
        return list;
    }

    pub fn add(self: *World, severity: Severity, code: []const u8, span: Span, message: []const u8) void {
        if (self.in_broken(span)) { // 语法上坏掉的语句里的：语法错已经报了，这里的多半是连带的
            self.last = null;
            return;
        }
        if (severity == .error_) self.errors += 1;
        self.last = self.diags.items.len;
        self.diags.push(self.a, .{ .severity, .code, .span, .message, .serial = self.next_serial });
        self.next_serial += 1;
    }

    fn in_broken(self: *const World, span: Span) bool {
        if (span.unit == no_unit or span.unit as usize >= self.prog.units.items.len) return false;
        for b in self.prog.units.items[span.unit as usize].module.broken {
            if (span.begin >= b.begin and span.begin < b.end) return true;
        }
        return false;
    }

    // 给刚报的那条加一个改法（刚报的被 @allow 消掉了就不加）
    pub fn fix(self: *World, title: []const u8, edits: []const Edit) void {
        const i = self.last ?? return;
        self.diags.items[i].fixes.push(self.a, .{ .title, .edits = mem.dupe(self.a, Edit, edits) });
    }

    // first 以后报的每一条都加这条附注：在哪个实例里、那个实例是哪里造的。一层套一层的只留里头几层
    pub fn note_since(self: *World, first: usize, span: Span, message: []const u8) void {
        const most = 5;
        for *d in self.diags.items[first..] {
            d.from_instance = true;
            const n = d.notes.items.len;
            if (n < most) d.notes.push(self.a, .{ .span, .message })
            else if (n == most)
                d.notes.push(self.a, .{ .span, .message = "… made by more instances, one inside the other" });
        }
    }

    pub fn note(self: *World, span: Span, message: []const u8) void {
        const i = self.last ?? return;
        self.diags.items[i].notes.push(self.a, .{ .span, .message });
    }

    // 连带的错：说的类型里有已经报过错的那种（<error>）；找不到的名字（S001、S012）、个数对不上的函数（S010）
    // 声明在语法坏掉的那句里——声明没读进来，当然找不到
    fn follows(self: *const World, d: *const Diag) bool {
        if (d.severity != .error_) return false;
        if (d.message.contains("<error>")) return true;
        if (d.code != "S001" and d.code != "S012" and d.code != "S010" and !d.message.starts_with("missing field '"))
            return false;
        // 说法里头一个引号引着的就是那个名字；“module 'ui.dom' has no 'El'”的是第二个
        var rest = d.message;
        while (rest.index_of("'")) |i| {
            const about = rest[0..i];
            rest = rest[i + 1 ..];
            const end = rest.index_of("'") ?? return false;
            var name = rest[0..end];
            rest = rest[end + 1 ..];
            if (about.ends_with("module ")) continue;
            if (name.last_index_of(".")) |dot| name = name[dot + 1 ..]; // Type.method
            return self.lost(name);
        }
        return false;
    }

    // 哪个文件里语法坏掉的那几句声明着这个名字
    fn lost(self: *const World, name: []const u8) bool {
        for u in self.prog.units.items {
            for b in u.module.broken { if (declares(u.text[b.begin..b.end], name)) return true; }
        }
        return false;
    }

    // 有语法错的文件
    fn has_broken(self: *const World) bool {
        for u in self.prog.units.items { if (u.module.broken.len != 0) return true; }
        return false;
    }

    /// 这一段里有语法坏掉的语句
    pub fn broken_within(self: *const World, span: Span) bool {
        if (span.unit == no_unit or span.unit as usize >= self.prog.units.items.len) return false;
        for b in self.prog.units.items[span.unit as usize].module.broken {
            if (b.begin < span.end and span.begin < b.end) return true;
        }
        return false;
    }

    // 警告照它那个包的规矩：依赖、用户程序里的 std 的不要；package.jsonc 里关掉的不要、要当错误的改成错误。不要的给 false
    pub fn heeds(self: *const World, d: *Diag) bool {
        if ((d.severity != .warning and d.severity != .hint) or d.span.unit == no_unit) return true;
        const p = &self.prog.packages.items[self.prog.units.items[d.span.unit].package];
        if (p.external) return false;
        const k = warning_kind(d.code) ?? return true;
        if (p.warn[k] == 1) d.severity = .error_;
        return p.warn[k] != 2;
    }

    // 查完收尾：连带的错去掉；警告按它所在的包调——下载的包里的不报，包的 "warnings" 把一种调成错误 / 不报
    pub fn settle_diags(self: *World) void {
        self.failed.clear(); // 往后不再倒回
        if (self.errors != 0) {
            var follow: u32 = 0;
            for *d in self.diags.items { if (self.follows(d)) follow += 1; }
            // 只有连带的、起因没报出来（不该有）：留着
            if (follow != 0 and (follow < self.errors or self.has_broken())) {
                var n: usize = 0;
                for d in self.diags.items {
                    if (self.follows(&d)) continue;
                    self.diags.items[n] = d;
                    n += 1;
                }
                self.diags.items = self.diags.items[0..n];
                self.errors -= follow;
            }
        }
        var kept: RawList(Diag) = .{};
        var seen: HashMap([]const u8, Repeated) = .{}; // 一处写错、泛型的每个实例都报一遍的：只留第一条，注明还有几个
        defer seen.deinit(self.a);
        var told: Set(u64) = .{};
        defer told.deinit(self.a);
        var checked: RawList(Span) = .{};
        defer checked.deinit(self.a);
        for *d in self.diags.items { // 先看一遍：说清了的那句不一定报在头里（实例的体先查，它调的检查后查）
            if (d.severity != .error_ or d.code != "S029") continue;
            if (self.user_note(d)) |n| told.put(self.a, n.span.unit as u64 << 32 | n.span.begin as u64);
        }
        for d in self.diags.items {
            var x = d;
            if (!self.heeds(&x)) continue;
            if (x.severity == .error_ and d.severity != .error_) self.errors += 1;
            const blamed = d.severity == .error_ and self.blame_user(&x);
            if (blamed) { // 库已经用一句话说清了哪里用错（#compile_error）：同一处连带的不再念
                const at = x.span.unit as u64 << 32 | x.span.begin as u64;
                if (x.code == "S029") checked.push(self.a, x.span) else if (told.contains(at)) continue;
            }
            // 实参里面库说过哪里不对了：整个实参因此算不成编译期的值，不再跟一条
            if (d.code == "S019" and checked.items.any(|s| => within(s, x.span))) continue;
            if (d.notes.items.len != 0 or d.severity == .error_) {
                // 错误只看位置和编号：各个实例的说法里带着自己的类型名（'Sliding(i32, 1).thumb' 和 '…(f32, 1).thumb'）。
                // 指回用的人那一处的（blame_user）照说法分：同一行上可能不止一件事
                const said = if (d.severity == .error_ and !blamed) "" else d.message;
                const key = fmt.alloc_print(self.a, $"{x.span.unit}:{x.span.begin}:{x.span.end}:{d.code}:{said}");
                if (seen.get_ptr(key)) |r| {
                    r.more += 1;
                    continue;
                }
                seen.put(self.a, key, .{ .first = kept.items.len, .more = 0 });
            }
            kept.push(self.a, x);
        }
        for e in seen {
            const d = &kept.items[e.value.first];
            if (e.value.more == 0 or d.notes.items.len == 0) continue; // 没有“在这里实例化”的：重复的去掉就行
            d.notes.push(self.a, .{
                .span = d.span,
                .message = fmt.alloc_print(self.a, $"the same in {e.value.more} more instances")
            });
        }
        self.diags = kept;
        self.order_diags();
    }

    /// 一个文件里从上到下（同一处的照报的先后，都是警告的按代号）：先查哪个函数是查的人的事，改过一处接着查的（update.bsl）和从头查的也一样
    pub fn order_diags(self: *World) void {
        self.diags.items.sort_stable(self.a, |x, y| => {
            if (x.span.unit != y.span.unit) return x.span.unit < y.span.unit;
            if (x.span.begin != y.span.begin) return x.span.begin < y.span.begin;
            return x.severity == .warning and y.severity == .warning and x.code.compare(y.code) < 0;
        });
    }

    fn within(x: Span, all: Span) bool { return x.unit == all.unit and x.begin >= all.begin and x.end <= all.end; }

    // 别的包（std、库）的泛型实例里报的错，是用的人给的类型不合适（键没有 hash、交给它的没有 next()）：报在用的人写的那一处
    // （附注里第一个不在库里的“在这里实例化 / 调用”），库里的那句改成附注。返回挪没挪
    fn blame_user(self: *World, d: *Diag) bool {
        const n = self.user_note(d) ?? return false;
        const check = d.span;
        d.span = n.span;
        n.* = .{
            .span = check,
            .message = if (d.code == "S029") "the library checks it here" else "the library needs it here"
        };
        if (d.code == "S029") self.use_other(d);
        return true;
    }

    // 报在库里的：附注里用的人那一处
    fn user_note(self: *const World, d: *const Diag) ?*Note {
        if (!self.in_library(d.span.unit)) return null;
        for *n in d.notes.items {
            if (n.span.unit != no_unit and !self.in_library(n.span.unit) and n.message.starts_with("in ")) return n;
        }
        return null;
    }

    // 库的话以“use 某个方法”收尾的（HashMap.get gives a copy, …: use get_ptr）：调用的那一处带上换过去的改法。
    // 换过去给的是指针，后面怎么用要看写的人，只当猜测
    fn use_other(self: *World, d: *Diag) void {
        const k = d.message.last_index_of(": use ") ?? return;
        const other = d.message[k + 6 ..];
        for c in other { if (!ascii.is_ident(c)) return; }
        const dot = d.message.index_of(".") ?? return;
        const end = d.message[dot..].index_of(" ") ?? return;
        const called = fmt.alloc_print(self.a, $"{d.message[dot .. dot + end]}(");
        const text = self.prog.units.items[d.span.unit].text[d.span.begin as usize .. d.span.end as usize];
        const at = d.span.begin + (text.last_index_of(called) ?? return) as u32 + 1;
        d.fixes.push(self.a, .{
            .title = fmt.alloc_print(self.a, $"call '{other}'"),
            .edits = mem.dupe(self.a, Edit, &.{Edit{
                .span = .{ .unit = d.span.unit, .begin = at, .end = at + called.len as u32 - 2 }, .text = other
            }}),
            .guess = true
        });
    }

    pub fn in_library(self: *const World, unit: u32) bool {
        return unit != no_unit and self.prog.in_library(unit);
    }

    /// 给人一条条念的（命令行、MCP）：同一个文件里说法、附注一模一样的只说第一条，附上后面还有哪几处——一个名字忘了 import、
    /// 用了十几处，就是一件事。编辑器每一处都要标，不用这个。a 用区
    pub fn said_once(self: *const World, @arena a: mem.Allocator) []Said {
        var out: RawList(Said) = .{};
        var first: HashMap([]const u8, usize) = .{};
        for *d in self.diags.items {
            var key = fmt.alloc_print(a, $"{d.span.unit}:{d.severity as u8}:{d.code}:{d.message}");
            // 附注指着别处的是另一件事
            for n in d.notes.items { key = fmt.alloc_print(a, $"{key}\n{n.span.unit}:{n.span.begin}:{n.message}"); }
            if (d.span.unit != no_unit) {
                if (first.get(key)) |i| {
                    out.items[i].more.push(a, d.span);
                    continue;
                }
            }
            first.put(a, key, out.items.len);
            out.push(a, .{ .diag = d });
        }
        return out.items;
    }

    // 试着做一件事前记下诊断的位置，不行时退回去
    pub const Mark = struct {
        diags: usize, errors: u32, escapes: usize, handed: usize, leaks: usize, given: usize, spills: usize,
        failed: usize
    };

    // LSP 的分析被取消了（Options.cancel）、补全要的已经探到了：结果不全，不能用
    pub fn cancelled(self: *const World) bool {
        if (self.opts.probe) |x| { if (x.stop_at_hit and x.hit) return true; }
        const p = self.opts.cancel ?? return false;
        return #atomic_load(p, .acquire);
    }

    // 猜的预算用完了
    pub fn out_of_guesses(self: *const World) bool {
        return (self.guesses_left ?? return false) == 0;
    }

    pub fn mark(self: *const World) Mark {
        return .{
            .diags = self.diags.items.len, .errors = self.errors, .escapes = self.escapes.items.len,
            .handed = self.handed.items.len, .leaks = self.leaks.items.len, .given = self.given.items.len,
            .spills = self.spills.items.len, .failed = self.failed.items.len
        };
    }

    /// 退回到 m：之后报的都不要了，只有声明自己的（keep_from）留着。
    /// 这中间顺路查过体的函数（编译期调到的）不归这次试查管，错倒掉了就当没查过，真用到时再查一遍——
    /// 不然它记着“有错”、谁也没听说，写错的程序一声不吭（2027-01-02：if (comptime f(T)) |x| 里的 f）
    pub fn rewind(self: *World, m: Mark) void {
        const since = self.diags.items[#min(m.diags, self.diags.items.len)..];
        var failed = #min(m.failed, self.failed.items.len);
        for x in self.failed.items[failed..] {
            const told = since.any(|d| => d.firm and x.from <= d.serial and d.serial < x.to);
            if (told) { self.failed.items[failed] = x; failed += 1; } else x.func.forget_body();
        }
        self.failed.truncate(failed);
        var n = m.diags;
        var errors = m.errors;
        for i in [m.diags..self.diags.items.len) {
            const d = self.diags.items[i];
            if (!d.firm) continue;
            self.diags.items[n] = d;
            n += 1;
            if (d.severity == .error_) errors += 1;
        }
        self.diags.items = self.diags.items[0..n];
        self.last = null;
        self.errors = errors;
        // 查完才报的也倒回去：试查的、走不到的代码里记下的不算（lent.settle 会去查它调的函数，拿着这一支不会有的类型）
        self.escapes.truncate(#min(m.escapes, self.escapes.items.len));
        self.handed.truncate(#min(m.handed, self.handed.items.len));
        self.leaks.truncate(#min(m.leaks, self.leaks.items.len));
        self.given.truncate(#min(m.given, self.given.items.len));
        self.spills.truncate(#min(m.spills, self.spills.items.len));
    }

    /// 一个声明（常量、类型的字段、默认值）算完了，from 是开始算以前有几条：它报的只报这一次，以后记住的是结果。
    /// 头一次碰巧在试查里算（推一个 lambda 的结果类型）的，试查退回去时要留着——以前错跟着丢了，写错的程序一声不吭地编过去
    /// （2026-12-31 写界面库的示范程序时撞到）。泛型实例里的不算：试查可能拿猜的类型造它
    pub fn keep_from(self: *World, from: usize) void {
        for *d in self.diags.items[#min(from, self.diags.items.len)..] { d.firm = true; }
    }

    // first 以后重复的（同一个编号、位置、说法）只留第一条（反射循环 每遍都报的同一个错）
    pub fn dedupe(self: *World, first: usize) void {
        var kept: usize = first;
        var i: usize = first;
        while (i < self.diags.items.len) : (i += 1) {
            const d = self.diags.items[i];
            var dup = false;
            for k in self.diags.items[first..kept] {
                if (k.severity == d.severity
                        and k.code == d.code
                        and k.span.unit == d.span.unit
                        and k.span.begin == d.span.begin
                        and k.span.end == d.span.end
                        and k.message == d.message) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                if (d.severity == .error_) self.errors -= 1;
                continue;
            }
            self.diags.items[kept] = d;
            kept += 1;
        }
        self.diags.items = self.diags.items[0..kept];
        self.last = null; // 去掉了几条：刚报的那条不一定还在原处
    }

    // first 以后报在 within 里的去掉（#compile_error 以后这个函数里连带的错不报，同 Zig），别处的留着；null 是全去掉
    pub fn drop_since(self: *World, first: usize, within0: ?Span) void {
        var kept: usize = first;
        for d in self.diags.items[first..] {
            const inside = if (within0) |w| d.span.unit == w.unit and d.span.begin >= w.begin and d.span.end <= w.end
                else true;
            if (inside) {
                if (d.severity == .error_) self.errors -= 1;
                continue;
            }
            self.diags.items[kept] = d;
            kept += 1;
        }
        self.diags.items = self.diags.items[0..kept];
        self.last = null; // 去掉了几条：刚报的那条不一定还在原处
    }

    // 这条警告在不在哪个 @allow 管的范围里
    pub fn allowed(self: *const World, code: []const u8, span: Span) bool {
        const k = warning_kind(code) ?? return false;
        if (span.unit == no_unit) return false;
        for x in self.allows[span.unit].items {
            if ((x.kinds >> (k as u5)) & 1 != 0 and x.begin <= span.begin and span.begin < x.end) return true;
        }
        return false;
    }
};
