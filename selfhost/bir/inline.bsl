// 内联（toolchain.md 第 3 节的 ⑧，release 档；自己的后端在选指令以前做）：小的直接调用把被调的 BIR 抄进来。
// 调用所在的块在调用处断开，后半截成新块，调用的值换成新块的参数（后面用到它的地方不用改）；被调的块照抄（值重新编号，
// 入口块的形参就是实参），ret 换成带着结果跳到后半截。被调的作用域挂在调用处下面一层（Scope.callee：内联帧的调试信息；
// 值的源码位置照旧是被调的，panic 报的位置不变）。被调里的 bind（调试器看的变量位置）不抄：内联进来的变量调试器看不到。
// 抄完的函数要重新 verify 一遍拿块的顺序（不过就不内联，用原来的）
import std.core.mem;
import std.core.collections.{RawList};
import basalt.front.hir;
import .ir;
import .remap;
import .ir.{Id, Term};

// 默认值量过（release 的编译器 check selfhost）：被调至多 96 个值、两层、不限增长时 24.9 MB、2.82 s；
// 现在这组 16.7 MB、2.81 s；被调至多 16 个值时 15.6 MB 但 3.23 s（热的小函数也抄不进来了）
pub const Limits = struct {
    values: usize = 32, // 被调的 BIR 至多这么多个值（常量也算一个值）
    blocks: usize = 12,
    rounds: u32 = 1, // 抄几层（抄进来的里面的调用再抄算第二层）
    growth: usize = 25, // 整个函数至多长到原来的 (100 + growth)% 再加 slack 个值（防代码膨胀）
    slack: usize = 50,
    tiny: usize = 12, // 至多这么多个值的被调（和 @inline(.always) 的）不管增长的限额、再多抄 tiny_rounds 层
    //                   （抄进来和调用本身差不多大：Parser.cur 这类；抄进来的 accept、advance 里面还调着 cur）
};
const tiny_rounds: u32 = 3; // 小被调多抄的层数（递归的小函数也就多抄这么几份）

// 被调的 BIR 能不能抄：不大；入口块没人跳回来（入口的形参换成了实参）；没有 #asm（模板里的标签抄两份会重名）。
// 被调里的尾调用抄进来是普通的调用、带着结果跳到后半截；不回来的调用（call_exit）照抄
pub fn inlinable(g: *const ir.Function, limits: Limits) bool {
    return why_not(g, limits) == null;
}

// 抄不了的原因（统计、查错用）；抄得了是 null
pub fn why_not(g: *const ir.Function, limits: Limits) ?[]const u8 {
    if (g.blocks.items.len == 0) return "no blocks";
    if (g.values.items.len > limits.values or g.blocks.items.len > limits.blocks) return "too big";
    for b in g.blocks.items {
        switch (b.end) {
            .open => return "open block",
            .jump => |e| if (e.target == 0) return "jump to the entry",
            .branch => |br| if (br.yes.target == 0 or br.no.target == 0) return "jump to the entry",
            .switch_ => |sw| {
                if (sw.otherwise == 0) return "jump to the entry";
                for c in sw.cases {
                    if (c.target == 0) return "jump to the entry";
                }
            },
            else => {},
        }
    }
    for v in g.values.items {
        if (v.op == .asm) return "asm";
    }
    return null;
}

