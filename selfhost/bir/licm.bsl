//*
循环里不变的运算外提（LICM，release 档，自己的后端在 sroa 以后做；同 LLVM 的 LICM）。循环按回边的 latch 认（同 unroll.bsl），
要外面进来的边只有一条（那个前驱块支配循环开头）。循环里不会出错、没有副作用的运算（常量、整数的加减乘和位运算、比较、
不查的类型转换、指针偏移……）操作数都在循环外定义的，挪到那个前驱块的末尾（循环不进也算一次：都是不出错的）；
挪出去的又让别的能挪，走到不变。不挪的：除法、取余（除以零各档都查）、查的运算、读写内存、地址（选指令把地址并进读写）。
里层的循环先做：挪到里层循环前面的，外层再接着往外挪。

    const changed = licm.run(&f);
*//

import std.core.mem;
import std.core.collections.{RawList};
import .ir;
import .ir.{Id};

// 改了给 true
pub fn run(f: *ir.Function) bool {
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
    var changed = false;
    var q = nb;
    while (q > 0) { // 块的编号大的回边先：多半是里层的
        q -= 1;
        const h = latch_target(f.blocks.items[q].end) ?? continue;
        changed = hoist(f, al, preds, h, q) or changed;
    }
    return changed;
}

fn latch_target(t: ir.Term) ?Id {
    return switch (t) {
        .jump => |e| if (e.latch != null) e.target else null,
        .branch => |br| if (br.yes.latch != null) br.yes.target else if (br.no.latch != null) br.no.target else null,
        else => null,
    };
}

fn hoist(f: *ir.Function, al: mem.Allocator, preds: []const RawList(Id), h: Id, latch: Id) bool {
    const nb = f.blocks.items.len;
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
    // 外面进来的只有一条边
    var pre: Id = ~(0 as Id);
    var outside: u32 = 0;
    for p in preds[h].items {
        if (!inloop[p]) {
            pre = p;
            outside += 1;
        }
    }
    if (outside != 1) return false;
    // 循环里定义的值
    const def_in = mem.alloc(al, bool, f.values.items.len);
    for *x in def_in { x.* = false; }
    for blk, b in f.blocks.items, [0..) {
        if (!inloop[b]) continue;
        for x in blk.params.items { def_in[x] = true; }
        for x in blk.body.items { def_in[x] = true; }
    }
    var moved = RawList(Id){};
    defer moved.deinit(al);
    var ops = RawList(Id){};
    defer ops.deinit(al);
    var grew = true;
    while (grew) {
        grew = false;
        for blk, b in f.blocks.items, [0..) {
            if (!inloop[b]) continue;
            for x in blk.body.items {
                if (!def_in[x] or !movable(f, x)) continue;
                ops.clear();
                ir.value_operands(f, x, &ops, al);
                var invariant = true;
                for o in ops.items { invariant = invariant and !def_in[o]; }
                if (!invariant) continue;
                def_in[x] = false;
                moved.push(al, x);
                grew = true;
            }
        }
    }
    if (moved.items.len == 0) return false;
    // 从循环的块里拿掉，按挪的先后（操作数先挪）接到前驱块的末尾
    for *blk, b in f.blocks.items, [0..) {
        if (!inloop[b]) continue;
        var k: usize = 0;
        for x in blk.body.items {
            if (!def_in[x]) continue;
            blk.body.items[k] = x;
            k += 1;
        }
        blk.body.items = blk.body.items[0..k];
    }
    for x in moved.items { f.blocks.items[pre].body.push(f.a, x); }
    return true;
}

// 不会出错、没有副作用、不碰内存的运算
fn movable(f: *const ir.Function, x: Id) bool {
    const v = f.values.items[x];
    return switch (v.op) {
        .int, .bool_, .float_bits, .layout, .bool_to_int, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int => true,
        .binary => |b| !b.checked and switch (b.op) {
            .add, .sub, .mul, .add_wrap, .sub_wrap, .mul_wrap, .band, .bor, .bxor, .shl, .shr => true,
            else => false,
        },
        .cmp => true,
        .unary => |u| u.op == .not or u.op == .bnot or u.op == .neg_wrap,
        .resize => |r| !r.checked,
        .offset => true,
        else => false,
    };
}
