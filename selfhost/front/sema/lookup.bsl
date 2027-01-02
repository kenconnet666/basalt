//*
名字的查找（build.md 第 1 节）：模块自己的、同文件夹别的文件 pub 的、import 进来的、index.bsl 自动带来的；
没找到时说它在哪、是不是没转出、该写哪一条 import。
*//

import std.core.mem;
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList};
import std.core.text.{Nearest, ascii, same_loosely};
import basalt.syntax.ast;
import basalt.syntax.lexer.{find_word};
import .hir;
import .from_zig;
import .ifaces;
import .spelling;
import .phrasebook;
import .whereabouts;
import ..load;
import .code_index;

// 报错：位置在 x 的模块里
pub fn report_in(x: Ctx, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    x.c.err(code, x.c.at(span), fmt.alloc_print(x.al(), s));
}

pub fn is_error(t: *const Type) bool {
    return t.data == .error_;
}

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
    if (pick_exported(c, u.siblings.items, name, at, "declare")) |s| {
        if (s.owner != no_unit) c.w.prog.units.items[s.owner].called = true;
        return s;
    }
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
            if (c.ambiguous.put(c.al(), name)) {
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
pub fn makes_type(decl: ?*const ast.Node) bool {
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
    // 也可能是再往外几层的 index.bsl 转出的（std.io 给出 fs/watch.bsl 的 Watcher）
    var outer: ?*const load.Unit = me;
    while (outer) |u| {
        for e in u.imports.items {
            if (!e.decl.is_pub or e.decl.items.len == 0 or e.target.unit == no_unit) continue;
            if (m.w.prog.units.items[e.target.unit].path != path) continue;
            var names: []const u8 = "";
            for x in e.decl.items { names = if (names.len == 0) x.name else fmt.alloc_print(a, $"{names}, {x.name}"); }
            const who = if (u == me) "the folder" else fmt.alloc_print(a, $"'{u.prefix}'");
            return .{ .how = fmt.alloc_print(
                a, $"what {what} has for others is given out by {who}: 'import {u.prefix}.{{{names}}};'"
            ) };
        }
        outer = folder_around(m, u);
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

// 外面一层文件夹的 index.bsl（同一个包里的）
fn folder_around(m: *Checker, me: *const load.Unit) ?*const load.Unit {
    const path = io.path.join(m.al(), io.path.parent(io.path.parent(me.path)), "index.bsl");
    for *u in m.w.prog.units.items { if (u.is_index and u.package == me.package and u.path == path) return u; }
    return null;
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
    for made in [_][]const u8{ "io.current()", "io.blocking()" } {
        if (rest.starts_with(made) and rest[made.len..].starts_with(",")) return rest[0..made.len];
    }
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
    var whole = whereabouts.with_path(&m.w.mods[at.unit], at) ?? return;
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

    if (m.src().is_c) {
        const kept = fmt.alloc_print(a, $"{name}_"); // lua_type 去掉前缀撞上了关键字
        if (exports(m, kept) != null) {
            say(fmt.alloc_print(a, $"it's '{kept}' here, '{name}' is a word of the language"));
            return change(kept);
        }
        if (load.c_missing(a, m.src().text, name)) |how| return say(how); // 没翻的、在别的头文件里的
    }
    const whole_path = at.end - at.begin == (mod.len + 1 + name.len) as u32; // import 里的一整条
    if (whole_path and prefix.starts_with("std.")) if (whereabouts.std_module_path(name)) |own| // import std.core.fmt.hex：在 std.core.hex
        if (own != fmt.alloc_print(a, $"{prefix}.{name}") and unexported_module(m, name) == null) {
            say(fmt.alloc_print(a, $"it's 'import {own}'"));
            return m.fix(fmt.alloc_print(a, $"import '{own}'"), at, own);
        };
    if (!whole_path and prefix.starts_with("std"))
        if (in_braces(m, at)) |x| if (whereabouts.std_module_path(name)) |own|
            if (unexported_module(m, name) == null and std_package(m, name) == null) { // import std.core.{cli}：在 std.io.process 里
                say(fmt.alloc_print(a, $"it's 'import {own}'"));
                const line = fmt.alloc_print(a, $"import {own};");
                const text = m.w.prog.units.items[at.unit].text;
                const alone = text[x.begin as usize ..].starts_with("import "); // 花括号里只有它：整行换掉
                const end = x.end as usize + (text[x.end as usize ..].index_of(";") ?? 0) + 1;
                const whole = Span{ .unit = at.unit, .begin = x.begin, .end = if (alone) x.end else end as u32 };
                const rest = if (alone) "" else text[x.end as usize .. end];
                return m.fix(
                    fmt.alloc_print(a, $"add '{line}'"), whole,
                    if (alone) fmt.alloc_print(a, $"{line}\n") else fmt.alloc_print(a, $"{rest}\n{line}")
                );
            };
    if (whole_path and prefix.starts_with("std") and whereabouts.no_such_std(name).len != 0)
        return say(whereabouts.no_such_std(name));
    if (from_zig.outer_call(m, at, name)) |x| { say(x.how); return x.offer(m); } // io.getStdOut().writer()、heap.GeneralPurposeAllocator(.{}){}
    if (phrasebook.module_way(prefix, name)) |way| {
        say(way.how);
        if (way.path.len != 0) whereabouts.move_fix(m, at, name, way.path);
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
    if (spelling.in_sub_module(m, name, at)) |x| return elsewhere(m, at, lead, &x); // io.exit：io.process 里的
    if (spelling.method_of_export(m, name, true)) |x| return elsewhere(m, at, lead, &x); // fs.mkdir：Io 的 make_dir
    if (phrasebook.limit_elsewhere(name, .module)) |how| return say(how); // math.maxInt(u8)
    if (phrasebook.go_limit(a, name)) |own| {
        say(fmt.alloc_print(a, $"it's '{own}' (import std.core.num)"));
        const whole = whereabouts.with_module(m, at, name) ?? return;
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
        const whole = whereabouts.with_module(m, at, name) ?? return;
        return m.fix(fmt.alloc_print(a, $"write '{name}'"), whole, name);
    }

    if (!mod.contains("{")) if (std_package(m, name)) |own| { // import std.core.heap、std.core.mem.heap：它在 std 底下
        say(fmt.alloc_print(a, $"it's 'import {own}'"));
        if (whole_path) m.fix(fmt.alloc_print(a, $"import '{own}'"), at, own);
        return;
    }
    var like = spelling.of_export(m, name, false);
    // 大写开头的是类型，不拿小写的函数来猜（Take 对 make）；只差写法的（fmt.Println）、登记过的照说
    if (like.len != 0 and ascii.is_upper(name[0]) and ascii.is_lower(like[0]) and !same_loosely(name, like)
            and spelling.exported_as(m, name) == null)
        like = "";
    if (mod.ends_with("ascii") and like.len == 0) if (phrasebook.ascii_name(name)) |own| { // ascii.isWhitespace
        say(fmt.alloc_print(a, $"it's '{own}' here"));
        return change(own);
    };
    if (prefix in .{ "std.core.fmt", "std.core.math", "std.core.text" } and like.len == 0)
        if (phrasebook.is_number_text(name)) return say(phrasebook.number_text_how);
    // math.max(a, b)、math.sqrt(x)、math.Sqrt(x)：别的语言里在库里、这里是内建；一模一样的（math.atan2）比模块里长得像的（atanh）准
    if (builtin_loosely(name)) |x|
        if (like.len == 0 or ascii.is_upper(name[0]) or x.name == name and spelling.exported_as(m, name) == null) {
            say(fmt.alloc_print(a, $"it's the builtin '#{x.name}(…)'"));
            const whole = whereabouts.with_module(m, at, name) ?? return;
            const write = fmt.alloc_print(a, $"#{x.name}");
            return m.fix(fmt.alloc_print(a, $"write '{write}'"), whole, write);
        };
    if (prefix == "std.core.math") if (ifaces.std_module(m.w, "std.core.math.num")) |num| // math.log2_int(n)
        if (spelling.registered_name(num, name)) |own|
        return say(fmt.alloc_print(a, $"it's a method of the number: 'n.{own}(…)'"));
    if (beside(m, name)) |other| {
        const path = m.w.mods[other].src().prefix;
        const c = &m.w.mods[at.unit]; // 写它的那个文件
        // 自己也在这个文件夹里：pub 的名字不用 import、不带模块名
        if (other == at.unit or c.src().siblings.items.contains(other))
            if (whereabouts.with_module(c, at, name)) |whole| {
                say(fmt.alloc_print(
                    a, $"it's in '{path}', and the files of one folder see each other's pub names: just '{name}'"
                ));
                return m.fix(fmt.alloc_print(a, $"write '{name}'"), whole, name);
            };
        // 别的包里的：旁边那个文件自己不一定往外给，说转出了它的外面那层（tasks.Channel 是 std.thread 的）
        if (whereabouts.in_outer(m, name)) |x| {
            say(x.how);
            return whereabouts.move_fix(m, at, name, x.path);
        }
        if (c.src().package == m.src().package)
            return say(fmt.alloc_print(a, $"it's in '{path}', the file next to it: 'import {path}.{{{name}}};'"));
    }
    // 标准库里：底下的模块里一字不差的，比别的包里同名的、长得像的准（thread.Mutex 是 sync 的，不是 io 的）；
    // 外面一层转出了的说外面那个（io.fs.Watcher 是 io.Watcher）
    if (prefix.starts_with("std")) if (whereabouts.in_submodule(m, name, at.unit)) |inner| {
        const x = whereabouts.in_outer(m, name) ?? inner;
        say(x.how);
        return whereabouts.move_fix(m, at, name, x.path);
    };
    // mem.List：说有名的那个（collections 的），不说别的包里碰巧同名的（std.markdown）
    // 模块自己登记过这个叫法的（io.Channel 是 io.Queue，不是给线程用的那个 std.thread.Channel）往下走，说登记的那个
    const known = spelling.exported_as(m, name) != null;
    if (!known and prefix.starts_with("std")) if (whereabouts.in_std(m, name)) |x| {
        say(x.how);
        return whereabouts.move_fix(m, at, name, x.path);
    };
    if (!known) if (whereabouts.used_by(m, name)) |x| {
        say(x.how);
        return whereabouts.move_fix(m, at, name, x.path);
    };
    if (!known and !prefix.starts_with("std") and m.src().package != m.w.prog.units.items[at.unit].package)
        if (whereabouts.kept_inside(m, name)) |path| if (whereabouts.in_submodule(m, name, at.unit) == null) // 那个包里有，它没转出来
        return say(fmt.alloc_print(
            a, $"'{path}' has it, but '{prefix}' doesn't pass it on: add it to the 'pub import' lines of its index.bsl"
        ));
    if (!known) if (whereabouts.in_package(m, name)) |x| { // engine.human.{Take}：同一个包的 engine.figure 有
        say(x.how);
        if (x.path.len != 0) whereabouts.move_fix(m, at, name, x.path);
        return;
    };
    const others = if (known) &.{} else m.w.prog.exporters(at.unit, m.src().package, name); // ui.view.{Harness}：依赖的别的包里有
    if (others.len in .{ 2, 3 }) { // engine.human.{Take}：engine.anim 和 engine.figure 都有，换成哪个说不准
        const last = others.len - 1;
        return say(fmt.alloc_print(a, $"it's in '{others[0..last].join(a, "', '")}' and '{others[last]}'"));
    }
    if (others.len == 1) {
        const other = others[0];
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
    }
    if (spelling.method_of_export(m, name, false)) |x| return elsewhere(m, at, lead, &x); // time.parse：DateTime.parse
    if (like.len == 0) {
        if (prefix.starts_with("std")) if (phrasebook.type_from_std(name)) |other| { // import std.core.collections.{HashSet}
            say(other.how);
            if (other.own.len != 0 and hide_symbol(m, other.own) != null) change(other.own);
            return;
        };
        if (whereabouts.in_submodule(m, name, at.unit)) |x| { // thread.Mutex 在 std.thread.sync 里
            say(x.how);
            return whereabouts.move_fix(m, at, name, x.path);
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
    const few = if (like.len == 0) all_exports(m) else "";
    spelling.report(m, "S012", at, if (few.len == 0) lead else fmt.alloc_print(a, $"{lead}: it has {few}"), name, like);
}

// 模块给别处用的东西不多时全列出来；多的是空的
fn all_exports(m: *Checker) []const u8 {
    const a = m.al();
    var out: []const u8 = "";
    var n: usize = 0;
    for *s in m.symbols.items {
        if (!s.is_pub or s.name.starts_with("operator")) continue;
        n += 1;
        if (n > 12) return "";
        out = if (n == 1) s.name else fmt.alloc_print(a, $"{out}, {s.name}");
    }
    return out;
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
pub fn export_symbol(m: *Checker, name: []const u8, at: Span, quiet: bool, shown: []const u8) ?*Symbol {
    const mod = if (shown.len != 0) shown else m.src().prefix;
    const s = hide_symbol(m, name);
    if (s == null) {
        if (glob_export(m, name, at)) |g| return g; // pub import .x.*：x 导出的也转出
        if (!quiet) no_export(m, mod, name, at);
        return null;
    }
    if (!s.is_pub) {
        if (!quiet) {
            const way = phrasebook.module_way(m.src().prefix, name); // heap.Arena：要的是 mem.Arena
            if (way == null and s.kind in .{ .alias, .module }) if (import_of(m, name)) |path| { // io.fmt：io 自己用着 fmt，不转出
                m.err("S017", at, fmt.alloc_print(
                    m.al(),
                    $"'{mod}' uses '{name}' itself but doesn't pass it on: import it here, 'import {path};', then '{name}.…'"
                ));
                return null;
            };
            if (way == null and s.is_import) if (whereabouts.used_by(m, name, false)) |x| { // shape.Size：shape 里写着 import geo.{Size};
                m.err(
                    "S017", at, fmt.alloc_print(m.al(), $"'{mod}' uses '{name}' itself but doesn't pass it on: {x.how}")
                );
                whereabouts.move_fix(m, at, name, x.path);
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
            if (way) |x| if (x.path.len != 0) whereabouts.move_fix(m, at, name, x.path);
            if (way == null and at.unit < m.w.prog.units.items.len
                and m.w.prog.units.items[at.unit].package == m.src().package) whereabouts.pub_fix(m, name, s.span);
        }
        return null;
    }
    resolve(m, s);
    if (s.kind != .alias) return s;
    if (!quiet) old_name(m, s, at);
    if (s.target != null) code_index.note_alias(m, at, s);
    return s.target;
}

// 函数的旧名字（标了弃用的 pub const make = make_it;）：跟到新的以前警告（S105）。转出它的 pub import 不算用
fn old_name(m: *Checker, s: *const Symbol, at: Span) void {
    const why = decl_deprecated(s.decl) ?? return;
    if (at.unit == s.span.unit or at.unit >= m.w.prog.units.items.len) return;
    for d in m.w.prog.units.items[at.unit].module.decls {
        if (d.data is .import_decl i and i.is_pub and d.span.begin <= at.begin and at.end <= d.span.end) return;
    }
    deprecated_use(m, why, s.name, at, s.span.unit);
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
pub fn is_local(x: Ctx, name: []const u8) bool {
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
    const own = &x.c.w.mods[m.unit];
    if (quiet) if (hide_symbol(own, name)) |s| if (s.kind == .alias) old_name(own, s, x.c.at(span)); // 先悄悄看一眼再用的（geo.make()）
    return export_symbol(own, name, x.c.at(span), quiet, x.text(path.span));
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

pub fn builtin_type(x: Ctx, name: []const u8) ?*Type {
    if (name == "Src") return x.tt().src_t();
    if (name == "Os") return x.tt().os_t();
    if (name == "Mode") return x.tt().mode_t();
    if (name == "Sanitize") return x.tt().sanitize_t();
    return null;
}

/// import builtin 里的一样东西。悬停的说明、补全的候选、报错里列的名字都从这张表来（2026-12-23：原来三处各写一遍，
/// 报错里漏了 hot、counters、Sanitize，补全没有）。值在 members.bsl 的 builtin_member 里给，类型在 builtin_type 里给：加一样这三处一起改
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
