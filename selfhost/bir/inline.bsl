// 内联（toolchain.md 第 3 节的 ⑧，release 档；自己的后端在选指令以前做）：小的直接调用把被调的 BIR 抄进来。
// 调用所在的块在调用处断开，后半截成新块，调用的值换成新块的参数（后面用到它的地方不用改）；被调的块照抄（值重新编号，
// 入口块的形参就是实参），ret 换成带着结果跳到后半截。被调的作用域挂在调用处下面一层（Scope.callee：内联帧的调试信息；
// 值的源码位置照旧是被调的，panic 报的位置不变）。被调里的 bind（调试器看的变量位置）不抄：内联进来的变量调试器看不到。
// 抄完的函数要重新 verify 一遍拿块的顺序（不过就不内联，用原来的）
import std.core.mem;
import std.core.collections.{RawList};
import basalt.front.hir;
import .ir;
import .ir.{Id, Op, Term, Edge, Case, Call};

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
    for k in [first..f.values.items.len) { f.values.items[k].op = remap(a, f.values.items[k].op, m); }
    for blk, j in g.blocks.items, [0..) {
        var end = remap_term(a, blk.end, m, bm, cont);
        if (blk.end is .tail c) { // 尾调用：抄进来就是普通的调用，结果带到后半截
            const v = f.values.items.len;
            f.values.push(a, .{ .ty = g.ret, .span = blk.span, .op = .{ .call = remap_call(a, c, m) }, .scope = scope_of(root, blk.scope), .fast = false });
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

fn ids(a: mem.Allocator, xs: []const Id, m: []const Id) []const Id {
    const out = mem.alloc(a, Id, xs.len);
    for x, i in xs, [0..) { out[i] = m[x]; }
    return out;
}

fn remap_call(a: mem.Allocator, c0: Call, m: []const Id) Call {
    var c = c0;
    switch (c.target) {
        .direct => {},
        .indirect => |*x| x.* = m[x.*],
        .closure => |*x| x.* = m[x.*],
        .method => |*x| x.receiver = m[x.receiver],
    }
    c.args = ids(a, c.args, m);
    return c;
}

// 一条指令的操作数换成抄本里的号（同 ir.operands 列的那些）
fn remap(a: mem.Allocator, op0: Op, m: []const Id) Op {
    var op = op0;
    switch (op) {
        .param, .int, .float_bits, .bool_, .bytes, .static_slice, .layout, .count, .none, .unit, .uninitialized, .poison, .error_name, .trace, .fn_ref => {},
        .ref, .load, .len, .array_len, .ptr, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int, .closure_ctx, .freeze, .assume_zero_end,
        .int_to_float, .float_to_int_sat, .float_resize, .bit_cast, .array_vector, .bool_to_int, .error_number, .enum_name, .some, .has, .has_at,
        .array_view, .tag, .error_text, .widen_error, .failure, .is_error, .error_code, .payload => |*x| x.* = m[x.*],
        .slot => |*x| if (x.init) |v| {
            x.init = m[v];
        },
        .address => |*x| {
            x.base = switch (x.base) {
                .value => |v| .{ .value = m[v] },
                .slot => |v| .{ .slot = m[v] },
                .array => |v| .{ .array = m[v] },
                .optional => |v| .{ .optional = m[v] },
                .variant => |v| .{ .variant = .{ .parent = m[v.parent], .index = v.index } },
                .global => x.base,
            };
            if (x.index) |k| x.index = m[k];
        },
        .atomic => |*x| x.args = ids(a, x.args, m),
        .numeric => |*x| x.args = ids(a, x.args, m),
        .intrinsic => |*x| x.args = ids(a, x.args, m),
        .asm => |*x| x.args = ids(a, x.args, m),
        .hash => |*x| {
            x.input = m[x.input];
            if (x.other) |o| x.other = m[o];
        },
        .store => |*x| {
            x.address = m[x.address];
            x.value = m[x.value];
        },
        .offset => |*x| {
            x.base = m[x.base];
            x.count = m[x.count];
        },
        .slice => |*x| {
            x.base = m[x.base];
            x.lo = m[x.lo];
            if (x.hi) |h| x.hi = m[h];
        },
        .resize, .enum_cast, .unwrap => |*x| x.value = m[x.value],
        .record, .array => |*xs| xs.* = ids(a, xs.*, m),
        .array_item => |*x| {
            x.base = m[x.base];
            x.index = m[x.index];
        },
        .field => |*x| x.base = m[x.base],
        .variant => |*x| if (x.value) |v| {
            x.value = m[v];
        },
        .project => |*x| x.base = m[x.base],
        .success => |*x| if (x.*) |v| {
            x.* = m[v];
        },
        .assertion => |*x| x.ok = m[x.ok],
        .same_len => |*x| {
            x.first = m[x.first];
            x.other = m[x.other];
        },
        .expect => |*x| x.cond = m[x.cond],
        .binary => |*x| {
            x.lhs = m[x.lhs];
            x.rhs = m[x.rhs];
        },
        .unary => |*x| x.operand = m[x.operand],
        .iface => |*x| x.context = m[x.context],
        .closure => |*x| if (x.context) |c| {
            x.context = m[c];
        },
        .call => |*x| x.* = remap_call(a, x.*, m),
        .cmp => |*x| {
            x.lhs = m[x.lhs];
            x.rhs = m[x.rhs];
        },
        .bind => |*x| x.value = m[x.value],
    }
    return op;
}

fn cases(a: mem.Allocator, cs: []const Case, bm: []const Id) []const Case {
    const out = mem.alloc(a, Case, cs.len);
    for c, i in cs, [0..) {
        out[i] = c;
        out[i].target = bm[c.target];
    }
    return out;
}

fn edge(a: mem.Allocator, e: Edge, m: []const Id, bm: []const Id) Edge {
    return .{ .target = bm[e.target], .args = ids(a, e.args, m), .latch = e.latch };
}

// 结尾：跳转的目标换成抄本里的块；ret 换成带着结果跳到后半截
fn remap_term(a: mem.Allocator, t: Term, m: []const Id, bm: []const Id, cont: Id) Term {
    return switch (t) {
        .jump => |e| .{ .jump = edge(a, e, m, bm) },
        .branch => |br| .{ .branch = .{ .cond = m[br.cond], .yes = edge(a, br.yes, m, bm), .no = edge(a, br.no, m, bm), .cover = br.cover } },
        .switch_ => |sw| .{ .switch_ = .{ .subject = m[sw.subject], .cases = cases(a, sw.cases, bm), .otherwise = bm[sw.otherwise], .otherwise_hint = sw.otherwise_hint } },
        .ret => |v| .{ .jump = .{ .target = cont, .args = one(a, m[v]) } },
        .ret_void => .{ .jump = .{ .target = cont } },
        .panic => |v| .{ .panic = m[v] },
        .panic_error => |v| .{ .panic_error = m[v] },
        .call_exit => |c| .{ .call_exit = remap_call(a, c, m) },
        .open, .missing_case, .unreachable_, .trap, .tail => t, // tail 由 splice 换成调用加跳转
    };
}
