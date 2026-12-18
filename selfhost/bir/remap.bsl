// 换号：指令、结尾里的值和块换成新的编号（内联抄被调、compact 去掉走不到的块都用）。
// m 是值的新号（m[旧] = 新），bm 是块的新号
import std.core.mem;
import std.core.collections.{RawList};
import .ir;
import .ir.{Id, Op, Term, Edge, Case, Call};

pub fn ids(a: mem.Allocator, xs: []const Id, m: []const Id) []const Id {
    const out = mem.alloc(a, Id, xs.len);
    for x, i in xs, [0..) { out[i] = m[x]; }
    return out;
}

pub fn call(a: mem.Allocator, c0: Call, m: []const Id) Call {
    var c = c0;
    switch (c.target) {
        .direct => {},
        .indirect => |*x| x.* = m[x.*],
        .closure => |*x| x.* = m[x.*],
        .method => |*x| x.receiver = m[x.receiver],
    }
    c.args = ids(a, c.args, m);
    return c;
}

// 一条指令的操作数换号（同 ir.operands 列的那些）
pub fn op(a: mem.Allocator, op0: Op, m: []const Id) Op {
    var o = op0;
    switch (o) {
        .param, .int, .float_bits, .bool_, .bytes, .static_slice, .layout, .count, .none, .unit, .uninitialized, .poison, .error_name, .trace, .fn_ref => {},
        .ref, .load, .len, .array_len, .ptr, .ptr_cast, .const_cast, .int_from_ptr, .ptr_from_int, .closure_ctx, .freeze, .assume_zero_end,
        .int_to_float, .float_to_int_sat, .float_resize, .bit_cast, .array_vector, .bool_to_int, .error_number, .enum_name, .some, .has, .has_at,
        .array_view, .tag, .tag_at, .error_text, .widen_error, .failure, .is_error, .error_code, .payload => |*x| x.* = m[x.*],
        .slot => |*x| if (x.init) |v| {
            x.init = m[v];
        },
        .address => |*x| {
            x.base = switch (x.base) {
                .value => |v| .{ .value = m[v] },
                .slot => |v| .{ .slot = m[v] },
                .array => |v| .{ .array = m[v] },
                .optional => |v| .{ .optional = m[v] },
                .variant => |v| .{ .variant = .{ .parent = m[v.parent], .index = v.index } },
                .global => x.base,
            };
            if (x.index) |k| x.index = m[k];
        },
        .atomic => |*x| x.args = ids(a, x.args, m),
        .numeric => |*x| x.args = ids(a, x.args, m),
        .intrinsic => |*x| x.args = ids(a, x.args, m),
        .asm => |*x| x.args = ids(a, x.args, m),
        .hash => |*x| {
            x.input = m[x.input];
            if (x.other) |v| x.other = m[v];
        },
        .store => |*x| {
            x.address = m[x.address];
            x.value = m[x.value];
        },
        .offset => |*x| {
            x.base = m[x.base];
            x.count = m[x.count];
        },
        .slice => |*x| {
            x.base = m[x.base];
            x.lo = m[x.lo];
            if (x.hi) |h| x.hi = m[h];
        },
        .resize, .enum_cast, .unwrap => |*x| x.value = m[x.value],
        .record, .array => |*xs| xs.* = ids(a, xs.*, m),
        .array_item => |*x| {
            x.base = m[x.base];
            x.index = m[x.index];
        },
        .field => |*x| x.base = m[x.base],
        .variant => |*x| if (x.value) |v| {
            x.value = m[v];
        },
        .project => |*x| x.base = m[x.base],
        .success => |*x| if (x.*) |v| {
            x.* = m[v];
        },
        .assertion => |*x| x.ok = m[x.ok],
        .same_len => |*x| {
            x.first = m[x.first];
            x.other = m[x.other];
        },
        .expect => |*x| x.cond = m[x.cond],
        .binary => |*x| {
            x.lhs = m[x.lhs];
            x.rhs = m[x.rhs];
        },
        .unary => |*x| x.operand = m[x.operand],
        .iface => |*x| x.context = m[x.context],
        .closure => |*x| if (x.context) |c| {
            x.context = m[c];
        },
        .call => |*x| x.* = call(a, x.*, m),
        .cmp => |*x| {
            x.lhs = m[x.lhs];
            x.rhs = m[x.rhs];
        },
        .bind => |*x| x.value = m[x.value],
    }
    return o;
}

