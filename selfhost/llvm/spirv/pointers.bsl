//*
着色器里的指针（优化完、出代码之前，ops.lower 先调它）。

SPIR-V 的着色器里没有真的指针：一个地址只能是“某个变量，按类型一层层往里走”（OpAccessChain），不能运行时从两个变量里挑、不能先走
几个字节再当数组接着走，读写的类型也得和那里放着的一样。LLVM 的优化器不管这些，平常的代码就会变成后端认不了的样子，它走进 unreachable、
整个编译器当场崩：
    xs[i + 1]                                   → 先走 4 个字节、再按下标走（两层指针运算）
    if (c) xs[i] = v else ys[j] = v             → 两处写合成一处，写到哪儿是 phi 出来的指针
    out[i] = #bit_cast(u32, 小数)               → 直接按小数写进放 u32 的地方
    可空的“有没有”那一格                        → 开成 i8、按 i1 写

这里把每个读写追到它从哪个变量来（局部变量、模块变量、缓冲），算出离变量开头几个字节，再照变量的类型重新走一遍：
- 只从一个变量来：换成带类型的下标；放着的类型不一样的旁边转一下；
- 从几个里挑的：phi / select 换成“第几个变量”和“各自走几个字节”；读是都读出来再挑（没挑中的读第 0 个），写和原子操作分支去做；
- 后端本来就认、类型也对得上的不动。
追不到的（函数的指针参数）、走进结构体对不上任何一格的不动，留给后端。
*//
import std.core.c;
import std.core.mem;
import std.core.collections.{HashMap, RawList};
import basalt.llvm.llvm;

pub fn settle(api: *const llvm.Api, m: *llvm.Module, b: *llvm.Builder, a: mem.Allocator) void {
    var f = api.get_first_function(m);
    while (f) |fun| {
        f = api.get_next_function(fun);
        if (api.get_first_basic_block(fun) == null) continue;
        var p = Pointers{
            .api, .b, .a, .f = fun, .dl = api.get_module_data_layout(m),
            .i32_t = api.int32_type_in_context(api.get_module_context(m)),
        };
        p.function();
    }
}

// 从哪儿来：局部变量、模块变量，或者一个缓冲（value 是它的句柄，call 是哪次取元素——照着它再取别的元素）
const Root = struct { value: *llvm.Value, call: ?*llvm.Value = null, handle: ?*llvm.Value = null };

// 离开头几个字节：k + v，v 是 step 的倍数（没有算出来的部分时 v 是 null）
const Off = struct { k: i64 = 0, v: ?*llvm.Value = null, step: u64 = 0 };

// 一个指针是怎么来的
const Walk = struct {
    seen: RawList(*llvm.Value) = .{},
    roots: RawList(u32) = .{},
    picked: bool = false, // 中间有 phi / select
    hops: u32 = 0, // 走了几次
    moving: bool = false, // 有算出来的下标
    known: bool = true, // 都追到了
};

// 照类型走到的一处：ptr 指着 ty；when 是走到这里的条件（只有这一处时不用看）
const Leaf = struct { ptr: *llvm.Value, ty: *llvm.Type, when: ?*llvm.Value };

// 走到一半：从 base（指着 base_ty）按 path 走，正在 ty 里、还剩 off
const Spot = struct {
    base: *llvm.Value,
    base_ty: *llvm.Type,
    path: [12]?*llvm.Value = undefined,
    depth: u32 = 0,
    ty: *llvm.Type,
    off: Off,
    when: ?*llvm.Value = null,
};

@derive(.eq, .hash)
const Key = struct { p: *llvm.Value, root: u32 };
const Forked = struct { x: *llvm.Value, leaves: []Leaf };

