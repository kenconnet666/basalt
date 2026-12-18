// 跳转穿透（release 档，自己的后端在内联、常量折叠以后做；同 LLVM 的 SimplifyCFG / JumpThreading）：跳到一个空块（没有指令）的边
// 直接接到它的去处——
// - 空块的结尾是跳转：接到跳转的目标（实参里空块的参数换成这条边带进来的）；
// - 空块的结尾按条件分支：条件（顺着 bind 找）是它的参数时换成这条边带进来的值。是常量的直接跳到那一边；不是的话，
//   原来只有这一个跳转的块自己按它分支（`a or b` 这类短路求值的结果不再先变成 0 / 1、到汇合的块里再判一次）。
// 先去掉 bind（调试器看的变量位置：release 档不出变量），不然只有 bind 的块不算空。空块的参数只在它自己的结尾用到才穿
// （它支配的块里也用它的话，穿过去以后那条路上没有这个值）；空块里没有别的定义，它的结尾用到的（参数以外）都支配着它，
// 也就支配着跳进来的块。循环的回边（带 latch）不动。改完 remap.compact 去掉走不到的块、重新编号。
// 2026-12-18 量过：只是跳转的空块也穿，release 的编译器 check selfhost 2.25 → 2.19 s（以前量的“变慢”是那时穿透的两处错让
// 不少函数校验不过、退回不优化）
import std.core.mem;
import std.core.collections.{RawList};
import .ir;
import .ir.{Id, Edge, Term};
import .remap;

const rounds = 8; // 一串空块至多穿这么多层（每轮每条边穿一层）

// 改了给 true
pub fn run(f: *ir.Function) bool {
    const a = f.a;
    const alias = mem.alloc(a, Id, f.values.items.len);
    for *x, i in alias, [0..) { x.* = i; }
    var changed = false;
    for v, i in f.values.items, [0..) {
        if (v.op != .bind) continue;
        var y = v.op.bind.value;
        while (f.values.items[y].op == .bind) y = f.values.items[y].op.bind.value;
        alias[i] = y;
        changed = true;
    }
    if (changed) {
        for *blk in f.blocks.items {
            var n: usize = 0;
            for x in blk.body.items {
                if (f.values.items[x].op == .bind) continue;
                blk.body.items[n] = x;
                n += 1;
            }
            blk.body.items = blk.body.items[0..n];
        }
    }
    // 空块的参数只在它自己的结尾用到时才穿得过去（它支配的块里也可能用它：穿过去以后那条路上就没有这个值了）
    const outside = mem.alloc(a, bool, f.values.items.len); // 在块的指令里、或者别的块的结尾用到过
    for *x in outside { x.* = false; }
    var ops = RawList(Id){};
    defer ops.deinit(a);
    for blk in f.blocks.items {
        for x in blk.body.items {
            ops.clear();
            ir.operands(f.values.items[x].op, &ops, a);
            for o in ops.items { outside[alias[o]] = true; }
        }
    }
    for blk in f.blocks.items {
        ops.clear();
        ir.term_operands(blk.end, &ops, a);
        for o in ops.items {
            if (!blk.params.items.contains(alias[o])) outside[alias[o]] = true;
        }
    }
    const t = Thread{ .f = f, .alias = alias, .outside = outside };
    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        var any = false;
        for b in [0..f.blocks.items.len) {
            switch (f.blocks.items[b].end) {
                .jump => |e| if (t.through(b, e)) |end| {
                    f.blocks.items[b].end = end;
                    any = true;
                },
                .branch => |br| {
                    var nb = br;
                    if (t.forward(b, br.yes)) |e| if (e.target != nb.no.target) {
                        nb.yes = e;
                        any = true;
                    };
                    if (t.forward(b, br.no)) |e| if (e.target != nb.yes.target) {
                        nb.no = e;
                        any = true;
                    };
                    f.blocks.items[b].end = .{ .branch = nb };
                },
                else => {},
            }
        }
        if (!any) break;
        changed = true;
    }
    if (changed) remap.compact(f, alias);
    return changed;
}

const Thread = struct {
    f: *ir.Function,
    alias: []const Id,
    outside: []const bool, // 值在定义它的块的结尾以外用到过

    // 块 p 唯一的跳转 e 穿过空块以后的结尾
    fn through(self: Thread, p: Id, e: Edge) ?Term {
        const blk = self.passable(p, e) ?? return null;
        switch (blk.end) {
            .jump => |x| {
                if (x.latch != null or x.target == e.target) return null;
                return .{ .jump = self.subst(blk, e, x) };
            },
            .branch => |br| {
                if (br.yes.latch != null or br.no.latch != null) return null;
                const c = arg_of(blk, e, self.alias[br.cond]); // 先顺着 bind 找：条件可能是参数的 bind
                if (self.known(c)) |v| return .{ .jump = self.subst(blk, e, if (v) br.yes else br.no) };
                return .{ .branch = .{ .cond = c, .yes = self.subst(blk, e, br.yes), .no = self.subst(blk, e, br.no), .cover = br.cover } };
            },
            else => return null,
        }
    }

    // 块 p 的分支的一条边 e 穿过空块以后的边（空块按条件分支时只有条件已知才穿）
    fn forward(self: Thread, p: Id, e: Edge) ?Edge {
        const blk = self.passable(p, e) ?? return null;
        switch (blk.end) {
            .jump => |x| {
                if (x.latch != null or x.target == e.target) return null;
                return self.subst(blk, e, x);
            },
            .branch => |br| {
                if (br.yes.latch != null or br.no.latch != null) return null;
                const v = self.known(arg_of(blk, e, self.alias[br.cond])) ?? return null;
                return self.subst(blk, e, if (v) br.yes else br.no);
            },
            else => return null,
        }
    }

    // e 跳到的块能穿过去时给它：不是入口、不是 p 自己、没有指令，e 不是回边，参数只在它自己的结尾用到
    fn passable(self: Thread, p: Id, e: Edge) ?*const ir.Block {
        if (e.target == 0 or e.target == p or e.latch != null) return null;
        const blk = &self.f.blocks.items[e.target];
        if (blk.body.items.len != 0) return null;
        for x in blk.params.items {
            if (self.outside[x]) return null;
        }
        return blk;
    }

    // 空块 blk 的出边 x 改成从 e 的来处直接跳：实参里 blk 的参数换成 e 带进来的
    fn subst(self: Thread, blk: *const ir.Block, e: Edge, x: Edge) Edge {
        const args = mem.alloc(self.f.a, Id, x.args.len);
        for v, i in x.args, [0..) { args[i] = arg_of(blk, e, self.alias[v]); }
        return .{ .target = x.target, .args = args };
    }

    // 已知的 bool 常量
    fn known(self: Thread, v: Id) ?bool {
        const op = self.f.values.items[self.alias[v]].op;
        return if (op is .bool_ b) b else null;
    }
};

// 值 v 是 blk 的参数时换成边 e 带进来的实参
fn arg_of(blk: *const ir.Block, e: Edge, v: Id) Id {
    for p, k in blk.params.items, [0..) {
        if (p == v) return e.args[k];
    }
    return v;
}
