// 寄存器分配（toolchain.md 第 3 节的 ⑤，plan.md 记着做法；各架构共用，对寄存器的类型 R 泛型：x64 的通用寄存器、xmm，a64 的……）：
// BIR 的临时值分到被调用方保存的寄存器（跨调用不用溢出，不和选指令用的临时寄存器打架），
// 分不到的照旧用槽。做法：按生成的先后把块排成一列、每个值和每个块的结尾编号；数据流算每个块进出时活着的值；一个值的区间是
// 它的定义、各处使用、它活着进出的块的整段的外包（没有空洞，保守但对）；按区间的开头排、线性扫描，寄存器不够时让结尾最远的那个回到槽里。
// 只分 select 说可以的值（cells：0 不分；1 是单个格的整数；2 是成对的值（切片、可选值……），要两个寄存器，一起分、一起放）。
// 调用方保存的寄存器（caller_saved：System V 上的 rsi、rdi，两边的 r8、r9）只给区间里（含两头）没有会写掉它们的指令的值（clobbers：调用、
// 聚合的拷贝、宽整数、内建这些，select 定），不用在序言里存；这样的值先拿它们，被调用方保存的留给跨调用的。
import std.core.mem;
import std.core.collections.{List, RawList};
import basalt.bir.ir;

// 每个值分到的寄存器（null 是用槽）；成对的值第二格的在 regs2；used 是用到的被调用方保存的（序言里存）
pub const Result(R: type) = struct { regs: []?R, regs2: []?R, used: []const R };

// 哪些地方会写掉调用方保存的寄存器：values 按值，ends 按块的结尾，entry 是入口块的开头（收参数）
pub const Clobbers = struct { values: []const bool, ends: []const bool };