pub fn cases(a: mem.Allocator, cs: []const Case, bm: []const Id) []const Case {
    const out = mem.alloc(a, Case, cs.len);
    for c, i in cs, [0..) {
        out[i] = c;
        out[i].target = bm[c.target];
    }
    return out;
}

pub fn edge(a: mem.Allocator, e: Edge, m: []const Id, bm: []const Id) Edge {
    return .{ .target = bm[e.target], .args = ids(a, e.args, m), .latch = e.latch };
}

// 结尾换号（ret 照旧是 ret：内联把它换成跳到后半截的在 inline.bsl 里另做）
pub fn term(a: mem.Allocator, t: Term, m: []const Id, bm: []const Id) Term {
    return switch (t) {
        .jump => |e| .{ .jump = edge(a, e, m, bm) },
        .branch => |br| .{ .branch = .{ .cond = m[br.cond], .yes = edge(a, br.yes, m, bm), .no = edge(a, br.no, m, bm), .cover = br.cover } },
        .switch_ => |sw| .{ .switch_ = .{ .subject = m[sw.subject], .cases = cases(a, sw.cases, bm), .otherwise = bm[sw.otherwise], .otherwise_hint = sw.otherwise_hint } },
        .ret => |v| .{ .ret = m[v] },
        .panic => |v| .{ .panic = m[v] },
        .panic_error => |v| .{ .panic_error = m[v] },
        .call_exit => |c| .{ .call_exit = call(a, c, m) },
        .tail => |c| .{ .tail = call(a, c, m) },
        .open, .ret_void, .missing_case, .unreachable_, .trap => t,
    };
}

// 结尾跳到的块
pub fn successors(t: Term, out: *RawList(Id), a: mem.Allocator) void {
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

// 去掉走不到的块和不在（走得到的）块里的值，块和值按原来的先后重新编号。alias 不是 null 时用到值 x 的地方
// 换成 alias[x]（去掉的 bind 换成它绑的值）。改过跳转（thread.bsl）、拿掉过指令以后用，让校验认得
pub fn compact(f: *ir.Function, alias: ?[]const Id) void {
    const a = f.a;
    const none = ~(0 as Id);
    const nb = f.blocks.items.len;
    // 走得到的块（从入口沿结尾）
    const bm = mem.alloc(a, Id, nb);
    for *x in bm { x.* = none; }
    var stack = RawList(Id){};
    defer stack.deinit(a);
    var next = RawList(Id){};
    defer next.deinit(a);
    const seen = mem.alloc(a, bool, nb);
    for *s in seen { s.* = false; }
    seen[0] = true;
    stack.push(a, 0);
    while (stack.pop()) |b| {
        next.clear();
        successors(f.blocks.items[b].end, &next, a);
        for t in next.items {
            if (seen[t]) continue;
            seen[t] = true;
            stack.push(a, t);
        }
    }
    var kept: Id = 0;
    for s, b in seen, [0..) {
        if (!s) continue;
        bm[b] = kept;
        kept += 1;
    }
    // 留下的值：在走得到的块里的（参数、指令），按原来的编号先后
    const nv = f.values.items.len;
    const placed = mem.alloc(a, bool, nv);
    for *p in placed { p.* = false; }
    for b in [0..nb) {
        if (!seen[b]) continue;
        for x in f.blocks.items[b].params.items { placed[x] = true; }
        for x in f.blocks.items[b].body.items { placed[x] = true; }
    }
    const m = mem.alloc(a, Id, nv);
    var count: Id = 0;
    for p, x in placed, [0..) {
        m[x] = if (p) count else none;
        if (p) count += 1;
    }
    // 用到的号：先按 alias 换成真正的值，再换新号
    const use = mem.alloc(a, Id, nv);
    for *u, x in use, [0..) { u.* = if (alias) |al| m[al[x]] else m[x]; }
    var values = RawList(ir.Value){};
    values.ensure_capacity(a, count);
    for v, x in f.values.items, [0..) {
        if (!placed[x]) continue;
        var nvv = v;
        nvv.op = op(a, v.op, use);
        values.push(a, nvv);
    }
    var blocks = RawList(ir.Block){};
    blocks.ensure_capacity(a, kept);
    for blk, b in f.blocks.items, [0..) {
        if (!seen[b]) continue;
        var nbk = ir.Block{ .end = term(a, blk.end, use, bm), .scope = blk.scope, .span = blk.span };
        for x in blk.params.items { nbk.params.push(a, m[x]); }
        for x in blk.body.items { nbk.body.push(a, m[x]); }
        blocks.push(a, nbk);
    }
    f.values = values;
    f.blocks = blocks;
}