// f 里 body 给得出 BIR 的直接调用都抄进来（抄进来的里面的再抄，嵌套至多 limits.rounds 层）；抄了给 true。
// 用工作表走块：抄完以后调用后面那半截（新块，和原来的同一层）接着看、照样抄，被调抄进来的块深一层
// （以前一轮里一个块只抄第一个调用、后半截下一轮才看，两轮下来一个块里只抄得了一两个调用：量过，热的小函数大多没内联）。
// 整个函数长到限额（原来的大小按 growth、slack 放大）以后不再抄
pub fn run(f: *ir.Function, body: Fn(*hir.Function) ?*const ir.Function, limits: Limits) bool {
    const a = f.a;
    const budget = f.values.items.len + f.values.items.len * limits.growth / 100 + limits.slack;
    var changed = false;
    var depth = RawList(u32){};
    defer depth.deinit(a);
    var work = RawList(Id){};
    defer work.deinit(a);
    for b in [0..f.blocks.items.len) {
        depth.push(a, 0);
        work.push(a, b);
    }
    while (work.pop()) |b| {
        if (depth.items[b] >= limits.rounds + tiny_rounds) continue;
        var i: usize = 0;
        while (i < f.blocks.items[b].body.items.len) : (i += 1) {
            const id = f.blocks.items[b].body.items[i];
            const v = f.values.items[id];
            if (v.op != .call or v.op.call.target != .direct) continue;
            const callee = v.op.call.target.direct;
            const g = body(callee) ?? continue;
            const tiny = g.values.items.len <= limits.tiny or callee.inline_always;
            if (!tiny and (f.values.items.len > budget or depth.items[b] >= limits.rounds)) continue;
            if (g.blocks.items[0].params.items.len != v.op.call.args.len) continue;
            const r = g.ret.data;
            if (r != .void_ and r != .noreturn and !ir.passable(g.ret)) continue; // 结果要当后半截的块参数
            const before = f.blocks.items.len;
            splice(f, b, i, id, callee, g);
            changed = true;
            // splice 先建后半截（before），再是被调的各块
            for nb in [before..f.blocks.items.len) {
                depth.push(a, if (nb == before) depth.items[b] else depth.items[b] + 1);
                work.push(a, nb);
            }
            break; // 这个块到调用处就断了：后半截在工作表里接着看
        }
    }
    return changed;
}

