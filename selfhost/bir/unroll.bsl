//*
计数已知的小循环整个展开（release 档，自己的后端在内联、折叠以后做；同 LLVM 的 full unroll）。循环按带 latch 的回边认
（ir.Edge.latch：回到循环开头的那条边）：开头的块按条件分支进循环体或者出去，条件是开头的一个块参数（循环变量）和常量比，
它从外面进来时是常量、latch 带回去的是它加减一个常量——照着模拟算出次数（至多 max_trips 次）。展开是把循环（开头加循环体）
抄 T 份首尾接起来：每份的开头不带参数，参数直接换成上一份 latch 带过来的值（第一份是外面进来的），循环变量在每份里都是常量，
折一遍以后下标是常量，sroa 能把小数组拆开；最后一份的开头直接跳到出口。原来的循环走不到了，由 remap.compact 去掉。
不展开的：循环里定义的值在循环外面直接用到（不经边的实参）、多于一条回边、外面进来的边多于一条、循环体里还有跳到外面的块的出口（break）、展开以后太大的。

    const changed = unroll.run(&f);
*//

import std.core.mem;
import std.core.collections.{RawList};
import .ir;
import .ir.{Id};
import .remap;

const max_trips = 8;
const max_values = 1500; // 展开以后循环的值至多这么多（内联进来的 mem.read 一次是八个字节的读、拼：一轮就上百个值）

// 改了给 true
pub fn run(f: *ir.Function) bool {
    var changed = false;
    var rounds: u32 = 0;
    while (rounds < 16) : (rounds += 1) { // 一次展开一个（编号变了，重新找）；里外几层的逐个展开
        const alias = unroll_one(f) ?? break;
        changed = true;
        remap.compact(f, alias);
    }
    return changed;
}

const none: Id = ~(0 as Id);

// 展开了一个循环时给出外面用到的开头的值要换成的（最后一份里的那个）
fn unroll_one(f: *ir.Function) ?[]Id {
    var arena = mem.Arena.init(f.a);
    defer arena.deinit();
    const al = arena.allocator();
    const nb = f.blocks.items.len;
    const preds = mem.alloc(al, RawList(Id), nb);
    for *p in preds { p.* = .{}; }
    for blk, b in f.blocks.items, [0..) {
        var it = ir.successors(blk.end);
        while (it.next()) |s| preds[s].push(al, b);
    }
    // 里层的先：块的编号大的回边先试
    var q = nb;
    while (q > 0) {
        q -= 1;
        const h = latch_target(f.blocks.items[q].end) ?? continue;
        if (try_unroll(f, al, preds, h, q)) |alias| return alias;
    }
    return null;
}

// 结尾里带 latch 的边跳到哪
fn latch_target(t: ir.Term) ?Id {
    return switch (t) {
        .jump => |e| if (e.latch != null and !ir.pinned(e)) e.target else null,
        .branch => |br| if (br.yes.latch != null and !ir.pinned(br.yes)) br.yes.target else if (br.no.latch != null and !ir.pinned(br.no)) br.no.target else null,
        else => null,
    };
}

// 值 x 顺着 bind / freeze 下去是不是整数常量
fn const_of(f: *const ir.Function, x0: Id) ?i512 {
    var x = x0;
    while (true) {
        switch (f.values.items[x].op) {
            .int => |v| return v,
            .bind => |b| x = b.value,
            .freeze => |y| x = y,
            else => return null,
        }
    }
}

fn root_of(f: *const ir.Function, x0: Id) Id {
    var x = x0;
    while (true) {
        switch (f.values.items[x].op) {
            .bind => |b| x = b.value,
            .freeze => |y| x = y,
            else => return x,
        }
    }
}

// 结尾里跳到 h 的边（至多一条）
fn edge_to(t: ir.Term, h: Id) ?ir.Edge {
    return switch (t) {
        .jump => |e| if (e.target == h) e else null,
        .branch => |br| if (br.yes.target == h) br.yes else if (br.no.target == h) br.no else null,
        else => null,
    };
}

