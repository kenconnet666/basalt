//*
公共子表达式消除（release 档，自己的后端用：x64/unit.bsl 校验以后跑，只看走得到的块（order）；LLVM 那条路它自己做）。自己定的做法：
在扩展基本块里（只有一个前驱的后继接着父块的表，run 的说明），同样的运算（同一种、同样的操作数和类型）只算一次，后面那个改成 `freeze(前面那个)`——拷贝，选指令时共用寄存器 / 槽，
不用改用到它的地方。收的：算术和比较（带检查的也收：前面那个没 panic，后面的一样的也不会）、类型转换、字段 / 长度 / 指针的投影；
读内存（不是 volatile 的、地址按结构一样：基址、字段、下标）在两次之间没有写、调用、原子操作、内联汇编、内建（保守：都当会写内存）、
初始化的栈槽时也收，后面那个读的地址只给它用的话改成 unit（不生成：一样的下标检查前面已经过了）。地址本身不改成 freeze：
别的地址按链往上找基址（ir.volatile_address、选指令）时要它还是地址。操作数顺着这里改出来的 freeze 找回原来的值。
键里放散列，命中以后再逐项比（same）：撞了只是不收，不会错。
*//
import std.core.mem;
import std.core.collections.{ArenaList, ArenaMap, RawList};
import .ir;

@derive(.hash, .eq)
const Key = struct { code: u32, a: u64, b: u64, c: u64, ty: usize };

// 表里的一项：值、读内存的那一代（写了内存就换一代，只认这一代读的）
const Entry = struct { id: ir.Id, gen: u32 };
const Undo = struct { k: Key, prev: ?Entry };

// 带撤销的表：子块里加的，回到父块时撤掉
const Table = struct {
    map: ArenaMap(Key, Entry),
    log: ArenaList(Undo),

    fn put(self: *Table, k: Key, e: Entry) void {
        self.log.push(.{ .k, .prev = self.map.get(k) });
        self.map.put(k, e);
    }

    fn rollback(self: *Table, mark: usize) void {
        while (self.log.len() > mark) {
            const u = self.log.pop().!;
            if (u.prev) |p| self.map.put(u.k, p) else _ = self.map.remove(u.k);
        }
    }
};

// 扩展基本块（同 LLVM 早年的 EarlyCSE 的做法）：从只有一个前驱的后继接着往下走，父块里算过的（读内存的：中间没写过）子块里照用；
// 合流的块（多个前驱）从空表起
pub fn run(f: *ir.Function, order: []const ir.Id) void {
    var arena = mem.Arena.init(f.a);
    defer arena.deinit();
    const al = arena.allocator();
    const uses = count_uses(f, order, al);
    const preds = mem.alloc(al, u32, f.blocks.items.len);
    for *p in preds { p.* = 0; }
    var succ = arena.list(ir.Id);
    for bi in order {
        succ.clear();
        successors(f.blocks.items[bi].end, &succ);
        for s in succ.items() { preds[s] += 1; }
    }
    var table = Table{ .map = arena.map(Key, Entry), .log = arena.list(Undo) };
    var gen: u32 = 0;
    var next_gen: u32 = 1;
    const Frame = struct { block: ir.Id, mark: usize, gen: u32 };
    var stack = arena.list(Frame);
    const visited = mem.alloc(al, bool, f.blocks.items.len);
    for *v in visited { v.* = false; }
    for root in order {
        if (visited[root] or (preds[root] == 1 and root != order[0])) continue; // 只有一个前驱的从它的前驱那里走到
        stack.push(.{ .block = root, .mark = 0, .gen = 0 });
        while (stack.pop()) |fr| {
            table.rollback(fr.mark);
            gen = fr.gen;
            if (visited[fr.block]) continue;
            visited[fr.block] = true;
            for id in f.blocks.items[fr.block].body.items {
                const op = f.values.items[id].op;
                if (clobbers(op)) {
                    gen = next_gen;
                    next_gen += 1;
                    continue;
                }
                const k = key_of(f, id) ?? continue;
                if (table.map.get(k)) |prev| if ((op != .load or prev.gen == gen) and same(f, prev.id, id)) {
                    if (op == .load and uses[op.load] == 1) f.values.items[op.load].op = .unit; // 只给它用的地址：不用再算
                    f.values.items[id].op = .{ .freeze = prev.id };
                    continue;
                };
                table.put(k, .{ .id, .gen });
            }
            // 只有一个前驱的后继：带着这张表接着走（回到这里时撤到现在）
            succ.clear();
            successors(f.blocks.items[fr.block].end, &succ);
            const mark = table.log.len();
            for s in succ.items() {
                if (preds[s] == 1 and !visited[s]) stack.push(.{ .block = s, .mark = mark, .gen = gen });
            }
        }
        table.rollback(0);
    }
}

// 终结指令跳到的块（同 x64/regalloc.bsl 的）
fn successors(t: ir.Term, out: *ArenaList(ir.Id)) void {
    switch (t) {
        .jump => |e| out.push(e.target),
        .branch => |b| {
            out.push(b.yes.target);
            out.push(b.no.target);
        },
        .switch_ => |sw| {
            for c in sw.cases { out.push(c.target); }
            out.push(sw.otherwise);
        },
        else => {},
    }
}

