// 读窄（release 档，自己的后端在跳转穿透（它去掉 bind）以后做；同 LLVM 的 SROA / instcombine 把只取一部分的整块读拆开）：
// 整块读出来的聚合（load 一个结构体、联合）只拿来取字段、取变体、看标签时，直接按地址读要的那一部分——
//   field(load A, i)   → load(A 再加字段 i)
//   project(load A, k) → load(A 的第 k 个变体的载荷)
//   tag(load A)        → tag_at A
// 不先把整块拷到栈上（`switch (e.data)` 这类：以前每个分支把整个联合读一遍、拷一遍）。只换和整块读在同一个块里、
// 中间没有写内存的（存、调用、原子、#asm、内建、局部变量的存储）的；整块读的每个用处都换得了才换（换完它就没用了）。
// 换出来的读又是聚合的、又只取一部分的，接着换（走到不变）。易变的（volatile）不动。换完用 remap.compact 去掉没用的
import std.core.mem;
import std.core.collections.{RawList};
import .ir;
import .ir.{Id};
import .remap;

const rounds = 4; // 一层层取下去（字段的字段……）至多这么多遍

// 改了给 true
pub fn run(f: *ir.Function) bool {
    var changed = false;
    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        if (!pass(f)) break;
        changed = true;
    }
    if (changed) drop_unused(f);
    return changed;
}

fn pass(f: *ir.Function) bool {
    const a = f.a;
    const n = f.values.items.len;
    // 每个值的用处（谁用的；块的结尾用的记成 none）
    const none = ~(0 as Id);
    var users = mem.alloc(a, RawList(Id), n);
    for *u in users { u.* = .{}; }
    var ops = RawList(Id){};
    defer ops.deinit(a);
    for blk in f.blocks.items {
        for id in blk.body.items {
            ops.clear();
            ir.operands(f.values.items[id].op, &ops, a);
            for o in ops.items {
                if (o < n) users[o].push(a, id); // 没定义的号（不该有）留给校验报
            }
        }
        ops.clear();
        ir.term_operands(blk.end, &ops, a);
        for o in ops.items {
            if (o < n) users[o].push(a, none);
        }
    }
    var changed = false;
    for bb in [0..f.blocks.items.len) {
        var k: usize = 0;
        while (k < f.blocks.items[bb].body.items.len) : (k += 1) {
            const l = f.blocks.items[bb].body.items[k];
            if (l >= n) continue; // 这一遍刚放进来的：下一遍再看
            const lv = f.values.items[l];
            const addr = if (lv.op is .load x) x else continue;
            if (lv.ty.data != .struct_ and lv.ty.data != .union_) continue;
            const av = f.values.items[addr];
            if (!(av.op is .address)) continue;
            if (ir.volatile_access(f.values.items[addr].ty) or volatile_base(f, av.op.address)) continue;
            const us = users[l].items;
            if (us.len == 0 or !all_narrowable(f, bb, k, l, us, none)) continue;
            // 换：每个用处前面放新的地址（取变体的、加字段的），用处换成读它（看标签的换成 tag_at）
            for u in us {
                const at = index_in(f.blocks.items[bb].body.items, u);
                const uv = f.values.items[u];
                switch (uv.op) {
                    .tag => f.values.items[u].op = .{ .tag_at = addr },
                    .field => |fx| {
                        var loc = av.op.address;
                        const fields = mem.alloc(a, u32, loc.fields.len + 1);
                        mem.copy_forwards(fields[0..loc.fields.len], loc.fields);
                        fields[loc.fields.len] = fx.index;
                        loc.fields = fields;
                        const na = insert(f, bb, at, .{ .ty = uv.ty, .span = uv.span, .op = .{ .address = loc }, .scope = uv.scope, .fast = uv.fast });
                        f.values.items[u].op = .{ .load = na };
                    },
                    .project => |pj| {
                        const na = insert(f, bb, at, .{ .ty = uv.ty, .span = uv.span, .op = .{ .address = .{ .base = .{ .variant = .{ .parent = addr, .index = pj.index } }, .checked = pj.checked } }, .scope = uv.scope, .fast = uv.fast });
                        f.values.items[u].op = .{ .load = na };
                    },
                    else => unreachable,
                }
            }
            f.values.items[l].op = .unit; // 整块读没用了（drop_unused 从块里拿掉）
            changed = true;
        }
    }
    for *u in users { u.deinit(a); }
    return changed;
}