const Pointers = struct {
    api: *const llvm.Api,
    b: *llvm.Builder,
    @arena a: mem.Allocator,
    f: *llvm.Value,
    dl: *llvm.TargetData,
    i32_t: *llvm.Type,
    roots: RawList(Root) = .{},
    offs: HashMap(Key, Off) = .{}, // 换过的指针
    whiches: HashMap(*llvm.Value, *llvm.Value) = .{},
    forked: RawList(Forked) = .{}, // 要分支去做的，最后一起做（那时要拆基本块）
    dry: bool = false, // 只看走到哪儿、不出指令

    fn function(self: *Pointers) void {
        const api = self.api;
        var all: RawList(*llvm.Value) = .{};
        var block = api.get_first_basic_block(self.f);
        while (block != null) {
            var at = api.get_first_instruction(block);
            while (at) |x| {
                at = api.get_next_instruction(x);
                if (api.get_instruction_opcode(x) in .{ .load, .store, .atomic_rmw, .atomic_cmp_xchg })
                    all.push(self.a, x);
            }
            block = api.get_next_basic_block(block);
        }
        for x in all.items { self.access(x); }
        for one in self.forked.items { self.fork(one.x, one.leaves); }
    }

    fn access(self: *Pointers, x: *llvm.Value) void {
        const api = self.api;
        const op = api.get_instruction_opcode(x);
        const p = api.get_operand(x, if (op == .store) 1 else 0);
        const t = if (op == .load) api.type_of(x) else api.type_of(api.get_operand(x, if (op == .store) 0 else 1));
        var w = Walk{};
        self.walk(p, &w);
        if (!w.known or w.roots.items.len == 0) return;
        if (!w.picked and !(w.hops > 1 and w.moving) and !self.far(p, x)) { // 后端认得的走法：类型也对得上就不动
            self.dry = true;
            defer self.dry = false;
            const seen = self.leaves(x, p, &w, t, 0);
            if (seen.len != 1 or seen[0].ty == t) return;
        }
        const found = self.leaves(x, p, &w, t, 0);
        if (found.len == 0) {
            if (op in .{ .load, .store }) self.by_lane(x, p, &w, t);
            return;
        }
        api.position_builder_before(self.b, x);
        if (op == .load) {
            self.put(x, self.read(found, x, t));
        } else if (found.len == 1) {
            self.point(x, found[0]);
        } else {
            self.forked.push(self.a, .{ .x, .leaves = found });
        }
    }

    // 指针是在别的块里算的：接着整理控制流（structurizecfg）会把块重新接线，跨块用的值补成 phi——指针不行，要挨着用的地方算
    fn far(self: *Pointers, p: *llvm.Value, x: *llvm.Value) bool {
        const api = self.api;
        const here = api.get_instruction_parent(x);
        var q = p;
        while (api.get_value_kind(q) == .instruction and api.get_instruction_opcode(q) != .alloca) {
            const from = api.get_instruction_parent(q);
            if (from != here and from != api.get_entry_basic_block(self.f)) return true;
            q = api.get_operand(q, 0);
            if (api.get_type_kind(api.type_of(q)) not in .{ .pointer, .target_ext }) return false;
        }
        return false;
    }

    // 向量整个读写、那里放的是一个个标量：一格一格来
    fn by_lane(self: *Pointers, x: *llvm.Value, p: *llvm.Value, w: *const Walk, t: *llvm.Type) void {
        const api = self.api;
        if (api.get_type_kind(t) != .vector) return;
        const one = api.get_element_type(t).!;
        const n = api.get_vector_size(t);
        const loading = api.get_instruction_opcode(x) == .load;
        var all: *llvm.Value = if (loading) api.get_poison(t) else api.get_operand(x, 0);
        for k in [0 as u32 .. n) {
            const found = self.leaves(x, p, w, one, k as i64 * api.abi_size_of_type(self.dl, one) as i64);
            if (found.len != 1) return;
            api.position_builder_before(self.b, x);
            const at = api.const_int(self.i32_t, k, 0);
            if (loading) {
                all = api.build_insert_element(self.b, all, self.read(found, x, one), at, "");
            } else {
                _ = api.build_store(
                    self.b, self.turned(api.build_extract_element(self.b, all, at, ""), found[0].ty), found[0].ptr
                );
            }
        }
        if (loading) self.put(x, all) else api.instruction_erase_from_parent(x);
    }

    // 都读出来，挑走到的那个
    fn read(self: *Pointers, found: []const Leaf, x: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const api = self.api;
        var r: ?*llvm.Value = null;
        for l in found {
            const v = api.build_load2(self.b, l.ty, l.ptr, "");
            api.set_volatile(v, api.get_volatile(x));
            if (api.get_ordering(x) != .not_atomic) api.set_ordering(v, api.get_ordering(x));
            api.set_alignment(v, #max(api.abi_size_of_type(self.dl, l.ty) as u32, 1));
            const mine = self.turned(v, t);
            r = if (r) |so_far| api.build_select(self.b, l.when, mine, so_far, "") else mine;
        }
        return r.!;
    }

    // 写、原子操作换个地方做
    fn point(self: *Pointers, x: *llvm.Value, l: Leaf) void {
        const api = self.api;
        const store = api.get_instruction_opcode(x) == .store;
        if (store) api.set_operand(x, 0, self.turned(api.get_operand(x, 0), l.ty));
        api.set_operand(x, if (store) 1 else 0, l.ptr);
    }

    // 走到哪处就去哪处做：if (第一处的条件) 做 else if … else 最后一处
    fn fork(self: *Pointers, x: *llvm.Value, found: []const Leaf) void {
        const api = self.api;
        const start = api.get_instruction_parent(x);
        const rest = self.cut_after(x);
        const ctx = api.get_type_context(self.i32_t);
        var results: RawList(?*llvm.Value) = .{};
        var from: RawList(?*llvm.BasicBlock) = .{};
        var here = start;
        for l, i in found, [0..) {
            const last = i + 1 == found.len;
            const does = if (last) here else api.insert_basic_block_in_context(ctx, rest, "");
            if (!last) {
                const next = api.insert_basic_block_in_context(ctx, rest, "");
                api.position_builder_at_end(self.b, here);
                _ = api.build_cond_br(self.b, l.when, does, next);
                here = next;
            }
            api.position_builder_at_end(self.b, does);
            const mine = api.instruction_clone(x);
            api.insert_into_builder(self.b, mine);
            self.point(mine, .{ .ptr = self.beside(l.ptr, mine), .ty = l.ty, .when = null });
            api.position_builder_at_end(self.b, does);
            _ = api.build_br(self.b, rest);
            results.push(self.a, mine);
            from.push(self.a, does);
        }
        if (api.get_type_kind(api.type_of(x)) != .void) {
            const first = api.get_first_instruction(rest).!;
            api.position_builder_before(self.b, first);
            const all = api.build_phi(self.b, api.type_of(x), "");
            api.add_incoming(all, results.items.ptr, from.items.ptr, results.items.len as u32);
            api.replace_all_uses_with(x, all);
        }
        api.instruction_erase_from_parent(x);
    }

    // 指针在 x 旁边再算一份（理由同 far），建造器停在 x 前面
    fn beside(self: *Pointers, p: *llvm.Value, x: *llvm.Value) *llvm.Value {
        const api = self.api;
        api.position_builder_before(self.b, x);
        if (api.get_value_kind(p) != .instruction or api.get_instruction_opcode(p) == .alloca) return p;
        const new = api.instruction_clone(p);
        api.insert_into_builder(self.b, new);
        if (api.get_type_kind(api.type_of(api.get_operand(p, 0))) == .pointer) {
            api.set_operand(new, 0, self.beside(api.get_operand(p, 0), new));
            api.position_builder_before(self.b, x);
        }
        return new;
    }

    // x 后面的搬进新的基本块；后面那些块里的 phi 记着从 x 这块来的，改成从新的来
    fn cut_after(self: *Pointers, x: *llvm.Value) *llvm.BasicBlock {
        const api = self.api;
        const block = api.get_instruction_parent(x);
        const rest = api.append_basic_block_in_context(api.get_type_context(self.i32_t), self.f, "");
        api.move_basic_block_after(rest, block);
        const end = api.get_basic_block_terminator(block).!;
        for k in [0 as u32 .. api.get_num_successors(end)) {
            var at = api.get_first_instruction(api.get_successor(end, k));
            while (at) |phi| {
                at = api.get_next_instruction(phi);
                if (api.get_instruction_opcode(phi) != .phi) break;
                var values: RawList(?*llvm.Value) = .{};
                var blocks: RawList(?*llvm.BasicBlock) = .{};
                for i in [0 as u32 .. api.count_incoming(phi)) {
                    values.push(self.a, api.get_incoming_value(phi, i));
                    const from = api.get_incoming_block(phi, i);
                    blocks.push(self.a, if (from == block) rest else from);
                }
                api.position_builder_before(self.b, phi);
                const new = api.build_phi(self.b, api.type_of(phi), "");
                api.add_incoming(new, values.items.ptr, blocks.items.ptr, values.items.len as u32);
                self.put(phi, new);
            }
        }
        var at = api.get_next_instruction(x);
        while (at) |y| {
            at = api.get_next_instruction(y);
            api.instruction_remove_from_parent(y);
            api.position_builder_at_end(self.b, rest);
            api.insert_into_builder(self.b, y);
        }
        return rest;
    }

    // —— 从哪儿来 ——

    fn walk(self: *Pointers, p: *llvm.Value, w: *Walk) void {
        const api = self.api;
        if (self.nowhere(p)) return;
        for q in w.seen.items { if (q == p) return; }
        w.seen.push(self.a, p);
        if (self.root_of(p)) |r| {
            for q in w.roots.items { if (q == r) return; }
            return w.roots.push(self.a, r);
        }
        if (api.get_value_kind(p) != .instruction) {
            w.known = false;
            return;
        }
        switch (api.get_instruction_opcode(p)) {
            .get_element_ptr => {
                w.hops += 1;
                for k in [1 .. api.get_num_operands(p) as u32) {
                    if (api.get_value_kind(api.get_operand(p, k)) != .constant_int) w.moving = true;
                }
                self.walk(api.get_operand(p, 0), w);
            },
            .phi => {
                w.picked = true;
                for i in [0 as u32 .. api.count_incoming(p)) { self.walk(api.get_incoming_value(p, i), w); }
            },
            .select => {
                w.picked = true;
                self.walk(api.get_operand(p, 1), w);
                self.walk(api.get_operand(p, 2), w);
            },
            else => w.known = false,
        }
    }

    fn nowhere(self: *Pointers, p: *llvm.Value) bool {
        return self.api.is_undef(p) != 0 or self.api.is_poison(p) != 0 or self.api.is_null(p) != 0;
    }

    // p 自己就是一个变量、一个缓冲的元素：第几个（头一次见就登记）
    fn root_of(self: *Pointers, p: *llvm.Value) ?u32 {
        const api = self.api;
        if (api.get_value_kind(p) == .global_variable) return self.listed(.{ .value = p });
        if (api.get_value_kind(p) != .instruction) return null;
        if (api.get_instruction_opcode(p) == .alloca) return self.listed(.{ .value = p });
        if (!self.calls(p, "llvm.spv.resource.getpointer")) return null;
        const h = api.get_operand(p, 0);
        // 句柄按绑定算：同一个缓冲在几处各取一次句柄
        if (!self.calls(h, "llvm.spv.resource.handlefrombinding") or self.buffer_of(h) == null) return null;
        for r, i in self.roots.items, [0..) {
            if (r.call != null and self.same_handle(r.value, h)) return i as u32;
        }
        self.roots.push(self.a, .{ .value = h, .call = p });
        return (self.roots.items.len - 1) as u32;
    }

    fn listed(self: *Pointers, root: Root) u32 {
        for r, i in self.roots.items, [0..) { if (r.value == root.value) return i as u32; }
        self.roots.push(self.a, root);
        return (self.roots.items.len - 1) as u32;
    }

    fn calls(self: *Pointers, x: *llvm.Value, name: []const u8) bool {
        const api = self.api;
        if (api.get_value_kind(x) != .instruction or api.get_instruction_opcode(x) != .call) return false;
        return c.span(api.get_value_name(api.get_called_value(x)) ?? return false).starts_with(name);
    }

    fn same_handle(self: *Pointers, x: *llvm.Value, y: *llvm.Value) bool {
        const api = self.api;
        if (x == y) return true;
        const n = api.get_num_operands(x);
        if (n != api.get_num_operands(y) or api.type_of(x) != api.type_of(y)) return false;
        for k in [0 as u32 .. n as u32) { if (api.get_operand(x, k) != api.get_operand(y, k)) return false; }
        return true;
    }

    // 句柄（target("spirv.VulkanBuffer", [0 x T], …)）是放什么的缓冲：[0 x T]；uniform 块这些不是数组的不管
    fn buffer_of(self: *Pointers, h: *llvm.Value) ?*llvm.Type {
        const api = self.api;
        const t = api.type_of(h);
        if (api.get_type_kind(t) != .target_ext or api.get_target_ext_type_num_type_params(t) == 0) return null;
        const all = api.get_target_ext_type_type_param(t, 0);
        return if (api.get_type_kind(all) == .array) all else null;
    }

    // —— 离开头几个字节 ——

    fn off(self: *Pointers, p: *llvm.Value, r: u32) Off {
        const api = self.api;
        if (self.nowhere(p)) return .{};
        if (self.root_of(p)) |mine| {
            if (mine != r or self.roots.items[r].call == null) return .{};
            const each = self.size(api.get_element_type(self.buffer_of(self.roots.items[r].value).!).!);
            if (!self.dry) api.position_builder_before(self.b, p);
            return self.plus(.{}, api.get_operand(p, 1), each as i64);
        }
        const key = Key{ .p, .root = r };
        if (!self.dry) { if (self.offs.get(key)) |o| return o; }
        const op = api.get_instruction_opcode(p);
        if (op == .get_element_ptr) {
            var o = self.off(api.get_operand(p, 0), r);
            if (!self.dry) api.position_builder_before(self.b, p);
            self.each_step(p, |by, each| => { o = self.plus(o, by, each); });
            if (!self.dry) self.offs.put(self.a, key, o);
            return o;
        }
        var seen: RawList(*llvm.Value) = .{};
        const step = self.stride(p, &seen);
        if (step == 0) return .{}; // 都指着开头
        if (self.dry) return .{ .v = api.const_null(self.i32_t), .step };
        if (op == .select) {
            const x = self.off(api.get_operand(p, 1), r);
            const y = self.off(api.get_operand(p, 2), r);
            api.position_builder_before(self.b, p);
            const v = api.build_select(self.b, api.get_operand(p, 0), self.total(x), self.total(y), "");
            self.offs.put(self.a, key, .{ .v, .step });
            return .{ .v, .step };
        }
        api.position_builder_before(self.b, p);
        const v = api.build_phi(self.b, self.i32_t, "");
        self.offs.put(self.a, key, .{ .v, .step }); // 先记下：绕回自己的（循环里往前走的指针）用它
        for i in [0 as u32 .. api.count_incoming(p)) {
            const o = self.off(api.get_incoming_value(p, i), r);
            const from = api.get_incoming_block(p, i);
            api.position_builder_before(self.b, api.get_basic_block_terminator(from));
            var one = [_]?*llvm.Value{self.total(o)};
            var blocks = [_]?*llvm.BasicBlock{from};
            api.add_incoming(v, &one, &blocks, 1);
        }
        return .{ .v, .step };
    }

    fn total(self: *Pointers, o: Off) *llvm.Value {
        const k = self.api.const_int(self.i32_t, #bit_cast(u64, o.k), 1);
        const v = o.v ?? return k;
        return if (o.k == 0) v else self.api.build_add(self.b, v, k, "");
    }

    // 再走 by 个 each 字节
    fn plus(self: *Pointers, o: Off, by: *llvm.Value, each: i64) Off {
        const api = self.api;
        if (api.get_value_kind(by) == .constant_int)
            return .{ .k = o.k + api.const_int_get_s_ext_value(by) * each, .v = o.v, .step = o.step };
        const step = gcd(o.step, #abs(each) as u64);
        if (self.dry) return .{ .k = o.k, .v = api.const_null(self.i32_t), .step };
        const n = api.build_int_cast2(self.b, by, self.i32_t, 1, "");
        const far = api.build_nsw_mul(self.b, n, api.const_int(self.i32_t, #bit_cast(u64, each), 1), "");
        return .{ .k = o.k, .v = if (o.v) |v| api.build_add(self.b, v, far, "") else far, .step };
    }

    // getelementptr 的每一步：下标、下标加一走几个字节（走进结构体的是“走 1 个那么多字节”）
    fn each_step(self: *Pointers, p: *llvm.Value, f: Fn(*llvm.Value, i64) void) void {
        const api = self.api;
        var t = api.get_gep_source_element_type(p);
        f(api.get_operand(p, 1), self.size(t) as i64);
        for k in [2 .. api.get_num_operands(p) as u32) {
            const by = api.get_operand(p, k);
            if (api.get_type_kind(t) == .struct_) {
                const field = api.const_int_get_z_ext_value(by) as u32;
                f(api.const_int(self.i32_t, 1, 0), api.offset_of_element(self.dl, t, field) as i64);
                t = api.struct_get_type_at_index(t, field);
            } else {
                t = api.get_element_type(t).!;
                f(by, self.size(t) as i64);
            }
        }
    }

    // p 离开头的字节数总是几的倍数（0：总在开头）
    fn stride(self: *Pointers, p: *llvm.Value, seen: *RawList(*llvm.Value)) u64 {
        const api = self.api;
        if (self.nowhere(p)) return 0;
        for q in seen.items { if (q == p) return 0; }
        seen.push(self.a, p);
        var n: u64 = 0;
        if (self.root_of(p)) |r| {
            if (self.roots.items[r].call != null)
                n = self.size(api.get_element_type(self.buffer_of(self.roots.items[r].value).!).!);
            return n;
        }
        switch (api.get_instruction_opcode(p)) {
            .get_element_ptr => {
                n = self.stride(api.get_operand(p, 0), seen);
                self.each_step(p, |by, each| => {
                    const far = if (api.get_value_kind(by) == .constant_int) api.const_int_get_s_ext_value(by) * each
                        else each;
                    n = gcd(n, #abs(far) as u64);
                });
            },
            .phi => {
                for i in [0 as u32 .. api.count_incoming(p)) {
                    n = gcd(n, self.stride(api.get_incoming_value(p, i), seen));
                }
            },
            else => n = gcd(self.stride(api.get_operand(p, 1), seen), self.stride(api.get_operand(p, 2), seen)),
        }
        return n;
    }

    // 挑中的是第几个变量
    fn which(self: *Pointers, p: *llvm.Value) *llvm.Value {
        const api = self.api;
        if (self.nowhere(p)) return api.const_null(self.i32_t);
        if (self.root_of(p)) |r| return api.const_int(self.i32_t, r, 0);
        if (self.whiches.get(p)) |v| return v;
        const op = api.get_instruction_opcode(p);
        if (op == .get_element_ptr) return self.which(api.get_operand(p, 0));
        if (op == .select) {
            const x = self.which(api.get_operand(p, 1));
            const y = self.which(api.get_operand(p, 2));
            api.position_builder_before(self.b, p);
            const v = api.build_select(self.b, api.get_operand(p, 0), x, y, "");
            self.whiches.put(self.a, p, v);
            return v;
        }
        api.position_builder_before(self.b, p);
        const v = api.build_phi(self.b, self.i32_t, "");
        self.whiches.put(self.a, p, v);
        for i in [0 as u32 .. api.count_incoming(p)) {
            var one = [_]?*llvm.Value{self.which(api.get_incoming_value(p, i))};
            var blocks = [_]?*llvm.BasicBlock{api.get_incoming_block(p, i)};
            api.add_incoming(v, &one, &blocks, 1);
        }
        return v;
    }

    // —— 照类型走进去 ——

    // p 再往后 extra 个字节、读写 want 那么大的一格，会是哪几处；一处都对不上是空的
    fn leaves(
        self: *Pointers, x: *llvm.Value, p: *llvm.Value, w: *const Walk, want: *llvm.Type, extra: i64
    ) []Leaf {
        const api = self.api;
        var out: RawList(Leaf) = .{};
        for r in w.roots.items {
            var o = self.off(p, r);
            o.k += extra;
            if (o.step == 0) o.v = null;
            var when: ?*llvm.Value = null;
            if (w.roots.items.len > 1 and !self.dry) {
                const v = self.which(p);
                api.position_builder_before(self.b, x);
                when = api.build_i_cmp(self.b, .eq, v, api.const_int(self.i32_t, r, 0), "");
            }
            if (!self.dry) api.position_builder_before(self.b, x);
            const root = self.roots.items[r];
            if (root.call != null) {
                const all = self.buffer_of(root.value).!;
                const one = api.get_element_type(all).!;
                const .{ at, left } = self.step_into(o, self.size(one), when);
                const base = if (self.dry) root.value else self.element(r, at);
                self.into(.{ .base, .base_ty = one, .ty = one, .off = left, .when }, want, &out);
            } else {
                const t = if (api.get_value_kind(root.value) == .global_variable) api.global_get_value_type(root.value)
                    else api.get_allocated_type(root.value);
                self.into(.{ .base = root.value, .base_ty = t, .ty = t, .off = o, .when }, want, &out);
            }
        }
        return out.items;
    }

    fn into(self: *Pointers, from: Spot, want: *llvm.Type, out: *RawList(Leaf)) void {
        const api = self.api;
        var s = from;
        while (true) {
            const here = s.off.v == null and s.off.k == 0;
            if (here and s.ty == want
                    or here and self.plain(s.ty) and self.plain(want) and self.kept(s.ty) == self.kept(want))
                return out.push(self.a, .{ .ptr = self.typed(&s), .ty = s.ty, .when = s.when });
            switch (api.get_type_kind(s.ty)) {
                .array, .vector => {
                    const one = api.get_element_type(s.ty).!;
                    const .{ at, left } = self.step_into(s.off, self.size(one), s.when);
                    self.deeper(&s, at, one, left);
                },
                .struct_ => {
                    if (s.off.v == null) {
                        if (s.off.k < 0 or s.off.k as u64 >= self.size(s.ty)) return;
                        const k = api.element_at_offset(self.dl, s.ty, s.off.k as u64);
                        const left = s.off.k - api.offset_of_element(self.dl, s.ty, k) as i64;
                        self.deeper(
                            &s,
                            api.const_int(self.i32_t, k, 0),
                            api.struct_get_type_at_index(s.ty, k),
                            .{ .k = left }
                        );
                        continue;
                    }
                    // 走到哪个成员要运行时才知道：每个对得上的都算一处
                    for k in [0 as u32 .. api.count_struct_element_types(s.ty)) {
                        const t = api.struct_get_type_at_index(s.ty, k);
                        const lo = api.offset_of_element(self.dl, s.ty, k) as i64;
                        var next = s;
                        const left = Off{ .k = s.off.k - lo, .v = s.off.v, .step = s.off.step };
                        if (!self.dry) {
                            const inside = api.build_i_cmp(
                                self.b, .ult, self.total(left), api.const_int(self.i32_t, self.size(t), 0), ""
                            );
                            next.when = if (s.when) |w| api.build_and(self.b, w, inside, "") else inside;
                        }
                        // 只有一格的成员：走到它就是走到开头
                        const only = self.plain(t) and !self.is_vector(t);
                        self.deeper(&next, api.const_int(self.i32_t, k, 0), t, if (only) .{} else left);
                        self.into(next, want, out);
                    }
                    return;
                },
                else => return,
            }
        }
    }

    // 剩下的字节在一串 each 大的里：第几个、那一个里还剩多少
    fn step_into(self: *Pointers, o: Off, each: u64, when: ?*llvm.Value) .{ *llvm.Value, Off } {
        const api = self.api;
        const size = #max(each, 1) as i64;
        const whole = o.k.div_floor(size);
        const v = o.v ?? return .{ api.const_int(self.i32_t, #bit_cast(u64, whole), 1), .{ .k = o.k - whole * size } };
        if (o.step % size as u64 == 0) {
            if (self.dry) return .{ v, .{ .k = o.k - whole * size } };
            const n = api.build_exact_s_div(self.b, v, api.const_int(self.i32_t, each, 0), "");
            const at = if (whole == 0) n
                else api.build_add(self.b, n, api.const_int(self.i32_t, #bit_cast(u64, whole), 1), "");
            return .{ self.chosen(at, when), .{ .k = o.k - whole * size } };
        }
        const step = gcd(gcd(o.step, #abs(o.k) as u64), size as u64);
        if (self.dry) return .{ v, .{ .v, .step } };
        const all = self.total(o);
        const n = api.const_int(self.i32_t, each, 0);
        const at = self.chosen(api.build_u_div(self.b, all, n, ""), when);
        return .{ at, .{ .v = api.build_u_rem(self.b, all, n, ""), .step } };
    }

    // 没挑中的那几处也要读：下标用 0，不走到外面去
    fn chosen(self: *Pointers, at: *llvm.Value, when: ?*llvm.Value) *llvm.Value {
        const w = when ?? return at;
        return self.api.build_select(self.b, w, at, self.api.const_null(self.i32_t), "");
    }

    fn deeper(self: *Pointers, s: *Spot, at: *llvm.Value, t: *llvm.Type, left: Off) void {
        if (s.depth + 1 < s.path.len) s.path[s.depth + 1] = at;
        s.depth += 1;
        s.ty = t;
        s.off = left;
        if (left.step == 0) s.off.v = null;
    }

    fn typed(self: *Pointers, s: *Spot) *llvm.Value {
        if (s.depth == 0 or self.dry or s.depth + 1 > s.path.len) return s.base;
        s.path[0] = self.api.const_null(self.i32_t);
        return self.api.build_gep2(self.b, s.base_ty, s.base, s.path[0..].ptr, s.depth + 1, "");
    }

    // 缓冲的第 at 个：照着见过的那次取。句柄在函数开头另取一份，哪个分支里都用得着
    fn element(self: *Pointers, r: u32, at: *llvm.Value) *llvm.Value {
        const api = self.api;
        const root = &self.roots.items[r];
        if (root.handle == null) {
            const h = api.instruction_clone(root.value);
            const first = api.get_first_instruction(api.get_entry_basic_block(self.f)).!;
            const own = api.create_builder_in_context(api.get_type_context(self.i32_t));
            defer api.dispose_builder(own);
            api.position_builder_before(own, first);
            api.insert_into_builder(own, h);
            root.handle = h;
        }
        const one = api.instruction_clone(root.call);
        api.insert_into_builder(self.b, one);
        const index_t = api.type_of(api.get_operand(one, 1));
        const own = api.create_builder_in_context(api.get_type_context(self.i32_t));
        defer api.dispose_builder(own);
        api.position_builder_before(own, one);
        api.set_operand(one, 0, root.handle);
        api.set_operand(one, 1, api.build_int_cast2(own, at, index_t, 1, ""));
        return one;
    }

    // —— 辅助 ——

    // 占的字节一样多的另一种类型：真假是一个字节的 0 / 1（同 LLVM 写 i1），别的一位不动
    fn turned(self: *Pointers, v: *llvm.Value, t: *llvm.Type) *llvm.Value {
        const api = self.api;
        const from = api.type_of(v);
        if (from == t) return v;
        if (api.get_type_kind(from) == .integer and api.get_type_kind(t) == .integer)
            return api.build_int_cast2(self.b, v, t, 0, "");
        return api.build_bit_cast(self.b, v, t, "");
    }

    fn put(self: *Pointers, old: *llvm.Value, new: *llvm.Value) void {
        self.api.replace_all_uses_with(old, new);
        self.api.instruction_erase_from_parent(old);
    }

    fn is_vector(self: *Pointers, t: *llvm.Type) bool { return self.api.get_type_kind(t) == .vector; }

    // 标量、标量的向量
    fn plain(self: *Pointers, t: *llvm.Type) bool {
        const one = if (self.is_vector(t)) self.api.get_element_type(t).! else t;
        return self.api.get_type_kind(one) in .{ .half, .float, .double, .integer };
    }

    fn size(self: *Pointers, t: *llvm.Type) u64 { return self.api.abi_size_of_type(self.dl, t); }

    // 读写它时碰几个字节（3 个 f32 的向量占 16、碰 12）
    fn kept(self: *Pointers, t: *llvm.Type) u64 { return self.api.store_size_of_type(self.dl, t); }
};

fn gcd(x: u64, y: u64) u64 {
    var a = x;
    var b = y;
    while (b != 0) { .{ a, b } = .{ b, a % b }; }
    return a;
}