// 每个值被用了几次（值的操作数、块的结尾）
fn count_uses(f: *const ir.Function, order: []const ir.Id, a: mem.Allocator) []u32 {
    const out = mem.alloc(a, u32, f.values.items.len);
    for *u in out { u.* = 0; }
    var ops = RawList(ir.Id){};
    defer ops.deinit(a);
    for bi in order {
        const b = f.blocks.items[bi];
        for id in b.body.items {
            ops.clear();
            ir.value_operands(f, id, &ops, a);
            for x in ops.items { if (x < out.len) out[x] += 1; } // 内联留下的没接上的（还没校验）不算
        }
        ops.clear();
        ir.term_operands(b.end, &ops, a);
        for x in ops.items { if (x < out.len) out[x] += 1; }
    }
    return out;
}

// 会写内存（之后的读不能拿以前读到的）
fn clobbers(op: ir.Op) bool {
    return switch (op) {
        .store, .call, .atomic, .asm, .intrinsic, .count, .slot => true,
        else => false,
    };
}

// 顺着 freeze 找回原来的值
fn canon(f: *const ir.Function, id: ir.Id) ir.Id {
    var x = id;
    while (x < f.values.items.len and f.values.items[x].op == .freeze) x = f.values.items[x].op.freeze;
    return x;
}

// 地址的基址：哪一种、哪个值
fn base_of(f: *const ir.Function, b: ir.Base) struct { kind: u32, id: u64 } {
    return switch (b) {
        .value => |x| .{ .kind = 0, .id = canon(f, x) },
        .slot => |x| .{ .kind = 1, .id = x },
        .array => |x| .{ .kind = 2, .id = canon(f, x) },
        .optional => |x| .{ .kind = 3, .id = canon(f, x) },
        .variant => |v| .{ .kind = 4 +% v.index *% 8, .id = canon(f, v.parent) }, // 只当键：回绕没关系
        .global => |g| .{ .kind = 5, .id = #int_from_ptr(g) },
    };
}

fn key_of(f: *const ir.Function, id: ir.Id) ?Key {
    const v = f.values.items[id];
    const ty = #int_from_ptr(v.ty);
    return switch (v.op) {
        .binary => |x| .{ .code = 1, .a = canon(f, x.lhs), .b = canon(f, x.rhs), .c = (x.op as u64) * 2 + (if (x.checked) 1 else 0), .ty },
        .cmp => |x| .{ .code = 2, .a = canon(f, x.lhs), .b = canon(f, x.rhs), .c = x.op as u64, .ty },
        .unary => |x| .{ .code = 3, .a = canon(f, x.operand), .b = 0, .c = x.op as u64, .ty },
        .resize => |x| .{ .code = 4, .a = canon(f, x.value), .b = 0, .c = if (x.checked) 1 else 0, .ty },
        .field => |x| .{ .code = 5, .a = canon(f, x.base), .b = x.index, .c = 0, .ty },
        .len => |x| .{ .code = 6, .a = canon(f, x), .b = 0, .c = 0, .ty },
        .ptr => |x| .{ .code = 7, .a = canon(f, x), .b = 0, .c = 0, .ty },
        .load => |a| { // 按地址的结构：基址、字段、下标
            if (a >= f.values.items.len) return null;
            const x = switch (f.values.items[a].op) {
                .address => |x| x,
                else => return null,
            };
            if (ir.volatile_address(f, a)) return null;
            var h: u64 = if (x.checked) 1 else 0;
            for n in x.fields { h = h *% 31 +% n as u64 +% 1; }
            const base = base_of(f, x.base);
            return .{ .code = 16 +% base.kind, .a = base.id, .b = if (x.index) |i| canon(f, i) +% 1 else 0, .c = h, .ty };
        },
        else => null,
    };
}

// 两条真是同一个运算（键里的散列撞了的不算）
fn same(f: *const ir.Function, x: ir.Id, y: ir.Id) bool {
    const a = f.values.items[x];
    const b = f.values.items[y];
    if (a.ty != b.ty) return false;
    const eq: Fn(ir.Id, ir.Id) bool = |p, q| => canon(f, p) == canon(f, q);
    return switch (a.op) {
        .binary => |p| b.op == .binary and p.op == b.op.binary.op and p.checked == b.op.binary.checked and eq(p.lhs, b.op.binary.lhs) and eq(p.rhs, b.op.binary.rhs),
        .cmp => |p| b.op == .cmp and p.op == b.op.cmp.op and eq(p.lhs, b.op.cmp.lhs) and eq(p.rhs, b.op.cmp.rhs),
        .unary => |p| b.op == .unary and p.op == b.op.unary.op and eq(p.operand, b.op.unary.operand),
        .resize => |p| b.op == .resize and p.checked == b.op.resize.checked and eq(p.value, b.op.resize.value),
        .field => |p| b.op == .field and p.index == b.op.field.index and eq(p.base, b.op.field.base),
        .len => |p| b.op == .len and eq(p, b.op.len),
        .ptr => |p| b.op == .ptr and eq(p, b.op.ptr),
        .load => |p| b.op == .load and same_address(f, f.values.items[p].op.address, f.values.items[b.op.load].op.address),
        else => false,
    };
}

fn same_address(f: *const ir.Function, p: ir.Address, q: ir.Address) bool {
    if (p.checked != q.checked or p.fields.len != q.fields.len) return false;
    if ((p.index == null) != (q.index == null)) return false;
    if (p.index) |i| if (canon(f, i) != canon(f, q.index.!)) return false;
    for n, k in p.fields, [0..) { if (n != q.fields[k]) return false; }
    const x = base_of(f, p.base);
    const y = base_of(f, q.base);
    return x.kind == y.kind and x.id == y.id;
}