// 整块读 l（在块 bb 的第 k 个）的用处 us 都换得了：都在这个块里、在它后面、是取字段 / 变体 / 标签，中间没有写内存的
fn all_narrowable(f: *const ir.Function, bb: usize, k: usize, l: Id, us: []const Id, none: Id) bool {
    const body = f.blocks.items[bb].body.items;
    var last = k;
    for u in us {
        if (u == none) return false;
        switch (f.values.items[u].op) {
            .tag => {},
            .field => |fx| if (fx.base != l) return false,
            .project => |pj| if (pj.base != l) return false,
            else => return false,
        }
        const at = index_in(body, u);
        if (at == body.len or at <= k) return false; // 不在这个块里
        last = #max(last, at);
    }
    for x in body[k + 1 .. last] {
        if (writes_memory(f.values.items[x].op)) return false;
    }
    return true;
}

// 会写内存（或者不知道写不写）的指令：中间有它就不能晚读
fn writes_memory(op: ir.Op) bool {
    return switch (op) {
        .store, .call, .atomic, .asm, .intrinsic, .count, .slot, .hash, .numeric, .trace, .same_len, .assertion => true,
        else => false,
    };
}

// 地址的基址是易变的指针（volatile 的读写不能拆、不能挪）
fn volatile_base(f: *const ir.Function, loc: ir.Address) bool {
    return switch (loc.base) {
        .value => |p| ir.volatile_access(f.values.items[p].ty),
        else => false,
    };
}

fn index_in(xs: []const Id, x: Id) usize {
    for y, i in xs, [0..) {
        if (y == x) return i;
    }
    return xs.len;
}

// 在块 bb 的第 at 个前面放一个新值
fn insert(f: *ir.Function, bb: usize, at: usize, v: ir.Value) Id {
    const id = f.values.items.len;
    f.values.push(f.a, v);
    f.blocks.items[bb].body.insert(f.a, at, id);
    return id;
}

// 换完没人用的整块读（成了 unit 的）、地址从块里拿掉，再重新编号
fn drop_unused(f: *ir.Function) void {
    const a = f.a;
    const n = f.values.items.len;
    const count = mem.alloc(a, u32, n);
    for *c in count { c.* = 0; }
    var ops = RawList(Id){};
    defer ops.deinit(a);
    for blk in f.blocks.items {
        for id in blk.body.items {
            ops.clear();
            ir.operands(f.values.items[id].op, &ops, a);
            for o in ops.items {
                if (o < n) count[o] += 1;
            }
        }
        ops.clear();
        ir.term_operands(blk.end, &ops, a);
        for o in ops.items {
            if (o < n) count[o] += 1;
        }
    }
    // 倒着走：拿掉一个地址以后它的操作数的计数也减（地址的基址可能也是只给它用的地址）
    var bi = f.blocks.items.len;
    while (bi > 0) {
        bi -= 1;
        const blk = &f.blocks.items[bi];
        var j = blk.body.items.len;
        while (j > 0) {
            j -= 1;
            const id = blk.body.items[j];
            const op = f.values.items[id].op;
            const dead = count[id] == 0 and (op == .unit or op == .address);
            if (!dead) continue;
            ops.clear();
            ir.operands(op, &ops, a);
            for o in ops.items {
                if (o < n) count[o] -= 1;
            }
            _ = blk.body.remove(j);
        }
    }
    remap.compact(f, null);
}
