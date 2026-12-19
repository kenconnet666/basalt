//*
聚合的局部变量拆成标量再放进块参数（SROA + mem2reg，release 档，自己的后端在读窄以后做；同 LLVM 的 SROA）。
没逃出去的局部变量（槽）：地址只拿来读、写（不传给函数、不存起来、不当指针算），每处地址是“常量下标 + 几层字段”——
这样的每一块（按路径分：路径一样的是同一块，一条是另一条前缀的不拆）改成一个 SSA 的值：写换成新的定义，读换成当时的定义
（freeze），定义合流的地方加块参数（照 Braun 等人的“Simple and Efficient Construction of SSA Form”：只有一个前驱的块顺着前驱找，
多个前驱的加参数，参数的实参都一样的再去掉）。槽的初值按路径取出来（array_item / field），没有初值的是 poison（读到的不定）。
不做的：形参的存储（初值在形参里）、switch 的目标有多个前驱的函数（switch 的边带不了实参）。之后再折一遍常量，读出来的接着能折。

    const changed = sroa.run(&f);
*//

import std.core.mem;
import std.core.collections.{RawList};
import std.core.slice;
import basalt.front.types.{Type};
import .ir;
import .ir.{Id};
import .remap;

const none: Id = ~(0 as Id);
const index_step: u64 = 1 << 63; // 路径里的一步是下标（低位是常量下标），不然是字段号

// 一块：哪个槽、路径、类型
const Piece = struct { slot: usize, path: []const u64, ty: *Type };

const Slot = struct { id: Id, ok: bool = true, pieces: RawList(usize) = .{} };

// 加的块参数：在哪个块、是哪一块
const Param = struct { block: Id, piece: usize, id: Id };

