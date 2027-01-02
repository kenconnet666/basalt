//*
增量检查（用户 2026-12-21 定做；daemon.md 第 1.4 节）：编辑器里改了一个文件、只动了函数体时，在上一次查完的 World 上只重查变了的那几个函数。

    if (update.edit(w, unit, text, fresh)) …   // fresh 是新文字解析出来的；false：这次改动要整个重查（World 没动过）

- 函数体以外的记号一个不差才走这里（fresh 和原来的声明一一对上；空白和注释可以变）：签名、类型、import、全局变量都没变，别的函数查出来的结果照样算数；
- 语法树长得一样的地方节点留在原来的地址、内容换成新的（泛型的实例按声明的地址认，HIR、符号都指着它们）：所以这个文件的树不能是几份分析共用的那份
  （没存盘的文件由 load 单独解析）；
- 位置（索引、诊断、符号、类型）按改动前后的长度差平移，变了的函数体里的去掉、重查时重新登记；
- 函数的体被别处借走过的退回整个重查：编译期跑过（结果可能进了类型）、调的地方读过它的体（贴进去、内联、翻成 SQL：World.borrowed）、类型函数、@target 的多版本。

泛型的实例里报的错，造它的那一处改了以后还在不在说不准：照旧留着、记 w.doubtful——编辑器里停手以后后台整个查一遍；命令行
和 MCP 要的是准的，看到它就当场整个重查（2026-12-31：改好了的错常驻进程还在报，冷启动没有）。
留着上一次的、等整个重查时才更新的（语言服务停手以后在后台查一遍兜底）：没用的 !（S117，有索引时）、只有旧的体才用到的泛型实例里报的错。
改了的函数会出的错误不一样了，别处按错误分支的 switch（S021）当场全部重新核对。
*//

import std.core.mem;
import std.core.collections.{RawList, Set};
import basalt.syntax.ast;
import basalt.syntax.lexer;
import basalt.syntax.lexer.{Diags};
import .lent;
import .attributes;
import .spilled;
import .eval;
import .guesses;
import .hir;
import .lints;
import .errsets;
import .reach;
import .dangling;
import .module;
import .body;

// 一个函数体：声明（原来的和新的，都是同一种）和体的范围
const Slot = struct {
    old: Owner,
    new: Owner,
    was: ast.Span,
    now: ast.Span,
    changed: bool = false,

    const Owner = union(enum) { func: *ast.FnDecl, block: *ast.TestDecl };
};

// 两份文字里对得上的一段：体外一串相对位置没变的记号，或者一个函数体（changed：里面变了）
const Piece = struct { was: ast.Span, now: ast.Span, changed: bool = false };

// 改的这一次：原来的位置 → 新的位置
const Moves = struct {
    unit: u32,
    slots: []const Slot,
    pieces: []const Piece, // 按位置排；段和段之间只有空白和注释

    // 体外的、没变的体里的平移；变了的体里的给 null。两段紧挨着时那个位置算谁的：一段文字的末尾（ending）跟前一段，开头跟后一段
    fn at(self: *const Moves, off: u32, ending: bool) ?u32 {
        const lo = self.pieces.partition_point(|x| => x.was.begin < off or (x.was.begin == off and !ending)); // 前一段的开头在 off 以前
        if (lo == 0) return off;
        const p = &self.pieces[lo - 1];
        if (off >= p.was.end) return off - p.was.end + p.now.end;
        return if (p.changed and off != p.was.begin) null else off - p.was.begin + p.now.begin;
    }

    fn span(self: *const Moves, s: ast.Span) ?ast.Span {
        if (s.end == 0) return s; // 没有位置的
        return .{
            .begin = self.at(s.begin, s.begin == s.end) ?? return null,
            .end = self.at(s.end, true) ?? return null
        };
    }

    // 别的模块里的不动；在变了的体里的给 null
    fn whole(self: *const Moves, s: Span) ?Span {
        if (s.unit != self.unit) return s;
        const m = self.span(.{ .begin = s.begin, .end = s.end }) ?? return null;
        return .{ .unit = s.unit, .begin = m.begin, .end = m.end };
    }

    fn move(self: *const Moves, s: *ast.Span) void {
        s.* = self.span(s.*) ?? return;
    }

    fn move_whole(self: *const Moves, s: *Span) void {
        s.* = self.whole(s.*) ?? return;
    }
};