pub fn allocate(R: type, a: mem.Allocator, f: *const ir.Function, order: []const ir.Id, pool: []const R, caller_saved: []const R, clobbers: Clobbers, cells: Fn(ir.Id) u32) Result(R) {
    const n = f.values.items.len;
    const nb = f.blocks.items.len;
    const words = (n + 63) / 64;
    // 编号：块的开头（块参数在这里定义）、块里的每个值、块的结尾（终结指令用到的在这里）
    const def_pos = mem.alloc(a, u32, n);
    const start = mem.alloc(a, u32, nb);
    const end = mem.alloc(a, u32, nb);
    for *x in def_pos { x.* = 0; }
    var pos: u32 = 0;
    var clob = RawList(bool){}; // 每个编号：会不会写掉调用方保存的寄存器
    defer clob.deinit(a);
    for b, oi in order, [0..) {
        start[b] = pos;
        for p in f.blocks.items[b].params.items { def_pos[p] = pos; }
        clob.push(a, oi == 0); // 入口：参数从传参的寄存器收进来
        pos += 1;
        for id in f.blocks.items[b].body.items {
            def_pos[id] = pos;
            clob.push(a, clobbers.values[id]);
            pos += 1;
        }
        end[b] = pos;
        clob.push(a, clobbers.ends[b]);
        pos += 1;
    }
    // 前缀和：[lo, hi] 里有没有会写掉的
    const before = mem.alloc(a, u32, pos + 1);
    before[0] = 0;
    for c, i in clob.items, [0..) { before[i + 1] = before[i] + (if (c) 1 else 0) as u32; }
    // 每个值的代价：定义和各处用到的权重之和，循环里每深一层乘 8（让位时按代价 / 区间长度挑最小的，见线性扫描）
    const weight = loop_weights(a, f);
    const cost = mem.alloc(a, u64, n);
    for *c in cost { c.* = 0; }
    // 每个块：用到的（在本块定义以前用的）、定义的
    const uses = bitsets(a, nb, words);
    const defs = bitsets(a, nb, words);
    const live_in = bitsets(a, nb, words);
    const live_out = bitsets(a, nb, words);
    var ops: RawList(ir.Id) = .{};
    defer ops.deinit(a);
    const first = mem.alloc(a, u32, n); // 区间的开头、结尾
    const last = mem.alloc(a, u32, n);
    for i in [0..n) {
        first[i] = def_pos[i];
        last[i] = def_pos[i];
    }
    for b in order {
        const blk = f.blocks.items[b];
        const w = weight[b];
        for p in blk.params.items {
            set(defs[b], p);
            cost[p] += w;
        }
        for id in blk.body.items {
            ops.clear();
            ir.value_operands(f, id, &ops, a);
            for o in ops.items {
                if (!has(defs[b], o)) set(uses[b], o);
                last[o] = #max(last[o], def_pos[id]);
                cost[o] += w;
            }
            set(defs[b], id);
            cost[id] += w;
        }
        ops.clear();
        ir.term_operands(blk.end, &ops, a);
        for o in ops.items {
            if (!has(defs[b], o)) set(uses[b], o);
            last[o] = #max(last[o], end[b]);
            cost[o] += w;
        }
    }
    // 活跃：倒着迭代到不变（出 = 各后继的进；进 = 用到的 ∪ (出 − 定义的)）
    var changed = true;
    while (changed) {
        changed = false;
        var k = order.len;
        while (k > 0) {
            k -= 1;
            const b = order[k];
            var it = ir.successors(f.blocks.items[b].end);
            while (it.next()) |s| {
                for w in [0..words) { live_out[b][w] |= live_in[s][w]; }
            }
            for w in [0..words) {
                const v = uses[b][w] | (live_out[b][w] & ~defs[b][w]);
                if (v != live_in[b][w]) {
                    live_in[b][w] = v;
                    changed = true;
                }
            }
        }
    }
    // 区间：活着进出的块整段都算
    for b in order {
        for w in [0..words) {
            var bits = live_in[b][w] | live_out[b][w];
            while (bits != 0) {
                const i = w * 64 + #ctz(bits) as usize;
                bits &= bits - 1;
                if (i >= n) break;
                if (has(live_in[b], i)) first[i] = #min(first[i], start[b]);
                if (has(live_out[b], i)) last[i] = #max(last[i], end[b]);
            }
        }
    }
    // 线性扫描
    const regs = mem.alloc(a, ?R, n);
    const regs2 = mem.alloc(a, ?R, n);
    for *r in regs { r.* = null; }
    for *r in regs2 { r.* = null; }
    const width = mem.alloc(a, u32, n);
    var cand = List(ir.Id).init(a);
    defer cand.deinit();
    for b in order {
        for p in f.blocks.items[b].params.items {
            width[p] = cells(p);
            if (width[p] != 0) cand.push(p);
        }
        for id in f.blocks.items[b].body.items {
            width[id] = cells(id);
            if (width[id] != 0) cand.push(id);
        }
    }
    var active = List(ir.Id).init(a); // 按结尾排
    defer active.deinit();
    var free = List(R).init(a);
    defer free.deinit();
    var k = pool.len;
    while (k > 0) {
        k -= 1;
        free.push(pool[k]);
    }
    var vfree = List(R).init(a); // 空着的调用方保存的
    defer vfree.deinit();
    k = caller_saved.len;
    while (k > 0) {
        k -= 1;
        vfree.push(caller_saved[k]);
    }
    var used = List(R).init(a);
    for v in cand.items {
        // 结尾在这个开头以前的都放掉
        var j: usize = 0;
        while (j < active.items.len) {
            const x = active.items[j];
            if (last[x] < first[v]) {
                release(regs[x].!, caller_saved, &free, &vfree);
                if (regs2[x]) |r2| release(r2, caller_saved, &free, &vfree);
                _ = active.remove(j);
            } else j += 1;
        }
        const clean = before[last[v] + 1] == before[first[v]]; // 区间里没有会写掉调用方保存的寄存器的
        if (width[v] == 2) continue; // 成对的在单格的分完以后再分（pair_pass）
        // 拷贝一类的值（同样的一个格）优先要源的寄存器：源正好死在这里就直接接过来，空着就从空的里拿——拷贝成了同一个寄存器，选指令时省掉 mov
        if (copy_of(f, v)) |h| if (width[h] == 1) if (regs[h]) |r| if (clean or !caller_saved.contains(r)) {
            if (last[h] <= first[v] and active.items.contains(h)) {
                _ = active.remove(index_of(active.items, h));
                regs[v] = r;
                insert_by_end(&active, v, last);
                continue;
            }
            const fl = if (caller_saved.contains(r)) &vfree else &free;
            if (fl.items.contains(r)) {
                _ = fl.remove(index_of(fl.items, r));
                regs[v] = r;
                insert_by_end(&active, v, last);
                continue;
            }
        };
        if (clean) if (vfree.pop()) |r| {
            regs[v] = r;
            insert_by_end(&active, v, last);
            continue;
        };
        if (free.pop()) |r| {
            regs[v] = r;
            if (!used.items.contains(r)) used.push(r);
            insert_by_end(&active, v, last);
        } else {
            // 没有空的：活跃的（一个格的、寄存器 v 能用的）里代价 / 区间长度最小的那个比 v 小，就让它让出来（回到槽里）——
            // 不再一律让结尾最远的：活在整个函数里的形参在内层循环里用得最多，常被循环变量挤掉
            var pick: usize = active.items.len;
            var best = density(cost, first, last, v);
            for x, ai in active.items, [0..) {
                if (width[x] != 1) continue;
                if (!clean and caller_saved.contains(regs[x].!)) continue;
                const d = density(cost, first, last, x);
                if (d < best) {
                    best = d;
                    pick = ai;
                }
            }
            if (pick < active.items.len) {
                const spill = active.remove(pick);
                regs[v] = regs[spill];
                regs[spill] = null;
                insert_by_end(&active, v, last);
            }
        }
    }
    pair_pass(a, cand.items, width, first, last, pool, regs, regs2, &used);
    return .{ .regs, .regs2, .used = used.to_owned_slice() };
}

// 代价 / 区间长度（放大 1024 倍的整数）
fn density(cost: []const u64, first: []const u32, last: []const u32, v: ir.Id) u64 {
    return cost[v] * 1024 / ((last[v] - first[v]) as u64 + 1);
}

