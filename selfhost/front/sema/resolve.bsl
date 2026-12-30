//*
声明的解析：名字的查找（build.md 第 1 节）、类型表达式、每个声明解析成什么——
类型（字段、枚举成员、联合变体、类型里的声明、方法和运算符的签名）、函数的签名、全局变量写了的类型、import 的别名指到的声明；
泛型类型的实例。

- 解析时“在哪”是显式传的 `Ctx`（哪个模块、哪个类型里、泛型实例的绑定、接口签名的 Self）；
- 类型的成员、方法、实例的绑定、套在谁里面跟着类型走（types.bsl 的 `Named`）；
- 编译期的值是 hir.bsl 的 `Value`。

类型里要编译期求值的（数组和 #Vector 的长度、#Int 的位数、泛型的值实参、类型函数、#TypeOf、编译期 if 选类型）：函数体里
照局部的写法查，函数体以外照全局常量的初值查（body.bsl 的 check_outside / type_outside）。
*//

import std.core.mem;
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList};
import std.core.text.{Nearest, ascii};
import basalt.syntax.ast;
import basalt.syntax.lexer.{find_word};
import .hir;
import .types;
import .from_zig;
import .spelling;
import .reflect;
import ..load;
import .code_index;
import basalt.platform.target as platform;
import basalt.platform.cpu_features.{cpu_feature_known, llvm_feature};

// 解析时在哪
pub const Ctx = struct {
    c: *Checker, // 名字在哪个模块里查、诊断的位置在哪个文件
    owner: ?*Type = null, // 在哪个类型里：直接写的名字也查它的成员（套在类型里的一层层往外），Self 是它
    env: ?*hir.Env = null, // 泛型实例的绑定
    self_t: ?*Type = null, // 接口的签名、默认实现里的 Self：具体的类型
    iface: ?*types.InterfaceInfo = null, // 接口的签名里：关联类型查 self_t 里同名的
    bounds: []const hir.Bound = &.{}, // 泛型实例的 where 约束
    scope: ?*Body = null, // 函数体里：类型里的长度能写局部常量

    // 具名类型里面（它的字段、方法的签名、成员）：在它声明的模块里、带着它的绑定
    pub fn in_type(w: *World, t: *Type) Ctx {
        const nd = t.named().!;
        return .{ .c = &w.mods[nd.unit], .owner = t, .env = nd.env };
    }

    fn tt(self: Ctx) *TypeTable {
        return self.c.w.types;
    }

    @arena
    pub fn al(self: Ctx) mem.Allocator {
        return self.c.al();
    }

    fn error_t(self: Ctx) *Type {
        return self.c.w.types.error_t;
    }

    fn name(self: Ctx, t: *const Type) []u8 {
        return types.type_name(self.c.al(), t);
    }

    fn text(self: Ctx, s: ast.Span) []const u8 {
        const t = self.c.src().text;
        if (s.begin > s.end or s.end > t.len) return ""; // 位置不在这个文件里（别的模块的声明配错了检查器）：给空的，不读界外
        return t[s.begin..s.end];
    }
};

// 报错：位置在 x 的模块里
fn report(x: Ctx, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    x.c.err(code, x.c.at(span), fmt.alloc_print(x.al(), s));
}

fn is_error(t: *const Type) bool {
    return t.data == .error_;
}

// ---------------------------------------------------------------- 名字的查找（build.md 第 1 节）

pub fn hide_symbol(c: *Checker, name: []const u8) ?*Symbol {
    const i = c.syms.get(name) ?? return null;
    return &c.symbols.items[i];
}

// 这个文件的声明和 import → 同文件夹别的文件 pub 的 → 各层 index.bsl 的 auto import（近的先）→ import x.* 带进来的。
// 别名跟着走到真正的声明；指不到的别名给它自己（报过了，用的地方不再连着报）
pub fn lookup(c: *Checker, name: []const u8, at: Span) ?*Symbol {
    if (hide_symbol(c, name)) |s| {
        s.used = true;
        if (s.kind != .alias) {
            if (test_only(s) and !in_test_code(c, at) and !c.test_misuse.contains(at.begin)) {
                c.test_misuse.put(c.al(), at.begin);
                c.err(
                    "S034", at,
                    fmt.alloc_print(
                        c.al(),
                        $"'{name}' is test-only (a 'test' declaration): only tests and other 'test' declarations can use it, a normal build doesn't have it"
                    )
                );
            }
            return s;
        }
        resolve(c, s);
        if (s.target != null) code_index.note_alias(c, at, s);
        return s.target ?? s;
    }
    const u = c.src();
    if (pick_exported(c, u.siblings.items, name, at, "declare")) |s| return s;
    for idx in u.index_chain.items {
        if (auto_symbol(&c.w.mods[idx], name)) |s| return s;
    }
    if (c.globs.items.len == 0) return null;
    var units = List(u32).init(c.al());
    defer units.deinit();
    for g in c.globs.items { units.push(g.unit); }
    const s = pick_exported(c, units.items, name, at, "export") ?? return null;
    for *g in c.globs.items {
        if (g.unit == no_unit) continue;
        if (export_symbol(&c.w.mods[g.unit], name, at, true, "")) |e| {
            if (e == s) g.used = true;
        }
    }
    return s;
}

// 几个模块里找导出的 name：都有、又不是同一个声明时报歧义（只报一次；index.bsl 转出兄弟文件的声明和那个声明算一个）
// test fn / test const / test var（只能在本文件里用：不能 pub）
fn test_only(s: *const Symbol) bool {
    const d = s.decl ?? return false;
    return switch (d.data) {
        .var_decl => |v| v.is_test,
        .fn_decl => |f| f.is_test,
        else => false,
    };
}

// 这个位置在测试代码里：测试块、test 声明（连同它的方法、初值）
pub fn in_test_code(c: *const Checker, at: Span) bool {
    if (at.unit != c.unit) return true; // 别处的位置（展开的代码）不在这里管
    for t in c.test_spans.items {
        if (at.begin >= t.begin and at.end <= t.end) return true;
    }
    return false;
}

fn pick_exported(c: *Checker, units: []const u32, name: []const u8, at: Span, verb: []const u8) ?*Symbol {
    var hit: ?*Symbol = null;
    var hit_unit: u32 = no_unit;
    for u in units {
        if (u == no_unit) continue;
        const s = export_symbol(&c.w.mods[u], name, at, true, "") ?? continue;
        if (hit) |h| {
            if (h == s) continue;
            if (!c.ambiguous.put(c.al(), name)) {
                const first = display_of(c.w, hit_unit);
                const second = display_of(c.w, u);
                const stem = io.path.stem(second);
                c.err(
                    "S003", at,
                    fmt.alloc_print(
                        c.al(),
                        $"'{name}' is ambiguous: both {first} and {second} {verb} it; import the one you mean (e.g. 'import .{stem}.{{{name}}};')"
                    )
                );
            }
            return h;
        }
        hit = s;
        hit_unit = u;
    }
    return hit;
}

fn display_of(w: *World, unit: u32) []const u8 {
    const u = &w.prog.units.items[unit];
    return if (u.path.len != 0) u.path else u.prefix;
}

// 模块路径的最后一段：import 以后叫的名字
fn name_of(prefix: []const u8) []const u8 {
    return prefix[if (prefix.last_index_of(".")) |i| i + 1 else 0..];
}

// 返回类型写着 type 的函数（NumberField(T)）：当类型用时差的是括号里的参数
fn makes_type(decl: ?*const ast.Node) bool {
    const d = if (decl) |x| (if (x.data is .fn_decl f) f else return false) else return false;
    return is_type_kw(d.ret);
}

// m 是文件夹的 index.bsl、要的 name 它没导出，可是文件夹里正有这个文件 / 子文件夹（别的包只看得见 index.bsl 导出的）：说它在、
// 没导出；包最上面的 index.bsl 把它转出了的话，说从哪 import（std.core.collections.slice → std.core.slice）。
// name 是 index：文件夹的 index.bsl 就是文件夹自己
fn unexported_module(m: *Checker, name: []const u8) ?Unexported {
    const a = m.al();
    const me = m.src();
    if (!me.is_index) return null;
    if (name == "index")
        return .{
            .how = fmt.alloc_print(a, $"a folder's index.bsl is the folder itself, import '{me.prefix}'"),
            .path = me.prefix
        };
    const dir = io.path.parent(me.path);
    const here = m.w.prog.list_dir(dir);
    const file = fmt.alloc_print(a, $"{name}.bsl");
    const is_file = here.files.items.contains(file);
    if (!is_file and !here.dirs.items.contains(name)) return null;
    const what = if (is_file) fmt.alloc_print(a, $"the file '{file}'") else fmt.alloc_print(a, $"the folder '{name}'");
    const path = if (is_file) io.path.join(a, dir, file) else io.path.join(a, io.path.join(a, dir, name), "index.bsl");
    // 包最上面的 index.bsl：同一个包里前缀最短的那个
    var top: u32 = no_unit;
    for *u, i in m.w.prog.units.items, [0..) {
        if (!u.is_index or u.package != me.package) continue;
        if (top == no_unit or u.prefix.len < m.w.prog.units.items[top].prefix.len) top = i as u32;
    }
    var via: []const u8 = "";
    if (top != no_unit) {
        const u = &m.w.prog.units.items[top];
        for e in u.imports.items {
            const imp = e.decl;
            if (!imp.is_pub or imp.glob or imp.items.len != 0 or imp.path.len == 0) continue;
            if (e.target.unit == no_unit or e.target.member.len != 0) continue;
            if (m.w.prog.units.items[e.target.unit].path != path) continue;
            via = fmt.alloc_print(a, $"{u.prefix}.{if (imp.alias.len != 0) imp.alias else imp.path[^1]}");
        }
    }
    // index.bsl 写了 pub import .thread.*：文件里的名字就在文件夹自己身上
    for e in me.imports.items {
        if (!e.decl.is_pub or !e.decl.glob or e.target.unit == no_unit) continue;
        if (m.w.prog.units.items[e.target.unit].path != path) continue;
        return .{ .how = fmt.alloc_print(
            a,
            $"the names in {what} belong to '{me.prefix}' itself: 'import {me.prefix};', then '{name_of(me.prefix)}.…'"
        ), .path = me.prefix };
    }
    // index.bsl 写了 pub import .list.{List, RawList}：文件本身看不见，名字都在文件夹身上
    for e in me.imports.items {
        if (!e.decl.is_pub or e.decl.items.len == 0 or e.target.unit == no_unit) continue;
        if (m.w.prog.units.items[e.target.unit].path != path) continue;
        var names: []const u8 = "";
        for x in e.decl.items { names = if (names.len == 0) x.name else fmt.alloc_print(a, $"{names}, {x.name}"); }
        return .{ .how = fmt.alloc_print(
            a, $"what {what} has for others is given out by the folder: 'import {me.prefix}.{{{names}}};'"
        ) };
    }
    // 文件夹自己没有 index.bsl、也没转出，它里面的文件写了 pub import .event.group.{Group, …}：名字在上面这一层
    if (!is_file) if (given_out(m, me, io.path.join(a, dir, name))) |names| return .{ .how = fmt.alloc_print(
        a, $"what {what} has for others is given out by '{me.prefix}': 'import {me.prefix}.{{{names}}};'"
    ) };
    if (via.len != 0)
        return .{ .how = fmt.alloc_print(
            a, $"{what} is there, but other packages only see what index.bsl exports; import '{via}'"
        ), .path = via };
    return .{ .how = fmt.alloc_print(
        a, $"{what} is there, but its index.bsl doesn't export it (other packages only see what index.bsl exports)"
    ) };
}