// 把块 b 的第 i 个值（调用 id）换成被调 g 的抄本
fn splice(f: *ir.Function, b: Id, i: usize, id: Id, callee: *hir.Function, g: *const ir.Function) void {
    const a = f.a;
    const call = f.values.items[id];
    const args = call.op.call.args;
    // 作用域：调用处下面一层是被调，被调自己的各层接在它下面
    f.scopes.push(a, .{ .parent = call.scope, .span = call.span, .callee });
    const root = f.scopes.items.len;
    for s in g.scopes.items { f.scopes.push(a, .{ .parent = scope_of(root, s.parent), .span = s.span, .callee = s.callee }); }
    // 后半截：调用后面的值和原来的结尾；调用的值成了它的参数（被调不返回值时没有参数）
    const cont = f.block();
    const n = f.blocks.items[b].body.items.len;
    const returns = g.ret.data != .void_ and g.ret.data != .noreturn;
    if (!returns) f.blocks.items[cont].body.push(a, id); // 不返回值的调用成了 unit：也得在块里（不然校验说它没定义，整个退回不内联）
    for x in f.blocks.items[b].body.items[i + 1 .. n] { f.blocks.items[cont].body.push(a, x); }
    f.blocks.items[b].body.replace_range(a, i, n - i, &.{});
    f.blocks.items[cont].end = f.blocks.items[b].end;
    f.blocks.items[cont].span = f.blocks.items[b].span;
    f.blocks.items[cont].scope = f.blocks.items[b].scope;
    f.values.items[id].op = if (returns) .param else .unit;
    if (returns) f.blocks.items[cont].params.push(a, id);
    // 被调的块、值：先都编上新号（跳回来的边、循环要用到后面的值），再改操作数
    const bm = mem.alloc(a, Id, g.blocks.items.len);
    for *x in bm { x.* = f.block(); }
    const none = ~(0 as Id);
    const m = mem.alloc(a, Id, g.values.items.len);
    for *x in m { x.* = none; }
    // 入口的形参就是实参；类型不全一样的（*T 传给 *const T 这些，调用处隐式加了限定）先 freeze 成形参的类型，放在前半截的最后
    for p, k in g.blocks.items[0].params.items, [0..) {
        const pt = g.values.items[p].ty;
        if (f.values.items[args[k]].ty == pt) {
            m[p] = args[k];
            continue;
        }
        const cv = f.values.items.len;
        f.values.push(a, .{ .ty = pt, .span = call.span, .op = .{ .freeze = args[k] }, .scope = call.scope, .fast = call.fast });
        f.blocks.items[b].body.push(a, cv);
        m[p] = cv;
    }
    const first = f.values.items.len;
    for blk, j in g.blocks.items, [0..) {
        if (j != 0) {
            for p in blk.params.items {
                m[p] = copy(f, g.values.items[p], root);
                f.blocks.items[bm[j]].params.push(a, m[p]);
            }
        }
        for x in blk.body.items {
            if (g.values.items[x].op == .bind) continue;
            m[x] = copy(f, g.values.items[x], root);
            f.blocks.items[bm[j]].body.push(a, m[x]);
            // 被调的形参槽（入口块里拿实参当初值的那种）抄进来就是普通的局部槽：换一份不是形参的 Local
            if (f.values.items[m[x]].op is .slot s) if (s.local.is_param) {
                const l = mem.create(a, hir.Local);
                l.* = s.local.*;
                l.is_param = false;
                f.values.items[m[x]].op = .{ .slot = .{ .local = l, .init = s.init } };
            }
        }
    }
    // 没抄的 bind（调试器看的变量位置）也是值：用到它的地方换成它绑的那个（顺着 bind 链找）。以前留着空号，
    // 抄完的函数校验不过、整个退回不内联：量过 selfhost 有六千多个函数这样，内联几乎没生效
    for blk in g.blocks.items {
        for x in blk.body.items {
            if (g.values.items[x].op != .bind) continue;
            var y = x;
            while (g.values.items[y].op == .bind) y = g.values.items[y].op.bind.value;
            m[x] = m[y];
        }
    }
    for k in [first..f.values.items.len) { f.values.items[k].op = remap.op(a, f.values.items[k].op, m); }
    for blk, j in g.blocks.items, [0..) {
        var end = remap_term(a, blk.end, m, bm, cont);
        if (blk.end is .tail c) { // 尾调用：抄进来就是普通的调用，结果带到后半截
            const v = f.values.items.len;
            f.values.push(a, .{ .ty = g.ret, .span = blk.span, .op = .{ .call = remap.call(a, c, m) }, .scope = scope_of(root, blk.scope), .fast = false });
            f.blocks.items[bm[j]].body.push(a, v);
            end = if (returns) .{ .jump = .{ .target = cont, .args = one(a, v) } } else .{ .jump = .{ .target = cont } };
        }
        const nb = &f.blocks.items[bm[j]];
        nb.end = end;
        nb.span = blk.span;
        nb.scope = scope_of(root, blk.scope);
    }
    f.blocks.items[b].end = .{ .jump = .{ .target = bm[0] } };
}

fn scope_of(root: Id, s: Id) Id {
    return if (s == 0) root else root + s;
}

fn copy(f: *ir.Function, v: ir.Value, root: Id) Id {
    const id = f.values.items.len;
    var c = v;
    c.scope = scope_of(root, v.scope);
    f.values.push(f.a, c);
    return id;
}

fn one(a: mem.Allocator, v: Id) []const Id {
    const out = mem.alloc(a, Id, 1);
    out[0] = v;
    return out;
}

// 结尾：跳转的目标换成抄本里的块；ret 换成带着结果跳到后半截
fn remap_term(a: mem.Allocator, t: Term, m: []const Id, bm: []const Id, cont: Id) Term {
    return switch (t) {
        .ret => |v| .{ .jump = .{ .target = cont, .args = one(a, m[v]) } },
        .ret_void => .{ .jump = .{ .target = cont } },
        .tail => t, // tail 由 splice 换成调用加跳转
        else => remap.term(a, t, m, bm),
    };
}