// ---------------------------------------------------------------- 能不能只查变了的

fn body_of(o: Slot.Owner) ?*ast.Node {
    return switch (o) {
        .func => |f| f.body,
        .block => |t| if (t.table) |tb| tb.data.for_loop.body else t.body, // 表测试的体是表的 for 的体
    };
}

// 两份声明里的函数体一一对上（类型里的方法也进去）；对不上给 false。别的声明不看：里面的字都算体外的，变了下面比得出来
fn pair_up(a: mem.Allocator, old: []*ast.Node, new: []*ast.Node, out: *RawList(Slot)) bool {
    if (old.len != new.len) return false;
    for o, i in old, [0..) {
        const n = new[i];
        switch (o.data) {
            .fn_decl => |f| {
                if (n.data != .fn_decl) return false;
                const g = n.data.fn_decl;
                // 类型函数：体是造类型的（在编译期跑），变了要整个重查；它造的类型的方法和别的方法一样，钻进去找
                if (module.is_type_kw(f.ret) and f.body != null and g.body != null) {
                    if (!pair_made(a, f.body, g.body, out)) return false;
                } else if (!pair_one(a, .{ .func = f }, .{ .func = g }, out)) return false;
            },
            .test_decl => |t| {
                if (n.data != .test_decl) return false;
                if (!pair_one(a, .{ .block = t }, .{ .block = n.data.test_decl }, out)) return false;
            },
            .var_decl => |v| {
                if (n.data != .var_decl) return false;
                const ov = v.value ?? continue;
                const nv = n.data.var_decl.value ?? return false;
                if (ov.data != .container_type) continue;
                if (nv.data != .container_type
                        or !pair_up(a, ov.data.container_type.decls, nv.data.container_type.decls, out))
                    return false;
            },
            else => {},
        }
    }
    return true;
}

// 类型函数的体里写着的 struct { … } 这些：里面的方法一一对上
fn pair_made(a: mem.Allocator, old: *ast.Node, new: *ast.Node, out: *RawList(Slot)) bool {
    if (old.data is .container_type c) {
        return new.data == .container_type and pair_up(a, c.decls, new.data.container_type.decls, out);
    }
    var xs: RawList(*ast.Node) = .{};
    defer xs.deinit(a);
    var ys: RawList(*ast.Node) = .{};
    defer ys.deinit(a);
    ast.children(a, old, &xs);
    ast.children(a, new, &ys);
    if (xs.items.len != ys.items.len) return false;
    for x, i in xs.items, [0..) {
        if (!pair_made(a, x, ys.items[i], out)) return false;
    }
    return true;
}

fn pair_one(a: mem.Allocator, old: Slot.Owner, new: Slot.Owner, out: *RawList(Slot)) bool {
    const ob = body_of(old);
    const nb = body_of(new);
    if (ob == null and nb == null) return true; // extern fn
    if (ob == null or nb == null) return false;
    out.push(a, .{ .old, .new, .was = ob.span, .now = nb.span });
    return true;
}

// 体以外的记号一个不差（空白、注释可以变）：给出两份文字怎么对上；对不上是 false
fn match_outside(
    a: mem.Allocator, was: []const u8, now: []const u8, slots: []const Slot, out: *RawList(Piece)
) bool {
    var i: u32 = 0;
    var j: u32 = 0;
    for s in slots {
        if (s.was.begin < i or s.now.begin < j) return false; // 没按位置排：语法错得对不上了（节点的先后都是写的先后）
        if (!match_gap(a, was, now, .{ .begin = i, .end = s.was.begin }, .{ .begin = j, .end = s.now.begin }, out))
            return false;
        out.push(a, .{ .was = s.was, .now = s.now, .changed = s.changed });
        i = s.was.end;
        j = s.now.end;
    }
    return match_gap(a, was, now, .{ .begin = i, .end = was.len as u32 }, .{ .begin = j, .end = now.len as u32 }, out);
}