// 改了给 true
pub fn run(f: *ir.Function) bool {
    var arena = mem.Arena.init(f.a);
    defer arena.deinit();
    const al = arena.allocator();
    const n0 = f.values.items.len;
    const nb = f.blocks.items.len;
    // 候选的槽
    const slot_of = mem.alloc(al, usize, n0); // 值 → 槽的序号（不是候选的是 none）
    for *x in slot_of { x.* = none; }
    var slots = RawList(Slot){};
    defer slots.deinit(al);
    for blk in f.blocks.items {
        for id in blk.body.items {
            const op = f.values.items[id].op;
            if (op is .slot s) if (!s.local.is_param) {
                slot_of[id] = slots.items.len;
                slots.push(al, .{ .id });
            };
        }
    }
    if (slots.items.len == 0) return false;
    // 前驱（每条边一次）；switch 的目标有多个前驱的不做
    const preds = mem.alloc(al, RawList(Id), nb);
    for *p in preds { p.* = .{}; }
    for blk, b in f.blocks.items, [0..) {
        var it = ir.successors(blk.end);
        while (it.next()) |s| preds[s].push(al, b);
    }
    if (preds[0].items.len != 0) return false; // 入口块被跳回来：入口处的值不是“没定义”
    for blk in f.blocks.items {
        if (blk.end is .switch_ sw) {
            for c in sw.cases {
                if (preds[c.target].items.len > 1) return false;
            }
            if (preds[sw.otherwise].items.len > 1) return false;
        }
    }
    // 地址：从候选的槽接下来的（基址是槽，或者基址是这样的地址的 array：取数组元素是两层地址），记下槽和路径。
    // 这样的地址取成指针（ref；内联进来的 `fn g(s: *[16]V)` 拿到的 &s）也算：以它为基址（value）的地址接着同一条路径，
    // 指针本身只许当地址的基址（不然是逃出去了）。地址的基址一般在同一块里、先定义；按块的先后走到不变
    const root = mem.alloc(al, usize, n0); // 地址、指针 → 槽的序号（不是从候选的槽接下来的是 none）
    const paths = mem.alloc(al, []const u64, n0);
    const is_ptr = mem.alloc(al, bool, n0); // root 里的是 ref 出来的指针（不是地址）
    for *x in root { x.* = none; }
    for *x in is_ptr { x.* = false; }
    var grew = true;
    while (grew) {
        grew = false;
        for blk in f.blocks.items {
            for id in blk.body.items {
                if (root[id] != none) continue;
                const op = f.values.items[id].op;
                if (op is .ref r) {
                    if (r < n0 and root[r] != none and !is_ptr[r]) {
                        root[id] = root[r];
                        paths[id] = paths[r];
                        is_ptr[id] = true;
                        grew = true;
                    }
                    continue;
                }
                const loc = if (op is .address l) l else continue;
                var si: usize = none;
                var prefix_path: []const u64 = &.{};
                var t: *Type = undefined;
                switch (loc.base) {
                    .slot => |sl| {
                        si = slot_of[sl];
                        t = f.values.items[sl].ty;
                    },
                    .array => |a| if (a < n0 and root[a] != none and !is_ptr[a]) {
                        si = root[a];
                        prefix_path = paths[a];
                        t = f.values.items[a].ty;
                    },
                    .value => |p| if (p < n0 and root[p] != none and is_ptr[p]) { // 经指针：指着的就是 ref 的那个地址
                        si = root[p];
                        prefix_path = paths[p];
                        t = f.values.items[p].ty.data.pointer.elem;
                    },
                    else => {},
                }
                if (si == none or !slots.items[si].ok) continue;
                paths[id] = extend(f, al, prefix_path, t, loc) ?? {
                    slots.items[si].ok = false;
                    continue;
                };
                root[id] = si;
                grew = true;
            }
        }
    }
    // 用法：槽只给地址当基址；接下来的地址只给读、写（地址那一边）用，或者当下一层地址（array）的基址
    var ops = RawList(Id){};
    defer ops.deinit(al);
    const accessed = mem.alloc(al, bool, n0); // 地址被读、写过（是一块）
    for *x in accessed { x.* = false; }
    for blk in f.blocks.items {
        for id in blk.body.items {
            const op = f.values.items[id].op;
            switch (op) {
                .load => |x| if (x < n0) {
                    accessed[x] = true;
                },
                .store => |x| if (x.address < n0) {
                    accessed[x.address] = true;
                },
                else => {},
            }
            ops.clear();
            ir.value_operands(f, id, &ops, al);
            for o in ops.items {
                if (o >= n0) continue;
                if (slot_of[o] != none) {
                    const ok = if (op is .address l) (if (l.base is .slot sl) sl == o and (l.index == null or l.index.! != o) else false) else op is .slot;
                    if (!ok) slots.items[slot_of[o]].ok = false;
                }
                if (root[o] != none) {
                    const ok = if (is_ptr[o]) switch (op) { // 指针只当地址的基址
                        .address => |l| (if (l.base is .value p) p == o else false) and (l.index == null or l.index.! != o),
                        else => false,
                    } else switch (op) {
                        .load => |x| x == o,
                        .store => |x| x.address == o and x.value != o,
                        .address => |l| (if (l.base is .array a) a == o else false) and (l.index == null or l.index.! != o),
                        .ref => |x| x == o,
                        else => false,
                    };
                    if (!ok) slots.items[root[o]].ok = false;
                }
            }
        }
        ops.clear();
        ir.term_operands(blk.end, &ops, al);
        for o in ops.items {
            if (o >= n0) continue;
            if (slot_of[o] != none) slots.items[slot_of[o]].ok = false;
            if (root[o] != none) slots.items[root[o]].ok = false;
        }
    }
    // 块：被读写的地址按路径分（路径一样的是同一块，类型得一样）
    var pieces = RawList(Piece){};
    defer pieces.deinit(al);
    const piece_of = mem.alloc(al, usize, n0); // 被读写的地址 → 块
    for *x in piece_of { x.* = none; }
    for blk in f.blocks.items {
        for id in blk.body.items {
            if (root[id] == none or !accessed[id]) continue;
            const si = root[id];
            if (!slots.items[si].ok) continue;
            const path = paths[id];
            const ty = f.values.items[id].ty;
            if (type_at(f.values.items[slots.items[si].id].ty, path) != ty) { // 初值按路径取出来的类型得正好是它（限定符不同的不拆）
                slots.items[si].ok = false;
                continue;
            }
            var found: usize = none;
            for pi in slots.items[si].pieces.items {
                if (slice.eql(pieces.items[pi].path, path)) found = pi;
            }
            if (found == none) {
                found = pieces.items.len;
                pieces.push(al, .{ .slot = si, .path, .ty });
                slots.items[si].pieces.push(al, found);
            } else if (pieces.items[found].ty != ty) slots.items[si].ok = false;
            piece_of[id] = found;
        }
    }
    // 路径互相是前缀的（整块读又按字段读……）不拆；太多块的不拆
    for *s in slots.items {
        if (!s.ok) continue;
        if (s.pieces.items.len > 64) s.ok = false;
        for a in s.pieces.items {
            for b in s.pieces.items {
                if (a != b and prefix(pieces.items[a].path, pieces.items[b].path)) s.ok = false;
            }
        }
    }
    var any = false;
    for s in slots.items { any = any or (s.ok and s.pieces.items.len != 0); }
    if (!any) return false;
    const np = pieces.items.len;
    const good = mem.alloc(al, bool, np);
    for p, i in pieces.items, [0..) { good[i] = slots.items[p.slot].ok; }

    var c = Construct{ .f = f, .al = al, .pieces = pieces.items, .preds = preds, .nb = nb };
    c.init();
    // 每个块走一遍：槽的定义是各块的初值，写是新的定义，读换成当时的定义（块里还没定义的先记下，等块进来时的值）
    const Pending = struct { load: Id, block: Id, piece: usize };
    const Repl = struct { load: Id, value: Id }; // 读换成的值（最后经 alias 换掉用到它的地方：freeze 不能复制一般的值，校验只认指针、切片换限定符）
    var repl = RawList(Repl){};
    defer repl.deinit(al);
    var pending = RawList(Pending){};
    defer pending.deinit(al);
    var drop = RawList(Id){};
    defer drop.deinit(al);
    const index_t = mem.create(al, Type);
    index_t.* = .{ .data = .{ .int = .{ .bits = 64, .is_signed = false, .is_size = true } } };
    for b in [0..nb) {
        const cur = c.def_end[b];
        const body = f.blocks.items[b].body.items;
        var rebuilt = RawList(Id){};
        for id in body {
            rebuilt.push(f.a, id);
            const v = f.values.items[id];
            switch (v.op) {
                .slot => |s| {
                    const si = slot_of[id];
                    if (si == none or !slots.items[si].ok) continue;
                    drop.push(al, id);
                    for pi in slots.items[si].pieces.items {
                        const p = pieces.items[pi];
                        var x: Id = undefined;
                        if (s.init) |init| {
                            x = init;
                            var t = v.ty;
                            for step in p.path {
                                if (step & index_step != 0) {
                                    const k = f.put(b, index_t, v.span, .{ .int = (step & ~index_step) as i512 });
                                    rebuilt.push(f.a, k);
                                    t = element(t);
                                    x = f.put(b, t, v.span, .{ .array_item = .{ .base = x, .index = k, .checked = false } });
                                } else {
                                    t = t.data.struct_.fields.items[step as usize].ty;
                                    x = f.put(b, t, v.span, .{ .field = .{ .base = x, .index = step as u32 } });
                                }
                                rebuilt.push(f.a, x);
                            }
                        } else {
                            x = f.put(b, p.ty, v.span, .poison); // 没有初值（undefined）：读到的不定（uninitialized 只能占构造里的位置、不能当操作数）
                            rebuilt.push(f.a, x);
                        }
                        cur[pi] = x;
                    }
                },
                .address, .ref => if (id < n0 and root[id] != none and slots.items[root[id]].ok) drop.push(al, id),
                .load => |a| if (a < n0 and piece_of[a] != none and good[piece_of[a]]) {
                    const pi = piece_of[a];
                    if (cur[pi] != none) {
                        repl.push(al, .{ .load = id, .value = cur[pi] });
                    } else pending.push(al, .{ .load = id, .block = b, .piece = pi });
                    drop.push(al, id);
                },
                .store => |st| if (st.address < n0 and piece_of[st.address] != none and good[piece_of[st.address]]) {
                    cur[piece_of[st.address]] = st.value;
                    drop.push(al, id);
                },
                else => {},
            }
        }
        // put 把取初值的值也追加到了块的末尾：按 rebuilt 的先后（紧跟着槽）重排，去掉末尾重复的
        var seen = mem.alloc(al, bool, f.values.items.len);
        for *x in seen { x.* = false; }
        var out = RawList(Id){};
        for id in rebuilt.items {
            if (seen[id]) continue;
            seen[id] = true;
            out.push(f.a, id);
        }
        f.blocks.items[b].body = out;
        rebuilt.deinit(f.a);
    }
    for p in pending.items { repl.push(al, .{ .load = p.load, .value = c.entry(p.block, p.piece) }); }
    c.fill();
    // 读换成它的值；实参都一样的块参数换成那个值
    const alias = mem.alloc(f.a, Id, f.values.items.len);
    for *x, i in alias, [0..) { x.* = i; }
    for r in repl.items { alias[r.load] = r.value; }
    const removed = c.trivial(alias);
    for *x, i in alias, [0..) { x.* = resolve(alias, i); } // 摊平成一层（compact 只换一层）
    // 剩下的参数：各前驱的边带上实参
    for q in [0..nb) {
        rewrite_edges(&c, q, removed, alias);
    }
    for b in [0..nb) {
        var k: usize = 0;
        const ps = f.blocks.items[b].params.items;
        for x in ps {
            if (removed[x]) continue;
            ps[k] = x;
            k += 1;
        }
        f.blocks.items[b].params.items = ps[0..k];
    }
    const dropped = mem.alloc(al, bool, f.values.items.len);
    for *x in dropped { x.* = false; }
    for id in drop.items {
        f.values.items[id].op = .unit;
        dropped[id] = true;
    }
    for *blk in f.blocks.items { // 拿掉换成 unit 的写、地址、槽
        var k: usize = 0;
        for x in blk.body.items {
            if (dropped[x]) continue;
            blk.body.items[k] = x;
            k += 1;
        }
        blk.body.items = blk.body.items[0..k];
    }
    remap.compact(f, alias);
    return true;
}