// me（index.bsl）从 folder 底下的文件里转出的名字，逗号隔开（多了只列前十个）；一个都没有是 null
fn given_out(m: *Checker, me: *const load.Unit, folder: []const u8) ?[]const u8 {
    const a = m.al();
    var names: RawList([]const u8) = .{};
    for e in me.imports.items {
        if (!e.decl.is_pub or e.decl.items.len == 0 or e.target.unit == no_unit) continue;
        const path = m.w.prog.units.items[e.target.unit].path;
        if (path.len <= folder.len or !path.starts_with(folder) or path[folder.len] != '/') continue;
        for x in e.decl.items { names.push(a, x.name); }
    }
    if (names.items.len == 0) return null;
    const most = 10;
    const all = names.items[0..#min(names.items.len, most)].join(a, ", ");
    return if (names.items.len > most) fmt.alloc_print(a, $"{all}, …") else all;
}

// 文件在、可是够不着：怎么说；path：该 import 哪个（空的是没有）
const Unexported = struct { how: []const u8, path: []const u8 = "" };

// m 在标准库里，name 是 std 底下另一个包（std.core 没有 heap，有 std.heap）
fn std_package(m: *Checker, name: []const u8) ?[]const u8 {
    const me = m.src();
    if (!me.prefix.starts_with("std.")) return null;
    var root = io.path.parent(me.path);
    for _ in [0 .. me.prefix.count(".") - (if (me.is_index) 0 else 1)) { root = io.path.parent(root); }
    const here = m.w.prog.list_dir(root);
    if (!here.dirs.items.contains(name) and !here.files.items.contains(fmt.alloc_print(m.al(), $"{name}.bsl")))
        return null;
    return fmt.alloc_print(m.al(), $"std.{name}");
}

// m 是 index.bsl：它的文件夹里名字和 name 最像的文件（不带 .bsl）/ 子文件夹
fn near_file(m: *Checker, name: []const u8) ?[]const u8 {
    const me = m.src();
    if (!me.is_index) return null;
    const here = m.w.prog.list_dir(io.path.parent(me.path));
    var near = Nearest.to(name);
    for f in here.files.items { if (f.ends_with(".bsl") and f != "index.bsl") near.offer(f[0 .. f.len - 4]); }
    for d in here.dirs.items { near.offer(d); }
    return near.found();
}

// at 后面的括号里第一个实参像是一个 Io（io、io_、self.io、rt……，后面还有别的实参）：它怎么写的
fn io_given(m: *Checker, at: Span) ?[]const u8 {
    const text = m.w.prog.units.items[at.unit].text;
    const rest = (text[at.end as usize ..].strip_prefix("(")) ?? return null;
    var n: usize = 0;
    while (n < rest.len and (ascii.is_ident(rest[n]) or rest[n] == '.')) n += 1;
    if (n == 0 or !rest[n..].starts_with(",")) return null;
    const own = rest[0..n];
    const last = if (own.last_index_of(".")) |k| own[k + 1 ..] else own;
    return if (last in .{ "io", "io_", "_io", "rt", "sys", "dev", "the_io", "ioh" }) own else null;
}

// 要的是某个类型上的方法：说在哪，写得出来的带改法——名字一样的是确定的，换了名字的（open_dir → read_dir）是猜的
fn elsewhere(m: *Checker, at: Span, lead: []const u8, x: *const spelling.Placed) void {
    m.err("S012", at, fmt.alloc_print(m.al(), $"{lead}: {x.how}"));
    if (x.write.len == 0) return;
    var whole = spelling.with_path(&m.w.mods[at.unit], at) ?? return;
    if (x.write.strip_prefix("io.blocking().")) |method| if (io_given(m, at)) |own| {
        // io.make_dirs(dev, path)：Io 已经给在第一个实参里了，方法就在它上面调
        const text = m.w.prog.units.items[at.unit].text;
        whole.end = at.end + 1 + own.len as u32;
        while (text[whole.end as usize] in .{ ' ', ',' }) whole.end += 1;
        const new = fmt.alloc_print(m.al(), $"{own}.{method}(");
        return m.guess(fmt.alloc_print(m.al(), $"write '{new}…)'"), whole, new);
    }
    const title = fmt.alloc_print(m.al(), $"write '{x.write}'");
    if (x.same) m.fix(title, whole, x.write) else m.guess(title, whole, x.write);
}

// at 是 import x.{a, b} 花括号里的一项：连着逗号删掉的那一段，只有它一项时是整条 import；不是的给 null
fn in_braces(m: *Checker, at: Span) ?Span {
    const text = m.w.prog.units.items[at.unit].text;
    var from = at.begin as usize;
    var to = at.end as usize;
    while (from > 0 and text[from - 1] == ' ') from -= 1;
    while (to < text.len and text[to] == ' ') to += 1;
    if (from == 0 or to >= text.len or !(text[from - 1] in .{ '{', ',' }) or !(text[to] in .{ '}', ',' })) return null;
    if (text[to] == ',') { // 后面还有：删到下一项的开头
        to += 1;
        while (to < text.len and text[to] == ' ') to += 1;
        return .{ .unit = at.unit, .begin = at.begin, .end = to as u32 };
    }
    if (text[from - 1] == ',') return .{ .unit = at.unit, .begin = (from - 1) as u32, .end = at.end };
    const line = (text[0..from].last_index_of("import ")) ?? return null;
    const end = text[to..].index_of("\n") ?? return null;
    return .{ .unit = at.unit, .begin = line as u32, .end = (to + end + 1) as u32 };
}

// 别的模块要 m 的 name，没有：说它在哪、这里叫什么，拿得准的给改法。
// 从最准的说起：专门登记过的、文件夹里真有的，再到内建和别处同名的，最后才是长得像的
fn no_export(m: *Checker, mod: []const u8, name: []const u8, at: Span) void {
    const a = m.al();
    const prefix = m.src().prefix;
    const lead = fmt.alloc_print(a, $"module '{mod}' has no '{name}'");
    const word: Span = .{ .unit = at.unit, .begin = at.end - (name.len as u32), .end = at.end };
    const say = |how: []const u8| => m.err("S012", at, fmt.alloc_print(a, $"{lead}: {how}"));
    const change = |to: []const u8| => m.fix(fmt.alloc_print(a, $"change to '{to}'"), word, to);

    if (m.src().is_c) if (load.c_missing(a, m.src().text, name)) |how| return say(how); // 没翻的、在别的头文件里的
    const whole_path = at.end - at.begin == (mod.len + 1 + name.len) as u32; // import 里的一整条
    if (whole_path and prefix.starts_with("std.")) if (spelling.std_module_path(name)) |own| // import std.core.fmt.hex：在 std.core.hex
        if (own != fmt.alloc_print(a, $"{prefix}.{name}") and unexported_module(m, name) == null) {
            say(fmt.alloc_print(a, $"it's 'import {own}'"));
            return m.fix(fmt.alloc_print(a, $"import '{own}'"), at, own);
        };
    if (whole_path and prefix.starts_with("std") and spelling.no_such_std(name).len != 0)
        return say(spelling.no_such_std(name));
    if (from_zig.outer_call(m, at, name)) |x| { say(x.how); return x.offer(m); } // io.getStdOut().writer()、heap.GeneralPurposeAllocator(.{}){}
    if (spelling.module_way(prefix, name)) |way| {
        say(way.how);
        if (way.path.len != 0) spelling.move_fix(m, at, name, way.path);
        if (way.to.len == 0) return;
        // 换成的是个调用（mem.page_allocator → c_allocator()），本来就带着括号的不再添一对
        const next = m.span_text(.{ .unit = at.unit, .begin = at.end, .end = at.end + 1 });
        if (way.called and next != "(") return;
        return change(if (next == "(") way.to.strip_suffix("()") ?? way.to else way.to);
    }
    if (unexported_module(m, name)) |x| {
        say(x.how);
        if (x.path.len != 0 and whole_path) m.fix(fmt.alloc_print(a, $"import '{x.path}'"), at, x.path);
        return;
    }
    if (spelling.method_of_export(m, name, true)) |x| return elsewhere(m, at, lead, &x); // fs.mkdir：Io 的 make_dir
    if (spelling.limit_elsewhere(name, .module)) |how| return say(how); // math.maxInt(u8)
    if (spelling.go_limit(a, name)) |own| {
        say(fmt.alloc_print(a, $"it's '{own}' (import std.core.num)"));
        const whole = spelling.with_module(m, at, name) ?? return;
        return m.fix(fmt.alloc_print(a, $"write '{own}'"), whole, own);
    }

    if (m.w.types.builtin(name) != null) if (spelling.registered_name(m, name)) |own| { // ORM 的 col.bool()：这里叫 boolean
        say(fmt.alloc_print(a, $"it's '{own}' here"));
        return change(own);
    };
    if (m.w.types.builtin(name) != null) { // import std.core.math.{d64}、math.f32
        say(fmt.alloc_print(
            a, $"'{name}' is a type of the language, there everywhere: write '{name}', with nothing to import"
        ));
        if (in_braces(m, at)) |x| return m.fix("take it out of the import", x, "");
        const whole = spelling.with_module(m, at, name) ?? return;
        return m.fix(fmt.alloc_print(a, $"write '{name}'"), whole, name);
    }

    if (!mod.contains("{")) if (std_package(m, name)) |own| { // import std.core.heap、std.core.mem.heap：它在 std 底下
        say(fmt.alloc_print(a, $"it's 'import {own}'"));
        if (whole_path) m.fix(fmt.alloc_print(a, $"import '{own}'"), at, own);
        return;
    }
    const like = spelling.of_export(m, name, false);
    if (mod.ends_with("ascii") and like.len == 0) if (spelling.ascii_name(name)) |own| { // ascii.isWhitespace
        say(fmt.alloc_print(a, $"it's '{own}' here"));
        return change(own);
    };
    // math.max(a, b)、math.sqrt(x)、math.Sqrt(x)：别的语言里在库里、这里是内建；一模一样的（math.atan2）比模块里长得像的（atanh）准
    if (builtin_loosely(name)) |x|
        if (like.len == 0 or ascii.is_upper(name[0]) or x.name == name and spelling.exported_as(m, name) == null) {
            say(fmt.alloc_print(a, $"it's the builtin '#{x.name}(…)'"));
            const whole = spelling.with_module(m, at, name) ?? return;
            const write = fmt.alloc_print(a, $"#{x.name}");
            return m.fix(fmt.alloc_print(a, $"write '{write}'"), whole, write);
        };
    if (beside(m, name)) |other| {
        const path = m.w.mods[other].src().prefix;
        const c = &m.w.mods[at.unit]; // 写它的那个文件
        // 自己也在这个文件夹里：pub 的名字不用 import、不带模块名
        if (other == at.unit or c.src().siblings.items.contains(other)) if (spelling.with_module(c, at, name)) |whole| {
            say(fmt.alloc_print(
                a, $"it's in '{path}', and the files of one folder see each other's pub names: just '{name}'"
            ));
            return m.fix(fmt.alloc_print(a, $"write '{name}'"), whole, name);
        };
        // 别的包里的：旁边那个文件自己不一定往外给，说转出了它的外面那层（tasks.Channel 是 std.thread 的）
        if (spelling.in_outer(m, name)) |x| {
            say(x.how);
            return spelling.move_fix(m, at, name, x.path);
        }
        if (c.src().package == m.src().package)
            return say(fmt.alloc_print(a, $"it's in '{path}', the file next to it: 'import {path}.{{{name}}};'"));
    }
    // 标准库里：底下的模块里一字不差的，比别的包里同名的、长得像的准（thread.Mutex 是 sync 的，不是 io 的）；
    // 外面一层转出了的说外面那个（io.fs.Watcher 是 io.Watcher）
    if (prefix.starts_with("std")) if (spelling.in_submodule(m, name, at.unit)) |inner| {
        const x = spelling.in_outer(m, name) ?? inner;
        say(x.how);
        return spelling.move_fix(m, at, name, x.path);
    };
    // mem.List：说有名的那个（collections 的），不说别的包里碰巧同名的（std.markdown）
    // 模块自己登记过这个叫法的（io.Channel 是 io.Queue，不是给线程用的那个 std.thread.Channel）往下走，说登记的那个
    const known = spelling.exported_as(m, name) != null;
    if (!known and prefix.starts_with("std")) if (spelling.in_std(m, name)) |x| {
        say(x.how);
        return spelling.move_fix(m, at, name, x.path);
    };
    if (!known) if (m.w.prog.sole_exporter(at.unit, m.src().package, name)) |other| { // ui.view.{Harness}：依赖的别的包里有，正好一处
        say(fmt.alloc_print(a, $"it's in '{other}': 'import {other}.{{{name}}};'"));
        if (whole_path)
            return m.fix(fmt.alloc_print(a, $"import it from '{other}'"), at, fmt.alloc_print(a, $"{other}.{name}"));
        const own = in_braces(m, at) ?? return; // 花括号里的一项：挪成单独一条
        const text = m.w.prog.units.items[at.unit].text;
        const line = text[0 .. at.begin as usize].last_index_of("import ") ?? return;
        const add = fmt.alloc_print(a, $"import {other}.{{{name}}};\n");
        return m.w.fix(fmt.alloc_print(a, $"import it from '{other}'"), &.{
            .{ .span = own, .text = "" },
            .{ .span = .{ .unit = at.unit, .begin = line as u32, .end = line as u32 }, .text = add }
        });
    };
    if (spelling.method_of_export(m, name, false)) |x| return elsewhere(m, at, lead, &x); // time.parse：DateTime.parse
    if (like.len == 0) {
        if (prefix.starts_with("std")) if (spelling.type_from_std(name)) |other| { // import std.core.collections.{HashSet}
            say(other.how);
            if (other.own.len != 0 and hide_symbol(m, other.own) != null) change(other.own);
            return;
        };
        if (spelling.in_submodule(m, name, at.unit)) |x| { // thread.Mutex 在 std.thread.sync 里
            say(x.how);
            return spelling.move_fix(m, at, name, x.path);
        }
        // 导出的名字里没有像的，文件夹里有名字差不多的文件 / 子文件夹（lst 对 list.bsl）：说它，连同它为什么够不着
        if (near_file(m, name)) |x| {
            const how = if (unexported_module(m, x)) |u| u.how else "";
            return m.err("S012", at, fmt.alloc_print(a, $"{lead}; did you mean '{x}'? {how}").trim_end());
        }
    }
    // import x.{Session, session}：最像的那个已经在花括号里了，换过去就重了
    if (like.len != 0) if (in_braces(m, at)) |own| {
        const text = m.w.prog.units.items[at.unit].text;
        const from = text[0 .. at.begin as usize].last_index_of("{") ?? 0;
        const to = at.begin as usize + (text[at.begin as usize ..].index_of("}") ?? 0);
        if (find_word(text[from..to], like, 0) != null) {
            m.err("S012", at, fmt.alloc_print(a, $"{lead} (it has '{like}', which is imported here already)"));
            return m.guess("take it out of the import", own, "");
        }
    };
    spelling.report(m, "S012", at, lead, name, like);
}

// 同一个文件夹的另一个文件里 pub 着的（import .exprs.{coerce}，它在 coerce.bsl 里）：是哪个文件；没有是 null
fn beside(m: *Checker, name: []const u8) ?u32 {
    if (m.src().is_index) return null; // 文件夹自己的：没转出的由 unexported_module、in_submodule 说
    for i in m.src().siblings.items {
        if (i == no_unit) continue;
        const other = &m.w.mods[i];
        const s = exports(other, name) ?? continue;
        if (s.kind == .alias or s.kind == .module or s.kind == .builtin_module) continue;
        return i;
    }
    return null;
}

// m 里 import a.b.name; 写的整个路径（相对的、改了名的、只拿几个名字的不算）
fn import_of(m: *Checker, name: []const u8) ?[]const u8 {
    for d in m.src().module.decls {
        const x = if (d.data is .import_decl i) i else continue;
        if (x.items.len != 0 or x.glob or x.alias.len != 0 or x.path.len < 2 or x.path[^1] != name) continue;
        if (x.dots != 0) return null;
        var out: []const u8 = x.path[0];
        for p in x.path[1..] { out = fmt.alloc_print(m.al(), $"{out}.{p}"); }
        return out;
    }
    return null;
}

// 别的模块要 m 的 name：自己的声明和 import 里 pub 的（转出的跟着走到真正的声明），在 m 里解析；quiet 时不报错（只是看看有没有）
fn export_symbol(m: *Checker, name: []const u8, at: Span, quiet: bool, shown: []const u8) ?*Symbol {
    const mod = if (shown.len != 0) shown else m.src().prefix;
    const s = hide_symbol(m, name);
    if (s == null) {
        if (glob_export(m, name, at)) |g| return g; // pub import .x.*：x 导出的也转出
        if (!quiet) no_export(m, mod, name, at);
        return null;
    }
    if (!s.is_pub) {
        if (!quiet) {
            const way = spelling.module_way(m.src().prefix, name); // heap.Arena：要的是 mem.Arena
            if (way == null and s.kind in .{ .alias, .module }) if (import_of(m, name)) |path| { // io.fmt：io 自己用着 fmt，不转出
                m.err("S017", at, fmt.alloc_print(
                    m.al(),
                    $"'{mod}' uses '{name}' itself but doesn't pass it on: import it here, 'import {path};', then '{name}.…'"
                ));
                return null;
            };
            m.err(
                "S017", at,
                fmt.alloc_print(
                    m.al(),
                    $"'{name}' is not pub in module '{mod}'{if (way != null) ": " else ""}{if (way) |x| x.how else ""}"
                )
            );
            m.note(s.span, "declared here");
            if (way) |x| if (x.path.len != 0) spelling.move_fix(m, at, name, x.path);
            if (way == null and at.unit < m.w.prog.units.items.len
                and m.w.prog.units.items[at.unit].package == m.src().package) spelling.pub_fix(m, name, s.span);
        }
        return null;
    }
    resolve(m, s);
    if (s.kind != .alias) return s;
    if (s.target != null) code_index.note_alias(m, at, s);
    return s.target;
}

/// m 导出 name 吗：只是看看（不解析、不报错），给“这个名字在哪个模块里”的提示用
pub fn exports(m: *Checker, name: []const u8) ?*Symbol {
    const s = hide_symbol(m, name) ?? return null;
    return if (s.is_pub) s else null;
}

/// m 导出的 name 是不是函数（泛型的也算）；不报错
pub fn exports_fn(m: *Checker, name: []const u8, at: Span) bool {
    const s = export_symbol(m, name, at, true, "") ?? return false;
    return s.kind == .fn_;
}

/// m 导出的函数 name（转出的跟着走到真正的声明）；没有、不是函数、是泛型的模板给 null。只是看看，不报错
pub fn exported_fn(m: *Checker, name: []const u8, at: Span) ?*hir.Function {
    const s = export_symbol(m, name, at, true, "") ?? return null;
    if (s.kind != .fn_ or s.generic) return null;
    if (s.owner != no_unit) resolve(&m.w.mods[s.owner], s);
    return s.func;
}

// pub import .x.*：x 导出的全部也由 m 转出（自己的声明和具名的 import 优先）；两个模块互相转出对方的 .* 时不绕圈
fn glob_export(m: *Checker, name: []const u8, at: Span) ?*Symbol {
    if (m.exporting_globs) return null;
    var units = List(u32).init(m.al());
    defer units.deinit();
    for g in m.globs.items {
        if (g.decl.is_pub) units.push(g.unit);
    }
    if (units.items.len == 0) return null;
    m.exporting_globs = true;
    defer m.exporting_globs = false;
    return pick_exported(m, units.items, name, at, "export");
}

/// 模块 unit 导出的名字在哪几个模块里：它自己，和它 pub import x.* 转出的（一层层下去，转圈的只走一遍）。补全、拼写建议列名字用
pub fn exporting(w: *World, unit: u32, out: *RawList(u32)) void {
    if (unit == no_unit or out.items.contains(unit)) return;
    out.push(w.a, unit);
    for g in w.mods[unit].globs.items { if (g.decl.is_pub) exporting(w, g.unit, out); }
}

// m（index.bsl）的 auto import
fn auto_symbol(m: *Checker, name: []const u8) ?*Symbol {
    const i = m.auto_syms.get(name) ?? return null;
    const s = &m.symbols.items[i];
    if (s.kind != .alias) return s;
    resolve(m, s);
    return s.target ?? s;
}

// 名字（或者模块的成员路径 app.shapes）是不是一个模块
// 函数体里这个名字是局部变量（自己的或者 lambda 外层的）
fn is_local(x: Ctx, name: []const u8) bool {
    const sb = x.scope ?? return false;
    return sb.find_local(name) != null or has_outer(sb, name);
}

pub fn module_named(x: Ctx, n: *ast.Node) ?*Symbol {
    switch (n.data) {
        .ident => |name| {
            if (is_local(x, name)) return null;
            const s = lookup(x.c, name, x.c.at(n.span)) ?? return null;
            if (s.kind != .module) return null;
            code_index.index_module_use(x.c, x.c.at(n.span), name, s); // 着色；跳到那个模块的文件
            return s;
        },
        .field => |f| {
            const m = module_named(x, f.base) ?? return null;
            const s = module_member(x, m, f.base, f.name, f.name_span, true) ?? return null;
            if (s.kind != .module) return null;
            code_index.index_module_use(x.c, x.c.at(f.name_span), f.name, s); // text.ascii 的 ascii：着色、跳到它的文件
            return s;
        },
        else => return null,
    }
}

// geo.name：模块 pub 的声明（转出的跟着走），在它自己的检查器里解析
pub fn module_member(x: Ctx, m: *Symbol, path: *ast.Node, name: []const u8, span: ast.Span, quiet: bool) ?*Symbol {
    if (m.unit == no_unit) return null; // 装模块时报过了
    return export_symbol(&x.c.w.mods[m.unit], name, x.c.at(span), quiet, x.text(path.span));
}

// 名字是不是 import builtin 绑的
pub fn is_builtin_module(x: Ctx, n: *ast.Node) bool {
    const name = switch (n.data) {
        .ident => |s| s,
        else => return false,
    };
    const s = lookup(x.c, name, x.c.at(n.span)) ?? return false;
    return s.kind == .builtin_module and s.module == "builtin";
}

fn builtin_type(x: Ctx, name: []const u8) ?*Type {
    if (name == "Src") return x.tt().src_t();
    if (name == "Os") return x.tt().os_t();
    if (name == "Mode") return x.tt().mode_t();
    if (name == "Sanitize") return x.tt().sanitize_t();
    return null;
}

/// import builtin 里的一样东西。悬停的说明、补全的候选、报错里列的名字都从这张表来（2026-12-23：原来三处各写一遍，
/// 报错里漏了 hot、counters、Sanitize，补全没有）。值在 exprs.bsl 的 builtin_member 里给，类型在 builtin_type 里给：加一样这三处一起改
pub const BuiltinMember = struct { name: []const u8, doc: []const u8, is_type: bool = false };

pub const builtin_members: []const BuiltinMember = &.{
    .{
        .name = "arch",
        .doc = "the CPU architecture the program is built for, as text: \"x86_64\", \"aarch64\", \"riscv64\", …"
    },
    .{
        .name = "libc",
        .doc = "the C library it links: \"ucrt\", \"glibc\", \"musl\", \"libSystem\", \"bionic\", \"wasi-libc\", or \"none\" (bare metal, GPU, --nocrt)"
    },
    .{ .name = "endian", .doc = "the target's byte order: \"little\" or \"big\"" },
    .{ .name = "os", .doc = "the operating system (or GPU / bare-metal target) the program is built for" },
    .{ .name = "mode", .doc = ".release with --release, else .debug" },
    .{ .name = "is_test", .doc = "true in a test build (basalt test)" },
    .{ .name = "sanitize", .doc = "the sanitizer built in (--sanitize=address / thread), else .none" },
    .{ .name = "profile", .doc = "true with --profile: the profiling zones and the Tracy client are built in" },
    .{ .name = "hot", .doc = "true in a hot-reload build (basalt run --hot)" },
    .{ .name = "counters", .doc = "true when LLVM's counters are built in (--coverage, --pgo-gen)" },
    .{ .name = "Src", .doc = "a place in the source, what #src() gives", .is_type = true },
    .{ .name = "Os", .doc = "the type of builtin.os", .is_type = true },
    .{ .name = "Mode", .doc = "the type of builtin.mode", .is_type = true },
    .{ .name = "Sanitize", .doc = "the type of builtin.sanitize", .is_type = true },
};

pub fn builtin_doc(name: []const u8) []const u8 {
    for m in builtin_members { if (m.name == name) return m.doc; }
    return "";
}

// 报错里列名字：值，或者（type_names）类型，逗号隔开
pub fn builtin_names(a: mem.Allocator, type_names: bool) []const u8 {
    var out: RawList(u8) = .{};
    for m in builtin_members {
        if (m.is_type != type_names) continue;
        if (out.items.len != 0) out.append_slice(a, ", ");
        out.append_slice(a, m.name);
    }
    return out.to_owned_slice(a);
}

// 泛型实例里绑的名字
pub fn bound(x: Ctx, name: []const u8) ?*hir.Value {
    const e = x.env ?? return null;
    return e.get_ptr(name);
}

// 直接写的名字是不是类型里的常量 / 变量 / 类型别名：查所在的类型（套在类型里的一层层往外）；
// 接口的签名里的关联类型查满足它的那个类型
pub fn member_here(x: Ctx, name: []const u8) ?*Symbol {
    var t = x.owner;
    while (t) |cur| {
        if (type_member(x.c.w, cur, name)) |m| return m;
        t = cur.named().!.outer;
    }
    const it = x.iface ?? return null;
    for a in it.assoc.items {
        if (a == name) {
            const st = x.self_t ?? return null;
            return if (st.named() != null) type_member(x.c.w, st, name) else null;
        }
    }
    return null;
}

// ---------------------------------------------------------------- 符号的解析（用到时、按需；模块里的都解析一遍在 resolve_decls）

// 这个模块的全部声明（三步的第二步：所有模块都收完名字以后）
pub fn resolve_decls(c: *Checker) void {
    for *s in c.symbols.items {
        // 类型构造器收名字时就是 done（模板用到才展开），resolve 不经过它：LSP 的声明在这里记（没在这个文件实例化的 Atomic(T) 声明处也有着色、悬停）
        if (s.kind == .ctor) code_index.index_symbol(c, s);
        resolve(c, s);
    }
    name_module_ops(c);
}

// 别的模块的符号在它自己的检查器里解析
pub fn resolve(c: *Checker, s: *Symbol) void {
    if (s.state == .done) return;
    if (s.owner != no_unit and s.owner != c.unit) {
        resolve(&c.w.mods[s.owner], s);
    } else {
        resolve_symbol(c, s);
    }
}

fn resolve_symbol(c: *Checker, s: *Symbol) void {
    const was = in_body(c.w, false); // 查函数体查到一半来的：这里是声明
    defer _ = in_body(c.w, was);
    // 最外层的声明解析完（它的状态已经是 done）再解析排着的类型：先写在这里，最后才跑
    c.w.resolve_depth += 1;
    defer {
        c.w.resolve_depth -= 1;
        settle_idle(c.w);
    }
    const x = Ctx{ .c }; // 模块里的声明不带谁的泛型绑定
    if (s.state == .resolving) {
        // 结构体的方法、指针字段指回它自己：类型对象已经有了，照用（按值包含自己由 contains_by_value 报）
        if (s.kind == .type and s.ty != null) return;
        // 写了类型的全局、初值查到一半：类型和地址已经定了（两个全局互相指：.next = &last）；这时读它的值由 global_init 报
        if (s.kind == .global and s.global != null and s.global.ty != null) return;
        // import 的别名绕回来：再找一次目标，有没有环由目标自己的状态管
        if (s.kind == .alias and s.unit != no_unit) {
            s.target = export_symbol(&c.w.mods[s.unit], s.member, s.span, false, c.w.prog.units.items[s.unit].prefix);
            return;
        }
        report(x, "S015", s.decl.!.span, $"this declaration depends on itself");
        return;
    }
    s.state = .resolving;
    defer {
        code_index.index_symbol(c, s); // LSP：名字的声明（import 的别名：用到目标）
        s.state = .done;
    }
    // LSP：名字的声明（import 的别名：用到目标）
    switch (s.kind) {
        .type => type_decl(x, s, s.decl.!.data.var_decl), // 类型上的属性在 apply_type_attrs 里
        .fn_ => {
            const f = s.decl.!.data.fn_decl;
            if (is_operator_name(f.name) and !s.op) {
                if (f.name[8..] == "|>") {
                    report(x, "S005", f.name_span, $"'|>' is built in ('x |> f(a)' is 'f(x, a)'); it can't be defined");
                } else {
                    report(
                        x, "S005", f.name_span,
                        $"'{f.name}' goes inside a struct, union or enum (an operator belongs to the type on its left; only the symbol operators such as '⊗' '∪' '**' can be module functions)"
                    );
                }
            }
            if (s.op and f.params.len != 2) report(x, "S010", f.name_span, $"'{f.name}' takes 2 parameters");
            if (!s.generic and f.where.len != 0)
                report(
                    x, "S027", f.where[0].span,
                    $"a 'where' clause constrains the type parameters of a generic function; '{f.name}' has none"
                );
            if (s.generic) return; // 模板：用到时按实参展开
            const func = new_function(x, f, null, true);
            s.func = func;
            resolve_signature(c.w, func);
        },
        .global => {
            const v = s.decl.!.data.var_decl;
            if (v.is_const and v.ty == null) {
                const aliased = const_alias(x, v);
                if (named_by_value(v))
                    check_name(
                        c, v.name, c.at(v.name_span), if (aliased != null) "type" else "constant", aliased != null
                    );
                if (aliased) |t| { // const V = geo.Vec2;：类型的别名
                    s.kind = .type;
                    s.ty = t;
                    name_instance(c, t, v.name, v.name_span, v.value);
                    return;
                }
                // const dot = F.dot;：函数的别名（同 Zig），用它就是用那个函数
                if (v.value) |val| {
                    const fa = alias_fn(x, val);
                    if (fa.sym) |target| { // 模块里的函数（泛型的模板也行）：当 import 绑的那种别名，查名字时直接给它
                        s.kind = .alias;
                        s.target = target;
                        return;
                    }
                    if (fa.func) |func| { // 类型里的函数
                        s.kind = .fn_;
                        s.func = func;
                        return;
                    }
                }
            }
            resolve_global(x, s, null);
        },
        // import .geo.{Vec2}：目标模块里 pub 的那个（找不到、不是 pub 的在这里报）
        .alias => {
            if (s.op) {
                op_import(x, s);
                return;
            }
            if (s.unit != no_unit)
                s.target = export_symbol(
                    &c.w.mods[s.unit], s.member, s.span, false, c.w.prog.units.items[s.unit].prefix
                );
        },
        .ctor, .module, .builtin_module => {},
    }
}

// const Name = struct { … } / interface { … } / distinct T;：结构体、枚举、联合先登记到符号上再解析
// （方法、指针字段里写到它自己时拿到的是它）
fn type_decl(x: Ctx, s: *Symbol, v: *ast.VarDecl) void {
    const val = v.value.!;
    switch (val.data) {
        .interface_type => |ie| s.ty = new_interface(x, val, ie, v.name),
        .distinct_type => |base_n| s.ty = distinct_type(x, base_n, v.name),
        else => {
            const t = new_named(x.c, val, v.name, v.name_span);
            t.named().!.attrs = v.attrs;
            s.ty = t;
            if (x.c.w.shallow_args > 0) { // 当泛型的实参：只要类型对象，字段等外面的声明解析完（要字段的地方经 named_ready 当场补）
                x.c.w.pending_named.push(x.c.w.a, t);
            } else {
                resolve_named(x.c, t);
            }
        },
    }
}

// 解析排着的类型（解析的时候可能又排上新的）
pub fn settle_pending(w: *World) void {
    if (w.settling_named) return; // 正在外面那层的循环里：它会接着拿
    w.settling_named = true;
    defer w.settling_named = false;
    while (w.pending_named.pop()) |t| named_ready(w, t);
}

// 没有声明、类型正解析到一半才解析排着的：不然它要用的类型可能还没有 @derive 出来的 ==、哈希
fn settle_idle(w: *World) void {
    if (w.resolve_depth == 0 and w.resolving_types == 0) settle_pending(w);
}

// 函数体里声明的类型（const Local = struct { … };）、类型函数里造的（return struct { … };）：同模块级的 type_decl。
// symbol 是 C 里的名字（带着所在的函数，不和别处的重名）；泛型 / 类型函数的实例里带着实例的绑定（字段能写 T）。
// 函数里编译期就知道的局部常量、局部类型由调用的人抄进绑定（body.bsl 的 with_consts）；别的局部变量它看不到
// made：正在跑的类型函数，造出来的就是它的结果（里面的字段、签名能用自己）
// outer：套在哪个类型里（类型的成员函数造的类型：里面直接写的名字也查那个类型，Adapter 里的 Bound(Q) 能写 Session）
pub fn local_type(
    x: Ctx, val: *ast.Node, display: []const u8, symbol: []const u8, name_span: ast.Span, outer: ?*Type,
    made: ?*hir.Function, attrs: []ast.Attr
) *Type {
    switch (val.data) {
        .interface_type => |ie| return new_interface(x, val, ie, display),
        .distinct_type => |base_n| return distinct_type(x, base_n, display),
        else => {
            const t = new_named(x.c, val, display, name_span);
            const nd = t.named().!;
            nd.name = symbol;
            nd.attrs = attrs; // @derive 这些，同模块级的
            nd.env = x.env;
            if (x.env) |e| nd.depth = env_depth(e);
            if (made == null and x.c.src().text[val.span.begin..val.span.end].contains(display)) { // const Row = struct { fn sum(self: *const Row) … }：里面能写自己
                nd.env = own_env(x.al(), x.env);
                nd.env.put(x.al(), display, .{ .ty = t });
            }
            nd.outer = outer;
            if (made) |f| { if (f.type_made == null) f.type_made = t; }
            resolve_named(x.c, t);
            return t;
        },
    }
}

// 绑定的一份拷贝：再往里加名字，不影响别处
pub fn own_env(a: mem.Allocator, old: ?*const hir.Env) *hir.Env {
    const e = mem.create(a, hir.Env);
    e.* = .{};
    if (old) |x| e.add(a, x);
    return e;
}

pub fn is_type_decl_node(n: *ast.Node) bool {
    return switch (n.data) {
        .container_type, .distinct_type, .interface_type => true,
        else => false,
    };
}

// const Meters = distinct f32;
fn distinct_type(x: Ctx, base_n: *ast.Node, name: []const u8) *Type {
    const base = resolve_type(x, base_n);
    if (is_error(base)) return base;
    const ok = switch (base.data) {
        .int, .float, .bool_, .pointer => true,
        else => false,
    };
    if (!ok) {
        report(x, "S002", base_n.span, $"'distinct' needs a number, bool or pointer type, found {x.name(base)}");
        return x.error_t();
    }
    return x.tt().make_distinct(base, prefixed(x.c, name), name);
}

fn prefixed(c: *Checker, name: []const u8) []const u8 {
    const prefix = c.src().prefix;
    return fmt.alloc_print(c.al(), $"{prefix}.{name}");
}

// 泛型的实例起了别名（const IntList = RawList(i32);）：导出给 C 时叫这个名字。
// 类型函数用 #Struct / #Union / #Enum 造的类型（没有 struct { … } 的声明）：报错、悬停、#type_name 里也叫第一个别名
// （const User = query.table("t").fields(…)：叫 User，不是 TableSpec.fields(…)；2026-12-21 自己定的，ORM 的 Schema 按名字认实体）
fn name_instance(c: *Checker, t: *Type, name: []const u8, name_span: ast.Span, init: ?*ast.Node) void {
    const nd = t.named() ?? return;
    if (nd.alias_init == null and nd.display.index_of_byte('(') != null) {
        nd.alias_init = init;
        nd.alias_unit = c.unit;
    }
    // 用户自己的包里给很长的实例起的别名也用上：Adapter(…).SessionOf(App)，不是把 Schema 的几十个实参都抄一遍；
    // 实参里有一串数的结构体（Quantity(.{ 1, 0, -1, 0, 0 }) 是 Speed）写出来没人认得，早一点换（2026-12-30）；
    // 短的（Clamp(.{ 1, 10 })）照写
    const own = c.src().package == 0;
    const long_own = own and nd.display.len > 48 or nd.display.len > 24 and nd.display.contains(".{");
    if (nd.known_as.len == 0 and nd.name.index_of_byte('(') != null and (nd.decl == null or own))
        nd.known_as = prefixed(c, name);
    if ((nd.decl == null or long_own) and nd.display.index_of_byte('(') != null) {
        nd.display = mem.dupe(c.w.a, u8, name);
        if (nd.decl == null) if (init) |n| place_made_fields(c, t, name_span, n);
    }
    if (nd.alias.len != 0 or nd.name.index_of_byte('(') == null) return;
    const prefix = c.src().prefix;
    if (!nd.name.starts_with(prefix) or nd.name.len <= prefix.len or nd.name[prefix.len] != '.') return;
    nd.alias = prefixed(c, name);
}

// #Struct 造的结构体的字段没有源码（零长度、在类型函数里）：别名的右边（const User = query.table("t").fields(.{ .id = …, .name = … })）
// 里按名字找匿名字面量的项，字段的位置指到那一项（LSP 的跳转、悬停、着色落到用户写的那一行），类型本身指到别名；都找到了才改
fn place_made_fields(c: *Checker, t: *Type, name_span: ast.Span, init: *ast.Node) void {
    if (t.data != .struct_) return;
    const fs = t.data.struct_.fields.items;
    if (fs.len == 0) return;
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(c.al());
    ast.walk(c.al(), init, &nodes);
    const spans = mem.alloc(c.al(), ast.Span, fs.len);
    for *f, i in fs, [0..) {
        var found = false;
        for n in nodes.items {
            if (n.data != .anon_init) continue;
            for it in n.data.anon_init {
                if (!found and it.name == f.name and it.name_span.end > it.name_span.begin) {
                    spans[i] = it.name_span;
                    found = true;
                }
            }
        }
        if (!found) return;
    }
    for *f, i in fs, [0..) { f.span = spans[i]; }
    const nd = t.named().!;
    nd.unit = c.unit;
    nd.span = name_span;
    nd.name_span = name_span;
}

// const Item = T;：是类型的别名就给出类型
fn const_alias(x: Ctx, v: *const ast.VarDecl) ?*Type {
    return if (is_tuple_alias(x.c, v)) resolve_type(x, v.value) else alias_type(x, v.value);
}

// 一个表达式写的是不是类型（类型别名 const Item = T; 的右边）：是就给出类型，不是给 null（不报错）
pub fn alias_type(x: Ctx, n0: ?*ast.Node) ?*Type {
    const n = n0 ?? return null;
    switch (n.data) {
        .unary => |op| {
            if (op.op != .bang or alias_type(x, op.operand) == null) return null;
            return resolve_type(x, n);
        },
        .binary => |op| {
            if (op.op != .pipe) return null;
            var first = op.lhs;
            while (first.data == .binary and first.data.binary.op == .pipe) first = first.data.binary.lhs;
            if (first.data == .null_lit or alias_type(x, first) != null) return resolve_type(x, n);
            return null;
        },
        .ptr_type, .slice_type, .array_type, .optional_type, .error_union_type, .self_type, .fn_type => return resolve_type(x, n),
        .ident => |name| {
            if (bound(x, name)) |b| {
                if (b.* != .ty) return null;
                code_index.index_binding(x.c, x.c.at(n.span), name, b.*); // pub const Out = T; 的 T
                return b.ty;
            }
            if (x.tt().builtin(name)) |t| return t;
            if (member_here(x, name)) |m| {
                if (m.kind != .type) return null;
                code_index.index_type_use(x.c, x.c.at(n.span), m);
                return m.ty;
            }
            const s = lookup(x.c, name, x.c.at(n.span)) ?? return null;
            if (s.kind == .global) resolve(x.c, s);
            return if (s.kind == .type) resolve_type(x, n) else null;
        },
        .field, .call => return as_type_name(x, n),
        .builtin_call => |b| return if (b.name == "Vector"
            or b.name == "Matrix"
            or b.name == "Int"
            or b.name == "Fixed"
            or b.name == "GpuBuffer"
            or b.name == "GpuSampler"
            or b.name == "GpuTexture") resolve_type(x, n)
            else null,
        .if_expr => |i| { // const Slot = if (builtin.profile) On else Off;：编译期求值
            if (i.otherwise == null or i.capture != null or i.else_capture != null) return null;
            if (!looks_like_type(x.c, i.then) or !looks_like_type(x.c, i.otherwise)) return null; // 两支是值的（字符串、数）：是常量，不是类型
            return type_outside(x, n);
        },
        else => return null,
    }
}

// 写的是类型的名字（不报错，不是给 null）：名字、模块的成员、类型里的类型、类型构造器的实例
pub fn as_type_name(x: Ctx, n: *ast.Node) ?*Type {
    switch (n.data) {
        .ident => |name| {
            if (x.scope) |sb| {
                if (sb.local_type(name, n.span)) |t| return t; // 函数体里的局部类型、类型别名（const Color = enum { … }; Color.red）
            }
            if (is_local(x, name)) return null; // 局部变量盖住同名的类型（var u1 = …; u1.address）
            if (bound(x, name)) |b| {
                if (b.* != .ty) return null;
                code_index.index_binding(x.c, x.c.at(n.span), name, b.*);
                return b.ty;
            }
            if (member_here(x, name)) |m| {
                if (m.kind != .type) return null;
                code_index.index_type_use(x.c, x.c.at(n.span), m);
                return m.ty;
            }
            const s = lookup(x.c, name, x.c.at(n.span)) ?? return x.tt().builtin(name);
            if (s.kind == .global) resolve(x.c, s);
            if (s.kind != .type) return null;
            resolve(x.c, s);
            code_index.index_type_use(x.c, x.c.at(n.span), s);
            return s.ty;
        },
        .field => |f| {
            var s: ?*Symbol = null;
            if (module_named(x, f.base)) |m| {
                s = module_member(x, m, f.base, f.name, f.name_span, true);
            } else if (as_type_name(x, f.base)) |bt| {
                if (bt.named() != null) s = type_member(x.c.w, bt, f.name);
                if (s == null) code_index.index_guessed_type(x.c, x.c.at(f.name_span), bt, f.name); // Q.Row：类型参数里的类型（LSP 的占位实例里猜不中，照样着色）
            }
            const m = s ?? return null;
            if (m.kind != .type) return null;
            code_index.index_type_use(x.c, x.c.at(f.name_span), m);
            return m.ty;
        },
        .call => |call| {
            if (ctor_symbol(x, call.callee)) |s| return instantiate_type(x, s, call.args, n.span);
            if (type_fn_symbol(x, call.callee) != null) return type_fn_type(x, n); // const User = schema.Infer(s);：类型函数，编译期跑
            if (interface_callee(x, call.callee)) |t| return bind_interface(x, t, call.args, n.span); // const U32Iter = Iter(.{ .Item = u32 });
            // 同 resolve_type：套着的类型里的类型函数（const Session = SessionOf(Sch); 在 Adapter 里）、类型上的类型函数（A.SessionOf(App)）
            if (call.callee.data == .ident and enclosing_type_fn(x, call.callee.data.ident)) return type_fn_type(x, n);
            if (member_type_fn(x, call.callee) or value_type_fn(x, call.callee)) return type_fn_type(x, n);
            return null;
        },
        // #TypeOf(x).meta、#elem(T).Row：给类型的内建函数上接着取成员
        .builtin_call => |c| return if (c.name == "TypeOf" or c.name == "elem") type_fn_type(x, n) else null,
        .self_type => return x.owner,
        else => return null,
    }
}

// List / geo.List：类型构造器（不是给 null，不报错）
pub fn ctor_symbol(x: Ctx, n: *ast.Node) ?*Symbol {
    const s = callee_symbol(x, n) ?? return null;
    if (s.kind != .ctor) return null;
    const name: ?ast.Span = switch (n.data) {
        .ident => n.span,
        .field => |f| f.name_span,
        else => null,
    };
    if (name != null) code_index.index_type_use(x.c, x.c.at(name), s);
    return s;
}

// Partial(Style)：返回 type 的泛型函数（类型函数）
// 类型函数的调用当类型：检查时就跑完
fn type_fn_type(x: Ctx, n: *ast.Node) *Type {
    // 函数体里：实参能用局部变量（First(co.TaskOutput(fs[0].type))）
    const t = if (x.scope) |sb| type_of_value(sb, check(sb, n, null), n.span) else type_outside(x, n);
    code_index.index_made(x.c, n, t);
    return t;
}

fn type_fn_symbol(x: Ctx, n: *ast.Node) ?*Symbol {
    const s = callee_symbol(x, n) ?? return null;
    if (s.kind != .fn_ or !s.generic) return null;
    const f = s.decl.!.data.fn_decl;
    if (!is_type_kw(f.ret)) return null;
    const name: ?ast.Span = switch (n.data) {
        .ident => n.span,
        .field => |fe| fe.name_span,
        else => null,
    };
    if (x.c.w.opts.index != null) { // LSP：跳到类型函数
        if (name != null)
            code_index.index_builtin(
                x.c, x.c.at(name), fmt.alloc_print(x.al(), $"fn {f.name} (type function)"), .function, s.span
            );
    }
    return s;
}

fn callee_symbol(x: Ctx, n: *ast.Node) ?*Symbol {
    switch (n.data) {
        .ident => |name| {
            if (bound(x, name) != null) return null;
            if (type_fn_named(x, name)) return null; // 是类型自己的函数，不是类型构造器（也不去模块里找：同目录两个同名的会报歧义）
            return lookup(x.c, name, x.c.at(n.span));
        },
        .field => |f| {
            const m = module_named(x, f.base) ?? return null;
            return module_member(x, m, f.base, f.name, f.name_span, true);
        },
        else => return null,
    }
}

// 在类型里（一层层往外）直接写的 name 是不是它不带 self 的函数、泛型函数：它们先于模块里同名的
// （calls.type_fn_call 的先后；Soft(F) 里的 normalize 调的是自己的，不是同目录 decimal.bsl 的）
pub fn type_fn_named(x: Ctx, name: []const u8) bool {
    var tp = x.owner;
    while (tp) |t| {
        const nd = t.named() ?? break;
        if (nd.methods.get(name)) |f| {
            if (!takes_self(f.decl)) return true;
        }
        if (nd.generic_fns.get(name)) |d| {
            if (!takes_self(d)) return true;
        }
        tp = nd.outer;
    }
    return false;
}

// T.名字(…) 的 T 是类型、名字是它上面不收 self、返回 type 的函数（类型函数）
fn member_type_fn(x: Ctx, n: *ast.Node) bool {
    if (n.data != .field) return false;
    const t = alias_type(x, n.data.field.base) ?? return false;
    const nd = t.named() ?? return false;
    const name = n.data.field.name;
    if (nd.methods.get(name)) |f| return !takes_self(f.decl) and is_type_kw(f.decl.ret);
    if (nd.generic_fns.get(name)) |d| return !takes_self(d) and is_type_kw(d.ret);
    return false;
}

// 值.名字(…)：名字是值的类型上写 comptime self、返回 type 的方法（const Topic = query.table("t_topic").fields(.{ … });）。
// 先按签名认出来，真要用时才当表达式查、跑（type_fn_type）
fn value_type_fn(x: Ctx, callee: *ast.Node) bool {
    if (callee.data != .field) return false;
    const f = callee.data.field;
    const t = chain_type(x, f.base) ?? return false;
    const d = (t.named() ?? return false).generic_fns.get(f.name) ?? return false;
    return takes_self(d) and d.params[0].is_comptime and is_type_kw(d.ret);
}

// 一条链（调函数、接着调方法；从常量起也行）的值是什么类型，只看签名、不查实参；说不准的是 null
fn chain_type(x: Ctx, n: *ast.Node) ?*Type {
    switch (n.data) {
        .ident => |name| {
            if (is_local(x, name) or bound(x, name) != null) return null;
            const s = lookup(x.c, name, x.c.at(n.span)) ?? return null;
            if (s.kind != .global) return null;
            resolve(x.c, s);
            return (s.global ?? return null).ty;
        },
        .field => |f| {
            const m = module_named(x, f.base) ?? return null;
            const s = module_member(x, m, f.base, f.name, f.name_span, true) ?? return null;
            if (s.kind != .global) return null;
            resolve(x.c, s);
            return (s.global ?? return null).ty;
        },
        .call => |call| {
            var func: ?*hir.Function = null;
            if (callee_symbol(x, call.callee)) |s| {
                if (s.kind != .fn_ or s.generic) return null;
                resolve(x.c, s);
                func = s.func;
            } else if (call.callee.data == .field) {
                const f = call.callee.data.field;
                const t = chain_type(x, f.base) ?? return null;
                if (t.named() == null) return null;
                func = method_of(x.c.w, t, f.name);
            }
            const ty = (func ?? return null).ty ?? return null;
            return if (ty.data == .function) ty.data.function.ret else null;
        },
        else => return null,
    }
}

// 套着的类型里叫 name、返回 type 的函数（类型函数；inner_of(n) 这种返回值的不算）：as_type_name 拿它判断写的是不是类型
fn enclosing_type_fn(x: Ctx, name: []const u8) bool {
    var tp = x.owner;
    while (tp) |t| {
        const nd = t.named() ?? break;
        if (nd.methods.get(name)) |f| return !takes_self(f.decl) and is_type_kw(f.decl.ret);
        if (nd.generic_fns.get(name)) |d| return !takes_self(d) and is_type_kw(d.ret);
        tp = nd.outer;
    }
    return false;
}

fn takes_self(d: *const ast.FnDecl) bool {
    return d.params.len != 0 and d.params[0].name == "self";
}

const FnAlias = struct {
    sym: ?*Symbol = null,
    func: ?*hir.Function = null,
};

// 函数别名右边写的函数名：着色、悬停、跳到函数（泛型的模板没有 func，指到它的声明）
fn index_alias_target(x: Ctx, name_span: ast.Span, s: *Symbol) void {
    if (x.c.w.opts.index == null) return;
    resolve(x.c, s);
    if (s.func) |func| {
        code_index.index_fn_use(x.c, x.c.at(name_span), func);
    } else {
        code_index.index_builtin(x.c, x.c.at(name_span), fmt.alloc_print(x.al(), $"fn {s.name}"), .function, s.span);
    }
}

// const dot = F.dot; / const area = geo.area;：右边是不是函数
fn alias_fn(x: Ctx, n: *ast.Node) FnAlias {
    switch (n.data) {
        .ident => |name| {
            const s = lookup(x.c, name, x.c.at(n.span)) ?? return .{};
            if (s.kind != .fn_) return .{};
            index_alias_target(x, n.span, s); // pub const stat_path = bs_stat_path; 的右边
            return .{ .sym = s };
        },
        .field => |f| {
            if (module_named(x, f.base)) |m| { // geo.area
                const s = module_member(x, m, f.base, f.name, f.name_span, true) ?? return .{};
                if (s.kind != .fn_) return .{};
                index_alias_target(x, f.name_span, s); // pub const print = host.print; 的 print
                return .{ .sym = s };
            }
            const t = alias_type(x, f.base);
            if (t == null) return .{}; // F.dot：类型里的函数
            if (t.named() == null) return .{};
            const func = method_of(x.c.w, t, f.name) ?? return .{};
            code_index.index_fn_use(x.c, x.c.at(f.name_span), func); // F.dot 的 dot：着色、悬停、跳到方法
            return .{ .func = func };
        },
        else => return .{},
    }
}

// 类型上的函数（没有是 null）；泛型类型实例的还没定签名的这时定。取方法都经这里
pub fn method_of(w: *World, t: *Type, name: []const u8) ?*hir.Function {
    const nd = t.named() ?? return null;
    named_ready(w, t); // 当泛型实参只建了对象的类型：方法这时才登记（settle_pending 之前就有人要）
    const m = nd.methods.get(name) ?? return null;
    const func = m.func ?? make_method(w, t, name, m.decl);
    settle_signature(w, func);
    return func;
}

fn make_method(w: *World, t: *Type, name: []const u8, decl: *ast.FnDecl) *hir.Function {
    const func = make_function(Ctx.in_type(w, t), decl, t);
    func.sig_pending = true;
    t.named().!.methods.put(w.a, name, .{ .decl = decl, .func = func });
    return func;
}

// 等着的签名定下来
fn settle_signature(w: *World, func: *hir.Function) void {
    if (!func.sig_pending) return;
    func.sig_pending = false;
    resolve_signature(w, func);
    w.functions.push(w.a, func);
}

// ---------------------------------------------------------------- 类型表达式

// 指针、切片指着的，函数类型的参数和返回值，泛型的类型实参：只要类型对象，字段等外面的声明解析完再说。
// const F = *fn (*S) void; 写在 const S = struct { f: F }; 前面也行（C 的头文件里到处是），不算自己依赖自己
fn pointee(x: Ctx, n: ?*ast.Node) *Type {
    x.c.w.shallow_args += 1;
    defer x.c.w.shallow_args -= 1;
    return resolve_type(x, n);
}

// 报错里说的是哪种类型
fn container_word(kind: ast.ContainerKind) []const u8 {
    return switch (kind) {
        .struct_ => "struct",
        .enum_ => "enum",
        .union_ => "union",
    };
}

pub fn resolve_type(x: Ctx, n0: ?*ast.Node) *Type {
    const n = n0 ?? return x.error_t();
    switch (n.data) {
        .ident => |name| {
            if (code_index.probing(x.c, name)) code_index.probe_names(x, x.scope, true, null); // x: 探针
            if (bound(x, name)) |b| { // 泛型实例里的 T
                switch (b.*) {
                    .ty => |t| {
                        code_index.index_binding(x.c, x.c.at(n.span), name, b.*);
                        return t;
                    },
                    else => {
                        report(x, "S018", n.span, $"'{name}' is a compile-time value, not a type");
                        return x.error_t();
                    },
                }
            }
            if (x.tt().builtin(name)) |t| return t;
            if (carried_type(x.c.w, name)) |t| return t;
            if (x.scope) |sb| {
                if (sb.local_type(name, n.span)) |t| return t; // 函数体里的 const W = #Int(.unsigned, 64);
                if (sb.guessed_type(name, n.span)) return x.error_t(); // LSP 的占位实例里推不出的那种
            }
            if (member_here(x, name)) |m| { // const Item = T;
                if (m.kind == .type) {
                    code_index.index_type_use(x.c, x.c.at(n.span), m);
                    return m.ty ?? x.error_t();
                }
                if (code_index.index_guessed_alias(x.c, x.c.at(n.span), m)) return x.error_t(); // 同上，类型里的常量
            }
            const s = lookup(x.c, name, x.c.at(n.span));
            if (s == null) {
                if (spelling.missing_import(x.c, x.c.at(n.span), name, "type")) return x.error_t();
                if (spelling.type_elsewhere(x.c, x.c.at(n.span), x.c.at(n.span), name, &.{})) return x.error_t();
                if (spelling.another_file(x.c, x.c.at(n.span), name, "type")) return x.error_t();
                spelling.report(
                    x.c, "S001", x.c.at(n.span), fmt.alloc_print(x.al(), $"unknown type '{name}'"), name,
                    spelling.of_name(x, null, name, true)
                );
                return x.error_t();
            }
            if (s.kind == .global) resolve(x.c, s); // 可能是类型的别名
            switch (s.kind) {
                .type => {
                    resolve(x.c, s);
                    code_index.index_type_use(x.c, x.c.at(n.span), s);
                    return s.ty ?? x.error_t();
                },
                .alias => return x.error_t(), // 指不到的 import（报过了）
                .ctor, .fn_ => {
                    if (s.kind == .fn_ and !makes_type(s.decl)) report(x, "S018", n.span, $"'{name}' is not a type")
                    else spelling.needs_params(x.c, x.c.at(n.span), name, s);
                },
                else => report(x, "S018", n.span, $"'{name}' is not a type"),
            }
            return x.error_t();
        },
        .infer_type => |name| {
            if (bound(x, name)) |b| {
                if (b.* == .ty) {
                    code_index.index_binding(
                        x.c,
                        .{ .unit = x.c.unit, .begin = n.span.end - name.len as u32, .end = n.span.end },
                        name,
                        b.*
                    ); // $T 的 T
                    return b.ty;
                }
            }
            report(x, "S026", n.span, $"'${name}' only goes in a generic function's parameter types");
            return x.error_t();
        },
        .call => |call| { // RawList(u32)：类型构造器的实例
            if (ctor_symbol(x, call.callee)) |s| return instantiate_type(x, s, call.args, n.span);
            if (type_fn_symbol(x, call.callee) != null) return type_fn_type(x, n); // Partial(Style)：类型函数，编译期跑
            if (interface_callee(x, call.callee)) |t| return bind_interface(x, t, call.args, n.span); // Iterator(.{ .Item = u32 })
            if (call.callee.data == .ident and type_fn_named(x, call.callee.data.ident)) return type_fn_type(x, n); // 套着的类型里的类型函数（Adapter 里的 Bound(Q)）：一样编译期跑
            if (member_type_fn(x, call.callee)) return type_fn_type(x, n); // 类型上的类型函数（A.SessionOf(App)，A 是类型或它的别名）
            if (value_type_fn(x, call.callee)) return type_fn_type(x, n); // 值上的（query.table("t").fields(.{ … })）
            if (call.callee.data is .ident name) { // Set(i32)：没有 Set 这个名字——没 import、拼错了
                const at = x.c.at(call.callee.span);
                const s = lookup(x.c, name, at);
                if (s) |found| { if (found.kind == .alias) return x.error_t(); } // 指不到的 import：在 import 那里报过了
                if (s == null) {
                    if (spelling.missing_import(x.c, at, name, "type")) return x.error_t();
                    if (spelling.type_elsewhere(x.c, at, x.c.at(n.span), name, call.args)) return x.error_t();
                    if (spelling.another_file(x.c, at, name, "type")) return x.error_t();
                    spelling.report(
                        x.c, "S001", at, fmt.alloc_print(x.al(), $"unknown type '{name}'"), name,
                        spelling.of_name(x, null, name, true)
                    );
                    return x.error_t();
                }
            }
            if (spelling.std_path(x.c, x.c.at(n.span))) |path| {
                const first = x.c.span_text(x.c.at(n.span));
                report(
                    x, "S001", call.callee.span,
                    $"unknown name '{first[0 .. first.index_of(".") ?? first.len]}': {path.how}"
                );
                path.offer(x.c);
                return x.error_t();
            }
            const errors = x.c.w.errors;
            if (as_type_name(x, call.callee)) |t| if (t.data != .error_) { // VirtualList(Row){ … }：它就是一个类型
                const name = x.c.span_text(x.c.at(call.callee.span));
                report(x, "S018", n.span, $"'{name}' is a type already, it takes no arguments: write '{name}'");
                x.c.fix(fmt.alloc_print(x.al(), $"write '{name}'"), x.c.at(n.span), name);
                return x.error_t();
            };
            if (call.callee.data is .field f) _ = field_type(x, call.callee, f); // atomic.Atomic(u32)：模块没 import、里面没有它
            if (x.c.w.errors == errors) report(x, "S018", n.span, $"a type was expected here");
            return x.error_t();
        },
        .builtin_call => |b| {
            if (b.args.len == 0 and b.name == "StructField") return x.tt().struct_field_t();
            if (b.args.len == 0 and b.name == "EnumField") return x.tt().enum_field_t();
            if (b.args.len == 0 and b.name == "Decl") return x.tt().decl_t();
            if (b.args.len == 0 and b.name == "DeclKind") return x.tt().decl_kind_t();
            if (b.args.len == 0 and b.name == "Param") return x.tt().param_t();
            if (b.args.len == 0 and b.name == "Part") return x.tt().part_t();
            if (b.name == "Vector" or b.name == "Matrix") return vector_type(x, n, b);
            if (b.name == "GpuBuffer") return gpu_buffer_type(x, n, b);
            if (b.name == "GpuSampler") return x.tt().gpu_tex(null, 0);
            if (b.name == "GpuTexture") return gpu_texture_type(x, n, b);
            if (b.name == "Int") return int_type(x, n, b);
            if (b.name == "Fixed") return fixed_type(x, n, b);
            if (x.scope) |sb| return type_of_value(sb, check(sb, n, null), n.span); // #TypeOf(x)、#return_type(F)：当值查、要是一个类型
            return type_outside(x, n);
        },
        .self_type => {
            if (x.self_t) |t| return t; // 接口的签名、默认实现里：具体的类型
            if (x.owner) |t| return t;
            report(x, "S018", n.span, $"'Self' is only valid inside a struct");
            return x.error_t();
        },
        .ptr_type => |p| {
            if (p.elem.data == .fn_type and !p.elem.data.fn_type.closure)
                return x.tt().pointer(fn_sig(x, p.elem.data.fn_type), false, false, false); // *fn (A) R：C 的函数指针
            return x.tt()
                .pointer_of(.{
                    .elem = pointee(x, p.elem),
                    .is_const = p.is_const,
                    .many = p.many,
                    .zero_end = p.zero_end,
                    .is_volatile = p.is_volatile
                });
        },
        .fn_type => |ft| {
            if (!ft.closure) {
                report(
                    x, "S018", n.span,
                    $"a function type is written '*fn (…) R' (a C function pointer) or 'Fn(…) R' (a function with its context)"
                );
                if (x.c.span_text(.{ .unit = x.c.unit, .begin = n.span.begin, .end = n.span.begin + 2 }) == "fn") // 两种里收得多的那种
                    x.c.fix(
                        "write 'Fn(…)'",
                        .{ .unit = x.c.unit, .begin = n.span.begin, .end = n.span.begin + 2 },
                        "Fn"
                    );
                return x.error_t();
            }
            code_index.index_builtin(
                x.c,
                .{ .unit = x.c.unit, .begin = n.span.begin, .end = n.span.begin + 2 },
                "Fn(…) result: a function with its context (a lambda, a method bound to a value, a named function)",
                .type,
                .{}
            );
            return x.tt().closure(fn_sig(x, ft));
        },
        .slice_type => |s| return x.tt().slice_z(pointee(x, s.elem), s.is_const, s.zero_end),
        .array_type => |a| {
            var most = a.elem; // [0] ** 24、[0] * 24：Python、Zig 里重复几遍的列表，这里先当成了 [0]*T
            while (most.data is .ptr_type p) most = p.elem;
            if (most != a.elem and most.data == .int_lit) {
                const each = x.c.span_text(x.c.at(a.len.span));
                const many = x.c.span_text(x.c.at(most.span));
                report(
                    x, "S018", n.span,
                    $"nothing repeats a list here: {many} times the same value is '#splat([{many}]T, {each})' ('#zero([{many}]T)' for zeros), T the element's type"
                );
                return x.error_t();
            }
            const elem = resolve_type(x, a.elem);
            if (a.len.data == .ident and a.len.data.ident == "_") {
                report(
                    x, "S002", a.len.span,
                    $"'[_]T' takes its length from an array literal: write '[_]T{{ … }}', or give the length"
                );
                return x.error_t();
            }
            const r = type_int(x, a.len, x.tt().usize_t());
            const v = r.v;
            if (v == null) {
                if (!r.failed)
                    report(
                        x, "S019", a.len.span,
                        $"an array length must be a compile-time constant (one known only when the program runs: 'mem.alloc(a, T, n)')"
                    );
                return x.error_t();
            }
            if (!types.fits(v, x.tt().usize_t())) {
                report(x, "S007", a.len.span, $"{v} can't be the length of an array");
                return x.error_t();
            }
            const whole = x.tt().array(elem, v as u64);
            if (!is_error(elem) and types.type_size(&x.tt().layout, whole) >= types.too_big) {
                report(x, "S007", n.span, $"an array of {v} {x.name(elem)} is larger than any memory");
                return x.error_t();
            }
            return whole;
        },
        .optional_type => |inner| {
            const e = resolve_type(x, inner);
            if (is_error(e)) return e;
            if (e.data == .noreturn) { // ?void 行（同 Zig）：只有“有没有”，HashMap(K, void).remove 这种泛型里会出现
                report(x, "S002", n.span, $"'?{x.name(e)}' isn't a type: an optional needs a value type");
                return x.error_t();
            }
            return x.tt().optional(e);
        },
        .anon_init => |items| { // .{ A, B }：元组的类型，写法同值
            const elems = mem.alloc(x.al(), *Type, items.len);
            for it, i in items, [0..) {
                if (it.name.len != 0 or it.spread or it.value.data == .enum_lit or items.len == 0) {
                    report(x, "S018", it.value.span, $"a tuple type lists its element types: '.{{ i32, u8 }}'");
                    return x.error_t();
                }
                elems[i] = resolve_type(x, it.value);
                if (is_error(elems[i])) return elems[i];
            }
            if (items.len == 0) {
                report(x, "S018", n.span, $"a type was expected here");
                return x.error_t();
            }
            return x.tt().tuple(elems);
        },
        .container_type => |c| return struct_in_place(x, n, c),
        .distinct_type => {
            report(x, "S005", n.span, $"'distinct' declares a type: write 'const Name = distinct T;'");
            return x.error_t();
        },
        .binary => |op| {
            if (op.op == .pipe) return choice_type(x, n);
            report(x, "S018", n.span, $"a type was expected here, found an expression");
            return x.error_t();
        },
        .error_union_type => |p| return error_union_of(x, resolve_type(x, p), p.span),
        .unary => |u| { // !T 当值（类型实参 co.Task(!T)）解析成逻辑非：在类型位置是可能出错的 T
            if (u.op == .bang) return error_union_of(x, resolve_type(x, u.operand), u.operand.span);
            const refers = if (u.op == .amp and u.operand.data is .ident w) (if (w == "str") "[]const u8"
                else fmt.alloc_print(x.al(), $"*const {w}")) else ""; // List(&str)：Rust 的引用
            if (refers.len != 0) {
                report(x, "S018", n.span, $"there are no references here: this type is written '{refers}'");
                x.c.fix(fmt.alloc_print(x.al(), $"write '{refers}'"), x.c.at(n.span), refers);
                return x.error_t();
            }
            report(x, "S018", n.span, $"a type was expected here, found an expression");
            return x.error_t();
        },
        .unsupported => |what| {
            x.c.unsupported(x.c.at(n.span), what);
            return x.error_t();
        },
        .error_node => return x.error_t(),
        .field => |f| return field_type(x, n, f),
        .index => |ix| { // which[0]：编译期的一串类型（comptime list: []const type）里的一个
            var outside = Body{ .x };
            const b = x.scope ?? &outside;
            const of = glimpse_type(b, ix.base);
            const list = if (of) |t| (if (t.data == .pointer) t.data.pointer.elem else t) else null;
            if (list) |t|
                if (t.data is .slice s and s.elem.data == .meta or t.data is .array a and a.elem.data == .meta)
                    return type_of_value(b, check(b, n, null), n.span);
            report(x, "S018", n.span, $"a type was expected here");
            return x.error_t();
        },
        .typed_init => |l| { // mem.create(a, Node{ … })
            const shown = x.c.span_text(x.c.at(l.ty.span));
            report(
                x, "S018", n.span,
                $"a type was expected here, this makes a value of it: write '{shown}' and fill what comes back, 'p.* = .{{ … }}'"
            );
            return x.error_t();
        },
        else => {
            report(x, "S018", n.span, $"a type was expected here");
            return x.error_t();
        },
    }
}

// Shape.circle{ .r = 2 }（Rust、Swift 里造变体的写法，现在在类型 Shape.circle 上）：带改法 Shape{ .circle = .{ .r = 2 } }
fn variant_literal(x: Ctx, n: *ast.Node, f: ast.FieldExpr, payload: *Type) void {
    const c = x.c;
    const at = c.at(n.span);
    const text = c.w.prog.units.items[at.unit].text;
    var open = at.end as usize;
    while (open < text.len and text[open] == ' ') open += 1;
    if (payload.data != .struct_ or open >= text.len or text[open] != '{') return;
    const close = spelling.closed_at(text, open + 1) ?? return;
    const new = fmt.alloc_print(
        x.al(), $"{c.span_text(c.at(f.base.span))}{{ .{f.name} = .{text[open .. close + 1]} }}"
    );
    c.fix(
        "name the variant inside the braces",
        .{ .unit = at.unit, .begin = at.begin, .end = (close + 1) as u32 },
        new
    );
}

// geo.Vec2：别的模块 pub 的类型；Pool(u8).Item：类型里的类型；builtin.Src
fn field_type(x: Ctx, n: *ast.Node, f: ast.FieldExpr) *Type {
    const name = f.name;
    if (is_builtin_module(x, f.base)) {
        code_index.index_builtin(x.c, x.c.at(f.base.span), code_index.builtin_detail, .module, .{});
        if (code_index.probing(x.c, name)) code_index.probe_builtin(x.c, true); // x: builtin.探针
        if (builtin_type(x, name)) |t| {
            if (x.c.w.opts.index != null)
                code_index.index_builtin(
                    x.c,
                    x.c.at(f.name_span),
                    code_index.builtin_type_detail(x.c, name, t),
                    .type,
                    .{}
                );
            return t;
        }
        report(x, "S018", n.span, $"builtin has no type '{name}' (it has {builtin_names(x.al(), true)})");
        return x.error_t();
    }
    if (module_named(x, f.base)) |m| {
        if (code_index.probing(x.c, name)) code_index.probe_module(x.c, m, true); // x: geo.探针
        const s = module_member(x, m, f.base, name, f.name_span, false) ?? return x.error_t();
        if (s.kind == .type) {
            if (s.ty) |t| {
                code_index.index_type_use(x.c, x.c.at(f.name_span), s);
                return t;
            }
        }
        if (s.kind == .ctor or s.kind == .fn_ and makes_type(s.decl)) {
            spelling.needs_params(x.c, x.c.at(n.span), name, s);
        } else {
            report(x, "S018", n.span, $"'{name}' is not a type");
        }
        return x.error_t();
    }
    if (as_type_name(x, f.base)) |bt| {
        if (code_index.probing(x.c, name)) code_index.probe_inner_types(x.c, bt); // x: Table.探针
        if (bt.named() != null) {
            if (type_member(x.c.w, bt, name)) |m| {
                if (m.kind == .type) {
                    code_index.index_type_use(x.c, x.c.at(f.name_span), m);
                    return m.ty ?? x.error_t();
                }
            }
        }
        if (bt.data == .union_ and bt.data.union_.variant_index(name) != null) { // Expr.binary{ … }
            report(
                x, "S018", n.span,
                $"'{name}' is a variant of {x.name(bt)}, not a type: a value of it is written '{x.name(bt)}{{ .{name} = … }}' (or '.{{ .{name} = … }}' where the type is known)"
            );
            variant_literal(x, n, f, bt.data.union_.variants.items[bt.data.union_.variant_index(name).!].payload);
        } else if (!is_error(bt)) report(x, "S018", n.span, $"'{x.name(bt)}' has no type named '{name}'");
        code_index.index_guessed_type(x.c, x.c.at(f.name_span), bt, name);
        return x.error_t();
    }
    // 函数体里 f.type、#fields(T)[0].type（编译期的类型值）：当值查、要是一个类型（同 #TypeOf）
    if (x.scope) |sb| return type_of_value(sb, check(sb, n, null), n.span);
    return type_outside(x, n); // 函数体以外：照全局常量的初值查
}

// T | U | null：所有分支都按类型区分。先展开别名，再按稳定的类型键排序，最后放空值。
const Alternatives = struct {
    values: RawList(*Type) = .{},
    nullable: bool = false,

    fn add(self: *Alternatives, x: Ctx, t: ?*Type, at: ast.Span) bool {
        const ty = t;
        if (ty == null) {
            if (self.nullable) return false;
            self.nullable = true;
            return true;
        }
        if (ty.data == .union_ and ty.data.union_.choice) {
            for v in ty.data.union_.variants.items {
                if (!self.add(x, if (v.name == "null") null else v.payload, at)) return false;
            }
            return true;
        }
        if (is_error(ty)) return false;
        if (ty.data == .noreturn or types.comptime_only(ty)) {
            report(x, "S002", at, $"'{x.name(ty)}' is not a runtime alternative");
            return false;
        }
        const id = types.type_key(x.al(), ty);
        var i = self.values.items.len;
        for other, j in self.values.items, [0..) {
            if (ty == other) return false;
            if (mem.less(id, types.type_key(x.al(), other))) {
                i = j;
                break;
            }
        }
        self.values.push(x.al(), ty);
        var j = self.values.items.len - 1;
        while (j > i) : (j -= 1) self.values.items[j] = self.values.items[j - 1];
        self.values.items[i] = ty;
        return true;
    }

    fn collect(self: *Alternatives, x: Ctx, n: *ast.Node) bool {
        if (n.data == .binary and n.data.binary.op == .pipe) {
            return self.collect(x, n.data.binary.lhs) and self.collect(x, n.data.binary.rhs);
        }
        const ty: ?*Type = if (n.data == .null_lit) null else resolve_type(x, n);
        if (ty != null and is_error(ty)) return false;
        if (ty != null and ty.data == .error_set) {
            report(x, "S002", n.span, $"an error isn't a result alternative: write the return type as '!T'");
            return false;
        }
        if (self.add(x, ty, n.span)) return true;
        report(x, "S002", n.span, $"alternatives must be distinct");
        return false;
    }
};

fn choice_type(x: Ctx, n: *ast.Node) *Type {
    var parts = Alternatives{};
    defer parts.values.deinit(x.al());
    const op = n.data.binary;
    if (op.rhs.data == .undefined_lit) { // User | undefined（TypeScript）
        const t = resolve_type(x, op.lhs);
        const new = fmt.alloc_print(x.al(), $"?{x.c.span_text(x.c.at(op.lhs.span))}");
        report(x, "S018", n.span, $"a value that may be missing has the type '{new}' ('null' when there is none)");
        x.c.fix(fmt.alloc_print(x.al(), $"write '{new}'"), x.c.at(n.span), new);
        return if (is_error(t)) t else x.tt().optional(t);
    }
    if (!parts.collect(x, n)) return x.error_t();
    // 只有一种值加 null 的就是 ?T，不另造一个类型
    return if (parts.nullable and parts.values.items.len == 1) x.tt().optional(parts.values.items[0])
        else x.tt().choice(parts.values.items, parts.nullable);
}

// !T：要么是 T，要么是一个错误；!noreturn：只会失败的（同 Zig）
pub fn error_union_of(x: Ctx, base: *Type, span: ast.Span) *Type {
    if (is_error(base)) return base;
    if (base.data == .error_union or base.data == .error_set) {
        report(x, "S002", span, $"'!{x.name(base)}' isn't a type: an error union carries a value (or void)");
        return x.error_t();
    }
    return x.tt().error_union(base);
}

fn fn_sig(x: Ctx, ft: ast.FnType) *Type {
    var ps = List(*Type).init(x.al());
    defer ps.deinit();
    for p in ft.params { ps.push(pointee(x, p)); }
    const ret = if (ft.ret) |r| pointee(x, r) else x.tt().void_t;
    code_index.index_type_params(x.c, ft);
    return x.tt().function(ps.items, ret, ft.variadic);
}

const max_lanes = 256;

// #Int(.unsigned, 64) / #Int(.signed, n)：按位宽造整数类型（泛型里按 #bits(T) 算出要的宽度用，同 Zig 的 @Int；自己定的，数的类型 ③ 要）
fn int_type(x: Ctx, n: *ast.Node, b: ast.BuiltinCall) *Type {
    const usage = "'#Int' takes .signed or .unsigned and the bit count: '#Int(.unsigned, 64)'";
    if (b.args.len != 2 or b.args[0].data != .enum_lit) {
        report(x, "S010", n.span, usage);
        return x.error_t();
    }
    const which = b.args[0].data.enum_lit;
    const ws = b.args[0].span;
    if (x.c.w.opts.index != null)
        code_index.index_builtin(
            x.c,
            x.c.at(.{ .begin = ws.end - which.len as u32, .end = ws.end }),
            fmt.alloc_print(x.al(), $".{which} (#Int)"),
            .enum_member,
            .{}
        ); // LSP：.signed / .unsigned
    if (which != "signed" and which != "unsigned") {
        report(x, "S010", b.args[0].span, usage);
        return x.error_t();
    }
    // 位数能写常量的名字、#bits(T) 这类编译期的式子（同数组的长度）
    const r = type_int(x, b.args[1], x.tt().int_t(32, false, false));
    const got = r.v;
    if (got == null) {
        if (!r.failed) report(x, "S019", b.args[1].span, $"the bit count of '#Int' must be a compile-time constant");
        return x.error_t();
    }
    const v: i128 = if (got >= 0 and got <= types.max_int_bits) got as i128 else -1; // 越界的照下面报
    const signed = which == "signed";
    const min: i128 = if (signed) 2 else 1;
    if (v < min or v > types.max_int_bits) {
        report(
            x, "S007", b.args[1].span,
            $"'#Int' makes {if (signed) "i2" else "u1"} … {if (signed) "i" else "u"}{types.max_int_bits}, not {v} bits"
        );
        return x.error_t();
    }
    return x.tt().int_t(v as u32, signed, false);
}

// #Fixed(i32, 16)：二进制定点（数的类型 ④）——整数类型和小数的位数（0 … 位宽，有符号的少一位）
fn fixed_type(x: Ctx, n: *ast.Node, b: ast.BuiltinCall) *Type {
    if (b.args.len != 2) {
        report(x, "S010", n.span, $"'#Fixed' takes an integer type and the number of fraction bits: '#Fixed(i32, 16)'");
        return x.error_t();
    }
    const it = resolve_type(x, b.args[0]);
    if (is_error(it)) return it;
    if (!it.is_int() or it.data.int.is_size) {
        report(x, "S002", b.args[0].span, $"'#Fixed' is built on an integer type like i32 or u16, found {x.name(it)}");
        return x.error_t();
    }
    const r = type_int(x, b.args[1], x.tt().int_t(32, false, false));
    const got = r.v;
    if (got == null) {
        if (!r.failed)
            report(x, "S019", b.args[1].span, $"the fraction bits of '#Fixed' must be a compile-time constant");
        return x.error_t();
    }
    const f: i128 = if (got >= 0 and got <= 1 << 20) got as i128 else -1;
    const top: i128 = it.data.int.bits - (if (it.data.int.is_signed) 1 else 0);
    if (f < 0 or f > top) {
        report(x, "S007", b.args[1].span, $"'#Fixed({x.name(it)}, …)' takes 0 … {top} fraction bits, not {f}");
        return x.error_t();
    }
    return x.tt().fixed(it, f as u32);
}

// #GpuTexture(T[, 维度])：纹理（T 是分量的类型：f32、i32、u32；整数的只能 gpu.load，不能采样；维度 0 = 2D（默认）、1 = 3D、2 = 2D 数组、3 = 1D）；#GpuSampler()：采样器
// （std.gpu 的 Texture2D(T) / Texture3D(T) / Texture2DArray(T) / Sampler）
fn gpu_texture_type(x: Ctx, n: *ast.Node, b: ast.BuiltinCall) *Type {
    if (b.args.len != 1 and b.args.len != 2) {
        report(
            x, "S010", n.span,
            $"'#GpuTexture' takes the component type and optionally the dimension: '#GpuTexture(f32)'"
        );
        return x.error_t();
    }
    var dim: u8 = 0;
    if (b.args.len == 2) {
        dim = switch (b.args[1].data) {
            .int_lit => |t| if (t == "1") 1 else if (t == "2") 2 else if (t == "3") 3 else if (t == "4") 4 else 0,
            else => 0,
        };
    }
    const elem = resolve_type(x, b.args[0]);
    if (is_error(elem)) return elem;
    const ok = (elem.is_float() and elem.data.float.bits() == 32) or (elem.is_int() and elem.data.int.bits == 32);
    if (!ok) {
        report(x, "S002", b.args[0].span, $"a texture's components are f32, i32 or u32, found {x.name(elem)}");
        return x.error_t();
    }
    return x.tt().gpu_tex(elem, dim);
}

// #GpuBuffer(T, 可写[, uniform])：GPU 的存储缓冲（syntax.md 第 19.2 节；std.gpu 的 Buffer(T) / RwBuffer(T) / Uniform(T) 写成它）
fn gpu_buffer_type(x: Ctx, n: *ast.Node, b: ast.BuiltinCall) *Type {
    if ((b.args.len != 2 and b.args.len != 3)
            or b.args[1].data != .bool_lit
            or (b.args.len == 3 and b.args[2].data != .bool_lit)) {
        report(
            x, "S010", n.span,
            $"'#GpuBuffer' takes the element type and whether it's writable (and optionally whether it's a uniform block): '#GpuBuffer(f32, true)'"
        );
        return x.error_t();
    }
    const elem = resolve_type(x, b.args[0]);
    if (is_error(elem)) return elem;
    if (!elem.is_int()
            and !elem.is_float()
            and elem.data != .vector
            and elem.data != .struct_
            and elem.data != .array) {
        report(
            x, "S002", b.args[0].span, $"a GPU buffer holds numbers, vectors, arrays or structs, found {x.name(elem)}"
        );
        return x.error_t();
    }
    const uniform = b.args.len == 3 and b.args[2].data.bool_lit;
    if (uniform and b.args[1].data.bool_lit) {
        report(x, "S002", n.span, $"a uniform block is read-only");
        return x.error_t();
    }
    return x.tt().gpu_buffer(elem, b.args[1].data.bool_lit, uniform);
}

// #Vector(8, f32) / #Matrix(4, 4, f32)
fn vector_type(x: Ctx, n: *ast.Node, b: ast.BuiltinCall) *Type {
    const matrix = b.name == "Matrix";
    const dims: usize = if (matrix) 2 else 1;
    if (b.args.len != dims + 1) {
        if (matrix) {
            report(x, "S010", n.span, $"'#Matrix' takes rows, columns and the element type: '#Matrix(4, 4, f32)'");
        } else {
            report(x, "S010", n.span, $"'#Vector' takes a length and the element type: '#Vector(8, f32)'");
        }
        return x.error_t();
    }
    var lens = [2]u32{ 1, 1 };
    for i in [0..dims) {
        // 长度能写常量的名字（函数体里也能写局部常量：const n = #lanes(f32); #Vector(n, f32)），同数组的长度：usize；
        // 泛型函数的参数里写 $N：按实参推出来的（generic_calls.bsl 的 infer）
        var got: i512 = 0;
        if (b.args[i].data == .infer_type) {
            const name = b.args[i].data.infer_type;
            const bv = bound(x, name);
            if (bv == null or bv.* != .int) {
                report(x, "S026", b.args[i].span, $"'${name}' only goes in a generic function's parameter types");
                return x.error_t();
            }
            const ns = b.args[i].span;
            code_index.index_binding(
                x.c,
                .{ .unit = x.c.unit, .begin = ns.end - name.len as u32, .end = ns.end },
                name,
                bv.*
            ); // $N 的 N
            got = bv.int.v;
        } else {
            const r = type_int(x, b.args[i], x.tt().usize_t());
            const found_got = r.v;
            if (found_got == null) {
                if (!r.failed)
                    report(x, "S019", b.args[i].span, $"the length of '#{b.name}' must be a compile-time constant");
                return x.error_t();
            }
            got = found_got;
        }
        const v: i128 = if (got > 0 and got <= max_lanes) got as i128 else 0; // 越界的照下面报
        if (v <= 0 or v > max_lanes) {
            const what = if (!matrix) "length" else if (i == 0) "row count" else "column count";
            report(x, "S007", b.args[i].span, $"the {what} of '#{b.name}' is a constant from 1 to 256");
            return x.error_t();
        }
        lens[i] = v as u32;
    }
    const elem = resolve_type(x, b.args[dims]);
    if (is_error(elem)) return elem;
    if (!elem.is_int() and !elem.is_float() and (matrix or elem.data != .bool_)) {
        const holds = if (matrix) "integers or floats" else "integers, floats or bool";
        report(x, "S002", b.args[dims].span, $"'#{b.name}' holds {holds}, found {x.name(elem)}");
        return x.error_t();
    }
    if (elem.data == .float and elem.data.float == .f80) {
        report(
            x, "S002", b.args[dims].span,
            $"'#{b.name}' can't hold f80 (x87 values don't pack into vector registers); use f64 or f128"
        );
        return x.error_t();
    }
    if (lens[0] * lens[1] > max_lanes) {
        report(x, "S007", n.span, $"'#Matrix' holds at most 256 elements");
        return x.error_t();
    }
    return if (matrix) x.tt().vector(elem, lens[0] * lens[1], lens[0]) else x.tt().vector(elem, lens[0], 0);
}

// ---------------------------------------------------------------- 编译期的整数（表达式移植过来以前的最小版本）

// 快的那一步：字面量、泛型实例绑定的整数，和它们的 + - * / % << >> & | ^ 和取负；算不了的给 null（调用方再照表达式查）
fn const_int(x: Ctx, n: *ast.Node, depth: u32) ?i128 {
    if (depth > 64) return null;
    switch (n.data) {
        .int_lit => |s| return parse_int(s),
        .char_lit => |ch| return ch as i128,
        .ident => |name| {
            const b = bound(x, name) ?? return null;
            return switch (b.*) {
                .int => |iv| iv.v,
                else => null,
            };
        },
        .unary => |u| {
            const v = const_int(x, u.operand, depth + 1) ?? return null;
            return if (u.op == .minus) -v else if (u.op == .tilde) ~v else null;
        },
        .binary => |b| {
            const l = const_int(x, b.lhs, depth + 1) ?? return null;
            const r = const_int(x, b.rhs, depth + 1) ?? return null;
            const big: i128 = 1 << 100; // 超出的不算（留给表达式那一步：溢出要按类型报）
            if (l > big or l < -big or r > big or r < -big) return null;
            const lim: i128 = 1 << 60;
            return switch (b.op) {
                .plus => l + r,
                .minus => l - r,
                .star => if (l > lim or l < -lim or r > lim or r < -lim) null else l * r,
                .slash => if (r == 0) null else l / r,
                .percent => if (r == 0) null else l % r,
                .shl => if (r < 0 or r > 64) null else l << (r as u7),
                .shr => if (r < 0 or r > 127) null else l >> (r as u7),
                .amp => l & r,
                .pipe => l | r,
                .caret => l ^ r,
                else => null,
            };
        },
        .builtin_call => |bc| { // #bits(T) / #size_of(T) / #align_of(T)：签名、@align 里按泛型实参的类型算（#Int(.unsigned, 2 * #bits(T))）
            if (bc.args.len != 1 or (bc.name != "bits" and bc.name != "size_of" and bc.name != "align_of")) return null;
            const t = resolve_type(x, bc.args[0]);
            if (is_error(t)) return null;
            if (bc.name == "size_of") return types.type_size(&x.c.w.types.layout, t) as i128;
            if (bc.name == "align_of") return types.type_align(&x.c.w.types.layout, t) as i128;
            if (types.int_repr(t)) |it| return it.data.int.bits as i128;
            if (t.is_float()) return t.data.float.bits() as i128;
            if (t.is_decimal()) return t.data.decimal.bits() as i128;
            if (types.packed_int(t)) |it| return it.data.int.bits as i128;
            return if (t.data == .bool_) 1 else null;
        },
        else => return null,
    }
}

// 整数字面量的原样（带 _ 和 0x / 0o / 0b）；装不进 i128 给 null
fn parse_int(s: []const u8) ?i128 {
    return fmt.parse_int(i128, s, 0) catch return null;
}

// ---------------------------------------------------------------- 泛型类型的实例

// “'PriorityQueue' takes 1 parameter (T)”
fn takes_types(a: mem.Allocator, v: *const ast.VarDecl) []const u8 {
    var names: []const u8 = "";
    for p in v.params { names = fmt.alloc_print(a, $"{names}{if (names.len == 0) "" else ", "}{p.name}"); }
    return fmt.alloc_print(
        a, $"'{v.name}' takes {v.params.len} parameter{if (v.params.len == 1) "" else "s"} ({names})"
    );
}

// PriorityQueue(Job, less).init(a)、PriorityQueue(Job, void, less).init(a, {})（C++、Zig 把比较写在类型里）：
// 比较是给 init 的，PriorityQueue(Job).init(less)；字段的类型只去掉多的
fn order_to_init(x: Ctx, args: []*ast.Node) void {
    const c = x.c;
    const text = c.w.prog.units.items[c.unit].text;
    const first = args[0].span;
    const order = args[args.len - 1].span;
    const less = text[order.begin as usize .. order.end as usize];
    const rest = text[order.end as usize ..];
    const tail = rest.strip_prefix(").init(") ?? {
        c.fix(
            "leave the comparison to init: 'PriorityQueue(T).init(less)'",
            .{ .unit = c.unit, .begin = first.end, .end = order.end }, ""
        );
        return;
    };
    const close = tail.index_of(")") ?? return;
    if (tail[0..close].contains("(") or less.contains("\n")) return;
    const end = order.end + (").init(".len + close + 1) as u32;
    const new = fmt.alloc_print(c.al(), $").init({less})");
    c.fix(
        fmt.alloc_print(c.al(), $"give the comparison to init: '{new[1..]}'"),
        .{ .unit = c.unit, .begin = first.end, .end }, new
    );
}

// RawList(u32)、geo.Pair(i32, u8)：实参在调用方这里算，实例在模板所在的模块里造
pub fn instantiate_type(x: Ctx, s: *Symbol, args: []*ast.Node, at: ast.Span) *Type {
    const v = s.decl.!.data.var_decl;
    if (args.len > v.params.len) {
        report(x, "S010", at, $"{takes_types(x.al(), v)}, got {args.len}");
        if (v.name == "PriorityQueue" and args.len in [2..3]) order_to_init(x, args);
        const unit = x.c.w.mods[s.owner].unit;
        if (reflect.doc_at(x, unit, v.name_span.begin)) |says|
            x.c.note(x.c.at_unit(unit, v.name_span), fmt.alloc_print(x.al(), $"'{v.name}': {says.headline()}"));
        return x.error_t();
    }
    var given: RawList(hir.Value) = .{};
    defer given.deinit(x.al());
    // 前面的类型实参绑上，后面参数的类型能用它们（comptime edges: []const Edge(S, E)）
    const env = mem.create(x.al(), hir.Env);
    env.* = .{};
    const decl_ctx = Ctx{ .c = &x.c.w.mods[s.owner], .env };
    for arg, i in args, [0..) {
        const p = v.params[i];
        if (is_type_kw(p.ty)) {
            var t = pointee(x, arg);
            if (x.c.w.guessing and types.has_error(t)) t = code_index.unknown_type(x.c); // 别的参数是知道的：照样造
            if (is_error(t)) {
                index_rest(x, v.params, args, i + 1);
                return t;
            }
            given.push(x.al(), .{ .ty = t });
            env.put(x.al(), p.name, .{ .ty = t });
        } else {
            // 参数写了类型（不带 $T）时照它查实参：.{ .closed, .open, .opened } 里的 .closed 要它落地
            var want: ?*Type = null;
            if (p.ty != null and !has_infer(p.ty)) {
                const w = x.c.w;
                const mark = w.mark();
                const t = resolve_type(decl_ctx, p.ty);
                if (w.errors != mark.errors or is_error(t)) w.rewind(mark) else want = t;
            }
            const val = comptime_value(x, arg, want) ?? {
                index_rest(x, v.params, args, i + 1);
                return x.error_t();
            };
            given.push(x.al(), val);
            env.put(x.al(), p.name, val);
        }
    }
    const inst = type_instance(&x.c.w.mods[s.owner], v, &given, x.c.at(at));
    settle_idle(x.c.w); // 函数体里写的实例：没有外层的声明替它解析
    return inst;
}

// LSP：前面的实参出了错、实例造不出来了，后面写的类型实参照样解析一遍（HashMap(FieldType(Row, key), Row) 里后一个 Row：
// 只为登记，着色、跳转；报的错丢掉）
fn index_rest(x: Ctx, params: []const ast.Param, args: []*ast.Node, from: usize) void {
    const w = x.c.w;
    if (w.opts.index == null) return;
    const mark = w.mark();
    for arg, i in args, [0..) {
        if (i >= from and i < params.len and is_type_kw(params[i].ty)) _ = pointee(x, arg);
    }
    w.rewind(mark);
}

// 类型构造器的编译期实参：整数、bool、字符串，或者由它们（和类型、枚举成员）组成的结构体、数组、元组（写字面量、常量的名字、
// 编译期的式子都行；函数体里能用局部常量）。复合的按渲染出的键分实例（同函数的 comptime 参数，fsm.Machine 的转移表、ecs.World 的类型元组）
fn comptime_value(x: Ctx, n: *ast.Node, want: ?*Type) ?hir.Value {
    switch (n.data) {
        .bool_lit => |b| if (want == null or want.data == .bool_) return .{ .bool_ = b },
        .string_lit => |s| if (want == null or want.data == .slice)
            return .{ .str = .{ .text = s, .at = x.c.at(n.span) } },
        else => {},
    }
    if (want == null or want.is_int()) {
        if (const_int(x, n, 0)) |v| return .{ .int = .{ .v, .ty = x.tt().untyped_int_t } };
    }
    const errors = x.c.w.errors;
    const e = ct_known(if (x.scope) |sb| expr(sb, n, want) else check_outside(x, n, want));
    if (x.c.w.errors != errors) return null; // 实参里有报过错的（.{ .a, .go, .d } 写错了名字）：不造实例，错不往里面带
    switch (e.data) {
        .int => |v| return .{ .int = .{ .v = v as i128, .ty = x.tt().untyped_int_t } },
        .bool_ => |v| return .{ .bool_ = v },
        .str => |t| return .{ .str = .{ .text = t, .at = x.c.at(n.span) } },
        else => {},
    }
    if (is_error(e.ty)) return null;
    if (is_constant(e) and has_key(e)) return .{ .expr = e };
    report(
        x, "S019", n.span,
        $"a type's compile-time argument must be known when compiling: an integer, a bool, a string, or a struct / array / tuple built from them"
    );
    return null;
}

// 类型里的编译期整数（数组和 #Vector 的长度、#Int 的位数、#Fixed 的小数位）：函数体里能写局部常量，函数体以外照全局常量的初值算
fn type_int(x: Ctx, n: *ast.Node, want: *Type) ConstInt {
    return if (x.scope) |sb| const_int_in(sb, n, want) else const_int_of(x, n, want);
}

// 泛型拿越来越大的实参实例化自己（S028）：最多套几层（实参里套着的、正在一层层解析的；仓库和 basalt-query 里最多 6 层，
// 2026-12-21 量的）、实参写出来最长多少（越来越长的常量）
const max_instance_key = 16384;
const max_instance_depth = 64;
pub const max_made_depth = 24; // 类型函数：一层要在解释器里跑一遍，栈用得多

// 一个实参里最多套着几层泛型实例（编译期常量里放着的类型也算）
fn value_depth(v: hir.Value) u32 {
    return switch (v) {
        .ty => |t| #max(types.instance_depth(t), types.wraps(t) / 4), // P(*T) 里再造 P(*T)：长出来的是一串指针
        .expr => |e| const_depth(e),
        else => 0,
    };
}

fn const_depth(e: *const hir.Expr) u32 {
    var d = types.instance_depth(e.ty);
    switch (e.data) {
        .type_value => |t| d = #max(d, types.instance_depth(t)),
        .opt_wrap, .const_slice => |x| d = #max(d, const_depth(x)),
        .struct_init, .array_init => |xs| {
            for x in xs { d = #max(d, const_depth(x)); }
        },
        .union_init => |u| {
            if (u.payload) |x| d = #max(d, const_depth(x));
        },
        else => {},
    }
    return d;
}

pub fn env_depth(env: *const hir.Env) u32 {
    var d: u32 = 0;
    for *kv in env.items { d = #max(d, value_depth(kv.value)); }
    return d + 1;
}

// 套了 deep 层、实参写出来 long 个字符的实例还造不造：太深、太长是没完没了地造自己，报一条，是 true
pub fn keeps_growing(
    m: *Checker, name: []const u8, deep: u32, long: usize, at: Span, most: u32 = max_instance_depth
) bool {
    if (deep <= most and long <= max_instance_key) return false;
    for *d in m.w.diags.items { // 停下来往回走的时候又碰到同一处（F(F(T)) 的里头、外头那个）
        if (d.code == "S028" and d.span.unit == at.unit and d.span.begin < at.end and at.begin < d.span.end)
            return true;
    }
    const how = if (deep > most) fmt.alloc_print(m.al(), $"{deep} generics deep")
        else fmt.alloc_print(m.al(), $"{long} characters");
    m.err(
        "S028", at,
        fmt.alloc_print(
            m.al(), $"the arguments of '{name}' keep growing ({how}): a generic that instantiates itself without end?"
        )
    );
    return true;
}

// 按实参造（或者找到造过的）类型的实例：少了的参数用默认值（能用前面的参数）
pub fn type_instance(m: *Checker, v: *ast.VarDecl, given: *RawList(hir.Value), at: Span) *Type {
    const tt = m.w.types;
    const decl = v.value ?? return tt.error_t;
    if (decl.data != .container_type) {
        m.err(
            "S005", m.at(v.name_span),
            "a type constructor makes a struct, a union or an enum: 'const RawList(T: type) = struct { … };' (type functions come with comptime)"
        );
        return tt.error_t;
    }
    const env = mem.create(m.al(), hir.Env);
    env.* = .{};
    const x = Ctx{ .c = m, .env };
    for p, i in v.params, [0..) {
        var b: hir.Value = undefined;
        if (i < given.items.len) {
            b = given.items[i];
        } else {
            const dv = p.value;
            if (dv == null) {
                m.err(
                    "S010", at,
                    fmt.alloc_print(m.al(), $"{takes_types(m.al(), v)}, got {given.items.len}")
                );
                return tt.error_t;
            }
            if (is_type_kw(p.ty)) {
                b = .{ .ty = resolve_type(x, dv) };
            } else {
                const found_b = comptime_value(
                    x, dv, if (p.ty != null and !has_infer(p.ty)) resolve_type(x, p.ty) else null
                );
                if (found_b == null) return tt.error_t;
                b = found_b;
            }
            given.push(m.al(), b);
        }
        if (b == .int and !is_type_kw(p.ty) and !has_infer(p.ty))
            b = .{ .int = .{ .v = b.int.v, .ty = resolve_type(x, p.ty) } }; // 落到参数的类型上
        // comptime table: $T：按常量的类型绑 T
        if (b == .expr and p.ty != null and p.ty.data == .infer_type)
            env.put(m.al(), p.ty.data.infer_type, .{ .ty = b.expr.ty });
        env.put(m.al(), p.name, b);
    }
    // 实参里带着报过错的类型不造实例：错报过了，造出来里面的错一层层放大
    for b in given.items {
        if (b == .ty and types.has_error(b.ty)) return tt.error_t;
    }
    var tmp = mem.Arena.init(mem.c_allocator()); // 键在这里拼，查到就不要了（同 generic_calls.bsl 的 fn_instance）
    defer tmp.deinit();
    const ta = tmp.allocator();
    const full = args_text(ta, given.items, true);
    var depth: u32 = 1;
    for b in given.items {
        depth = #max(depth, value_depth(b) + 1);
    }
    if (keeps_growing(m, v.name, #max(depth, m.w.instancing + 1), full.len, at)) return tt.error_t;
    const key_args = types.bounded(ta, full);
    const addr: u64 = #int_from_ptr(v);
    const looked = fmt.alloc_print(ta, $"{addr}{key_args}");
    if (m.instances.get(looked)) |t| return t;
    const key = mem.dupe(m.al(), u8, looked);
    const display = fmt.alloc_print(m.al(), $"{v.name}{args_text(ta, given.items, false)}");
    const t = new_named(m, decl, display, v.name_span);
    const nd = t.named().!;
    nd.name = fmt.alloc_print(m.al(), $"{prefixed(m, v.name)}{key_args}");
    nd.env = env;
    nd.depth = depth;
    nd.site = at;
    nd.ctor = v;
    nd.attrs = v.attrs;
    m.instances.put(m.al(), key, t);
    m.made_types.push(m.al(), t);
    m.w.instancing += 1;
    defer m.w.instancing -= 1;
    resolve_named(m, t);
    return t;
}

// 实例的名字：key 时用 type_key（不会撞），显示用 basalt 的写法（太长的截短）
pub fn args_text(a: mem.Allocator, args: []const hir.Value, key: bool) []const u8 {
    var out = List(u8).init(a);
    out.push('(');
    for b, i in args, [0..) {
        if (i != 0) out.append_slice(", ");
        out.append_slice(value_text(a, b, key));
    }
    out.push(')');
    return out.to_owned_slice();
}

fn value_text(a: mem.Allocator, b: hir.Value, key: bool) []const u8 {
    const s: []const u8 = switch (b) {
        .ty => |t| return if (key) types.type_key(a, t) else types.shown(a, types.type_name(a, t)),
        .str => |sv| {
            const str = sv.text;
            return if (key or str.len <= 24) fmt.alloc_print(a, $"\"{str}\"")
                else fmt.alloc_print(a, $"\"{str[0..21]}…\"");
        },
        .int => |iv| if (if (key) null else named_member(iv.ty, iv.v)) |m| fmt.alloc_print(a, $".{m}")
            else fmt.alloc_print(a, $"{iv.v}"),
        .bool_ => |v| if (v) "true" else "false",
        .expr => if (key) (const_key(a, b.expr) ?? "?") else short_const(a, b.expr),
    };
    return if (!key and s.len > 24) fmt.alloc_print(a, $"{s[0..21]}…") else s;
}

// 实例名里复合的编译期实参（报错、悬停、调用栈里看的）：装得下的原样写，&.{ 1, 3, 5 }；长的、里面还有别的写成 .{…}、&.{…}；别的照类型名
fn short_const(a: mem.Allocator, e: *const hir.Expr) []const u8 {
    return switch (e.data) {
        .struct_init, .array_init => |xs| {
            var all = List([]const u8).init(a);
            defer all.deinit();
            for x in xs { all.push(plain_const(a, x) ?? return ".{…}"); }
            const text = fmt.alloc_print(a, $".{{ {all.items.join(a, ", ")} }}");
            return if (xs.len != 0 and text.len <= 23) text else ".{…}"; // 前面还可能有个 &
        },
        .const_slice => |x| fmt.alloc_print(a, $"&{short_const(a, x)}"),
        else => fmt.alloc_print(a, $"{types.type_name(a, e.ty)}{{…}}"),
    };
}

fn plain_const(a: mem.Allocator, e: *const hir.Expr) ?[]const u8 {
    return switch (e.data) {
        .int => |v| if (named_member(e.ty, v)) |m| fmt.alloc_print(a, $".{m}") else fmt.alloc_print(a, $"{v}"),
        .bool_ => |v| if (v) "true" else "false",
        .str => |s| fmt.alloc_print(a, $"\"{s}\""),
        else => null,
    };
}

// 常量有没有键（const_key 给不给得出）：只问能不能当编译期实参时用，不拼文字
pub fn has_key(e: *const hir.Expr) bool {
    return switch (e.data) {
        .int, .float, .float_bits, .rat, .bool_, .str, .undef, .opt_none, .type_value, .error_const, .fn_ref => true,
        .opt_wrap, .const_slice => |x| has_key(x),
        .struct_init, .array_init => |xs| {
            for x in xs { if (!has_key(x)) return false; }
            return true;
        },
        .union_init => |u| if (u.payload) |x| has_key(x) else true,
        else => false,
    };
}

// 编译期常量的键：类型和每个值（两个常量的键一样就是同一个值）；有渲染不了的（指针这些）给空。
// 整棵常量写进一份缓冲（查询的计划当实参时一个键几十 KB：一层层拼的话每层都拷一遍）
pub fn const_key(a: mem.Allocator, e: *const hir.Expr) ?[]const u8 {
    var out = KeyOut{ .a };
    if (!write_const_key(&out, e)) {
        out.buf.deinit(a);
        return null;
    }
    return out.buf.to_owned_slice(a);
}

const KeyOut = struct {
    a: mem.Allocator,
    buf: RawList(u8) = .{},

    pub fn write(self: *KeyOut, bytes: []const u8) !void {
        self.buf.append_slice(self.a, bytes);
    }

    fn add(self: *KeyOut, s: fmt.Interp) void {
        #write(self as io.Writer, s) catch {};
    }

    fn ty(self: *KeyOut, t: *const Type) void {
        types.type_key_into(self.a, &self.buf, t);
    }
};

fn write_const_key(out: *KeyOut, e: *const hir.Expr) bool {
    switch (e.data) {
        .int => |v| {
            out.ty(e.ty);
            out.add($":{v}");
        },
        .float => |v| {
            out.ty(e.ty);
            out.add($":{#bit_cast(u64, v):x}");
        },
        .float_bits => |v| {
            out.ty(e.ty);
            out.add($":{v:x}");
        },
        .rat => |r| {
            out.ty(e.ty);
            out.add($":{r.num.digits(16, false)}/{r.den.digits(16, false)}{if (r.num.neg) "-" else ""}");
        },
        .bool_ => |v| out.add($"{if (v) "true" else "false"}"),
        .str => |v| out.add($"\"{v}\"#{v.len}"),
        .undef => out.add($"undefined"),
        .opt_none => {
            out.ty(e.ty);
            out.add($":null");
        },
        .type_value => |t| {
            out.add($"type:");
            out.ty(t);
        },
        .error_const => |n| out.add($"error.{n}"),
        .fn_ref => |f| out.add($"fn:{f.symbol}"),
        .opt_wrap, .const_slice => |x| {
            out.ty(e.ty);
            out.add($"(");
            if (!write_const_key(out, x)) return false;
            out.add($")");
        },
        .struct_init, .array_init => |xs| {
            out.ty(e.ty);
            out.add($"{{");
            for x, i in xs, [0..) {
                if (i != 0) out.add($",");
                if (!write_const_key(out, x)) return false;
            }
            out.add($"}}");
        },
        .union_init => |u| {
            out.ty(e.ty);
            out.add($".{u.variant}(");
            if (u.payload) |x| {
                if (!write_const_key(out, x)) return false;
            }
            out.add($")");
        },
        else => return false,
    }
    return true;
}

// ---------------------------------------------------------------- 具名类型

fn new_named(c: *Checker, decl: *ast.Node, display: []const u8, name_span: ast.Span) *Type {
    const tt = c.w.types;
    const t = switch (decl.data.container_type.kind) {
        .struct_ => tt.new_struct(),
        .enum_ => tt.new_enum(),
        .union_ => tt.new_union(),
    };
    const nd = t.named().!;
    nd.decl = decl;
    nd.display = display;
    nd.name = prefixed(c, display);
    nd.span = decl.span;
    nd.name_span = name_span;
    nd.unit = c.unit;
    return t;
}

// 先定字段 / 成员 / 变体，再定方法的签名（方法里可能用到这个类型自己）
// 具名类型先解析完（它的 @derive 生成的方法用到前要有）
pub fn named_ready(w: *World, t: *Type) void {
    const nd = t.named() ?? return;
    if (nd.state == .unresolved) resolve_named(&w.mods[nd.unit], t);
}

fn resolve_named(c: *Checker, t: *Type) void {
    const nd = t.named().!;
    if (nd.state != .unresolved) return;
    nd.state = .resolving;
    c.w.resolving_types += 1;
    const x = Ctx.in_type(c.w, t);
    nd.partial = true;
    // 类型里的 const / var / 套的类型先登记（用到才解析）：字段的类型里能直接写后面声明的里层类型；枚举先定成员（登记时查重名）
    switch (t.data) {
        .struct_ => |st| {
            register_member_vars(x, t);
            resolve_fields(x, t, st);
        },
        .enum_ => |et| {
            resolve_members(x, t, et);
            register_member_vars(x, t);
        },
        .union_ => |ut| {
            register_member_vars(x, t);
            resolve_variants(x, t, ut);
        },
        else => {},
    }
    nd.partial = false;
    resolve_type_decls(x, t);
    nd.state = .resolved;
    delegates(x, t); // 自己写了的方法都登记了：它们不生成
    apply_type_attrs(x, t);
    // 排着的默认值最后算：算的时候会查别的函数、解析别的类型，那里可能要用这个类型 @derive 出来的 ==、哈希
    c.w.resolving_types -= 1;
    if (c.w.resolving_types == 0) {
        run_late_signatures(c.w);
        run_late_defaults(c.w);
    }
    settle_idle(c.w);
    if (nd.decl) |d| { // 类型里的 comptime { … }：排上，函数体都查完以后跑（run_type_blocks）
        if (d.data == .container_type) {
            var k: usize = 0;
            for n in d.data.container_type.decls {
                if (n.data != .comptime_expr) continue;
                c.w.type_blocks.push(c.w.a, .{ .ty = t, .node = n, .index = k });
                k += 1;
            }
        }
    }
}

// 类型声明上的属性（类型解析完、方法都登记了以后）：@layout、@align 的位置、@flags 的位置；@derive 和 GPU 的布局是那一步
//（@flags 在排成员时、结构体的 @align 在排字段时就用了）
fn apply_type_attrs(x: Ctx, t: *Type) void {
    const nd = t.named().!;
    var udas = List(*hir.Expr).init(x.al());
    for a in nd.attrs {
        if (a.name == "derive") {
            derive(x, t, a);
        } else if (a.name == "flags") {
            if (t.data != .enum_) report(x, "S025", nd.span, $"'@flags' applies to enums");
        } else if (a.name == "layout") {
            layout_attr(x, t, a);
        } else if (a.name == "deprecated") {
            // 用到时警告（S105）：那一步
        } else if (a.name == "also_called") {
            also_called(x, a);
        } else if (a.name == "instead") {
            written_instead(x, a);
        } else if (a.name == "align") {
            if (t.data != .struct_) report(x, "S025", a.span, $"'@align' on a type applies to structs");
        } else if (user_attr(x, a, "a type")) |v| {
            udas.push(v);
        }
    }
    nd.udas = udas.to_owned_slice();
}

// @layout(.std430 / .std140 / .scalar)：每个字段在我们这边内存里的样子要和 GPU 上的一样（不一样的报错、说改成什么），才能整块拷给 GPU
fn gpu_layout_attr(x: Ctx, t: *Type, rule: u8, at: ast.Span) void {
    const st = t.data.struct_;
    const name = if (rule == 1) "std430" else if (rule == 2) "std140" else "scalar";
    var aligned = st.align != 0;
    for f in st.fields.items { aligned = aligned or f.align != 0; }
    if (aligned) {
        report(
            x, "S025", at,
            $"'@layout(.{name})' places every field by the GPU's rules; '@align' doesn't apply to it or its fields"
        );
        return;
    }
    var ok = true;
    for f in st.fields.items {
        if (gpu_why(x, f.ty, rule, name)) |w| {
            report(x, "S002", f.span, $"'{f.name}' in a '@layout(.{name})' struct: {w}");
            ok = false;
        }
    }
    if (ok) st.gpu = rule;
}

// 不对的说明（null 是对的）：t 在 GPU 上的样子要和我们这边一样
fn gpu_why(x: Ctx, t: *Type, rule: u8, name: []const u8) ?[]const u8 {
    if (t.data == .bool_) return "a GPU's bool is 4 bytes: use u32";
    if (t.is_int() or t.is_float() or t.data == .enum_) return null;
    switch (t.data) {
        .vector => |v| {
            if (v.rows == 0)
                return if (v.len <= 4 and v.elem.data != .bool_) null else "a GPU vector has 2 to 4 number lanes";
            const g = types.gpu_slot(t, rule);
            const here = types.type_size(&x.c.w.types.layout, t);
            if (g.size != here)
                return fmt.alloc_print(
                    x.al(),
                    $"the GPU pads each column of {x.name(t)} ({g.size} bytes there, {here} here): use 4 rows (#Matrix(4, …))"
                );
            return null;
        },
        .array => |a| {
            if (gpu_why(x, a.elem, rule, name)) |inner| return inner;
            const stride = types.gpu_slot(t, rule).size / #max(1, a.len);
            const here = types.type_size(&x.c.w.types.layout, a.elem);
            if (stride != here) {
                const hint = if (rule == 2) ": std140 pads array elements to 16 bytes, use an array of #Vector(4, …)"
                    else "";
                return fmt.alloc_print(
                    x.al(), $"the GPU puts the elements of {x.name(t)} every {stride} bytes ({here} here){hint}"
                );
            }
            return null;
        },
        .struct_ => |s| return if (s.gpu == rule) null
            else fmt.alloc_print(x.al(), $"a struct inside needs '@layout(.{name})' too"),
        else => return fmt.alloc_print(
            x.al(), $"{x.name(t)} can't go into a GPU buffer (numbers, vectors, matrices, arrays and structs of them)"
        ),
    }
}

// @layout(.packed)：按字节紧排（字段只收标量、数组和别的紧排的结构体；字段不能取地址，地址可能没对齐）；
// @layout(.std430 / .std140 / .scalar)：按 GPU 缓冲的规则排，那一步
fn layout_attr(x: Ctx, t: *Type, a: ast.Attr) void {
    const nd = t.named().!;
    const el: ?[]const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else null;
    const kind = el ?? "";
    if (kind != "packed" and kind != "std430" and kind != "std140" and kind != "scalar") {
        const as_c = kind in .{ "c", "C", "extern", "extern_", "sequential", "Sequential" }; // repr(C)、StructLayout
        const how = if (as_c) "a struct is laid out like C's already: drop '@layout'"
            else "'@layout' takes .packed (bytes without padding), .std430, .std140 or .scalar (laid out like a GPU buffer)";
        report(x, "S025", a.span, $"{how}");
        return;
    }
    if (t.data != .struct_ or container(t).packed) {
        const msg = if (t.data == .struct_) "a 'packed struct(…)' is laid out by bits already; '@layout' doesn't apply to it"
            else "'@layout' applies to structs";
        report(x, "S025", nd.span, $"{msg}");
        return;
    }
    if (kind != "packed") {
        gpu_layout_attr(x, t, if (kind == "std430") 1 else if (kind == "std140") 2 else 3, nd.span);
        return;
    }
    const st = t.data.struct_;
    var ok = true;
    var aligned = st.align != 0;
    for f in st.fields.items { aligned = aligned or f.align != 0; }
    if (aligned) {
        report(
            x, "S025", nd.span,
            $"'@layout(.packed)' packs bytes without padding; '@align' doesn't apply to it or its fields"
        );
        ok = false;
    }
    for f in st.fields.items {
        if (!byte_packable(f.ty)) {
            report(
                x, "S002", f.span,
                $"a '@layout(.packed)' struct's field is a number, bool, enum, pointer, array or another packed struct; '{f.name}' is {x.name(f.ty)}"
            );
            ok = false;
        }
    }
    st.byte_packed = ok;
}

fn byte_packable(t: *const Type) bool {
    if (t.is_int() or t.is_float() or t.data == .bool_ or t.data == .enum_ or t.data == .pointer) return true;
    return switch (t.data) {
        .array => |arr| byte_packable(arr.elem),
        .struct_ => |s| s.byte_packed or s.backing != null,
        else => false,
    };
}

fn container(t: *Type) *ast.Container {
    return t.named().!.decl.!.data.container_type;
}

pub fn has_member(t: *Type, n: []const u8) bool {
    return switch (t.data) {
        .struct_ => |st| st.field_index(n) != null,
        .enum_ => |et| et.member_index(n) != null,
        .union_ => |ut| ut.variant_index(n) != null,
        else => false,
    };
}

// pub const capacity: usize = 4; pub const Item = T; pub const Guard = struct { … };：先登记，用到时解析
fn register_member_vars(x: Ctx, t: *Type) void {
    const nd = t.named().!;
    for d in container(t).decls {
        if (d.data != .var_decl) continue;
        const v = d.data.var_decl;
        if (t.data is .enum_ et) {
            if (et.member_index(v.name)) |i| { // .red 就含糊了
                report(
                    x, "S003", et.members.items[i].span,
                    $"'{v.name}' is both a member and a declaration of '{nd.display}' ('.{v.name}' would be ambiguous)"
                );
                continue;
            }
        }
        if (member_declared(t, v.name)) {
            report(x, "S003", v.name_span, $"'{v.name}' is declared twice in '{nd.display}'");
            continue;
        }
        nd.members.push(x.al(), .{
            .name = v.name,
            .kind = .global,
            .decl = d,
            .is_pub = v.is_pub,
            .owner = x.c.unit,
            .span = x.c.at(v.name_span)
        });
    }
}

fn member_declared(t: *Type, name: []const u8) bool {
    for m in t.named().!.members.items {
        if (m.name == name) return true;
    }
    return false;
}

// 类型里的常量、变量、类型别名：在类型所在的模块里、带着实例的绑定解析；没有是 null
pub fn type_member(w: *World, t: *Type, name: []const u8) ?*Symbol {
    const nd = t.named() ?? return null;
    named_ready(w, t); // 同 method_of：T.Summary 的 T 可能还只是对象
    for *s in nd.members.items {
        if (s.name == name) {
            resolve_member(w, t, s);
            return s;
        }
    }
    return null;
}

fn resolve_member(w: *World, t: *Type, s: *Symbol) void {
    if (s.state == .done) return;
    const x = Ctx.in_type(w, t);
    if (s.state == .resolving) {
        if (s.global != null and s.global.ty != null) return; // 写了类型、初值查到一半：能取地址了（同 resolve_symbol）
        report(x, "S015", s.decl.!.span, $"this declaration depends on itself");
        return;
    }
    s.state = .resolving;
    const v = s.decl.!.data.var_decl;
    if (v.is_const and v.ty == null and v.value != null and v.value.data == .container_type) {
        // pub const Guard = struct { … };：类型里套的类型（Mutex.Guard）。泛型实例里的带着实例的绑定，名字跟着实例
        const nd = t.named().!;
        const nt = new_named(x.c, v.value, fmt.alloc_print(x.al(), $"{nd.display}.{v.name}"), v.name_span);
        const inner = nt.named().!;
        inner.name = fmt.alloc_print(x.al(), $"{nd.name}.{v.name}");
        inner.env = x.env;
        inner.attrs = v.attrs; // @derive、@layout 这些，同模块级的（原来没带过来：类型里套的类型写了 @derive(.eq) 也用不了 ==）
        inner.outer = t; // 它里面直接写的名字也查外面的类型（self: *Guard）
        s.kind = .type;
        s.ty = nt;
        s.state = .done; // 它的方法里又写到它自己：先登记好
        code_index.index_decl(x.c, x.c.at(v.name_span), v.name, code_index.kind_of_type(nt), false);
        resolve_named(x.c, nt);
    } else {
        const alias: ?*Type = if (v.is_const and v.ty == null) const_alias(x, v) else null;
        if (alias != null) {
            s.kind = .type;
            s.ty = alias;
            code_index.index_decl(x.c, x.c.at(v.name_span), v.name, code_index.kind_of_type(alias), false);
        } else {
            resolve_global(x, s, t);
        }
    }
    s.state = .done;
}

pub const LateDefault = struct { x: Ctx, st: *types.StructInfo, index: usize, node: *ast.Node };

// 排队的默认值：最外层的类型解析完了再查。写成 .{ … }、comptime f(T) 的要用到别的类型，那会儿它们可能正解析到一半
//（A 的字段 → … → B，B 又按值放着 A），现在查会少字段
fn run_late_defaults(w: *World) void {
    if (w.settling) return; // 算一个默认值时又解析了类型：它们的排在后面，别套着算（会用到正查到一半的函数）
    w.settling = true;
    defer w.settling = false;
    while (w.late_defaults_run < w.late_defaults.items.len) { // 查的时候可能又解析出新的类型、接着排
        w.late_defaults_run += 1;
        settle_default(w, w.late_defaults_run - 1);
    }
}

// 定签名会算参数的默认值（names: *const Names = &english），那里又可能解析类型、走回这里：不套着跑，外面那层会接着拿。
// 全局的初值查到一半时也不跑：等着的签名里可能正好拿它当默认值，那会儿它还不知道自己的类型，会误报“自己依赖自己”
fn run_late_signatures(w: *World) void {
    if (w.settling_sigs or w.initing > 0) return;
    w.settling_sigs = true;
    defer w.settling_sigs = false;
    var i: usize = 0;
    while (i < w.late_signatures.items.len) : (i += 1) settle_signature(w, w.late_signatures.items[i]); // 定的时候可能又排上新的
    w.late_signatures.clear();
}

fn settle_default(w: *World, at: usize) void {
    const d = w.late_defaults.items[at];
    const f = &d.st.fields.items[d.index];
    if (f.late == 0) return;
    f.late = 0;
    field_default(d.x, f, d.node);
}

/// 第 i 个字段的默认值，没写是 null；还在排队的当场算出来
pub fn default_of(w: *World, st: *types.StructInfo, i: usize) ?*hir.Expr {
    const f = &st.fields.items[i];
    if (f.late != 0) settle_default(w, f.late - 1);
    return st.fields.items[i].default;
}

// 默认值里造了结构体（.{ … }、T{ … }）；数、null、.红 这些不看类型的字段
fn builds_value(n: *const ast.Node) bool {
    return switch (n.data) {
        .int_lit, .float_lit, .bool_lit, .string_lit, .null_lit, .enum_lit, .undefined_lit => false,
        else => true
    };
}

fn resolve_fields(x: Ctx, t: *Type, st: *types.StructInfo) void {
    const nd = t.named().!;
    const decl = container(t);
    for a in nd.attrs { // 类型上的 @align(n)：布局算大小时就要
        if (a.name == "align") st.align = attr_align(x, a);
    }
    for f in decl.fields {
        if (st.field_index(f.name) != null) {
            report(x, "S003", f.span, $"field '{f.name}' is declared twice");
            continue;
        }
        check_field_name(x.c, f.name, x.c.at(f.span));
        var sf = types.StructField{ .name = f.name, .ty = type_of_field(x, t, f, f.ty), .span = f.span };
        if (contains_by_value(sf.ty, t)) {
            report(
                x, "S015", f.span, $"'{nd.display}' contains itself by value through field '{f.name}'; use a pointer"
            );
            sf.ty = x.error_t();
        }
        var udas = List(*hir.Expr).init(x.al());
        for a in f.attrs {
            if (a.name == "deprecated") {
                sf.deprecated = deprecation(x, a);
            } else if (a.name == "align") {
                sf.align = attr_align(x, a);
            } else if (a.name == "arena") {
                sf.arena = arena_goes_on(x, a.span, sf.ty);
            } else if (a.name == "also_called") {
                also_called(x, a);
                sf.also = a.args;
            } else if (a.name != "delegate") { // @delegate 在类型解析完时生成（derive.bsl）
                if (user_attr(x, a, "a field")) |v| udas.push(v);
            }
        }
        sf.udas = udas.to_owned_slice();
        st.fields.push(x.al(), sf);
        code_index.index_decl(x.c, x.c.at(f.span), f.name, .field, false);
    }
    for f, i in decl.fields, [0..) { // 默认值：类型都定了再查（默认值里可能用到别的结构体）
        const dv = f.value ?? continue;
        if (i >= st.fields.items.len) break;
        if (builds_value(dv)) {
            x.c.w.late_defaults.push(x.c.w.a, .{ .x, .st, .index = i, .node = dv });
            st.fields.items[i].late = x.c.w.late_defaults.items.len as u32;
            continue;
        }
        field_default(x, &st.fields.items[i], dv);
    }
    if (decl.packed) {
        var aligned = st.align != 0;
        for f in st.fields.items { aligned = aligned or f.align != 0; }
        if (aligned)
            report(
                x, "S025", nd.span,
                $"a 'packed struct(…)' is laid out by bits; '@align' doesn't apply to it or its fields"
            );
        packed_layout(x, t, st);
    }
    // 默认值是表达式那一步
}

// packed struct(u8)：字段从低位往高位排、一位不差，位数加起来等于底下整数的位数（syntax.md 第 5 节）
fn packed_layout(x: Ctx, t: *Type, st: *types.StructInfo) void {
    const tag = container(t).tag ?? return;
    const bt = resolve_type(x, tag);
    if (!bt.is_int()) {
        if (!is_error(bt))
            report(
                x, "S002", tag.span,
                $"a packed struct's backing type is an integer: 'packed struct(u8)', found {x.name(bt)}"
            );
        return;
    }
    var off: u32 = 0;
    var ok = true;
    for f in st.fields.items {
        const n = packed_bits(f.ty);
        if (n == 0) {
            if (!is_error(f.ty))
                report(
                    x, "S002", f.span,
                    $"a packed struct's field is an integer, bool, enum or another packed struct; '{f.name}' is {x.name(f.ty)}"
                );
            ok = false;
            continue;
        }
        st.bit_offset.push(x.al(), off as u16);
        off += n;
    }
    const bits = bt.data.int.bits;
    if (ok and off != bits) {
        report(
            x, "S002", tag.span,
            $"the fields of '{t.named().!.display}' take {off} bits, but its backing {x.name(bt)} has {bits}"
        );
        ok = false;
    }
    if (ok) st.backing = bt;
}

pub fn packed_bits(t: *const Type) u32 {
    return switch (t.data) {
        .int => |i| i.bits,
        .bool_ => 1,
        .enum_ => |e| if (e.tag) |tag| tag.data.int.bits else 0,
        .struct_ => |s| if (s.backing) |b| b.data.int.bits else 0,
        else => 0,
    };
}

// t 按值包含 target（数组、结构体的字段、联合的载荷）；外层正在排的那个在它自己那里查
fn contains_by_value(t: *Type, target: *Type) bool {
    if (t == target) return true;
    switch (t.data) {
        .array => |a| return contains_by_value(a.elem, target),
        .optional => |e| return contains_by_value(e, target),
        .error_union => |u| return contains_by_value(u.payload, target),
        .struct_ => |s| {
            if (s.named.state == .resolving) return false;
            for f in s.fields.items {
                if (contains_by_value(f.ty, target)) return true;
            }
        },
        .union_ => |u| {
            if (u.named.state == .resolving) return false;
            for v in u.variants.items {
                if (contains_by_value(v.payload, target)) return true;
            }
        },
        else => {},
    }
    return false;
}

// enum(u8) { red, green = 5, blue }：没写的是上一个加一（写了值的是表达式那一步，先当没写）；不写标签类型时按值的范围选最小的
fn resolve_members(x: Ctx, t: *Type, et: *types.EnumInfo) void {
    const nd = t.named().!;
    const decl = container(t);
    for a in nd.attrs { et.flags = et.flags or a.name == "flags"; } // @flags：每个成员是一位（syntax.md 第 7.1 节）
    var tag: ?*Type = null;
    if (decl.tag) |tg| {
        const ty = resolve_type(x, tg);
        if (ty.is_int()) {
            tag = ty;
        } else if (!is_error(ty)) {
            report(x, "S002", tg.span, $"an enum's tag type must be an integer, found {x.name(ty)}");
        }
        if (tag != null and ty.data.int.bits > 128) { // 成员的值按 128 位存
            report(x, "S007", tg.span, $"an enum's tag is at most 128 bits, found {x.name(ty)}");
            tag = null;
        }
        if (tag != null and et.flags and ty.data.int.is_signed) {
            report(x, "S018", tg.span, $"a '@flags' enum's tag must be unsigned, found {x.name(ty)}");
            tag = null;
        }
    }
    var next: i128 = 0;
    for f in decl.fields {
        check_name(x.c, f.name, x.c.at(f.span), "enum member", false);
        if (f.ty) |ft| report(x, "S002", ft.span, $"an enum member has no type (a union's variants carry values)");
        const ma = member_attrs(x, f.attrs, "an enum member");

        var v = next;
        if (et.flags) { // 第几个成员就是第几位，不能写值
            if (f.value) |fv| report(x, "S002", fv.span, $"a '@flags' member has no value: its position is its bit");
            v = (1 as i128) << (#min(et.members.items.len, 126) as u7);
        } else if (f.value) |dv| {
            if (dv.data is .string_lit s) { // Admin = "admin"（TS）：成员的名字就是它的文字
                const same = ascii.eql_ignore_case(s, f.name); // Admin 照规矩也该写成 admin
                const own = if (same) "leave the value out" else "its text comes from a function with a switch";
                report(
                    x, "S019", dv.span,
                    $"an enum member's value is an integer, not text; '#tag_name(x)' and '{{x}}' already give the name '{f.name}' as text: {own}"
                );
                if (same) x.c.fix("remove the value", x.c.at(.{ .begin = f.span.end, .end = dv.span.end }), "");
            } else {
                const r = const_int_of(x, dv, null);
                if (r.v) |cv| {
                    v = cv as i128;
                } else if (!r.failed) {
                    report(x, "S019", dv.span, $"an enum member's value must be a compile-time integer");
                }
            }
        }
        if (et.member_index(f.name) != null) {
            report(x, "S003", f.span, $"'{f.name}' is declared twice in '{nd.display}'");
            continue;
        }
        for m in et.members.items {
            if (m.value == v) {
                report(x, "S003", f.span, $"'{f.name}' has the same value ({v}) as '{m.name}'");
                break;
            }
        }
        et.members.push(x.al(), .{ .name = f.name, .value = v, .span = f.span, .deprecated = ma.dep, .udas = ma.udas });
        code_index.index_decl(x.c, x.c.at(f.span), f.name, .enum_member, false);
        next = v + 1;
    }
    const n = et.members.items.len;
    if (et.flags) { // 成员最多是标签的位数；不写标签时按个数选
        if (tag) |tg| {
            const bits = tg.data.int.bits;
            if (n > bits) {
                report(
                    x, "S007", decl.tag.!.span,
                    $"'{nd.display}' has {n} flags, more than the {bits} bits of {x.name(tg)}"
                );
                tag = null;
            }
        }
        if (tag == null) {
            if (n > 64) report(x, "S007", nd.span, $"'{nd.display}' has {n} flags, more than 64");
            tag = x.tt().int_t(if (n <= 8) 8 else if (n <= 16) 16 else if (n <= 32) 32 else 64, false, false);
        }
        et.tag = tag;
        for *m in et.members.items { m.value = wrap(m.value, tag); }
        return;
    }
    if (tag == null) {
        var lo: i128 = 0;
        var hi: i128 = 0;
        for m in et.members.items {
            lo = #min(lo, m.value);
            hi = #max(hi, m.value);
        }
        for bits in ([_]u16{ 8, 16, 32, 64 }) {
            tag = x.tt().int_t(bits, lo < 0, false);
            if (types.fits(lo, tag) and types.fits(hi, tag)) break;
        }
    }
    et.tag = tag;
    for *m in et.members.items {
        if (!types.fits(m.value, tag.!))
            report(x, "S007", m.span, $"'{m.name}' = {m.value} doesn't fit in {x.name(tag.!)}");
        m.value = wrap(m.value, tag.!);
    }
}

// 截到整数类型的位宽（有符号的按有符号）
fn wrap(v: i128, t: *const Type) i128 {
    const i = t.data.int;
    if (i.bits >= 127) return v;
    const full: i128 = (1 as i128) << (i.bits as u7);
    var r = v & (full - 1);
    if (i.is_signed and r >= full >> 1) r -= full;
    return r;
}

// @align(64)：2 的幂，不对时报错给 0
pub fn attr_align(x: Ctx, a: ast.Attr) u32 {
    if (a.args.len == 1) { // 字面量，或者编译期算得出的（泛型里按实参：@align(#size_of(T))，原子按大小对齐）
        if (const_int(x, a.args[0], 0)) |v| {
            if (v >= 1 and v <= 65536 and v & (v - 1) == 0) return v as u32;
        }
    }
    report(
        x, "S025", a.span,
        $"'@align' takes a power of two from 1 to 65536 known at compile time: '@align(64)', '@align(#size_of(T))'"
    );
    return 0;
}

// 属性 @also_called("include", "populate")：只查写法，用在写错名字的提示和补全里（spelling.bsl 的 called）
fn also_called(x: Ctx, a: ast.Attr) void {
    var ok = a.args.len != 0;
    for arg in a.args { ok = ok and arg.data == .string_lit and arg.data.string_lit.len != 0; }
    if (!ok)
        report(
            x, "S025", a.span,
            $"'@also_called' takes the names other libraries give this: '@also_called(\"append\", \"add\")'"
        );
}

// 属性 @instead("where", "set", "db.from(T).where(…)")：最后一段是怎么写，前面的是这个类型上没有、别人会写的名字
fn written_instead(x: Ctx, a: ast.Attr) void {
    var ok = a.args.len >= 2;
    for arg in a.args { ok = ok and arg.data == .string_lit and arg.data.string_lit.len != 0; }
    if (!ok)
        report(
            x, "S025", a.span,
            $"'@instead' takes the names people look for here, then what to write: '@instead(\"where\", \"db.from(T).where(…)\")'"
        );
}

// 属性 @deprecated / @deprecated("改用 xxx") 的说明（没写的是空的）
fn deprecation(x: Ctx, a: ast.Attr) []const u8 {
    if (a.args.len == 0) return "";
    if (a.args.len == 1 and a.args[0].data == .string_lit) return a.args[0].data.string_lit;
    report(x, "S025", a.span, $"'@{a.name}' takes one string: '@{a.name}(\"…\")'");
    return "";
}

// 枚举成员的属性：@deprecated 和库定义的
const MemberAttrs = struct { dep: ?[]const u8 = null, udas: []*hir.Expr = &.{} };

fn member_attrs(x: Ctx, attrs: []ast.Attr, site: []const u8) MemberAttrs {
    var out = MemberAttrs{};
    var udas = List(*hir.Expr).init(x.al());
    for a in attrs {
        if (a.name == "deprecated") {
            out.dep = deprecation(x, a);
        } else if (user_attr(x, a, site)) |v| {
            udas.push(v);
        }
    }
    out.udas = udas.to_owned_slice();
    return out;
}

//*
库定义的属性（syntax.md 第 6 节，第十六批 ①；用户 2026-12-12 定照 D 的 UDA）：不是内建的属性名时按类型找，是结构体类型就是库定义的属性——
`@ui.Range(.{ .min = 0, .max = 100 })` 的值是 `ui.Range{ .min = 0, .max = 100 }`（编译期常量），没写参数是 `.{}`（各字段用默认值）。
挂在类型、字段、枚举成员、联合变体、函数上，#attr(x, T) / #attrs(x, T) 读。别处写的（全局变量、参数）、不是结构体类型的报 S025；
内建的属性写错了地方照旧报“不用在这”（other_attr）。返回属性的值（不是库定义的、报了错的是 null）
*//
fn user_attr(x: Ctx, a: ast.Attr, site: []const u8) ?*hir.Expr {
    if (known_attr(a.name) or a.name == "allow") {
        other_attr(x.c, a, site);
        return null;
    }
    const t = attr_type(x, a);
    if (t == null) {
        const name = ast.Span{ .begin = a.span.begin + 1, .end = a.span.begin + 1 + a.name.len as u32 };
        if (!a.name.contains(".") and spelling.missing_import(x.c, x.c.at(name), a.name, "attribute")) return null;
        if (!said_as_doc(x.c, a))
            report(
                x, "S025", a.span,
                $"unknown attribute '@{a.name}' (a library-defined attribute is a struct type in scope)"
            );
        return null;
    }
    if (is_error(t)) return null;
    if (t.data != .struct_) {
        report(x, "S025", a.span, $"'@{a.name}' is {x.name(t)}: a library-defined attribute is a struct type");
        return null;
    }
    if (a.args.len > 1) {
        report(x, "S025", a.span, $"'@{a.name}' takes one value: '@{a.name}(.{{ … }})'");
        return null;
    }
    const arg = if (a.args.len == 1) only_field(x, t, a.args[0]) else empty_init_node(x, a.span);
    const e = ct_known(check_outside(x, arg, t));
    if (is_error(e.ty)) return null;
    if (!is_constant(e)) {
        report(x, "S019", arg.span, $"an attribute's value must be a compile-time constant");
        return null;
    }
    return e;
}

// @cli.Short('p')、@ui.Label("音量")：只有一个字段的属性，字面量直接当那个字段的值（2026-12-28 自己定的），同写 .{ .key = 'p' }
fn only_field(x: Ctx, t: *Type, arg: *ast.Node) *ast.Node {
    switch (arg.data) {
        .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit, .enum_lit => {},
        else => return arg,
    }
    const fields = t.data.struct_.fields.items;
    if (fields.len != 1) return arg;
    const items = mem.alloc(x.al(), ast.InitItem, 1);
    items[0] = .{ .name = fields[0].name, .value = arg };
    const n = mem.create(x.al(), ast.Node);
    n.* = .{ .span = arg.span, .data = .{ .anon_init = items } };
    return n;
}

// 属性名指的类型：名字一段段照类型的写法找（ui.Range 是 ui 这个模块里的 Range）；第一段找不到是 null（不认识的属性）
fn attr_type(x: Ctx, a: ast.Attr) ?*Type {
    var parts = a.name.split(".");
    const first = parts.next() ?? return null;
    if (lookup(x.c, first, x.c.at(a.span)) == null and member_here(x, first) == null) return null;
    // 每段是它自己的位置（@ 后面一个字起）：LSP 的引用按段记，@ui.Label 的 Label 跳到结构体、ui 跳到模块（以前都用整个 @ui.Label）
    var at = a.span.begin + 1;
    var n = node_at(x, .{ .begin = at, .end = at + first.len as u32 }, .{ .ident = first });
    at += first.len as u32;
    while (parts.next()) |p| {
        const ps = ast.Span{ .begin = at + 1, .end = at + 1 + p.len as u32 };
        n = node_at(x, .{ .begin = a.span.begin + 1, .end = ps.end }, .{ .field = .{
            .base = n,
            .name = p,
            .name_span = ps
        } });
        at = ps.end;
    }
    return resolve_type(x, n);
}

fn node_at(x: Ctx, span: ast.Span, data: ast.Data) *ast.Node {
    const n = mem.create(x.al(), ast.Node);
    n.* = .{ .span, .data };
    return n;
}

// 没写参数的属性：当成 .{}（各字段用默认值，缺了的照常报）
fn empty_init_node(x: Ctx, span: ast.Span) *ast.Node {
    return node_at(x, span, .{ .anon_init = &.{} });
}

// 字段、变体里就地写的类型归它自己：叫 外面的类型.字段（Save.pos）
fn own_type(x: Ctx, t: *Type, f: ast.FieldDecl, n: *ast.Node) *Type {
    const own = new_named(x.c, n, fmt.alloc_print(x.al(), $"{t.named().!.display}.{f.name}"), f.span);
    own.named().!.env = x.env; // 自己定的：泛型实例里的也能用实例的绑定
    own.named().!.outer = t;
    resolve_named(x.c, own);
    return own;
}

// 字段的类型：state: enum { idle, busy }、pos: struct { x: f32 = 0 }（外面可以包着 ?）是这个字段自己的类型；
// 只有字段的结构体照结构算（struct_in_place）
fn type_of_field(x: Ctx, t: *Type, f: ast.FieldDecl, n: ?*ast.Node) *Type {
    const ty = n ?? return resolve_type(x, n);
    if (ty.data is .optional_type inner and inner.data == .container_type)
        return x.tt().optional(type_of_field(x, t, f, inner));
    if (ty.data is .container_type c and !only_fields(c)) return own_type(x, t, f, ty);
    return resolve_type(x, ty);
}

// 只有字段的 struct { … }：没有缺省值、属性、方法
fn only_fields(c: *const ast.Container) bool {
    if (c.kind != .struct_ or c.packed or c.decls.len != 0) return false;
    for *f in c.fields { if (f.value != null or f.attrs.len != 0) return false; }
    return true;
}

// union(enum) { circle: f32, none }：变体的载荷类型（没有的是 void）；标签是编译器造的枚举，或者 union(E) 给的枚举（变体和成员一一对应）
fn resolve_variants(x: Ctx, t: *Type, ut: *types.UnionInfo) void {
    const nd = t.named().!;
    const decl = container(t);
    var tag: ?*Type = null;
    if (decl.tag) |tg| {
        const ty = resolve_type(x, tg);
        if (ty.data == .enum_) {
            tag = ty;
        } else if (!is_error(ty)) {
            report(x, "S002", tg.span, $"a union's tag must be an enum ('union(enum)' makes one), found {x.name(ty)}");
        }
    } else if (!decl.tag_enum) {
        x.c.unsupported(
            x.c.at(nd.span),
            "basalt's unions carry their tag: write 'union(enum) { … }' (or 'union(Tag)' with your own enum); C's untagged unions come in through C headers"
        );
        const at = x.c.at(nd.span);
        const word = Span{ .unit = at.unit, .begin = at.begin, .end = at.begin + 5 };
        if (x.c.span_text(word) == "union") x.c.fix("write 'union(enum)'", word, "union(enum)");
    }
    var vars: RawList(types.UnionVariant) = .{};
    for f in decl.fields {
        check_name(x.c, f.name, x.c.at(f.span), "union variant", false);
        var dup = false;
        for v in vars.items { dup = dup or v.name == f.name; }
        if (dup) {
            report(x, "S003", f.span, $"'{f.name}' is declared twice in '{nd.display}'");
            continue;
        }
        if (f.value) |fv|
            report(x, "S002", fv.span, $"a union variant has no value; write its payload type: '{f.name}: T'");
        var vudas = List(*hir.Expr).init(x.al());
        for a in f.attrs {
            if (user_attr(x, a, "a union variant")) |uv| vudas.push(uv);
        }
        var pt = x.tt().void_t;
        // rect: struct { w: f32, h: f32 }：变体的载荷能就地写类型，同字段的：只有字段的照结构算，两个变体的一样就是同一个类型
        if (f.ty) |ft| pt = type_of_field(x, t, f, ft);
        if (contains_by_value(pt, t)) {
            report(
                x, "S015", f.span, $"'{nd.display}' contains itself by value through variant '{f.name}'; use a pointer"
            );
            pt = x.error_t();
        }
        vars.push(x.al(), .{ .name = f.name, .payload = pt, .span = f.span, .udas = vudas.to_owned_slice() });
        code_index.index_decl(x.c, x.c.at(f.span), f.name, .enum_member, false);
    }
    if (tag) |tt| {
        // 按枚举成员的顺序排；对不上的报
        const et = tt.data.enum_;
        var ordered: RawList(types.UnionVariant) = .{};
        for m in et.members.items {
            var found: ?types.UnionVariant = null;
            for v in vars.items {
                if (v.name == m.name) found = v;
            }
            if (found) |v| {
                ordered.push(x.al(), v);
            } else {
                report(x, "S021", nd.span, $"union({et.named.display}) doesn't have a variant for '{m.name}'");
                ordered.push(x.al(), .{ .name = m.name, .payload = x.tt().void_t, .span = m.span });
            }
        }
        for v in vars.items {
            if (et.member_index(v.name) == null)
                report(x, "S012", v.span, $"{et.named.display} has no member \'{v.name}'");
        }
        vars = ordered;
    } else {
        // 编译器造的标签枚举：成员就是变体，值从 0 起
        const e = x.tt().new_enum();
        const et = e.data.enum_;
        et.named.display = fmt.alloc_print(x.al(), $"{nd.display}.Tag");
        et.named.name = fmt.alloc_print(x.al(), $"{nd.name}.Tag");
        et.named.span = nd.span;
        et.named.unit = nd.unit;
        et.named.state = .resolved;
        const n = vars.items.len;
        et.tag = x.tt().int_t(if (n <= 0x100) 8 else if (n <= 0x10000) 16 else 32, false, false);
        for v, i in vars.items, [0..) {
            et.members.push(x.al(), .{ .name = v.name, .value = i as i128, .span = v.span });
        }
        tag = e;
    }
    ut.tag = tag;
    ut.variants = vars;
}

// 类型里的声明：方法（泛型的先记下，调用时造）、运算符；const / var 在 register_member_vars 登记过了
fn resolve_type_decls(x: Ctx, t: *Type) void {
    const nd = t.named().!;
    const decl = container(t);
    for d in decl.decls {
        switch (d.data) {
            .fn_decl => |f| {
                if (is_operator_name(f.name)) {
                    add_operator(x, t, f);
                    continue;
                }
                if (nd.methods.contains(f.name)
                        or has_member(t, f.name)
                        or nd.generic_fns.contains(f.name)
                        or member_declared(t, f.name)) {
                    report(x, "S003", f.name_span, $"'{f.name}' is declared twice in '{nd.display}'");
                    continue;
                }
                // 泛型的方法：签名里的类型要等实参，调用时造
                var generic = false;
                for p in f.params { generic = generic or compile_time_param(p) or has_infer(p.ty); }
                if (generic) {
                    nd.generic_fns.put(x.al(), f.name, f);
                    continue;
                }
                // 泛型类型实例的方法用到才定签名（同 C++ 类模板的成员函数）：签名里会造新的实例，一造实例就定全部签名会一直造下去
                const lazy = x.env != null;
                const waits = x.c.w.resolving_types > 1; // 外面还有类型解析到一半：签名里的类型函数可能要看它的字段，等它完了再定
                if (lazy) {
                    check_function_name(x.c, f, t);
                    nd.methods.put(x.al(), f.name, .{ .decl = f });
                    continue;
                }
                const func = new_function(x, f, t, !waits);
                nd.methods.put(x.al(), f.name, .{ .decl = f, .func = func });
                func.sig_pending = waits;
                if (waits) x.c.w.late_signatures.push(x.c.w.a, func) else resolve_signature(x.c.w, func);
            },
            .var_decl, .comptime_expr => {}, // comptime { … } 在类型解析完时排上（resolve_named）
            .use_decl => report(
                x, "S027", d.span, $"'use' goes inside an interface (it brings in another interface's methods)"
            ),
            .unsupported => |what| x.c.unsupported(x.c.at(d.span), what),
            else => {
                const kind = switch (decl.kind) {
                    .struct_ => "struct",
                    .enum_ => "enum",
                    .union_ => "union",
                };
                report(
                    x, "S005", d.span,
                    $"this can't be declared inside a {kind} (a type holds fields, 'const' / 'var' / 'fn' declarations, nested types and 'comptime {{ … }}' blocks)"
                );
            },
        }
    }
    name_overloads(x, t);
}

pub fn compile_time_param(p: ast.Param) bool {
    return p.is_comptime or is_type_kw(p.ty);
}

// ---------------------------------------------------------------- 运算符（syntax.md 第 9 节）

// import m.{operator∪}：m 里要有 pub 的（自己写的，或者 pub import 转出的）；target 指到第一份（LSP 的跳转）
fn op_import(x: Ctx, s: *Symbol) void {
    const c = x.c;
    if (s.unit == no_unit) return; // 路径没找到，报过了
    s.target = op_target(c.w, &c.w.mods[s.unit], s.member, 0);
    if (s.target == null)
        c.err(
            "S012", s.span,
            fmt.alloc_print(c.al(), $"module '{c.w.prog.units.items[s.unit].prefix}' has no pub '{s.member}'")
        );
}

fn op_target(w: *World, m: *Checker, name: []const u8, depth: u32) ?*Symbol {
    const list = m.ops.get_ptr(name) ?? return null;
    for i in list.items {
        const s = &m.symbols.items[i];
        if (!s.is_pub) continue;
        if (s.kind == .fn_) return s;
        if (s.kind == .alias and s.unit != no_unit and depth < 8) {
            if (op_target(w, &w.mods[s.unit], s.member, depth + 1)) |t| return t;
        }
    }
    return null;
}

// 模块里同一个运算符写了几份时符号名带参数的类型（同 name_overloads；只有一份的不带）
fn name_module_ops(c: *Checker) void {
    var it = c.ops.iter();
    while (it.next()) |e| {
        var n: usize = 0;
        for i in e.value.items {
            const s = &c.symbols.items[i];
            if (s.kind == .fn_ and s.func != null) n += 1;
        }
        if (n < 2) continue;
        for i in e.value.items {
            const s = &c.symbols.items[i];
            if (s.kind != .fn_) continue;
            const func = s.func ?? continue;
            var k = List(u8).init(c.al());
            for p, j in func.ty.!.data.function.params, [0..) {
                if (j != 0) k.push(',');
                k.append_slice(types.type_key(c.al(), p));
            }
            func.symbol = fmt.alloc_print(c.al(), $"{func.symbol}({k.items})");
            k.deinit();
        }
    }
}

pub fn is_operator_name(name: []const u8) bool {
    if (name.len <= 8 or !name.starts_with("operator")) return false;
    const ch = name[8];
    return !((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_');
}

const OpWord = struct { op: []const u8, word: []const u8 };

const op_words = [_]OpWord{
    .{ .op = "+", .word = "add" },
    .{ .op = "-", .word = "sub" },
    .{ .op = "*", .word = "mul" },
    .{ .op = "/", .word = "div" },
    .{ .op = "%", .word = "rem" },
    .{ .op = "==", .word = "eq" },
    .{ .op = "!=", .word = "ne" },
    .{ .op = "<", .word = "lt" },
    .{ .op = "<=", .word = "le" },
    .{ .op = ">", .word = "gt" },
    .{ .op = ">=", .word = "ge" },
    .{ .op = "&", .word = "band" },
    .{ .op = "|", .word = "bor" },
    .{ .op = "^", .word = "bxor" },
    .{ .op = "~", .word = "bnot" },
    .{ .op = "<<", .word = "shl" },
    .{ .op = ">>", .word = "shr" },
    .{ .op = "[]", .word = "index" },
    .{ .op = "[..]", .word = "slice" },
    .{ .op = "+=", .word = "add_assign" },
    .{ .op = "-=", .word = "sub_assign" }, .{ .op = "*=", .word = "mul_assign" }, .{ .op = "/=", .word = "div_assign" },
    .{ .op = "%=", .word = "rem_assign" },
    .{ .op = "&=", .word = "band_assign" },
    .{ .op = "|=", .word = "bor_assign" },
    .{ .op = "^=", .word = "bxor_assign" },
    .{ .op = "<<=", .word = "shl_assign" },
    .{ .op = ">>=", .word = "shr_assign" },
};

// 符号运算符（syntax.md 第 6.4 节）：没有内建的意思（** 只对数有），写在类型里，也能写成模块函数、import 了才生效
const symbol_ops = [_]OpWord{
    .{ .op = "**", .word = "pow" },       .{ .op = "<|", .word = "pipe_left" }, .{ .op = "<|>", .word = "alt" },
    .{ .op = "~>", .word = "seq" },       .{ .op = "<>", .word = "combine" },   .{ .op = "<+>", .word = "plus" },
    .{ .op = "<*>", .word = "apply" },    .{ .op = "∘", .word = "compose" },    .{ .op = "⊗", .word = "otimes" },
    .{ .op = "⊕", .word = "oplus" },      .{ .op = "⊙", .word = "odot" },       .{ .op = "×", .word = "times" },
    .{ .op = "⋅", .word = "cdot" },       .{ .op = "∪", .word = "union" },      .{ .op = "∩", .word = "intersect" },
    .{ .op = "∈", .word = "elem" },       .{ .op = "∉", .word = "not_elem" },   .{ .op = "⊂", .word = "subset" },
    .{ .op = "⊆", .word = "subset_eq" },  .{ .op = "⊃", .word = "superset" },   .{ .op = "⊇", .word = "superset_eq" },
    .{ .op = "≈", .word = "approx" },     .{ .op = "≡", .word = "equiv" },
};

pub fn symbol_op(op: []const u8) bool {
    for e in symbol_ops {
        if (e.op == op) return true;
    }
    return false;
}

// operator 后面的写法 → 它是哪种运算（复合赋值的以 _assign 结尾）；不能重载的给 null
fn op_word(op: []const u8, nparams: usize) ?[]const u8 {
    if (op == "-" and nparams == 1) return "neg";
    for e in op_words {
        if (e.op == op) return e.word;
    }
    for e in symbol_ops {
        if (e.op == op) return e.word;
    }
    return null;
}

// 类型里的 operator 函数：查写法和参数个数、登记进 ops（同一个运算符按参数的类型能写几份，一样的参数写两次报 S003）
fn add_operator(x: Ctx, t: *Type, f: *ast.FnDecl) void {
    const nd = t.named().!;
    const op = f.name[8..];
    const np = f.params.len;
    const word = op_word(op, np);
    if (word == null) {
        if (op == "|>") {
            report(x, "S005", f.name_span, $"'|>' is built in ('x |> f(a)' is 'f(x, a)'); it can't be overloaded");
        } else {
            report(
                x, "S005", f.name_span,
                $"'{f.name}' can't be overloaded (only arithmetic, bitwise, comparison, '[]', '[..]', compound assignment and the symbol operators such as '⊗' '∪' '**'); write a method"
            );
        }
        return;
    }
    const want: usize = if (op == "~") 1 else if (op == "[..]") 3 else 2;
    const count_ok = if (op == "-") np == 1 or np == 2 else if (op == "[]") np >= 2 else np == want;
    if (!count_ok) {
        const what: []const u8 = if (op == "[]") "self and at least one index"
            else if (op == "-") "one or two parameters"
            else if (want == 1) "1 parameter"
            else fmt.alloc_print(x.al(), $"{want} parameters");
        report(x, "S010", f.name_span, $"'{f.name}' takes {what}");
        return;
    }
    for p in f.params {
        if (!compile_time_param(p)) continue;
        report(x, "S005", p.span, $"an operator can't take a compile-time parameter: nothing passes it in 'a {op} b'");
        return;
    }
    for p in f.params {
        if (!has_infer(p.ty)) continue;
        if (nd.ops.get_ptr(f.name) == null) nd.ops.put(x.al(), f.name, .{});
        nd.generic_ops.push(x.al(), f);
        return;
    }
    const func = new_function(x, f, t, true);
    func.symbol = fmt.alloc_print(x.al(), $"{nd.name}.{f.name}"); // 写的名字（Vec3.operator+）：和同名的方法分开
    resolve_signature(x.c.w, func);
    const sig = func.ty.!.data.function;
    if (word.ends_with("_assign")) {
        const ok = sig.params.len > 0
            and sig.params[0].data == .pointer
            and sig.params[0].data.pointer.elem == t
            and !sig.params[0].data.pointer.is_const
            and sig.ret.data == .void_;
        if (!ok) {
            report(
                x, "S002", f.name_span,
                $"'{f.name}' changes the value in place: it takes '*{nd.display}' first and returns void"
            );
            return;
        }
    }
    if (nd.ops.get_ptr(f.name) == null) nd.ops.put(x.al(), f.name, .{});
    const list = nd.ops.get_ptr(f.name).!;
    for g in list.items {
        if (same_types(g.ty.!.data.function.params, sig.params)) {
            report(
                x, "S003", f.name_span, $"'{f.name}' with these parameter types is declared twice in '{nd.display}'"
            );
            x.c.note(x.c.at(g.decl.name_span), "the other one is here");
            return;
        }
    }
    list.push(x.al(), func);
}

fn same_types(l: []*Type, r: []*Type) bool {
    if (l.len != r.len) return false;
    for a, b in l, r {
        if (a != b) return false;
    }
    return true;
}

// 同一个运算符写了几份时符号名带参数的类型：Vec3.mul(Vec3,f32)（只有一份的不带）
fn name_overloads(x: Ctx, t: *Type) void {
    var it = t.named().!.ops.iter();
    while (it.next()) |e| {
        if (e.value.items.len < 2) continue;
        for func in e.value.items {
            var k = List(u8).init(x.al());
            for p, i in func.ty.!.data.function.params, [0..) {
                if (i != 0) k.push(',');
                k.append_slice(types.type_key(x.al(), p));
            }
            func.symbol = fmt.alloc_print(x.al(), $"{func.symbol}({k.items})");
            k.deinit();
        }
    }
}

// ---------------------------------------------------------------- 接口（syntax.md 第 12 节）

// interface { … }：方法表（use 带进来的在前）、关联类型；默认实现留着语法树、用到时按具体的类型展开
fn new_interface(x: Ctx, node: *ast.Node, ie: *const ast.Interface, name: []const u8) *Type {
    const t = x.tt().new_interface();
    const it = t.data.interface_;
    it.display = name;
    it.name = prefixed(x.c, name);
    it.span = node.span;
    for u in ie.uses {
        const ut = resolve_type(x, u);
        if (ut.data != .interface_) {
            if (!is_error(ut)) report(x, "S027", u.span, $"'use' takes an interface, found {x.name(ut)}");
            continue;
        }
        for m in ut.data.interface_.methods.items { add_iface_method(x, it, m, u.span); }
        for a in ut.data.interface_.assoc.items { it.assoc.push(x.al(), a); }
    }
    for mn in ie.methods {
        const f = mn.data.fn_decl;
        add_iface_method(x, it, .{ .name = f.name, .decl = f, .owner_unit = x.c.unit }, f.name_span);
        code_index.index_sig_params(x.c, f); // 没有体的方法的参数也着色、悬停（有体的默认实现按具体的类型展开时另记）
    }
    for a in ie.assoc { it.assoc.push(x.al(), a.name); }
    code_index.index_interface(x, ie, name);
    return t;
}

// 调用的是不是接口（Iterator(…)）：先按名字找、是类型的才解析，不是的不报错，交给后面（普通的函数调用不多花时间）
pub fn interface_callee(x: Ctx, callee: *ast.Node) ?*Type {
    const s = callee_symbol(x, callee) ?? return null;
    if (s.kind != .type) return null;
    const t = resolve_type(x, callee);
    return if (t.data == .interface_) t else null;
}

// Iterator(.{ .Item = u32 })：绑了关联类型的接口（自己定的，2026-12-18：用现成的结构体字面量写绑法，不加新的语法）。
// 关联类型都绑了的能当运行时的接口值（方法的签名里的 Item 就是 u32）；当约束时满足它的类型的 Item 要正好是 u32。
// 同样的绑法是同一个类型（记在原来的接口上），名字 Iterator(Item = u32)
pub fn bind_interface(x: Ctx, base: *Type, args: []*ast.Node, at: ast.Span) *Type {
    const it = base.data.interface_;
    if (args.len != 1 or args[0].data != .anon_init) {
        report(
            x, "S018", at,
            $"bind an interface's associated types with a struct literal: '{it.display}(.{{ .Item = u32 }})'"
        );
        return x.error_t();
    }
    const env = mem.create(x.al(), hir.Env);
    env.* = .{};
    for item in args[0].data.anon_init {
        if (!it.assoc.items.contains(item.name)) {
            report(x, "S027", item.name_span, $"'{it.display}' has no associated type '{item.name}'");
            return x.error_t();
        }
        if (env.contains(item.name)) {
            report(x, "S003", item.name_span, $"'{item.name}' is bound twice");
            return x.error_t();
        }
        const t = resolve_type(x, item.value);
        if (is_error(t)) return x.error_t();
        env.put(x.al(), item.name, .{ .ty = t });
    }
    var key = List(u8).init(x.al());
    var shown = List(u8).init(x.al());
    for a in it.assoc.items { // 按接口里的先后排：写的先后不同也是同一个类型
        const v = env.get(a) ?? continue;
        const sep = if (key.items.len == 0) "" else ", ";
        key.append_slice(fmt.alloc_print(x.al(), $"{sep}{a} = {types.type_key(x.al(), v.ty)}"));
        shown.append_slice(fmt.alloc_print(x.al(), $"{sep}{a} = {x.name(v.ty)}"));
    }
    const k = key.to_owned_slice();
    const label = shown.to_owned_slice();
    if (it.bound.get(k)) |t| return t;
    const t = x.tt().new_interface();
    const bi = t.data.interface_;
    bi.name = fmt.alloc_print(x.al(), $"{it.name}({types.bounded(x.al(), k)})");
    bi.display = fmt.alloc_print(x.al(), $"{it.display}({label})");
    bi.span = it.span;
    bi.env = env;
    for m in it.methods.items {
        bi.methods.push(x.al(), .{ .name = m.name, .decl = m.decl, .owner_unit = m.owner_unit });
    }
    for a in it.assoc.items { bi.assoc.push(x.al(), a); }
    it.bound.put(x.al(), k, t);
    return t;
}

fn add_iface_method(x: Ctx, it: *types.InterfaceInfo, m: types.InterfaceMethod, at: ast.Span) void {
    if (it.method_index(m.name) != null) {
        report(x, "S003", at, $"'{m.name}' is declared twice in '{it.display}'");
        return;
    }
    it.methods.push(x.al(), m);
}

// ---------------------------------------------------------------- 函数和全局变量

fn symbol_name(c: *Checker, name: []const u8, owner: ?*Type) []const u8 {
    if (owner != null) return fmt.alloc_print(c.al(), $"{owner.named().!.name}.{name}");
    return prefixed(c, name);
}

pub fn has_attr(attrs: []ast.Attr, name: []const u8) bool {
    for a in attrs {
        if (a.name == name) return true;
    }
    return false;
}

// 泛型实例在哪个模块里生成（用户 2026-12-14 定：归到类型参数所在的模块）：实参（泛型函数的类型参数、泛型类型实例的方法的所属类型）里
// 声明在 std.core 以外的类型，取模块编号最小的那个（装模块的顺序固定，结果也固定）；都是 std.core 的、没有类型实参的照旧在泛型自己的模块。
// 改一个用户模块只牵动它自己的实例（json.stringify(LspMessage) 跟着 lsp 的模块），不再全堆在泛型的模块里：std.core.fmt.json 攒成过 3.5 MB，
// release 档改入口模块要等它重跑 ThinLTO 的后端（20 s）
fn instance_home(c: *Checker, owner: ?*Type, env: ?*hir.Env) ?u32 {
    var best: ?u32 = null;
    if (env != null) {
        for *kv in env.items {
            if (kv.value == .ty) home_of_type(c, kv.value.ty, &best, 0);
        }
    }
    if (owner != null) home_of_type(c, owner, &best, 0);
    return best;
}

fn home_of_type(c: *Checker, t: *Type, best: *?u32, depth: u32) void {
    if (depth > 8) return;
    const inner: ?*Type = switch (t.data) { // 指针、切片、数组、可选这些：看元素
        .pointer => |p| p.elem,
        .slice => |sl| sl.elem,
        .array => |a| a.elem,
        .vector => |v| v.elem,
        .optional => |o| o,
        .error_union => |eu| eu.payload,
        else => null,
    };
    if (inner != null) {
        home_of_type(c, inner, best, depth + 1);
        return;
    }
    const n = t.named() ?? return;
    if (n.unit < c.w.prog.units.items.len and !c.w.prog.is_std(c.w.prog.units.items[n.unit].package)) {
        if (best.* == null or n.unit < best.*) best.* = n.unit;
    }
    if (n.env) |e| { // 泛型类型的实例：再看它的实参
        for *kv in e.items { if (kv.value == .ty) home_of_type(c, kv.value.ty, best, depth + 1); }
    }
}

pub fn new_function(x: Ctx, f: *ast.FnDecl, owner: ?*Type, listed: bool) *hir.Function {
    check_function_name(x.c, f, owner);
    const func = make_function(x, f, owner);
    if (listed) x.c.w.functions.push(x.c.w.a, func);
    return func;
}

fn check_function_name(c: *Checker, f: *ast.FnDecl, owner: ?*Type) void {
    if (f.is_extern or f.is_export or is_operator_name(f.name)) return;
    // 类型函数（返回 type）和类型一样用 PascalCase；收 self 的是构建链的最后一步（.fields(.{ … })），读着是方法
    const type_fn = is_type_kw(f.ret) and !takes_self(f);
    const what = if (type_fn) "type function" else if (owner != null) "method" else "function";
    check_name(c, f.name, c.at(f.name_span), what, type_fn);
}

fn make_function(x: Ctx, f: *ast.FnDecl, owner: ?*Type) *hir.Function {
    const c = x.c;
    const func = mem.create(c.al(), hir.Function);
    func.* = .{
        .decl = f,
        .owner,
        .display = if (owner != null) fmt.alloc_print(c.al(), $"{owner.named().!.display}.{f.name}") else f.name,
        .symbol = if (f.is_extern or f.is_export) f.name else symbol_name(c, f.name, owner),
        .unit = c.unit,
        .env = x.env,
        .is_extern = f.is_extern,
        .is_export = f.is_export,
        .variadic = f.is_variadic,
        .arena = has_attr(f.attrs, "arena") or f.name == "allocator" and owner != null and region_type(c.w, owner),
        .releases = has_attr(f.attrs, "releases"),
        .discardable = has_attr(f.attrs, "discardable"),
        .runs_later = has_attr(f.attrs, "runs_later"),
        .site = if (owner != null) (if (owner.named()) |nd| nd.site else .{}) else .{}, // 泛型类型实例的方法：指到类型造出来的地方
    };
    if ((owner != null or x.env != null) and !f.is_extern and !f.is_export) { // 泛型的实例：归到类型参数所在的模块里生成
        if (instance_home(c, owner, x.env)) |h| {
            if (h != c.unit) func.home = h;
        }
    }
    return func;
}

// 函数的返回类型：能就地写结构体（fn bounds() struct { lo: f32, hi: f32 }：多个返回值，syntax.md 第 4 节），外面包着 ?、! 也行
fn result_type(x: Ctx, func: *hir.Function, r: *ast.Node) *Type {
    switch (r.data) {
        .container_type => {
            const t = new_named(x.c, r, fmt.alloc_print(x.al(), $"{func.display}.Result"), .{});
            t.named().!.env = x.env; // 自己定的：泛型实例里的也能用实例的绑定
            t.named().!.outer = func.owner;
            resolve_named(x.c, t);
            return t;
        },
        .optional_type => |inner| if (inner.data == .container_type) return x.tt()
            .optional(result_type(x, func, inner)),
        .error_union_type => |inner| {
            if (inner.data == .container_type
                    or (inner.data == .optional_type and inner.data.optional_type.data == .container_type))
                return error_union_of(x, result_type(x, func, inner), inner.span);
        },
        else => {},
    }
    return resolve_type(x, r);
}

// 就地写的 struct { q: u32, far: f32 }（List(struct { … })、Fn(F3) struct { … }、字段、参数）：只有字段的照结构算，字段名和类型一样
// 就是同一个类型（自己定的，2026-12-26；没写类型的 .{ .q = … } 也是这种）。带缺省值、方法的，枚举、联合：写的那一处自己的类型（named_in_place）
fn struct_in_place(x: Ctx, n: *ast.Node, c: *ast.Container) *Type {
    if (!only_fields(c)) return named_in_place(x, n, c);
    const names = mem.alloc(x.al(), []const u8, c.fields.len);
    const tys = mem.alloc(x.al(), *Type, c.fields.len);
    for *f, i in c.fields, [0..) {
        names[i] = f.name;
        tys[i] = resolve_type(x, f.ty);
        if (is_error(tys[i])) return tys[i];
        for earlier in names[0..i] {
            if (earlier != f.name) continue;
            report(x, "S003", f.span, $"field '{f.name}' is declared twice");
            return x.error_t();
        }
    }
    const t = x.tt().anon_struct(names, tys);
    if (x.c.w.opts.index != null) index_in_place(x, t, c.fields);
    return t;
}

// 写的那一处自己的类型（2026-12-28 自己定的，同 Zig）：c.state(struct { on: bool = false })、List(enum { a, b })。
// 函数体里的按写的地方记着：lambda 的体试查一遍再真查，两遍要是同一个
fn named_in_place(x: Ctx, n: *ast.Node, c: *ast.Container) *Type {
    const first = if (c.fields.len != 0) c.fields[0].name else "";
    const more = if (c.fields.len > 1) ", …" else "";
    const display = fmt.alloc_print(x.al(), $"{container_word(c.kind)} {{ {first}{more} }}");
    // 增量重查的：名字和上一版的分开（同函数体里声明的类型）
    const again = if (x.c.w.edits == 0) "" else fmt.alloc_print(x.al(), $"'{x.c.w.edits}");
    if (x.scope) |b| {
        var root = b;
        while (root.parent) |p| { root = p; }
        if (root.placed.get(n)) |t| return t;
        const home = if (root.func) |f| f.symbol else prefixed(x.c, "in_place");
        const symbol = fmt.alloc_print(x.al(), $"{home}.in_place{root.placed.len()}{again}");
        const t = local_type(with_consts(b, n), n, display, symbol, .{}, b.x.owner, null, &.{});
        root.placed.put(b.al(), n, t);
        return t;
    }
    const t = new_named(x.c, n, display, .{});
    const nd = t.named().!;
    nd.name = prefixed(x.c, fmt.alloc_print(x.al(), $"in_place{n.span.begin}{again}"));
    nd.env = x.env;
    nd.outer = x.owner;
    resolve_named(x.c, t);
    return t;
}

// 参数的类型：就地写的（除了只有字段的结构体）是这个参数自己的，叫 函数.参数
fn type_of_param(x: Ctx, func: *hir.Function, p: *const ast.Param, n: ?*ast.Node) *Type {
    const ty = n ?? return resolve_type(x, n);
    if (ty.data is .optional_type inner and inner.data == .container_type)
        return x.tt().optional(type_of_param(x, func, p, inner));
    if (ty.data is .container_type c and !only_fields(c)) {
        const own = new_named(x.c, ty, fmt.alloc_print(x.al(), $"{func.display}.{p.name}"), p.span);
        own.named().!.env = x.env;
        own.named().!.outer = func.owner;
        resolve_named(x.c, own);
        return own;
    }
    return resolve_type(x, ty);
}

// LSP：就地写的字段在这里着色；用它的地方跳过来——写在函数体里的只有这个函数里的跳（note_shape），签名、字段里的记在类型上
fn index_in_place(x: Ctx, t: *Type, fields: []ast.FieldDecl) void {
    const spans = mem.alloc(x.al(), ast.Span, fields.len);
    for *f, i in fields, [0..) {
        spans[i] = f.span;
        const own = &t.data.struct_.fields.items[i];
        index_field_at(x.c, x.c.at(f.span), f.name, own.ty, false);
        if (x.scope == null and own.origin.end == 0) own.origin = x.c.at(f.span);
    }
    if (x.scope) |b| note_shape(b, t, spans);
}

// 函数的签名：参数（编译期的参数在实例的绑定里、不传）、返回类型；在函数所在的模块里、带着它的绑定
pub fn resolve_signature(w: *World, func: *hir.Function) void {
    const f = func.decl;
    const outer = mem.replace(&w.signing, func);
    defer w.signing = outer;
    const x = Ctx{ .c = &w.mods[func.unit], .owner = func.owner, .env = func.env, .self_t = func.self_t };
    var params = List(*Type).init(x.al());
    var locals = List(*hir.Local).init(x.al());
    const defaults = mem.alloc(x.al(), ?*hir.Expr, f.params.len);
    for *d in defaults { d.* = null; }
    var seen_default = false;
    for p, ci in f.params, [0..) {
        for a in p.attrs {
            if (a.name == "arena") continue; // 查完类型再看（下面）
            if (a.name != "like") {
                report(x, "S025", a.span, $"the attributes for a parameter are '@like(T)' and '@arena'");
            } else if (a.args.len != 1 or p.ty == null or p.ty.data != .infer_type) {
                report(
                    x, "S025", a.span,
                    $"'@like(T)' goes on a '$T' parameter: a '.{{ … }}' given to it takes the types of T's fields"
                );
            } else if (w.opts.index != null) {
                // LSP：@like(Q.Target) 里的类型平时到调用处给了 .{ … } 才解析；这里照实例的绑定解析一遍，只为登记
                //（着色、跳转；报的错丢掉，该报的调用处会报）
                const mark = w.mark();
                _ = resolve_type(x, a.args[0]);
                w.rewind(mark);
            }
        }
        if (p.value == null and seen_default)
            report(x, "S024", p.span, $"parameters with default values must come last; '{p.name}' comes after one");
        if (p.value != null) seen_default = true;
        if (compile_time_param(p)) { // 编译期参数的默认值在调用处按实例的绑定算（calls.generic_call）
            // LSP：comptime q: $Q 的 Q 不在签名里解析（参数不传），体里、返回类型里又没写到它时就没处登记：这里登记一下
            if (w.opts.index != null and p.ty != null and p.ty.data == .infer_type) {
                const mark = w.mark();
                _ = resolve_type(x, p.ty);
                w.rewind(mark);
            }
            continue;
        }
        var t = x.error_t();
        t = type_of_param(x, func, &p, p.ty);
        // #src() 这类是空的：在调用处补；args: $A = .{} 的 $A 可能是实参定的（和默认值不是一个类型），默认值在没给的那次调用里才查
        const loose = if (p.ty) |pt| pt.data == .infer_type else false;
        // 泛型类型的方法拿 lambda 当默认值（PriorityQueue.init 的 a < b）：不是每个 T 都写得出来，哪次调用没给才查（calls.call_default）
        const late = func.env != null and p.value != null and p.value.data == .lambda;
        if (p.value) |dv| { if (!loose and !late) defaults[ci] = param_default(x, t, dv); }
        if (!f.is_extern and func.env == null) check_name(x.c, p.name, x.c.at(p.span), "parameter", false);
        if (is_interp(t)) func.comptime_only = true; // 插值按调用处展开，签名已经给出所需信息
        if (t.data == .closure) {
            for pt in t.data.closure.data.function.params {
                if (pt == x.tt().per_paste()) func.comptime_only = true;
            }
        }
        const l = mem.create(x.al(), hir.Local);
        l.* = .{
            .name = p.name,
            .ty = t,
            .span = x.c.at(p.span),
            .is_param = true,
            .param_index = params.items.len as u32,
            .arena = has_attr(p.attrs, "arena") and arena_goes_on(x, p.span, t)
        };
        locals.push(l);
        params.push(t);
    }
    func.params = locals.to_owned_slice();
    func.defaults = compact_defaults(x, f, defaults);
    code_index.index_fn(x.c, f, func.owner != null or func.iface != null); // 接口的默认实现（Io.make_path）也是方法：同它用到处的颜色
    var ret = x.tt().void_t;
    if (f.ret) |r| {
        ret = result_type(x, func, r);
    }
    func.ty = x.tt().function(params.items, ret, func.variadic);
    fn_attrs(x, func, f);
    if ((func.is_extern or func.is_export) and !func.naked) check_c_signature(x, func, f);
    if (f.is_extern) {
        if (f.body) |b| {
            if (b.data != .unsupported) report(x, "S002", b.span, $"an extern function has no body");
        }
    } else if (f.body == null) {
        report(x, "P001", f.name_span, $"the function '{f.name}' needs a body");
    } else if (func.version_checks.len != 0) {
        make_versions(x, func);
    } else {
        // 有人要的模块的 export fn、@export / @interrupt 的函数：C 那边、硬件会调，当根（load.Unit.requested）
        const root = func.is_export and x.c.src().requested;
        if (func.on_gpu or x.c.src().lazy and !root and func.env == null and func.self_t == null) {
            func.body_pending = true; // 依赖包里声明的：用到了才查体（泛型的实例、接口默认实现的展开本来就是用到才造）
            if (func.is_export and !func.on_gpu) x.c.held.push(x.al(), func);
        } else {
            x.c.bodies.push(x.al(), func);
        }
        // 有人要的模块给的算数，没人要的只补空缺
        if (func.is_export and !func.on_gpu and (root or !x.c.w.exports.contains(func.symbol)))
            x.c.w.exports.put(x.al(), func.symbol, func);
    }
    params.deinit();
}

// extern fn、export fn：签名里有 C 认不得的类型，指着它说为什么（S030）
fn check_c_signature(x: Ctx, func: *hir.Function, f: *const ast.FnDecl) void {
    const ft = func.ty.!.data.function;
    if (f.params.len != ft.params.len) return; // 有编译期参数的：别处报过
    for t, p in ft.params, f.params {
        const bad = if (t.data == .void_) types.NotInC{ .ty = t, .why = .nothing }
            else types.not_in_c(t, false) ?? continue;
        if (t.data == .error_) continue;
        const at = if (p.ty) |n| n.span else p.span;
        report(
            x, "S030", at, $"'{f.name}' is called the C way, and C can't take '{p.name}': {why_not_in_c(x, t, &bad)}"
        );
    }
    if (ft.ret.data == .error_) return;
    if (func.is_export and ft.ret.data in .{ .error_union, .error_set }) { // 用户 2026-12-16 定：错误不过边界
        return report(
            x, "S030", if (f.ret) |n| n.span else f.name_span,
            $"'{f.name}' is exported for C, which has no errors (and their numbers change from build to build): catch it in here and return a code of your own, or write the result through a pointer"
        );
    }
    if (types.not_in_c(ft.ret, false)) |bad| {
        const at = if (f.ret) |n| n.span else f.name_span;
        report(
            x, "S030", at,
            $"'{f.name}' is called the C way, and C can't get its result: {why_not_in_c(x, ft.ret, &bad)}"
        );
    }
}

fn why_not_in_c(x: Ctx, whole: *Type, bad: *const types.NotInC) []const u8 {
    const a = x.al();
    const t = types.type_name(a, bad.ty);
    const inside = if (bad.ty == whole) "" else fmt.alloc_print(a, $" (inside {types.type_name(a, whole)})");
    const why = switch (bad.why) {
        .odd_int => "C's integers have 8, 16, 32, 64 or 128 bits; take the next size up and cut it with '#trunc'",
        .array => fmt.alloc_print(a, $"C passes an array by pointer; take '*const {t}' and pass '&xs'"),
        .matrix => "a matrix goes by pointer (its elements lie column by column)",
        .bool_vector => "C has no vector of bools; use a vector of u8",
        .nothing => "there's nothing in it to pass",
        .basalt_only => "it only exists in basalt",
    };
    return fmt.alloc_print(a, $"{t}{inside}: {why}");
}

// @target(.{ "avx512f", "avx2" })：每组特性一个版本、再加一个默认的（这个模块的目标），各自查体——#lanes 按各自的宽度、
// LLVM 按各自的特性选指令；fn 本身成了分派（没有体）。同一段体查几遍报的一样的错只留一个（check_body）
fn make_versions(x: Ctx, func: *hir.Function) void {
    const f = func.decl;
    const c = x.c;
    if (func.inline_always or func.is_export or func.comptime_only or func.env != null or func.self_t != null) {
        report(
            x, "S025", f.name_span,
            $"'@target(.{{ … }})' makes versions of a plain function (not inline, exported, generic or a method of a generic type)"
        );
        func.version_checks = &.{};
        c.bodies.push(x.al(), func);
        return;
    }
    for checks in func.version_checks {
        var features = List(u8).init(x.al());
        var tag = List(u8).init(x.al());
        for ft, i in checks, [0..) {
            features.append_slice(if (i == 0) "+" else ",+");
            features.append_slice(llvm_feature(c.w.opts.target.arch, ft)); // aarch64 有几个 LLVM 的叫法不一样（fp16 是 fullfp16……）
            if (i != 0) tag.append_slice("_");
            tag.append_slice(ft);
        }
        if (func.target_features.len != 0) {
            features.append_slice(",");
            features.append_slice(func.target_features);
        }
        add_version(x, func, features.to_owned_slice(), tag.to_owned_slice());
    }
    add_version(x, func, func.target_features, "default");
}

fn add_version(x: Ctx, func: *hir.Function, features: []const u8, tag: []const u8) void {
    const c = x.c;
    const v = mem.create(x.al(), hir.Function);
    v.* = func.*;
    const ps = mem.alloc(x.al(), *hir.Local, func.params.len);
    for p, i in func.params, [0..) {
        const l = mem.create(x.al(), hir.Local);
        l.* = p.*;
        ps[i] = l;
    }
    v.params = ps;
    v.version_checks = &.{};
    v.versions = .{};
    v.target_features = features;
    v.symbol = fmt.alloc_print(x.al(), $"{func.symbol}.{tag}");
    v.version_of = func;
    c.w.functions.push(c.w.a, v);
    c.bodies.push(x.al(), v);
    func.versions.push(x.al(), v);
}

// 一个字符串参数：@section(".x")；不是的报 S025
// 属性的一个字符串参数：字面的，或者编译期算得出的（@section(if (builtin.os == .macos) "__DATA,__mine" else ".mine")）
fn attr_string(x: Ctx, a: ast.Attr) ?[]const u8 {
    if (a.args.len != 1) {
        report(x, "S025", a.span, $"'@{a.name}' takes one string: '@{a.name}(\"…\")'");
        return null;
    }
    if (a.args[0].data == .string_lit) return a.args[0].data.string_lit;
    var b = Body{ .x };
    return ct_string(&b, a.args[0], fmt.alloc_print(x.al(), $"the argument of '@{a.name}'"));
}

// @section 的名字：Mach-O 的要写成“段,节”（LLVM 遇到别的写法直接 fatal error，整个编译器就没了：先在这里报）
fn attr_section(x: Ctx, a: ast.Attr) ?[]const u8 {
    const s = attr_string(x, a) ?? return null;
    if (x.c.w.opts.target.os == .macos and s.index_of(",") == null) {
        report(
            x, "S025", a.span,
            $"a Mach-O section is written 'segment,section' ('__DATA,__mine', '__TEXT,__mine'), not '{s}': pick it by target with '@section(if (builtin.os == .macos) \"__DATA,__mine\" else \".mine\")'"
        );
        return null;
    }
    return s;
}

// 函数声明上的属性
// @arena 标的是 mem.Allocator（字段、参数、函数返回的）
fn arena_goes_on(x: Ctx, at: ast.Span, t: *Type) bool {
    if (is_error(t) or t == mem_allocator(x.c.w)) return true;
    report(
        x, "S025", at,
        $"'@arena' goes on a mem.Allocator whose memory is all released together (or on a 'deinit' that only frees memory), found {x.name(t)}"
    );
    return false;
}

fn fn_attrs(x: Ctx, func: *hir.Function, f: *ast.FnDecl) void {
    var udas = List(*hir.Expr).init(x.al());
    for a in f.attrs {
        const el: ?[]const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else null;
        const n = a.name;
        if (n == "inline") {
            if (el != null and el == "always") {
                func.inline_always = true;
            } else if (el != null and el == "never") {
                func.inline_never = true;
            } else {
                report(x, "S025", a.span, $"'@inline' takes .always or .never");
            }
        } else if (n == "arena") { // 返回区的分配器；deinit 上的：只放内存（regions.bsl）
            if (a.args.len != 0) report(x, "S025", a.span, $"'@arena' takes no arguments");
            if (f.name != "deinit") _ = arena_goes_on(x, a.span, func.ty.!.data.function.ret);
        } else if (n == "releases") {
            if (a.args.len != 0) report(x, "S025", a.span, $"'@releases' takes no arguments");
            func.releases = true;
        } else if (n == "runs_later") {
            if (a.args.len != 0) report(x, "S025", a.span, $"'@runs_later' takes no arguments");
            func.runs_later = true;
        } else if (n == "discardable") {
            if (a.args.len != 0) report(x, "S025", a.span, $"'@discardable' takes no arguments");
            if (func.ty.!.data.function.ret.data == .void_)
                report(
                    x, "S025", a.span,
                    $"'@discardable' says the result may be left unused, but '{f.name}' returns nothing"
                );
        } else if (n == "cold" or n == "hot") {
            if (a.args.len != 0) report(x, "S025", a.span, $"'@{n}' takes no arguments");
            if (n == "cold") func.cold = true else func.hot = true;
        } else if (n == "unchecked") {
            if (a.args.len != 0) report(x, "S025", a.span, $"'@unchecked' takes no arguments");
            func.unchecked = true;
        } else if (n == "link_name") { // extern fn 链接用的名字
            if (attr_string(x, a)) |s| {
                if (!func.is_extern)
                    report(x, "S025", a.span, $"'@link_name' names a C function: it goes on an 'extern fn'");
                func.symbol = s;
            }
        } else if (n == "wasm_import") { // wasm 的导入：从哪个模块、叫什么（LLVM 的 wasm-import-module / wasm-import-name）
            const ok = a.args.len == 2 and a.args[0].data == .string_lit and a.args[1].data == .string_lit;
            if (!ok) {
                report(
                    x, "S025", a.span,
                    $"'@wasm_import' takes the module and the name: '@wasm_import(\"wasi_snapshot_preview1\", \"fd_write\")'"
                );
            } else if (!func.is_extern) {
                report(
                    x, "S025", a.span,
                    $"'@wasm_import' names a function the WebAssembly host gives: it goes on an 'extern fn'"
                );
            } else {
                func.wasm_module = a.args[0].data.string_lit;
                func.wasm_name = a.args[1].data.string_lit;
            }
        } else if (n == "export") { // 给 C 调：外部名字就是它（同 export fn）
            if (attr_string(x, a)) |s| {
                func.is_export = true;
                func.symbol = s;
            }
        } else if (n == "section") {
            if (attr_section(x, a)) |s| func.section = s;
        } else if (n == "naked") { // @naked（syntax.md 第 19.3 节）：没有序言、尾声；体只能是 #asm（check_body 查），参数、返回值由汇编按约定自己处理
            if (a.args.len != 0) report(x, "S025", a.span, $"'@naked' takes no arguments");
            func.naked = true;
            func.inline_never = true; // 贴进别处就没有“裸”了（同 clang：naked 带 noinline）
        } else if (n == "interrupt") { // @interrupt(.SysTick)（syntax.md 第 19.3 节）：导出成异常的名字，链接脚本里它代替默认的处理
            const name: []const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit
                else "";
            if (!platform.cortex_m_exceptions[0..].contains(name)
                    and (name.len == 0 or !x.c.w.prog.interrupts.items.contains(name))) {
                report(
                    x, "S025", a.span,
                    $"'@interrupt' takes the exception's name (.SysTick, .PendSV, .SVCall, .HardFault, .NonMaskableInt, .MemoryManagement, .BusFault, .UsageFault, .SecureFault, .DebugMonitor) or one of the chip's interrupts listed in package.jsonc's \"interrupts\""
                );
            } else if (f.params.len != 0) {
                report(x, "S025", a.span, $"an '@interrupt' handler takes no parameters (the hardware calls it)");
            } else {
                func.is_export = true;
                func.symbol = name;
            }
        } else if (n == "target" and a.args.len == 1 and a.args[0].data == .anon_init) { // @target(.{ "avx512f", "avx2,fma" })：多版本
            const items = a.args[0].data.anon_init;
            var versions: RawList([]const []const u8) = .{};
            for item in items {
                if (item.name.len != 0) {
                    report(
                        x, "S025", item.name_span,
                        $"'@target(.{{ … }})' lists the versions' CPU features as strings: .{{ \"avx512f\", \"avx2,fma\" }}"
                    );
                    continue;
                }
                const v = item.value;
                var b = Body{ .x };
                const text = ct_string(&b, v, "a version's CPU features") ?? continue;
                var checks = List([]const u8).init(x.al());
                var it = text.split(",");
                while (it.next()) |part| {
                    const feat = part.trim();
                    if (feat.len == 0) continue;
                    if (!cpu_feature_known(x.c.w.opts.target.arch, feat)) {
                        report(
                            x, "S002", v.span,
                            $"'{feat}' isn't a CPU feature the version's check (#cpu_supports) knows on {x.c.w.opts.target.name()} (x86: avx2, fma, bmi2, avx512f …; aarch64: dotprod, sve2, i8mm …)"
                        );
                    } else {
                        checks.push(feat);
                    }
                }
                if (checks.items.len != 0) versions.push(x.al(), checks.to_owned_slice());
            }
            if (items.len == 0) report(x, "S025", a.span, $"'@target(.{{ … }})' needs at least one version");
            func.version_checks = versions.to_owned_slice(x.al());
        } else if (n == "target") { // @target("avx512f,bmi2") → "+avx512f,+bmi2"
            if (attr_string(x, a)) |s| {
                var out = List(u8).init(x.al());
                var it = s.split(",");
                while (it.next()) |part| {
                    const feat = part.trim();
                    if (feat.len == 0) continue;
                    out.append_slice(if (out.items.len == 0) "+" else ",+");
                    out.append_slice(feat);
                }
                func.target_features = out.to_owned_slice();
            }
        } else if (n == "float_mode") {
            if (el != null and (el == "fast" or el == "strict")) {
                func.fast_math = el == "fast";
            } else if (el == null and a.args.len == 1 and a.args[0].data == .anon_init) {
                x.c.unsupported(x.c.at(a.span), "'@float_mode' takes .fast or .strict, not a set of flags");
            } else {
                report(x, "S025", a.span, $"'@float_mode' takes .fast or .strict");
            }
        } else if (n == "deprecated") {
            _ = deprecation(x, a); // 用到时警告 S105（lints.bsl）；这里查写法
        } else if (n == "also_called") {
            also_called(x, a);
        } else if (n == "instead") {
            if (is_type_kw(f.ret)) written_instead(x, a)
            else report(x, "S025", a.span, $"'@instead' applies to types, and to functions that make one");
        } else if (n == "kernel") {
            kernel_attr(x, func, f, a);
        } else if (n == "vertex" or n == "fragment") {
            stage_attr(x, func, f, a, if (n == "vertex") 1 else 2);
        } else if (user_attr(x, a, "a function")) |v| {
            udas.push(v);
        }
    }
    func.udas = udas.to_owned_slice();
}

// 宿主 import 了计算核、着色器自己那个包里的文件（两边共用的结构体、算式写在那里）：入口、@shared、资源变量只登记，体不当宿主的代码查
fn in_gpu_package(x: Ctx) bool {
    const own = load.package_target(x.al(), x.c.src().key) ?? return false;
    return own.is_gpu();
}

// @kernel(x)、@kernel(x, y)、@kernel(x, y, z)：GPU 的入口和工作组的大小（syntax.md 第 19.2 节）——只在 GPU 的目标、pub；
// 参数是缓冲（描述符集 0 的绑定，按缓冲的先后）或者 push constant：32 / 64 位的数、它们的向量、@layout(.std430) 的结构体，
// 按先后各按自己的对齐排，一共不过 128 字节
fn kernel_attr(x: Ctx, func: *hir.Function, f: *ast.FnDecl, a: ast.Attr) void {
    if (!x.c.w.opts.target.is_gpu()) {
        if (in_gpu_package(x)) {
            func.on_gpu = true;
            return;
        }
        report(
            x, "S025", a.span,
            $"'@kernel' is an entry point of a GPU module (its package.jsonc says \"target\": \"spirv-vulkan\", or build it with --target=spirv-vulkan)"
        );
        return;
    }
    if (a.args.len == 0 or a.args.len > 3) {
        report(
            x, "S025", a.span,
            $"'@kernel' takes the workgroup size, one to three numbers: '@kernel(64)', '@kernel(8, 8)'"
        );
        return;
    }
    var sizes = [3]u32{ 1, 1, 1 };
    for d, i in a.args, [0..) {
        const r = const_int_of(x, d, x.tt().int_t(32, false, false));
        const v = r.v;
        if (v == null) {
            if (!r.failed) report(x, "S019", d.span, $"the workgroup size must be a compile-time constant");
            return;
        }
        if (v < 1 or v > 1024) {
            report(x, "S007", d.span, $"a workgroup dimension is from 1 to 1024");
            return;
        }
        sizes[i] = v as u32;
    }
    if (!f.is_pub) report(x, "S025", f.name_span, $"a kernel is pub (the host loads it by name)");
    const sig = func.ty.!.data.function;
    var push: u64 = 0;
    for p, i in sig.params, [0..) {
        const at = if (i < f.params.len) f.params[i].span else f.name_span;
        if (p.data == .gpu_buffer) {
            if (p.data.gpu_buffer.uniform) {
                const of = x.name(p.data.gpu_buffer.elem);
                report(
                    x, "S025", at,
                    $"a kernel takes a block of settings as a plain parameter, '{f.params[i].name}: {of}' (a push constant): gpu.Uniform is for @vertex / @fragment, in a module variable"
                );
            }
            continue;
        }
        const .{ size, align } = push_room(x, p) ?? {
            const loose = p.data is .struct_ s and s.gpu == 0;
            report(
                x, "S025", at,
                if (loose) $"a struct goes to a kernel byte for byte: write '@layout(.std430)' in front of {x.name(p)}"
                else $"a kernel parameter is a gpu.Buffer / gpu.RwBuffer, or a push constant: a 32- or 64-bit number, a vector of them, a '@layout(.std430)' struct, not {x.name(p)}"
            );
            continue;
        };
        push = push.next_multiple_of(align) + size;
    }
    if (push > 128)
        report(
            x, "S025", f.name_span,
            $"a kernel's push constants take at most 128 bytes (Vulkan's guaranteed minimum), these take {push}: put the big ones in a gpu.Buffer"
        );
    if (sig.ret.data != .void_)
        report(x, "S025", f.name_span, $"a kernel returns void (results go into a gpu.RwBuffer)");
    func.kernel = sizes;
}

// @vertex / @fragment：图形着色器的入口（syntax.md 第 19.2 节）。参数是这个阶段的输入（顶点输入、插值来的输入），位置按先后（0、1……）；
// 返回值是输出（一个标量 / 向量，或者字段都是标量 / 向量的结构体），位置也按先后；@vertex 的位置用 #gpu_set_position(v)（gpu.position）写
fn stage_attr(x: Ctx, func: *hir.Function, f: *ast.FnDecl, a: ast.Attr, stage: u8) void {
    if (!x.c.w.opts.target.is_gpu()) {
        if (in_gpu_package(x)) {
            func.on_gpu = true;
            return;
        }
        report(
            x, "S025", a.span, $"'@{a.name}' is an entry point of a GPU module (build it with --target=spirv-vulkan)"
        );
        return;
    }
    if (a.args.len != 0) {
        report(x, "S025", a.span, $"'@{a.name}' takes no arguments");
        return;
    }
    if (!f.is_pub) report(x, "S025", f.name_span, $"a shader entry is pub (the host loads it by name)");
    const sig = func.ty.!.data.function;
    for p, i in sig.params, [0..) {
        const at = if (i < f.params.len) f.params[i].span else f.name_span;
        if (!shader_io_ok(p))
            report(x, "S025", at, $"a shader input is a number or a vector of numbers (32-bit), not {x.name(p)}");
    }
    const ret = sig.ret;
    if (ret.data == .struct_) {
        for fd in ret.data.struct_.fields.items {
            if (!shader_io_ok(fd.ty))
                report(
                    x, "S025", f.name_span,
                    $"a shader output struct has numbers and vectors of numbers (32-bit) as fields, not {x.name(fd.ty)}"
                );
        }
    } else if (ret.data != .void_ and !shader_io_ok(ret)) {
        report(
            x, "S025", f.name_span,
            $"a shader returns void, a number or vector of numbers, or a struct of those, not {x.name(ret)}"
        );
    }
    func.stage = stage;
}

fn shader_io_ok(t: *Type) bool {
    if (t.data == .vector) return t.data.vector.rows == 0 and shader_io_ok(t.data.vector.elem);
    const size = push_size(t) ?? return false;
    return size == 4;
}

// 计算核的 push constant 占几个字节、按几对齐：同宿主那边的 #size_of、#align_of；不能当 push constant 的给 null
fn push_room(x: Ctx, t: *Type) ?.{ u64, u64 } {
    const ok = switch (t.data) {
        .vector => |v| v.rows == 0 and push_size(v.elem) != null,
        .struct_ => |s| s.gpu != 0,
        else => push_size(t) != null,
    };
    if (!ok) return null;
    const lay = &x.c.w.types.layout;
    return .{ types.type_size(lay, t), types.type_align(lay, t) };
}

// 计算核的数参数（push constant）一个占几个字节：32 / 64 位的整数和浮点；别的不行
pub fn push_size(t: *Type) ?u64 {
    const bits: u32 = if (t.is_int()) t.data.int.bits else if (t.is_float()) t.data.float.bits() else return null;
    return if (bits == 32 or bits == 64) (bits / 8) as u64 else null;
}

// 全局变量的属性
fn global_attrs(x: Ctx, g: *hir.Global, v: *ast.VarDecl) void {
    for a in v.attrs {
        if (a.name == "shared") { // @shared var tile: [64]f32;：GPU 的工作组共享内存
            if (!x.c.w.opts.target.is_gpu()) {
                if (!in_gpu_package(x)) report(
                    x, "S025", a.span,
                    $"'@shared' is workgroup memory of a GPU module (its package.jsonc says \"target\": \"spirv-vulkan\", or build it with --target=spirv-vulkan)"
                );
            } else if (v.is_const or v.is_extern) {
                report(x, "S025", a.span, $"'@shared' goes on a module 'var' (each workgroup has its own)");
            } else {
                g.shared = true;
            }
        } else if (a.name == "group" or a.name == "binding") { // @group(0) @binding(1) var camera: gpu.Uniform(Camera);：着色器的资源
            if (!x.c.w.opts.target.is_gpu()) {
                if (!in_gpu_package(x)) report(
                    x, "S025", a.span,
                    $"'@{a.name}' places a shader resource (a GPU module: build it with --target=spirv-vulkan or wgsl-webgpu)"
                );
            } else if (a.args.len != 1 or const_int(x, a.args[0], 0) == null) {
                report(x, "S025", a.span, $"'@{a.name}' takes a number: '@{a.name}(0)'");
            } else {
                const n = const_int(x, a.args[0], 0).! as u32;
                var at = g.binding ?? .{ 0, 0 };
                if (a.name == "group") at[0] = n else at[1] = n;
                g.binding = at;
                if (a.name == "group") g.has_group = true else g.has_binding = true;
            }
        } else if (a.name == "align") {
            g.align = attr_align(x, a);
        } else if (a.name == "section") {
            if (attr_section(x, a)) |s| g.section = s;
        } else if (a.name == "link_name") { // extern var 链接用的名字
            if (attr_string(x, a)) |s| {
                if (!v.is_extern)
                    report(x, "S025", a.span, $"'@link_name' names a C variable: it goes on an 'extern var'");
                g.symbol = s;
            }
        } else if (a.name == "export") {
            if (attr_string(x, a)) |s| {
                g.is_export = true;
                g.symbol = s;
            }
        } else if (a.name == "deprecated") {
            _ = deprecation(x, a);
        } else {
            not_here(x, a, "a global variable");
        }
    }
}

// 库定义的属性只挂在类型、字段、枚举成员、联合变体、函数上（#attr 读得到的地方）；别处写的说清楚，内建的照旧
fn not_here(x: Ctx, a: ast.Attr, site: []const u8) void {
    if (!known_attr(a.name) and a.name != "allow") {
        if (attr_type(x, a)) |t| {
            if (t.data == .struct_) {
                report(
                    x, "S025", a.span,
                    $"a library-defined attribute like '@{a.name}' goes on a type, a field, an enum member, a union variant or a function, not on {site}"
                );
                return;
            }
        }
    }
    other_attr(x.c, a, site);
}

// 默认值写的是 #src()：调用处补上调用处的位置
pub fn is_src_call(n: *ast.Node) bool {
    return n.data == .builtin_call and n.data.builtin_call.name == "src" and n.data.builtin_call.args.len == 0;
}

// 参数的默认值按运行时的参数排（编译期的参数在实例的绑定里、不传）
fn compact_defaults(x: Ctx, f: *ast.FnDecl, all: []?*hir.Expr) []?*hir.Expr {
    var out = List(?*hir.Expr).init(x.al());
    for p, i in f.params, [0..) {
        if (!compile_time_param(p)) out.push(all[i]);
    }
    return out.to_owned_slice();
}

// std.core.fmt.Interp：插值字符串的类型
pub fn is_interp(t: *Type) bool {
    const nd = t.named() ?? return false;
    return nd.name == "std.core.fmt.Interp";
}

// @group / @binding 的资源变量：类型是 gpu.Buffer / RwBuffer / Uniform，两个属性都要写；反过来缓冲类型的模块变量也要有绑定
fn check_resource(x: Ctx, g: *hir.Global, v: *ast.VarDecl) void {
    const t = g.ty ?? return;
    const is_buf = t.data == .gpu_buffer or t.data == .gpu_tex;
    if (is_buf and !x.c.w.opts.target.is_gpu() and in_gpu_package(x)) return; // 宿主引用的计算核包：绑定在它自己那边查
    if (g.has_group or g.has_binding) {
        if (!is_buf) {
            report(
                x, "S025", v.name_span,
                $"'@group' / '@binding' place a shader resource: the variable's type is gpu.Buffer(T), gpu.RwBuffer(T), gpu.Uniform(T), gpu.Texture2D(f32) or gpu.Sampler, not {x.name(t)}"
            );
        } else if (!(g.has_group and g.has_binding)) {
            report(x, "S025", v.name_span, $"a shader resource needs both '@group(n)' and '@binding(n)'");
        }
    } else if (is_buf) {
        report(
            x, "S025", v.name_span,
            $"a module variable of type {x.name(t)} is a shader resource: give it '@group(n) @binding(n)'"
        );
    }
}

// 全局变量；owner 不为空时是类型里的（符号名是 类型.名字）。只解析声明：初值不查，没写类型的不知道类型
fn resolve_global(x: Ctx, s: *Symbol, owner: ?*Type) void {
    const c = x.c;
    const v = s.decl.!.data.var_decl;
    const g = mem.create(c.al(), hir.Global);
    g.* = .{
        .name = v.name,
        .symbol = if (v.is_extern) v.name else symbol_name(c, v.name, owner),
        .span = v.name_span,
        .unit = c.unit,
        .is_mut = !v.is_const,
        .is_threadlocal = v.is_threadlocal and !c.w.opts.target.is_bare(), // 裸机没有线程，也没人备好线程指针：就是全局变量
        .is_extern = v.is_extern,
    };
    s.global = g;
    c.w.globals.push(c.w.a, g);
    code_index.index_decl(c, c.at(v.name_span), v.name, if (g.is_mut) .variable else .constant, g.is_mut);
    const t: ?*Type = if (v.ty) |tn| resolve_type(x, tn) else null;
    g.ty = t; // 写了类型的：初值还没查，别的全局的初值里已经能取它的地址
    if (v.is_extern) { // extern var x: T;：C 里定义的，只声明
        if (t == null) report(x, "S006", v.name_span, $"an extern variable needs a type: 'extern var {v.name}: T;'");
        if (v.value) |val| report(x, "S002", val.span, $"an extern variable is defined in C; it has no value here");
        g.ty = t ?? x.error_t();
        global_attrs(x, g, v); // @link_name 这些
        return;
    }
    global_attrs(x, g, v); // 先于初值：= undefined 的（@shared var tile: [64]f32 = undefined、@section 的缓冲区）也要它们
    const val = v.value;
    if (val == null) {
        report(x, "S019", v.name_span, $"a global needs an initial value (write '= undefined' to leave it zeroed)");
        g.ty = t ?? x.error_t();
        return;
    }
    if (val.data == .undefined_lit) {
        if (t == null) report(x, "S006", val.span, $"'undefined' needs a type: write 'var x: T = undefined;'");
        g.ty = t ?? x.error_t();
        check_resource(x, g, v);
        return;
    }
    // const english = Names{ … }：类型写在值前面，不用等值查完——同写了类型的，别处已经能取它的地址
    if (t == null and val.data is .typed_init l and plain_name(l.ty)) {
        const mark = c.w.mark();
        const named = resolve_type(x, l.ty);
        if (is_error(named)) c.w.rewind(mark) else g.ty = named; // 有错的由查初值那边报
    }
    c.w.initing += 1;
    global_init(x, g, v, val, t);
    c.w.initing -= 1;
    if (c.w.resolving_types == 0) run_late_signatures(c.w);
}

// 名字、模块.名字：写在字面量前面的类型一眼就定了（[_]T{ … } 的长度、?T{ … } 这些要看值）
fn plain_name(n: *const ast.Node) bool {
    return switch (n.data) {
        .ident => true,
        .field => |f| plain_name(f.base),
        else => false,
    };
}