fn match_gap(
    a: mem.Allocator, was: []const u8, now: []const u8, x: ast.Span, y: ast.Span, out: *RawList(Piece)
) bool {
    const old = was[x.begin..x.end];
    const new = now[y.begin..y.end];
    if (old == new) {
        if (old.len != 0) out.push(a, .{ .was = x, .now = y });
        return true;
    }
    var diags = Diags{ .a };
    defer diags.deinit();
    const xs = lexer.lex(a, old, &diags);
    defer mem.free(a, xs);
    const ys = lexer.lex(a, new, &diags);
    defer mem.free(a, ys);
    if (xs.len != ys.len or diags.list.items.len != 0) return false;
    const first = out.items.len;
    for t, k in xs, [0..) {
        const u = ys[k];
        if (t.kind != u.kind) return false;
        if (t.kind == .eof) break;
        if (k != 0 and t.newline_before != u.newline_before) return false; // 换行会改意思（下一行开头的 ( 不接上一行）
        if (old[t.begin..t.end] != new[u.begin..u.end]) return false;
        const p = Piece{
            .was = .{ .begin = x.begin + t.begin, .end = x.begin + t.end },
            .now = .{ .begin = y.begin + u.begin, .end = y.begin + u.end }
        };
        if (out.items.len > first) {
            const last = &out.items[^1];
            if (p.was.begin - last.was.end == p.now.begin - last.now.end) { // 中间一样宽：接成一段
                last.was.end = p.was.end;
                last.now.end = p.now.end;
                continue;
            }
        }
        out.push(a, p);
    }
    return true;
}