// 地址的路径：前缀接上这一层的常量下标、字段号（t 是这一层基址的类型）；下标不是常量、越界、取 packed struct 的字段给 null
fn extend(f: *const ir.Function, al: mem.Allocator, base: []const u64, t0: *Type, loc: ir.Address) ?[]const u64 {
    var out = RawList(u64){};
    out.append_slice(al, base);
    var t = t0;
    if (loc.index) |ix| {
        const k = if (f.values.items[ix].op is .int v) v else {
            out.deinit(al);
            return null;
        };
        const len: u64 = switch (t.data) {
            .array => |arr| arr.len,
            .vector => |vt| vt.len,
            else => {
                out.deinit(al);
                return null;
            },
        };
        if (k < 0 or k >= (len as i512)) {
            out.deinit(al);
            return null;
        }
        out.push(al, index_step | (k as u64));
        t = element(t);
    }
    for fi in loc.fields {
        if (t.data != .struct_ or t.data.struct_.backing != null) {
            out.deinit(al);
            return null;
        }
        out.push(al, fi);
        t = t.data.struct_.fields.items[fi].ty;
    }
    return out.to_owned_slice(al);
}

// 从槽的类型顺着路径走到的类型
fn type_at(t0: *Type, path: []const u64) *Type {
    var t = t0;
    for step in path {
        t = if (step & index_step != 0) element(t) else t.data.struct_.fields.items[step as usize].ty;
    }
    return t;
}

