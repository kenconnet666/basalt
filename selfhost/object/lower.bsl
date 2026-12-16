// 用已通过语义检查的直线函数验证自研对象写出与 C ABI。这里只处理形参、外部调用
// 初始化的局部量以及从局部量返回；不支持的 HIR 整体报错，不允许跳过语句或补默认值。
import std.core.mem;
import std.core.collections.{ArenaList, ArenaMap};
import std.core.text.{LineIndex};
import ..sema.hir;
import ..sema.types;
import ..platform;
import .schema;
import .abi;
import .x64;

pub const Error = error{ unsupported, invalid_object, out_of_memory };

const Context = struct {
    arena: *mem.Arena,
    defs: ArenaList(schema.Definition),
    ids: ArenaMap(*types.Type, u32),
    slots: ArenaMap(*hir.Local, u32),
    locals: ArenaList(x64.Local),
    top: u32 = 0,

    fn describe(self: *Context, ty: *types.Type) Error!schema.Type {
        if (ty.distinct_name != null) return error.unsupported;
        if (ty.data == .int) {
            const n = ty.data.int;
            return switch (n.bits) {
                8 => if (n.is_signed) .i8 else .u8,
                16 => if (n.is_signed) .i16 else .u16,
                32 => if (n.is_signed) .i32 else .u32,
                64 => if (n.is_signed) .i64 else .u64,
                else => return error.unsupported,
            };
        }
        if (self.ids.get(ty)) |i| return .{ .composite = i };
        var def: schema.Definition = undefined;
        switch (ty.data) {
            .struct_ => |st| {
                if (st.backing != null or st.byte_packed or st.gpu != 0 or st.align != 0 or st.structural()) return error.unsupported;
                const fields = try mem.alloc(self.arena.allocator(), schema.Member, st.fields.items.len);
                for (st.fields.items, 0..) |field, i| {
                    if (field.align != 0) return error.unsupported;
                    fields[i] = .{ .name = field.name, .ty = try self.describe(field.ty) };
                }
                def = .{ .structure = .{ .name = st.named.name, .fields } };
            },
            .array => |arr| {
                if (arr.len > 0xffffffff) return error.unsupported;
                def = .{ .array = .{ .element = try self.describe(arr.elem), .count = arr.len as u32 } };
            },
            else => return error.unsupported,
        }
        const id = self.defs.len() as u32;
        try self.defs.push(def);
        try self.ids.put(ty, id);
        return .{ .composite = id };
    }

    fn declare(self: *Context, local: *hir.Local) Error!void {
        if (local.align != 0 or local.hidden or local.ty.data == .array or self.slots.contains(local)) return error.unsupported;
        const ty = try self.describe(local.ty);
        try self.slots.put(local, self.locals.len() as u32);
        try self.locals.push(.{ .name = local.name, .param = local.is_param, .ty, .slot = 0 });
    }

    // 用 rbp 向下的正距离标记各槽。先量完类型，再统一分配，避免按源文件重复计算布局。
    fn allocate(self: *Context, shapes: []const schema.Layout) Error!void {
        for (self.locals.items()) |*v| {
            const size = try v.ty.layout(shapes);
            if (size.bytes > x64.max_stack - self.top) return error.unsupported;
            self.top = mem.align_forward(self.top + size.bytes, size.alignment) as u32;
            v.slot = self.top;
        }
    }

    fn index(self: *Context, x: *hir.Expr, limit: usize) Error!u32 {
        if (x.data != .local) return error.unsupported;
        const i = self.slots.get(x.data.local) orelse return error.unsupported;
        if (i >= limit) return error.unsupported;
        return i;
    }
};