fn try_unroll(f: *ir.Function, al: mem.Allocator, preds: []const RawList(Id), h: Id, latch: Id) ?[]Id {
    const nb = f.blocks.items.len;
    // 循环的块：从 latch 倒着找到 h
    const inloop = mem.alloc(al, bool, nb);
    for *x in inloop { x.* = false; }
    inloop[h] = true;
    var work = RawList(Id){};
    defer work.deinit(al);
    if (!inloop[latch]) {
        inloop[latch] = true;
        work.push(al, latch);
    }
    while (work.pop()) |x| {
        for p in preds[x].items {
            if (inloop[p]) continue;
            inloop[p] = true;
            work.push(al, p);
        }
    }
    // 开头：条件分支，一边进循环、一边出去；只有一条回边、外面进来的只有一条边
    const br = if (f.blocks.items[h].end is .branch b) b else return null;
    const enter_yes = inloop[br.yes.target] and !inloop[br.no.target];
    const enter_no = inloop[br.no.target] and !inloop[br.yes.target];
    if (!enter_yes and !enter_no) return null;
    const enter = if (enter_yes) br.yes else br.no;
    const exit = if (enter_yes) br.no else br.yes;
    var back: u32 = 0;
    var pre: Id = none;
    var outside: u32 = 0;
    for p in preds[h].items {
        if (inloop[p]) back += 1 else {
            pre = p;
            outside += 1;
        }
    }
    if (back != 1 or outside != 1) return null;
    // 跳到外面的块的出口只有开头那一条（循环体里 break 出去的话，那里用到的开头的值换成最后一份的就不支配那里了）
    for b in [0..nb) {
        if (!inloop[b] or b == h) continue;
        var it = ir.successors(f.blocks.items[b].end);
        while (it.next()) |sx| if (!inloop[sx]) return null;
    }
    const pre_edge = edge_to(f.blocks.items[pre].end, h) ?? return null;
    const back_edge = edge_to(f.blocks.items[latch].end, h) ?? return null;
    if (f.blocks.items[pre].end is .branch pb) if (pb.yes.target == h and pb.no.target == h) return null;
    // 条件：开头的块参数 iv 和常量比
    const params = f.blocks.items[h].params.items;
    const cmp = if (f.values.items[root_of(f, br.cond)].op is .cmp c) c else return null;
    var iv: usize = none;
    var iv_left = true;
    var bound: i512 = 0;
    for p, j in params, [0..) {
        if (root_of(f, cmp.lhs) == p) if (const_of(f, cmp.rhs)) |k| {
            iv = j;
            bound = k;
        };
        if (root_of(f, cmp.rhs) == p) if (const_of(f, cmp.lhs)) |k| {
            iv = j;
            bound = k;
            iv_left = false;
        };
    }
    if (iv == none) return null;
    const init = const_of(f, pre_edge.args[iv]) ?? return null;
    const step_op = if (f.values.items[root_of(f, back_edge.args[iv])].op is .binary sb) sb else return null;
    if (root_of(f, step_op.lhs) != params[iv]) return null;
    var step = const_of(f, step_op.rhs) ?? return null;
    switch (step_op.op) {
        .add, .add_wrap => {},
        .sub, .sub_wrap => step = -step,
        else => return null,
    }
    // 模拟：算出进循环体的次数（值都小，有没有符号没关系）
    const limit: i512 = 1 << 31;
    var i = init;
    var trips: u32 = 0;
    while (true) {
        if (i < -limit or i > limit or bound < -limit or bound > limit) return null;
        const l = if (iv_left) i else bound;
        const r = if (iv_left) bound else i;
        const holds = switch (cmp.op) {
            .lt => l < r,
            .le => l <= r,
            .gt => l > r,
            .ge => l >= r,
            .ne => l != r,
            .eq => l == r,
        };
        if (holds != enter_yes) break;
        trips += 1;
        if (trips > max_trips) return null;
        i += step;
    }
    if (trips == 0) return null;
    // 循环里定义的值只在循环里用（出去的经边的实参）；开头的参数、指令外面可以直接用（开头支配出口：换成最后一份里的）
    const def_in = mem.alloc(al, bool, f.values.items.len);
    for *x in def_in { x.* = false; }
    const def_h = mem.alloc(al, bool, f.values.items.len);
    for *x in def_h { x.* = false; }
    for x in f.blocks.items[h].params.items { def_h[x] = true; }
    for x in f.blocks.items[h].body.items { def_h[x] = true; }
    var count: usize = 0;
    for blk, b in f.blocks.items, [0..) {
        if (!inloop[b]) continue;
        for x in blk.params.items { def_in[x] = true; }
        for x in blk.body.items { def_in[x] = true; }
        count += blk.params.items.len + blk.body.items.len;
    }
    if (count * (trips as usize + 1) > max_values) return null;
    var ops = RawList(Id){};
    defer ops.deinit(al);
    for blk, b in f.blocks.items, [0..) {
        if (inloop[b]) continue;
        for x in blk.body.items {
            ops.clear();
            ir.value_operands(f, x, &ops, al);
            for o in ops.items {
                if (def_in[o] and !def_h[o]) return null;
            }
        }
        ops.clear();
        ir.term_operands(blk.end, &ops, al);
        for o in ops.items {
            if (def_in[o] and !def_h[o]) return null;
        }
    }
    // 抄：每份的块都先编上新号（第 trips 份只有开头）
    var loop_blocks = RawList(Id){};
    defer loop_blocks.deinit(al);
    for b in [0..nb) {
        if (inloop[b]) loop_blocks.push(al, b);
    }
    const copies = trips as usize + 1;
    const bms = mem.alloc(al, []Id, copies);
    for k in [0..copies) {
        bms[k] = mem.alloc(al, Id, nb);
        for *x, b in bms[k], [0..) { x.* = b; }
        for b in loop_blocks.items {
            if (k == copies - 1 and b != h) continue;
            const nbk = f.block();
            f.blocks.items[nbk].span = f.blocks.items[b].span;
            f.blocks.items[nbk].scope = f.blocks.items[b].scope;
            bms[k][b] = nbk;
        }
    }
    var prev: []Id = &.{};
    for k in [0..copies) {
        const m = mem.alloc(al, Id, f.values.items.len);
        for *x, v in m, [0..) { x.* = v; }
        const bm = bms[k];
        // 开头的参数：第一份是外面进来的实参，后面的是上一份 latch 带的
        for p, j in params, [0..) {
            m[p] = if (k == 0) pre_edge.args[j] else prev[back_edge.args[j]];
        }
        const first = f.values.items.len;
        for b in loop_blocks.items {
            if (k == copies - 1 and b != h) continue;
            const blk = f.blocks.items[b];
            if (b != h) {
                for p in blk.params.items {
                    m[p] = clone(f, p);
                    f.blocks.items[bm[b]].params.push(f.a, m[p]);
                }
            }
            for x in blk.body.items {
                m[x] = clone(f, x);
                f.blocks.items[bm[b]].body.push(f.a, m[x]);
            }
        }
        for v in [first..f.values.items.len) { f.values.items[v].op = remap.op(f.a, f.values.items[v].op, m); }
        for b in loop_blocks.items {
            if (k == copies - 1 and b != h) continue;
            var t = remap.term(f.a, f.blocks.items[b].end, m, bm);
            if (b == h) { // 开头：前几份进循环体，最后一份出去
                const e = if (k < copies - 1) enter else exit;
                t = .{ .jump = .{ .target = bm[e.target], .args = remap.ids(f.a, e.args, m) } };
            } else if (b == latch) { // 回边接到下一份的开头（不带参数）
                const next_h = bms[k + 1][h];
                t = retarget(t, bm[h], next_h);
            }
            f.blocks.items[bm[b]].end = t;
        }
        prev = m;
    }
    // 外面进来的边接到第一份
    f.blocks.items[pre].end = retarget(f.blocks.items[pre].end, h, bms[0][h]);
    // 外面用到的开头的值换成最后一份里的
    const alias = mem.alloc(f.a, Id, f.values.items.len);
    for *x, v in alias, [0..) { x.* = v; }
    for x in f.blocks.items[h].params.items { alias[x] = prev[x]; }
    for x in f.blocks.items[h].body.items { alias[x] = prev[x]; }
    return alias;
}

fn clone(f: *ir.Function, x: Id) Id {
    const id = f.values.items.len;
    f.values.push(f.a, f.values.items[x]);
    return id;
}

// 结尾里跳到 from 的边改成跳到 to、不带实参、不再是回边
fn retarget(t: ir.Term, from: Id, to: Id) ir.Term {
    var out = t;
    switch (out) {
        .jump => |*e| if (e.target == from) {
            e.* = .{ .target = to };
        },
        .branch => |*b| {
            if (b.yes.target == from) b.yes = .{ .target = to };
            if (b.no.target == from) b.no = .{ .target = to };
        },
        else => {},
    }
    return out;
}