fn element(t: *Type) *Type {
    return switch (t.data) {
        .array => |a| a.elem,
        .vector => |v| v.elem,
        else => unreachable,
    };
}

// a 是 b 的前缀（一样长的不算）
fn prefix(a: []const u64, b: []const u64) bool {
    if (a.len >= b.len) return false;
    return slice.eql(a, b[0..a.len]);
}

// 构造 SSA：各块末尾每一块的定义（def_end）、块进来时的值（entry：只有一个前驱的顺着找，多个的加参数）
const Construct = struct {
    f: *ir.Function,
    al: mem.Allocator,
    pieces: []const Piece,
    preds: []const RawList(Id),
    nb: usize,
    def_end: [][]Id = &.{},
    memo: [][]Id = &.{}, // 块进来时的值
    params: RawList(Param) = .{},
    todo: RawList(usize) = .{}, // 还没填实参的参数（params 的下标）
    undef: []Id = &.{}, // 入口没定义的：入口块里的 poison

    fn init(self: *Construct) void {
        const np = self.pieces.len;
        self.def_end = mem.alloc(self.al, []Id, self.nb);
        self.memo = mem.alloc(self.al, []Id, self.nb);
        for b in [0..self.nb) {
            self.def_end[b] = mem.alloc(self.al, Id, np);
            self.memo[b] = mem.alloc(self.al, Id, np);
            for *x in self.def_end[b] { x.* = none; }
            for *x in self.memo[b] { x.* = none; }
        }
        self.undef = mem.alloc(self.al, Id, np);
        for *x in self.undef { x.* = none; }
    }

    // 块 q 末尾这一块的值
    fn out(self: *Construct, q: Id, p: usize) Id {
        const d = self.def_end[q][p];
        return if (d != none) d else self.entry(q, p);
    }

    // 进块 b 时这一块的值：顺着只有一个前驱的链往上找（不递归），碰到多个前驱的块加参数、碰到入口给 poison
    fn entry(self: *Construct, b: Id, p: usize) Id {
        var chain = RawList(Id){};
        defer chain.deinit(self.al);
        var x = b;
        var val: Id = none;
        while (true) {
            if (self.memo[x][p] != none) {
                val = self.memo[x][p];
                break;
            }
            const ps = self.preds[x].items;
            if (x == 0 or ps.len == 0) {
                val = self.undef_value(p);
                break;
            }
            if (ps.len == 1 and !chain.items.contains(ps[0]) and ps[0] != x) {
                const q = ps[0];
                if (self.def_end[q][p] != none) {
                    val = self.def_end[q][p];
                    break;
                }
                chain.push(self.al, x);
                x = q;
                continue;
            }
            val = self.param(x, p);
            break;
        }
        self.memo[x][p] = val;
        for y in chain.items { self.memo[y][p] = val; }
        return val;
    }

    fn undef_value(self: *Construct, p: usize) Id {
        if (self.undef[p] != none) return self.undef[p];
        const span = self.f.blocks.items[0].span;
        const id = self.f.put(0, self.pieces[p].ty, span, .poison);
        // put 追加在入口块的末尾：挪到最前面（要支配所有用到它的地方）
        const body = self.f.blocks.items[0].body.items;
        var k = body.len - 1;
        while (k > 0) : (k -= 1) body[k] = body[k - 1];
        body[0] = id;
        self.undef[p] = id;
        return id;
    }

    fn param(self: *Construct, b: Id, p: usize) Id {
        const id = self.f.put(b, self.pieces[p].ty, self.f.blocks.items[b].span, .param);
        self.memo[b][p] = id;
        self.params.push(self.al, .{ .block = b, .piece = p, .id });
        self.todo.push(self.al, self.params.items.len - 1);
        return id;
    }

    // 参数的实参都要的值先求出来（求的时候可能再加参数）
    fn fill(self: *Construct) void {
        while (self.todo.pop()) |k| {
            const pm = self.params.items[k];
            for q in self.preds[pm.block].items { _ = self.out(q, pm.piece); }
        }
    }

    // 实参（除了它自己）都是同一个值的参数换成那个值（alias），到不再变；给出拿掉的参数
    fn trivial(self: *Construct, alias: []Id) []bool {
        const removed = mem.alloc(self.al, bool, self.f.values.items.len);
        for *x in removed { x.* = false; }
        var changed = true;
        while (changed) {
            changed = false;
            for pm in self.params.items {
                if (removed[pm.id]) continue;
                var same: Id = none;
                var multi = false;
                for q in self.preds[pm.block].items {
                    const a = resolve(alias, self.out(q, pm.piece));
                    if (a == pm.id) continue;
                    if (same == none) same = a else if (same != a) multi = true;
                }
                if (multi or same == none) continue;
                alias[pm.id] = same;
                removed[pm.id] = true;
                changed = true;
            }
        }
        return removed;
    }
};

