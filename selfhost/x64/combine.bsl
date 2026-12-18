// 按字节拼的整数读并成一条读（release 档；同 LLVM 的 load combine）。mem.read 内联、常量折叠（bir/fold.bsl）以后是
//   v = (p[c] as T) | (p[c + 1] as T) << 8 | … | (p[c + n - 1] as T) << 8(n - 1)
// 一串 |（树）：选指令以前每块扫一遍（scan），根（最外面的 |）记下基址、起始的下标，中间的值不生成（skip），根读一次 n 个字节。
// 只认小端（x86_64）、2 / 4 / 8 个字节正好是结果的宽度、每个中间值只用一次、都在这个块里；从第一个读的地址到根之间
// 不能有别的要生成的值（中间的值都不生成，基址的寄存器在这之间不会被别的值写掉）。
// 从 select.bsl 拆出来的一组 Sel 的操作：收 self: *Sel 的函数，同一个文件夹里 pub 的直接看得见
import std.core.mem;
import basalt.bir.ir;
import .encode.{Mem};

pub const Merge = struct { base: ir.Id, first: i32 };

const Leaf = struct { index: i64, shift: i64 };

// 每个函数开头：放扫描结果的数组
pub fn init(self: *Sel) void {
    const al = self.arena.allocator();
    const n = self.f.values.items.len;
    self.skip = mem.alloc(al, bool, n);
    for *s in self.skip { s.* = false; }
    self.merged = mem.alloc(al, ?Merge, n);
    for *m in self.merged { m.* = null; }
    self.merge_pos = mem.alloc(al, u32, n);
    for *p in self.merge_pos { p.* = 0; }
}

// 块 b 里能并的根记进 merged、中间的值记进 skip
pub fn scan(self: *Sel, b: *const ir.Block) void {
    if (self.merged.len == 0) return;
    const body = b.body.items;
    for id, k in body, [0..) { self.merge_pos[id] = (k + 1) as u32; }
    defer for id in body { self.merge_pos[id] = 0; };
    var k = body.len;
    while (k > 0) {
        k -= 1;
        const root = body[k];
        if (self.skip[root]) continue;
        try_root(self, body, root);
    }
}

// 根的值：一条读进分到的寄存器
pub fn emit(self: *Sel, id: ir.Id, m: Merge) !void {
    const base = self.in_reg(m.base, .rcx);
    const d = self.dst(id);
    try self.load_int(d, self.f.values.items[id].ty, try self.int_of(id), Mem.at(base, m.first));
    self.put(id, d);
}

fn try_root(self: *Sel, body: []const ir.Id, root: ir.Id) void {
    const rv = self.f.values.items[root];
    const b = if (rv.op is .binary x) x else return;
    if (b.op != .bor or b.checked or rv.ty.data != .int) return;
    const bits = rv.ty.data.int.bits;
    if (bits != 16 and bits != 32 and bits != 64) return;
    const n = bits / 8;
    var members: [64]ir.Id = undefined; // 中间的值（不含根）：8 个字节至多 4 × 8 + 7 个
    var nm: usize = 0;
    var leaves: [8]Leaf = undefined;
    var nl: usize = 0;
    var base: ?ir.Id = null;
    // 走 | 的树：栈里是待看的值
    var stack: [32]ir.Id = undefined;
    var ns: usize = 0;
    stack[0] = b.lhs;
    stack[1] = b.rhs;
    ns = 2;
    while (ns > 0) {
        ns -= 1;
        const x = stack[ns];
        if (!inner(self, x) or nm + 4 > members.len) return;
        const v = self.f.values.items[x];
        if (v.op is .binary c) if (c.op == .bor and !c.checked and v.ty == rv.ty) {
            if (ns + 2 > stack.len) return;
            members[nm] = x;
            nm += 1;
            stack[ns] = c.lhs;
            stack[ns + 1] = c.rhs;
            ns += 2;
            continue;
        };
        // 叶子：((p[c] as T) << s) 或 (p[c] as T)
        var y = x;
        var shift: i64 = 0;
        if (v.op is .binary s) if (s.op == .shl and !s.checked) {
            shift = const_int(self, s.rhs) ?? return;
            members[nm] = x;
            nm += 1;
            y = s.lhs;
            if (!inner(self, y)) return;
        };
        const ext = if (self.f.values.items[y].op is .resize r) r else return;
        if (ext.checked) return;
        members[nm] = y;
        nm += 1;
        const ld = ext.value;
        if (!inner(self, ld)) return;
        const lt = self.f.values.items[ld].ty;
        if (lt.data != .int or lt.data.int.bits != 8 or lt.data.int.is_signed) return;
        const ad = if (self.f.values.items[ld].op is .load a) a else return;
        members[nm] = ld;
        nm += 1;
        if (!inner(self, ad)) return;
        const loc = if (self.f.values.items[ad].op is .address l) l else return;
        members[nm] = ad;
        nm += 1;
        const p = if (loc.base is .value pv) pv else return;
        if (loc.fields.len != 0) return;
        const pt = self.f.values.items[p].ty;
        if (pt.data != .pointer or pt.data.pointer.is_volatile) return;
        if (base) |q| {
            if (q != p) return;
        } else base = p;
        const index: i64 = if (loc.index) |ix| (const_int(self, ix) ?? return) else 0;
        if (nl == leaves.len) return;
        leaves[nl] = .{ .index, .shift };
        nl += 1;
    }
    if (nl != n) return;
    // 下标连着、移位是 8 × (下标 - 起始)（小端）
    var first = leaves[0].index;
    for l in leaves[0..nl] { first = #min(first, l.index); }
    var seen: u8 = 0;
    for l in leaves[0..nl] {
        const at = l.index - first;
        if (at < 0 or at >= (n as i64) or l.shift != at * 8 or (seen >> (at as u3)) & 1 != 0) return;
        seen |= (1 as u8) << (at as u3);
    }
    if (first < -0x80000000 or first > 0x7fffffff) return;
    // 第一个中间值到根之间只有中间值和不生成的常量
    var lo = self.merge_pos[root];
    for m in members[0..nm] { lo = #min(lo, self.merge_pos[m]); }
    var j = lo;
    while (j < self.merge_pos[root]) : (j += 1) {
        const x = body[j - 1];
        var member = false;
        for m in members[0..nm] {
            if (m == x) member = true;
        }
        if (!member and !self.consts[x]) return;
    }
    self.merged[root] = .{ .base = base.!, .first = first as i32 };
    for m in members[0..nm] { self.skip[m] = true; }
}

// 树里的中间值：在这个块里、只用这一次
fn inner(self: *Sel, x: ir.Id) bool {
    return self.merge_pos[x] != 0 and self.uses[x] == 1;
}

fn const_int(self: *Sel, x: ir.Id) ?i64 {
    const op = self.f.values.items[x].op;
    const v = if (op is .int i) i else return null;
    return if (v >= -0x8000000000000000 and v <= 0x7fffffffffffffff) v as i64 else null;
}