// 变了的体对应的函数（泛型的每个实例、测试块）；有哪个的体被别处借走过、不能单独重查时给 null
fn touched(w: *World, slots: []const Slot) ?RawList(*hir.Function) {
    var decls: Set(u64) = .{};
    defer decls.deinit(w.a);
    for s in slots {
        if (!s.changed) continue;
        const key: u64 = switch (s.old) { .func => |f| #int_from_ptr(f), .block => |t| #int_from_ptr(t) };
        if (w.borrowed.contains(key)) return null;
        decls.put(w.a, key);
    }
    var out: RawList(*hir.Function) = .{};
    for f in w.functions.items {
        const key: u64 = if (f.test_decl) |t| #int_from_ptr(t) else #int_from_ptr(f.decl);
        if (!decls.contains(key) or f.body == null) continue; // 体没查过的：用到时查的就是新的
        if (f.thunk_of != null) continue; // 具名函数交给 Fn 时造的转发：声明是原函数的，体是编译器造的
        const type_fn = if (f.ty) |t| t.data.function.ret.data == .meta else true;
        if (f.ct_called
                or f.comptime_only
                or type_fn
                or f.version_of != null
                or f.version_checks.len != 0
                or f.checking) {
            out.deinit(w.a);
            return null;
        }
        out.push(w.a, f);
    }
    return out;
}

// ---------------------------------------------------------------- 换上新的

// 诊断：变了的函数里的去掉（重查时再报），别的平移。报在别处、附注指进变了的体里的（那里造出来的泛型实例里的错）留着、
// 去掉那条附注：改了以后还在不在要整个重查才知道，那一遍停手以后在后台做。2026-12-25 以前为它当场整个重查——
// 打到一半的一句常常留下这么一条，之后每打一个字都整个包查一遍（界面库上一秒多）
fn move_diags(w: *World, m: *const Moves) void {
    var kept: RawList(Diag) = .{};
    for d in w.diags.items {
        var x = d;
        x.span = m.whole(d.span) ?? continue;
        if (in_changed_head(m, d)) continue;
        x.notes = .{};
        for n in d.notes.items {
            if (m.whole(n.span)) |at| x.notes.push(w.a, .{ .span = at, .message = n.message });
        }
        var lost = false;
        for *f in x.fixes.items {
            const edits = mem.dupe(w.a, Edit, f.edits);
            for *e in edits { e.span = m.whole(e.span) ?? { lost = true; continue; }; }
            f.edits = edits;
        }
        if (lost) x.fixes = .{};
        kept.push(w.a, x);
    }
    w.diags = kept;
}

// 变了的函数的参数上报的“没用到”（S103）、“没放”（S106）也是查体时报的
fn in_changed_head(m: *const Moves, d: Diag) bool {
    if (d.span.unit != m.unit or (d.code != "S103" and d.code != "S106")) return false;
    for s in m.slots {
        if (!s.changed) continue;
        const head = switch (s.old) { .func => |f| f.name_span.begin, .block => |t| t.name_span.begin };
        if (d.span.begin >= head and d.span.end <= s.was.begin) return true;
    }
    return false;
}

fn move_symbols(m: *const Moves, list: *RawList(Symbol)) void {
    for *s in list.items {
        if (s.span.unit == m.unit) m.move_whole(&s.span);
    }
}

// 这个模块里声明的类型：自己的、字段 / 成员 / 变体的、里层声明的位置
fn move_types(w: *World, m: *const Moves) void {
    for e in w.name_origins { m.move_whole(w.name_origins.get_ptr(e.key).!); }
    for t in w.types.named_types.items {
        if (t.data == .interface_) continue;
        const nd = t.named() ?? continue;
        switch (t.data) { // 照着别的类型造的：可能抄自别的模块
            .struct_ => |s| for *f in s.fields.items { m.move_whole(&f.origin); },
            .enum_ => |e| for *x in e.members.items { m.move_whole(&x.origin); },
            .union_ => |u| for *v in u.variants.items { m.move_whole(&v.origin); },
            else => {},
        }
        if (nd.site.unit == m.unit) m.move_whole(&nd.site);
        if (nd.unit != m.unit) continue; // 没有声明节点的也要：query.table(…).fields(.{ … }) 造的，字段的位置是写在那里的
        m.move(&nd.span);
        m.move(&nd.name_span);
        move_symbols(m, &nd.members);
        switch (t.data) {
            .struct_ => |s| for *f in s.fields.items { m.move(&f.span); },
            .enum_ => |e| for *x in e.members.items { m.move(&x.span); },
            .union_ => |u| for *v in u.variants.items { m.move(&v.span); },
            else => {},
        }
    }
}

// 没变的函数的 HIR 里的位置（要生成代码的才做：调试信息的行、panic 报的位置）：这个模块的，和体里贴了它的代码的别的模块的
fn move_bodies(w: *World, m: *const Moves, changed: []const *hir.Function) void {
    var again: Set(*hir.Function) = .{};
    defer again.deinit(w.a);
    for f in changed { again.put(w.a, f); }
    var s = Shift{ .w, .moves = m };
    defer s.seen.deinit(w.a);
    for f in w.functions.items {
        if (f.unit != m.unit) continue;
        for *d in f.defaults { shift(?*hir.Expr, &s, d); }
        if (f.body != null and !again.contains(f)) shift(?*hir.Block, &s, &f.body);
    }
    if (w.foreign.get_ptr(m.unit)) |list| {
        for f in list.items {
            if (f.body != null and f.unit != m.unit and !again.contains(f)) shift(?*hir.Block, &s, &f.body);
        }
    }
}

const Shift = struct {
    w: *World,
    moves: *const Moves,
    seen: Set(usize) = .{}, // 节点会被几处指着（默认参数、解构）：只挪一次

    fn first(self: *Shift, p: usize) bool {
        if (self.seen.contains(p)) return false;
        self.seen.put(self.w.a, p);
        return true;
    }
};

// 按类型一层层走 HIR 的节点，碰到位置就平移。类型、函数、全局变量、语法树不进去
fn shift(T: type, s: *Shift, x: *T) void {
    if (T == Span) {
        s.moves.move_whole(x);
    } else if (T == hir.Var) {
        if (s.first(#int_from_ptr(x.local))) s.moves.move_whole(&x.local.span);
        shift(?*hir.Expr, s, &x.init);
    } else if (#type_kind(T) == .pointer) {
        const E = #elem(T);
        if (E == hir.Expr
                or E == hir.Stmt
                or E == hir.Block
                or E == hir.While
                or E == hir.Expect
                or E == hir.MakeIface
                or E == hir.IfaceCall
                or E == hir.CallValue
                or E == hir.MakeType) {
            if (s.first(#int_from_ptr(x.*))) shift(E, s, x.*);
        }
    } else if (#type_kind(T) == .slice) {
        if (#type_kind(#elem(T)) != .int) {
            for *e in x.* { shift(#elem(T), s, e); }
        }
    } else if (#type_kind(T) == .optional) {
        var v = x.* ?? return;
        shift(#elem(T), s, &v);
        x.* = v;
    } else if (#type_kind(T) == .struct_) {
        for f in #fields(T) { shift(f.type, s, &#field(x.*, f.name)); }
    } else if (#type_kind(T) == .union_) {
        for f in #fields(T) {
            if (comptime f.type != void) {
                if (#tag_name(x.*) == f.name) {
                    shift(f.type, s, &#field(x.*, f.name));
                    return;
                }
            }
        }
    }
}

// text：新的文字，fresh：它解析出来的（和 text 都从活得和 w 一样长的分配器来）。false 是这次改动要整个重查，w 没有动过；
// true 时 w、它的索引已经是新的样子——查到一半被取消（w.cancelled()）的不能再用
pub fn edit(w: *World, unit: u32, text: []const u8, fresh: *const ast.Module) bool {
    defer eval.drop_spare_stack();
    const c = &w.mods[unit];
    const u = c.src();
    if (u.is_c or w.cancelled()) return false;
    if (w.prog.packages.items[u.package].external or (u.lazy and !w.prog.editable)) return false; // 不是自己一份的语法树不能改
    var slots: RawList(Slot) = .{};
    defer slots.deinit(w.a);
    if (!pair_up(w.a, u.module.decls, fresh.decls, &slots)) return false;
    if (u.text == text) return true;
    for *s in slots.items {
        s.changed = u.text[s.was.begin..s.was.end] != text[s.now.begin..s.now.end]
            or meets(u.module.broken, s.was) or meets(fresh.broken, s.now);
    }
    var pieces: RawList(Piece) = .{};
    defer pieces.deinit(w.a);
    if (!match_outside(w.a, u.text, text, slots.items, &pieces)) return false;
    var funcs = touched(w, slots.items) ?? return false;
    defer funcs.deinit(w.a);
    const m = Moves{ .unit, .slots = slots.items, .pieces = pieces.items };

    // 从这里起动 w
    forget_uses(c, slots.items);
    w.edits += 1;
    move_diags(w, &m);
    if (w.opts.index) |ix| ix.edited(unit, |s| => m.whole(s));
    move_symbols(&m, &c.symbols);
    move_types(w, &m);
    for *s in w.error_switches.items { m.move_whole(&s.span); }
    for g in w.globals.items {
        if (g.unit == unit) m.move(&g.span);
    }
    for f in w.functions.items {
        if (f.site.unit == unit) m.move_whole(&f.site);
        if (f.unit != unit) continue;
        for p in f.params { m.move_whole(&p.span); }
    }
    if (w.prog.editable) {
        move_bodies(w, &m, funcs.items);
        w.moved.put(w.a, unit);
    }
    var ei = w.error_decls.iter();
    while (ei.next()) |e| m.move_whole(&e.value);
    for *s in c.test_spans.items { m.move(s); }
    for n, i in u.module.decls, [0..) { ast.overwrite(n, fresh.decls[i]); } // 声明一一对上了（pair_up）
    u.text = text;
    u.module = .{ ..fresh.*, .decls = u.module.decls }; // 别的（坏掉的那几句、着色用的位置……）都是新的：记的是新文字里的位置
    w.doc_lines.remove(unit);
    w.allows[unit].clear();
    module.collect_allows(c);
    recheck(w, c, funcs.items);
    return true;
}

// 变了的体里以前提到的 import 不再当用到了：最后一处用它的那句删了的话该说没用到（还用着的，查的时候、数名字的时候再记上）
fn forget_uses(c: *Checker, slots: []const Slot) void {
    const text = c.src().text;
    for *s in c.symbols.items {
        if (!s.is_import or !s.used) continue;
        const there = slots.any(|x| => x.changed and lexer.find_word(text[x.was.begin..x.was.end], s.name, 0) != null);
        if (there) s.used = false;
    }
}

// 坏掉的语句里有碰着这个体的：字一样、读出来的树也可能不一样（别处少一个括号，补救的办法就不同）
fn meets(broken: []const ast.Span, at: ast.Span) bool {
    return broken.any(|x| => x.begin < at.end and at.begin < x.end);
}

fn recheck(w: *World, c: *Checker, funcs: []const *hir.Function) void {
    var before = mem.replace(&w.diags, .{});
    w.last = null;
    w.errors = 0;
    w.escapes_reported = false;
    var gone = reach.old_lambdas(w, funcs);
    defer gone.deinit(w.a);
    var switches: usize = 0; // 对任意错误的 switch：变了的函数的去掉，重查时重新登记，只核对新的
    for s in w.error_switches.items {
        if (funcs.contains(s.func) or gone.contains(s.func)) continue;
        w.error_switches.items[switches] = s;
        switches += 1;
    }
    w.error_switches.items = w.error_switches.items[0..switches];
    var handed: usize = 0;
    for h in w.handed.items {
        if (funcs.contains(h.func) or gone.contains(h.func)) continue;
        w.handed.items[handed] = h;
        handed += 1;
    }
    w.handed.items = w.handed.items[0..handed];
    var leaks: usize = 0;
    for x in w.leaks.items {
        if (funcs.contains(x.func) or gone.contains(x.func)) continue;
        w.leaks.items[leaks] = x;
        leaks += 1;
    }
    w.leaks.truncate(leaks);
    var given: usize = 0;
    for x in w.given.items {
        if (funcs.contains(x.func) or gone.contains(x.func)) continue;
        w.given.items[given] = x;
        given += 1;
    }
    w.given.truncate(given);
    var spills: usize = 0;
    for x in w.spills.items {
        if (funcs.contains(x.func) or gone.contains(x.func)) continue;
        w.spills.items[spills] = x;
        spills += 1;
    }
    w.spills.truncate(spills);
    var sources: RawList(errsets.Own) = .{}; // 改以前各自会出哪些错误
    defer sources.deinit(w.a);
    for f in funcs { sources.push(w.a, errsets.own_sources(w.a, f)); }
    for f in funcs {
        f.body = null;
        f.lends = null;
        f.has_errors = false;
        f.pruned = false;
        w.reached.remove(f);
        for p in f.params { p.* = p.as_param(); }
        if (f.test_decl) |t| f.decl.body = t.body;
        const mark = w.mark();
        w.guessing = f.guessed; // 占位实例：同头一次查它时，算不出的类型实参拿“不知道”顶上
        body.check_one(c, f);
        if (f.guessed) { // LSP 的占位实例（和它带出来的）：报的错只留挑出来的
            drain(w);
            guesses.keep_names(w, mark.diags);
            w.rewind(mark);
        }
        guesses.report(w);
        w.guessing = false;
        if (w.cancelled()) return;
    }
    drain(w);
    run_type_blocks(w);
    if (w.cancelled()) return;
    lent.settle(w);
    reach.report_escapes(w);
    dangling.settle(w);
    spilled.settle(w);
    attributes.check_stages(w);
    var others = false; // 有哪个会出的错误不一样了：别的函数里的 switch 可能漏了、多了
    for f, i in funcs, [0..) { others = others or !errsets.own_sources(w.a, f).same(&sources.items[i]); }
    errsets.check_error_switches_from(w, if (others) 0 else switches);
    if (w.opts.index) |ix| ix.settle_tentative();
    w.settle_diags();
    // 旧的和新的合起来；没用到的 import、私有声明按新的语法树重新算
    var kept: usize = 0;
    for d in before.items {
        if ((d.code == "S102" or d.code == "S126") and d.span.unit == c.unit) continue;
        if (d.whole) continue; // 上面整个重算过
        if (others
                and d.code == "S021"
                and w.error_switches.items.any(|s| => s.span.unit == d.span.unit and s.span.begin == d.span.begin))
            continue; // 重新核对过了
        if (d.code == "S117" and w.opts.index == null) continue; // 见下面
        before.items[kept] = d;
        kept += 1;
    }
    before.items = before.items[0..kept];
    w.doubtful = before.items.any(|d| => d.from_instance);
    before.append_slice(w.a, w.diags.items);
    w.diags = before;
    if (!c.external()) { lints.warn_imports(c); lints.warn_private(c); }
    w.order_diags();
    w.last = null;
    w.errors = 0;
    for d in w.diags.items {
        if (d.severity == .error_) w.errors += 1;
    }
    // 接着编的（没有索引）：没用的 ! 照从头查的规矩，没错误时整个看一遍。编辑器里等停手以后那一遍
    if (w.opts.index == null and w.errors == 0 and w.prog.diags.items.len == 0) {
        errsets.check_infallible(w);
        var left: usize = 0; // 这时候才报的，前面 settle_diags 没过到：标准库里的、关掉的不要
        for *d in w.diags.items {
            if (d.code == "S117" and !w.heeds(d)) continue;
            if (d.severity == .error_) w.errors += 1;
            w.diags.items[left] = d.*;
            left += 1;
        }
        w.diags.items = w.diags.items[0..left];
        w.order_diags();
    }
}