fn resolve(alias: []const Id, x: Id) Id {
    var y = x;
    while (alias[y] != y) y = alias[y];
    return y;
}

// 块 q 的结尾：跳到加了参数的块的边带上实参（按参数加的先后）
fn rewrite_edges(c: *Construct, q: Id, removed: []const bool, alias: []const Id) void {
    const f = c.f;
    switch (f.blocks.items[q].end) {
        .jump => |*e| e.args = with_args(c, q, e.*, removed, alias),
        .branch => |*br| {
            br.yes.args = with_args(c, q, br.yes, removed, alias);
            br.no.args = with_args(c, q, br.no, removed, alias);
        },
        else => {},
    }
}

fn with_args(c: *Construct, q: Id, e: ir.Edge, removed: []const bool, alias: []const Id) []const Id {
    var extra = RawList(Id){};
    defer extra.deinit(c.al);
    for pm in c.params.items {
        if (pm.block != e.target or removed[pm.id]) continue;
        extra.push(c.al, resolve(alias, c.out(q, pm.piece)));
    }
    if (extra.items.len == 0) return e.args;
    const out = mem.alloc(c.f.a, Id, e.args.len + extra.items.len);
    for x, i in e.args, [0..) { out[i] = x; }
    for x, i in extra.items, [0..) { out[e.args.len + i] = x; }
    return out;
}