// 借用 HIR 的名字和源文件路径，产物必须在所属 World 释放前写完。
pub fn lower(arena: *mem.Arena, target: platform.Target, f: *hir.Function, path: []const u8, lines: *const LineIndex) Error!x64.Function {
    if (target.arch != .x86_64 or (target.os != .windows and target.os != .linux)) return error.unsupported;
    if (!f.is_export or f.is_extern or f.has_errors or f.variadic or f.naked or f.promise != null or f.section.len != 0 or f.target_features.len != 0) return error.unsupported;
    if (f.kernel != null or f.comptime_only or f.version_of != null or f.versions.items.len != 0) return error.unsupported;
    const sig = f.ty orelse return error.unsupported;
    const stmts = (f.body orelse return error.unsupported).stmts.items;
    if (stmts.len == 0 or stmts[^1].data != .return_) return error.unsupported;
    const ret = stmts[^1].data.return_.value orelse return error.unsupported;
    if (ret.ty != sig.data.function.ret or f.params.len != sig.data.function.params.len) return error.unsupported;
    var ctx = Context{
        .arena,
        .defs = arena.list(schema.Definition),
        .ids = arena.map(*types.Type, u32),
        .slots = arena.map(*hir.Local, u32),
        .locals = arena.list(x64.Local),
    };
    for (f.params, 0..) |v, i| {
        if (!v.is_param or v.ty != sig.data.function.params[i]) return error.unsupported;
        try ctx.declare(v);
    }
    const body = stmts[0..^1];
    for (body) |s| {
        if (s.data != .var_ or s.span.unit != f.unit) return error.unsupported;
        try ctx.declare(s.data.var_.local);
    }
    const shapes = try schema.resolve(arena, ctx.defs.items());
    try ctx.allocate(shapes);
    var code = x64.Bytes.init(arena);
    var imports = arena.list([]const u8);
    var calls = arena.list(x64.Call);
    var rows = arena.list(x64.Line);
    var args = arena.list(x64.Local);
    const locals = ctx.locals.items();
    for (body, 0..) |s, k| {
        const dst = f.params.len + k;
        const init = s.data.var_.init orelse return error.unsupported;
        if (init.data != .call or init.ty != s.data.var_.local.ty) return error.unsupported;
        const call = init.data.call;
        const callee = call.callee;
        if (!callee.is_extern or callee.variadic or callee.has_errors or call.tail) return error.unsupported;
        const signature = (callee.ty orelse return error.unsupported).data.function;
        if (signature.ret != init.ty) return error.unsupported;
        const params = signature.params;
        if (params.len != call.args.len) return error.unsupported;
        args.clear();
        for (call.args, 0..) |x, i| {
            if (x.ty != params[i]) return error.unsupported;
            try args.push(locals[try ctx.index(x, dst)]);
        }
        var id: usize = 0;
        while (id < imports.len() and imports.items()[id] != callee.symbol) id += 1;
        if (id == imports.len()) try imports.push(callee.symbol);
        try rows.push(.{ .offset = code.pos(), .line = lines.line_of(s.span.begin) });
        try calls.push(try abi.invoke(&code, target.os == .windows, shapes, id as u32, args.items(), locals[dst]));
        locals[dst].start = code.pos();
    }
    const result = try ctx.index(ret, locals.len);
    try rows.push(.{ .offset = code.pos(), .line = lines.line_of(stmts[^1].span.begin) });
    const aggregate = locals[result].ty == .composite;
    if (!aggregate) try locals[result].load_rax(&code);
    return .{
        .name = f.symbol, .source = path, .line = lines.line_of(f.decl.name_span.begin),
        .body = code.data(), .locals, .imports = imports.items(), .calls = calls.items(), .lines = rows.items(),
        .result = locals[result].ty, .result_local = if (aggregate) result else null, .types = ctx.defs.items(),
    };
}

import std.core.testing;
import std.core.fmt;
import std.io;
import std.io.process;
import ..load;
import ..sema.checker;
import .coff;
import .elf;

fn exercise(a: mem.Allocator, path: []const u8, target: platform.Target, dir: ?[]const u8, reject: bool) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var p = load.Program.init(a);
    defer p.deinit();
    p.target = target;
    p.object_library = true;
    try #expect(p.load(path) and p.diags.items.len == 0);
    var tt = types.TypeTable.init(al);
    defer tt.deinit();
    var world = checker.World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .target } };
    world.setup();
    checker.check_world(&world);
    try #expect(world.errors == 0);
    const lines = try LineIndex.init(al, p.units.items[0].text);
    var count: usize = 0;
    for (world.functions.items) |f| {
        if (!f.is_export or f.unit != 0) continue;
        count += 1;
        if (reject) {
            try #expect_error(error.unsupported, lower(&arena, target, f, path, &lines));
            continue;
        }
        const fun = try lower(&arena, target, f, path, &lines);
        const win = target.os == .windows;
        const bytes = if (win) try coff.encode(al, &fun) else try elf.encode(al, &fun);
        if (dir) |dest| {
            const ext = if (win) "obj" else "o";
            try io.write_file(io.blocking(), try fmt.alloc_print(al, $"{dest}/{fun.name}.{ext}"), bytes);
        }
    }
    try #expect(count == (if (reject) 5 else 10));
}

test "目标文件写出：从检查后的聚合函数生成双平台对象" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const root = io.path.parent(io.path.parent(io.path.parent(#src().file)));
    const path = try io.path.absolute(al, try io.path.join(al, root, "tests/debug/aggregate.bsl"));
    const dir = try process.env_var(al, "BASALT_OBJECT_TEST_DIR");
    try exercise(a, path, .{ .arch = .x86_64, .os = .windows }, dir, false);
    try exercise(a, path, .{ .arch = .x86_64, .os = .linux }, dir, false);
    // 对照用的五个手写指令样例含分支、算术、嵌套作用域和取地址，不能误作直线调用。
    const other = try io.path.absolute(al, try io.path.join(al, root, "tests/debug/object.bsl"));
    try exercise(a, other, .{ .arch = .x86_64, .os = .linux }, null, true);
}