// 每个块的权重：在几层循环里（回边按 latch 认，循环的块从 latch 倒着找到开头），每层乘 8，至多 8^4
fn loop_weights(a: mem.Allocator, f: *const ir.Function) []u64 {
    const nb = f.blocks.items.len;
    const depth = mem.alloc(a, u32, nb);
    for *d in depth { d.* = 0; }
    const preds = mem.alloc(a, RawList(ir.Id), nb);
    for *p in preds { p.* = .{}; }
    for blk, b in f.blocks.items, [0..) {
        var it = ir.successors(blk.end);
        while (it.next()) |t| preds[t].push(a, b);
    }
    const inloop = mem.alloc(a, bool, nb);
    var work = RawList(ir.Id){};
    defer work.deinit(a);
    for blk, q in f.blocks.items, [0..) {
        const h: ir.Id = switch (blk.end) {
            .jump => |e| if (e.latch != null) e.target else continue,
            .branch => |br| if (br.yes.latch != null) br.yes.target else if (br.no.latch != null) br.no.target else continue,
            else => continue,
        };
        for *x in inloop { x.* = false; }
        inloop[h] = true;
        if (!inloop[q]) {
            inloop[q] = true;
            work.push(a, q);
        }
        while (work.pop()) |x| {
            for p in preds[x].items {
                if (inloop[p]) continue;
                inloop[p] = true;
                work.push(a, p);
            }
        }
        for x, b in inloop, [0..) {
            if (x) depth[b] += 1;
        }
    }
    const out = mem.alloc(a, u64, nb);
    for d, b in depth, [0..) { out[b] = (1 as u64) << #trunc(u6, 3 * #min(d, 4)); }
    return out;
}

// 只是把一个值换个类型、换个名字的指令：给出源（同 select 里 copy 的那些；select 也拿它让 pair、agg 和源共用槽）
pub fn copy_of(f: *const ir.Function, id: ir.Id) ?ir.Id {
    return switch (f.values.items[id].op) {
        .ref, .freeze, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int, .bool_to_int, .widen_error, .error_number, .assume_zero_end => |x| x,
        .bind => |b| b.value,
        .expect => |x| x.cond,
        else => null,
    };
}

fn index_of(xs: []const $T, x: T) usize {
    for y, i in xs, [0..) {
        if (y == x) return i;
    }
    return xs.len;
}

// 成对的值（要两个寄存器）排在单格的后面：先分单格的（量过：一起线性扫描时成对的先占了寄存器，没分到的整数多了三倍，指令反而多）。
// 每个寄存器记下占着它的区间，按开头的先后给每个成对的值找两个在它整个区间里都空着的
fn pair_pass(a: mem.Allocator, cand: []const ir.Id, width: []const u32, first: []const u32, last: []const u32, pool: []const $R, regs: []?R, regs2: []?R, used: *List(R)) void {
    const Span = struct { lo: u32, hi: u32 };
    const busy = mem.alloc(a, RawList(Span), pool.len);
    for *b in busy { b.* = .{}; }
    for v in cand {
        if (width[v] != 1) continue;
        const r = regs[v] ?? continue;
        const k = index_of(pool, r);
        if (k < pool.len) busy[k].push(a, .{ .lo = first[v], .hi = last[v] }); // 调用方保存的不给成对的值
    }
    for v in cand {
        if (width[v] != 2) continue;
        var got: [2]usize = undefined;
        var n: usize = 0;
        for k in [0..pool.len) {
            if (n == 2) break;
            var clear = true;
            for s in busy[k].items {
                if (!(s.hi < first[v] or last[v] < s.lo)) {
                    clear = false;
                    break;
                }
            }
            if (clear) {
                got[n] = k;
                n += 1;
            }
        }
        if (n < 2) continue;
        regs[v] = pool[got[0]];
        regs2[v] = pool[got[1]];
        for k in got {
            busy[k].push(a, .{ .lo = first[v], .hi = last[v] });
            if (!used.items.contains(pool[k])) used.push(pool[k]);
        }
    }
}

// 放回它那一组空着的里面
fn release(r: $R, caller_saved: []const R, free: *List(R), vfree: *List(R)) void {
    if (caller_saved.contains(r)) vfree.push(r) else free.push(r);
}

fn insert_by_end(active: *List(ir.Id), v: ir.Id, last: []const u32) void {
    var at = active.items.len;
    while (at > 0 and last[active.items[at - 1]] > last[v]) at -= 1;
    active.insert(at, v);
}

fn bitsets(a: mem.Allocator, n: usize, words: usize) [][]u64 {
    const out = mem.alloc(a, []u64, n);
    for *x in out {
        x.* = mem.alloc(a, u64, words);
        for *w in x.* { w.* = 0; }
    }
    return out;
}

fn set(bits: []u64, i: usize) void {
    bits[i / 64] |= (1 as u64) << #trunc(u6, i % 64);
}

fn has(bits: []const u64, i: usize) bool {
    return bits[i / 64] & ((1 as u64) << #trunc(u6, i % 64)) != 0;
}
