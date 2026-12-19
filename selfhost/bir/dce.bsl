//*
删掉没人用的值（release 档，自己的后端用：mc/unit.bsl 在 cse 之后跑，只看走得到的块）。自己定的做法：
没有作用、也不会出错的运算（常量、算术和比较、类型转换、投影、构造聚合、不是 volatile 的读……）结果没人用就去掉，
它读的值少了一个用处，接着看（反复到没有变化：内联、sroa、cse 留下的一串死值一次清掉）。
会出错的只在 debug 档的检查关着时当没作用（checks 为 false：release 档）；除以 0 所有档都查，除法、取余不删。
写内存、调用、原子、内联汇编、内建、断言、调试用的 bind 都留着。
*//
import std.core.mem;
import std.core.collections.RawList;
import .ir;

// 删了几个值以后是不是改了
pub fn run(f: *ir.Function, order: []const ir.Id, checks: bool) bool {
    var arena = mem.Arena.init(f.a);
    defer arena.deinit();
    const al = arena.allocator();
    const n = f.values.items.len;
    const uses = mem.alloc(al, u32, n);
    for *u in uses { u.* = 0; }
    var ops = RawList(ir.Id){};
    defer ops.deinit(al);
    for bi in order {
        const b = f.blocks.items[bi];
        for id in b.body.items {
            ops.clear();
            ir.value_operands(f, id, &ops, al);
            for x in ops.items { if (x < n) uses[x] += 1; }
        }
        ops.clear();
        ir.term_operands(b.end, &ops, al);
        for x in ops.items { if (x < n) uses[x] += 1; }
    }
    const dead = mem.alloc(al, bool, n);
    for *d in dead { d.* = false; }
    var any = false;
    var changed = true;
    while (changed) { // 块里倒着看：一串只在块里用的一遍清掉；跨块的再来一遍
        changed = false;
        var bi = order.len;
        while (bi > 0) {
            bi -= 1;
            const body = f.blocks.items[order[bi]].body.items;
            var i = body.len;
            while (i > 0) {
                i -= 1;
                const id = body[i];
                if (dead[id] or uses[id] != 0 or !removable(f, id, checks)) continue;
                dead[id] = true;
                changed = true;
                any = true;
                ops.clear();
                ir.value_operands(f, id, &ops, al);
                for x in ops.items { if (x < n and uses[x] != 0) uses[x] -= 1; }
            }
        }
    }
    if (!any) return false;
    for bi in order {
        const body = &f.blocks.items[bi].body;
        var keep: usize = 0;
        for id in body.items {
            if (dead[id]) continue;
            body.items[keep] = id;
            keep += 1;
        }
        body.items = body.items[0..keep];
    }
    return true;
}

// 结果没人用时能不能直接去掉
fn removable(f: *const ir.Function, id: ir.Id, checks: bool) bool {
    return switch (f.values.items[id].op) {
        .int, .float_bits, .bool_, .bytes, .static_slice, .layout, .none, .unit, .poison, .error_name, .fn_ref => true,
        .ptr, .len, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int, .freeze, .assume_zero_end, .offset => true,
        .int_to_float, .float_to_int_sat, .float_resize, .bit_cast, .bool_to_int, .error_number => true,
        .some, .has, .record, .array, .field, .variant, .tag, .success, .failure, .is_error, .error_code, .widen_error, .cmp => true,
        .resize, .enum_cast, .unwrap => |c| !c.checked or !checks,
        .project => |p| !p.checked or !checks,
        .array_item => |x| !x.checked or !checks,
        .address => |a| !a.checked or !checks,
        .payload => !checks,
        .load => |a| f.values.items[a].op == .address and !ir.volatile_address(f, a),
        .binary => |b| b.op != .div and b.op != .rem and (!b.checked or !checks),
        .unary => |u| u.op != .neg or !checks,
        else => false,
    };
}
