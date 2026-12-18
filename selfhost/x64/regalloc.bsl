// 寄存器分配（toolchain.md 第 3 节的 ⑤，plan.md 记着做法）：BIR 的临时值分到被调用方保存的寄存器（跨调用不用溢出，不和选指令用的临时寄存器打架），
// 分不到的照旧用槽。做法：按生成的先后把块排成一列、每个值和每个块的结尾编号；数据流算每个块进出时活着的值；一个值的区间是
// 它的定义、各处使用、它活着进出的块的整段的外包（没有空洞，保守但对）；按区间的开头排、线性扫描，寄存器不够时让结尾最远的那个回到槽里。
// 只分 select 说可以的值（单个格的整数、没有地址被拿走的这些，由 can 决定）。
import std.core.mem;
import std.core.collections.{List, RawList};
import basalt.bir.ir;
import .encode.{Reg};

// 每个值分到的寄存器（null 是用槽）
pub const Result = struct { regs: []?Reg, used: []const Reg };

pub fn allocate(a: mem.Allocator, f: *const ir.Function, order: []const ir.Id, pool: []const Reg, can: Fn(ir.Id) bool) Result {
    const n = f.values.items.len;
    const nb = f.blocks.items.len;
    const words = (n + 63) / 64;
    // 编号：块的开头（块参数在这里定义）、块里的每个值、块的结尾（终结指令用到的在这里）
    const def_pos = mem.alloc(a, u32, n);
    const start = mem.alloc(a, u32, nb);
    const end = mem.alloc(a, u32, nb);
    for *x in def_pos { x.* = 0; }
    var pos: u32 = 0;
    for b in order {
        start[b] = pos;
        for p in f.blocks.items[b].params.items { def_pos[p] = pos; }
        pos += 1;
        for id in f.blocks.items[b].body.items {
            def_pos[id] = pos;
            pos += 1;
        }
        end[b] = pos;
        pos += 1;
    }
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
        for p in blk.params.items { set(defs[b], p); }
        for id in blk.body.items {
            ops.clear();
            ir.value_operands(f, id, &ops, a);
            for o in ops.items {
                if (!has(defs[b], o)) set(uses[b], o);
                last[o] = #max(last[o], def_pos[id]);
            }
            set(defs[b], id);
        }
        ops.clear();
        ir.term_operands(blk.end, &ops, a);
        for o in ops.items {
            if (!has(defs[b], o)) set(uses[b], o);
            last[o] = #max(last[o], end[b]);
        }
    }
    // 活跃：倒着迭代到不变（出 = 各后继的进；进 = 用到的 ∪ (出 − 定义的)）
    var changed = true;
    var succ: RawList(ir.Id) = .{};
    defer succ.deinit(a);
    while (changed) {
        changed = false;
        var k = order.len;
        while (k > 0) {
            k -= 1;
            const b = order[k];
            succ.clear();
            successors(f.blocks.items[b].end, &succ, a);
            for s in succ.items {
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
    const regs = mem.alloc(a, ?Reg, n);
    for *r in regs { r.* = null; }
    var cand = List(ir.Id).init(a);
    defer cand.deinit();
    for b in order {
        for p in f.blocks.items[b].params.items { if (can(p)) cand.push(p); }
        for id in f.blocks.items[b].body.items { if (can(id)) cand.push(id); }
    }
    var active = List(ir.Id).init(a); // 按结尾排
    defer active.deinit();
    var free = List(Reg).init(a);
    defer free.deinit();
    var k = pool.len;
    while (k > 0) {
        k -= 1;
        free.push(pool[k]);
    }
    var used = List(Reg).init(a);
    for v in cand.items {
        // 结尾在这个开头以前的都放掉
        var j: usize = 0;
        while (j < active.items.len) {
            const x = active.items[j];
            if (last[x] < first[v]) {
                free.push(regs[x].!);
                _ = active.remove(j);
            } else j += 1;
        }
        // 拷贝一类的值（同样的一个格）优先要源的寄存器：源正好死在这里就直接接过来，空着就从空的里拿——拷贝成了同一个寄存器，选指令时省掉 mov
        if (copy_of(f, v)) |h| if (can(h)) if (regs[h]) |r| {
            if (last[h] <= first[v] and active.items.contains(h)) {
                _ = active.remove(index_of(active.items, h));
                regs[v] = r;
                insert_by_end(&active, v, last);
                continue;
            }
            if (free.items.contains(r)) {
                _ = free.remove(index_of(free.items, r));
                regs[v] = r;
                insert_by_end(&active, v, last);
                continue;
            }
        };
        if (free.pop()) |r| {
            regs[v] = r;
            if (!used.items.contains(r)) used.push(r);
            insert_by_end(&active, v, last);
        } else if (active.items.len != 0 and last[active.items[active.items.len - 1]] > last[v]) {
            // 结尾最远的那个让出来（回到槽里）
            const spill = active.pop().!;
            regs[v] = regs[spill];
            regs[spill] = null;
            insert_by_end(&active, v, last);
        }
    }
    return .{ .regs, .used = used.to_owned_slice() };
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

fn insert_by_end(active: *List(ir.Id), v: ir.Id, last: []const u32) void {
    var at = active.items.len;
    while (at > 0 and last[active.items[at - 1]] > last[v]) at -= 1;
    active.insert(at, v);
}

// 终结指令跳到的块
fn successors(t: ir.Term, out: *RawList(ir.Id), a: mem.Allocator) void {
    switch (t) {
        .jump => |e| out.push(a, e.target),
        .branch => |b| {
            out.push(a, b.yes.target);
            out.push(a, b.no.target);
        },
        .switch_ => |sw| {
            for c in sw.cases { out.push(a, c.target); }
            out.push(a, sw.otherwise);
        },
        else => {},
    }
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
