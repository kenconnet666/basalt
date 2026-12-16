// 用已通过语义检查的直线函数验证自研对象写出与 C ABI。这里只处理形参、外部或内联调用
// 初始化的局部量以及从局部量返回；不支持的 HIR 整体报错，不允许跳过语句或补默认值。
import std.core.mem;
import std.core.collections.{ArenaList, ArenaMap};
import std.core.text.{LineIndex};
import std.diag.sym.frame.{Block};
import ..sema.hir;
import ..sema.types;
import ..platform;
import .schema;
import .abi;
import .generator;
import .x64;

pub const Error = error{ unsupported, invalid_object, out_of_memory };

const Source = struct { id: u32, lines: LineIndex };

const Context = struct {
    arena: *mem.Arena,
    defs: ArenaList(schema.Definition),
    ids: ArenaMap(*types.Type, u32),
    program: *const load.Program,
    files: ArenaList([]const u8),
    sources: ArenaMap(u32, Source),
    blocks: ArenaList(Block),
    origins: ArenaMap(*hir.Function, u32),
    inlinees: ArenaList(x64.Inlinee),
    locals: ArenaList(x64.Local),
    top: u32 = 0,

    // 以实际展开次序建立本对象的文件表，0 号永远是实体函数所在的文件。
    fn source(self: *Context, unit: u32) Error!Source {
        if (self.sources.get(unit)) |src| return src;
        if (unit >= self.program.units.items.len) return error.unsupported;
        const u = &self.program.units.items[unit];
        const src = Source{ .id = self.files.len() as u32, .lines = LineIndex.init(self.arena.allocator(), u.text) catch |err| return err };
        self.files.push(u.key) catch |err| return err;
        self.sources.put(unit, src) catch |err| return err;
        return src;
    }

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
                const fields = mem.alloc(self.arena.allocator(), schema.Member, st.fields.items.len) catch |err| return err;
                for (st.fields.items, 0..) |field, i| {
                    if (field.align != 0) return error.unsupported;
                    fields[i] = .{ .name = field.name, .ty = self.describe(field.ty) catch |err| return err };
                }
                def = .{ .structure = .{ .name = st.named.name, .fields } };
            },
            .array => |arr| {
                if (arr.len > 0xffffffff) return error.unsupported;
                def = .{ .array = .{ .element = self.describe(arr.elem) catch |err| return err, .count = arr.len as u32 } };
            },
            else => return error.unsupported,
        }
        const id = self.defs.len() as u32;
        self.defs.push(def) catch |err| return err;
        self.ids.put(ty, id) catch |err| return err;
        return .{ .composite = id };
    }

    fn declare(self: *Context, instance: *Instance, local: *hir.Local) Error!void {
        if (local.align != 0 or local.hidden or local.ty.data == .array or instance.slots.contains(local)) return error.unsupported;
        const ty = self.describe(local.ty) catch |err| return err;
        instance.slots.put(local, self.locals.len() as u32) catch |err| return err;
        self.locals.push(.{ .name = local.name, .param = local.is_param, .ty, .slot = 0, .scope = instance.scope }) catch |err| return err;
    }

    // 用 rbp 向下的正距离标记各槽。先量完类型，再统一分配，避免按源文件重复计算布局。
    fn allocate(self: *Context, shapes: []const schema.Layout) Error!void {
        for (self.locals.items()) |*v| {
            const size = v.ty.layout(shapes) catch |err| return err;
            if (size.bytes > x64.max_stack - self.top) return error.unsupported;
            self.top = mem.align_forward(self.top + size.bytes, size.alignment) as u32;
            v.slot = self.top;
        }
    }

    // 一个定义只写一次。形参和局部变量随调用点分配，不复用上一次展开的 HIR 指针映射。
    fn origin(self: *Context, f: *hir.Function) Error!u32 {
        if (self.origins.get(f)) |id| return id;
        const sig = (f.ty orelse return error.unsupported).data.function;
        const params = mem.alloc(self.arena.allocator(), schema.Type, sig.params.len) catch |err| return err;
        for (sig.params, 0..) |ty, i| params[i] = self.describe(ty) catch |err| return err;
        const id = self.inlinees.len() as u32;
        const src = self.source(f.unit) catch |err| return err;
        self.inlinees.push(.{ .name = f.symbol, .file = src.id, .line = src.lines.line_of(f.decl.name_span.begin), .params, .result = self.describe(sig.ret) catch |err| return err }) catch |err| return err;
        self.origins.put(f, id) catch |err| return err;
        return id;
    }

    fn prepare(self: *Context, f: *hir.Function, scope: u32, depth: usize) Error!*Instance {
        if (depth > 64 or f.is_extern or f.has_errors or f.variadic or f.naked or f.promise != null or f.section.len != 0 or f.target_features.len != 0) return error.unsupported;
        if (f.kernel != null or f.comptime_only or f.version_of != null or f.versions.items.len != 0) return error.unsupported;
        const sig = (f.ty orelse return error.unsupported).data.function;
        const stmts = (f.body orelse return error.unsupported).stmts.items;
        if (stmts.len == 0 or stmts[^1].data != .return_ or stmts[^1].span.unit != f.unit) return error.unsupported;
        const ret = stmts[^1].data.return_.value orelse return error.unsupported;
        if (ret.ty != sig.ret or f.params.len != sig.params.len) return error.unsupported;
        const body = stmts[0..^1];
        if (self.locals.len() + f.params.len + body.len > 65535) return error.unsupported;
        const a = self.arena.allocator();
        const src = self.source(f.unit) catch |err| return err;
        const instance = mem.create(a, Instance) catch |err| return err;
        instance.* = .{
            .scope, .base = self.locals.len(), .params = f.params.len, .slots = self.arena.map(*hir.Local, u32),
            .calls = mem.alloc(a, CallSite, body.len) catch |err| return err, .result = 0, .return_line = src.lines.line_of(stmts[^1].span.begin),
        };
        for (f.params, 0..) |v, i| {
            if (!v.is_param or v.ty != sig.params[i]) return error.unsupported;
            self.declare(instance, v) catch |err| return err;
        }
        for (body, 0..) |s, i| {
            if (s.data != .var_ or s.span.unit != f.unit) return error.unsupported;
            const init = s.data.var_.init orelse return error.unsupported;
            if (init.data != .call or init.ty != s.data.var_.local.ty) return error.unsupported;
            const call = init.data.call;
            const callee = call.callee;
            if (callee.variadic or callee.has_errors or call.tail) return error.unsupported;
            if (!callee.is_extern and !callee.inline_always) return error.unsupported;
            const signature = (callee.ty orelse return error.unsupported).data.function;
            if (signature.ret != init.ty or signature.params.len != call.args.len) return error.unsupported;
            const args = mem.alloc(a, u32, call.args.len) catch |err| return err;
            for (call.args, 0..) |arg, j| {
                if (arg.ty != signature.params[j]) return error.unsupported;
                args[j] = instance.index(arg) catch |err| return err;
            }
            instance.calls[i] = .{ .callee, .line = src.lines.line_of(s.span.begin), .args };
            self.declare(instance, s.data.var_.local) catch |err| return err;
        }
        instance.result = instance.index(ret) catch |err| return err;
        // 按先序编号，先收齐本层的所有变量再下降。重复调用同一函数也分配独立的块。
        for (instance.calls) |*call| {
            if (call.callee.is_extern) continue;
            const id = self.origin(call.callee) catch |err| return err;
            self.blocks.push(.{ .parent = scope, .begin = 0, .end = 0, .site = .{ .origin = id, .call_line = call.line } }) catch |err| return err;
            call.child = self.prepare(call.callee, self.blocks.len() as u32, depth + 1) catch |err| return err;
        }
        return instance;
    }
};

const CallSite = struct { callee: *hir.Function, args: []const u32, line: u32, child: ?*Instance = null };

const Instance = struct {
    scope: u32,
    base: usize,
    params: usize,
    slots: ArenaMap(*hir.Local, u32),
    calls: []CallSite,
    result: u32,
    return_line: u32,

    fn index(self: *Instance, x: *hir.Expr) Error!u32 {
        if (x.data != .local) return error.unsupported;
        return self.slots.get(x.data.local) orelse return error.unsupported;
    }
};

const Generator = struct {
    windows: bool,
    shapes: []const schema.Layout,
    locals: []x64.Local,
    blocks: []Block,
    code: x64.Bytes,
    imports: ArenaList([]const u8),
    calls: ArenaList(x64.Call),
    rows: ArenaList(x64.Line),
    args: ArenaList(x64.Local),

    fn row(self: *Generator, line: u32) Error!void {
        const offset = self.code.pos();
        if (offset >= 65535) return error.unsupported;
        // 无参内联展开在调用行上没有传参指令，实际执行行采用最内层的位置。
        if (self.rows.len() != 0 and self.rows.items()[^1].offset == offset) {
            const rows = self.rows.items();
            rows[^1].line = line;
        } else self.rows.push(.{ .offset, .line }) catch |err| return err;
    }

    fn emit(self: *Generator, instance: *Instance) Error!void {
        for (instance.calls, 0..) |call, i| {
            self.row(call.line) catch |err| return err;
            const dst = &self.locals[instance.base + instance.params + i];
            if (call.child) |child| {
                for (call.args, 0..) |arg, j| (abi.move_local(&self.code, self.shapes, self.locals[child.base + j], self.locals[arg]) catch |err| return err);
                const block = &self.blocks[child.scope - 1];
                block.begin = self.code.pos();
                for (self.locals[child.base .. child.base + child.params]) |*param| param.start = self.code.pos();
                self.emit(child) catch |err| return err;
                abi.move_local(&self.code, self.shapes, dst.*, self.locals[child.result]) catch |err| return err;
                block.end = self.code.pos();
            } else {
                self.args.clear();
                for (call.args) |arg| (self.args.push(self.locals[arg]) catch |err| return err);
                var id: usize = 0;
                while (id < self.imports.len() and self.imports.items()[id] != call.callee.symbol) id += 1;
                if (id == self.imports.len()) (self.imports.push(call.callee.symbol) catch |err| return err);
                self.calls.push(abi.invoke(&self.code, self.windows, self.shapes, id as u32, self.args.items(), dst.*) catch |err| return err) catch |err| return err;
            }
            dst.start = self.code.pos();
        }
        self.row(instance.return_line) catch |err| return err;
    }
};

// 借用 HIR 的名字和源文件路径，产物必须在所属 World 释放前写完。
pub fn lower(arena: *mem.Arena, target: platform.Target, f: *hir.Function, program: *const load.Program) Error!x64.Function {
    if (target.arch != .x86_64 or (target.os != .windows and target.os != .linux) or !f.is_export) return error.unsupported;
    var ctx = Context{
        .arena, .program, .files = arena.list([]const u8), .sources = arena.map(u32, Source),
        .defs = arena.list(schema.Definition), .ids = arena.map(*types.Type, u32),
        .blocks = arena.list(Block), .origins = arena.map(*hir.Function, u32), .inlinees = arena.list(x64.Inlinee),
        .locals = arena.list(x64.Local),
    };
    const src = ctx.source(f.unit) catch |err| return err;
    const root = ctx.prepare(f, 0, 0) catch |err| return err;
    const shapes = schema.resolve(arena, ctx.defs.items()) catch |err| return err;
    ctx.allocate(shapes) catch |err| return err;
    var gen = Generator{
        .windows = target.os == .windows, .shapes, .locals = ctx.locals.items(), .blocks = ctx.blocks.items(),
        .code = x64.Bytes.init(arena), .imports = arena.list([]const u8), .calls = arena.list(x64.Call),
        .rows = arena.list(x64.Line), .args = arena.list(x64.Local),
    };
    gen.emit(root) catch |err| return err;
    const result = gen.locals[root.result];
    if (result.ty != .composite) (result.load_rax(&gen.code) catch |err| return err);
    return .{
        .name = f.symbol, .source = ctx.files.items()[0], .other_sources = ctx.files.items()[1..], .line = src.lines.line_of(f.decl.name_span.begin),
        .body = gen.code.data(), .locals = gen.locals, .imports = gen.imports.items(), .calls = gen.calls.items(), .lines = gen.rows.items(),
        .result = result.ty, .result_local = if (result.ty == .composite) root.result else null,
        .types = ctx.defs.items(), .blocks = gen.blocks, .inlinees = ctx.inlinees.items(),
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

const Sample = enum { calls, reject_calls, generator, reject_generators };

fn exercise(a: mem.Allocator, path: []const u8, target: platform.Target, dir: ?[]const u8, sample: Sample) anyerror!void {
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    var p = load.Program.init(a);
    p.target = target;
    p.object_library = true;
    #expect(p.load(path) and p.diags.items.len == 0) catch |err| { p.deinit(); arena.deinit(); return err; };
    var tt = types.TypeTable.init(al);
    const failed_with: ?anyerror = finish: {
        var world = checker.World{ .a = al, .prog = &p, .types = &tt, .opts = .{ .target } };
        world.setup();
        checker.check_world(&world);
        #expect(world.errors == 0) catch |err| break :finish err;
        const lines = LineIndex.init(al, p.units.items[0].text) catch |err| break :finish err;
        var count: usize = 0;
        for (world.functions.items) |f| {
            if (f.unit != 0) continue;
            const is_generator = sample == .generator or sample == .reject_generators;
            if (is_generator) {
                if (f.yields == null and f.promise == null) continue;
            } else if (!f.is_export) continue;
            count += 1;
            const lowered = if (is_generator) generator.lower(&arena, f, path, &lines) else lower(&arena, target, f, &p);
            if (sample == .reject_calls or sample == .reject_generators) {
                #expect_error(error.unsupported, lowered) catch |err| break :finish err;
                continue;
            }
            const fun = lowered catch |err| break :finish err;
            const win = target.os == .windows;
            const bytes = if (win) (coff.encode(al, &fun) catch |err| break :finish err) else elf.encode(al, &fun) catch |err| break :finish err;
            if (dir) |dest| {
                const ext = if (win) "obj" else "o";
                io.write_file(io.blocking(), fmt.alloc_print(al, $"{dest}/{fun.name}.{ext}") catch |err| break :finish err, bytes) catch |err| break :finish err;
            }
        }
        const expected: usize = switch (sample) { .calls => 12, .reject_calls => 5, .generator => 1, .reject_generators => 5 };
        #expect(count == expected) catch |err| break :finish err;
        break :finish null;
    };
    tt.deinit();
    p.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "目标文件写出：从检查后的聚合函数生成双平台对象" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    const failed_with: ?anyerror = finish: {
        const al = arena.allocator();
        const root = io.path.parent(io.path.parent(io.path.parent(#src().file)));
        const path = io.path.absolute(al, io.path.join(al, root, "tests/debug/aggregate.bsl") catch |err| break :finish err) catch |err| break :finish err;
        const dir = process.env_var(al, "BASALT_OBJECT_TEST_DIR") catch |err| break :finish err;
        exercise(a, path, .{ .arch = .x86_64, .os = .windows }, dir, .calls) catch |err| break :finish err;
        exercise(a, path, .{ .arch = .x86_64, .os = .linux }, dir, .calls) catch |err| break :finish err;
        // 对照用的五个手写指令样例含分支、算术、嵌套作用域和取地址，不能误作直线调用。
        const other = io.path.absolute(al, io.path.join(al, root, "tests/debug/object.bsl") catch |err| break :finish err) catch |err| break :finish err;
        exercise(a, other, .{ .arch = .x86_64, .os = .linux }, null, .reject_calls) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "目标文件写出：从检查后的生成器写出恢复函数和状态标记" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    const failed_with: ?anyerror = finish: {
        const al = arena.allocator();
        const root = io.path.parent(io.path.parent(io.path.parent(#src().file)));
        const path = io.path.absolute(al, io.path.join(al, root, "tests/debug/sequence.bsl") catch |err| break :finish err) catch |err| break :finish err;
        const dir = process.env_var(al, "BASALT_OBJECT_TEST_DIR") catch |err| break :finish err;
        exercise(a, path, .{ .arch = .x86_64, .os = .windows }, dir, .generator) catch |err| break :finish err;
        exercise(a, path, .{ .arch = .x86_64, .os = .linux }, dir, .generator) catch |err| break :finish err;
        // 任务、非 u64 形参和需要调用普通函数的生成器都不在这个后端的支持范围内。
        const other = io.path.absolute(al, io.path.join(al, root, "tests/debug/coroutine.bsl") catch |err| break :finish err) catch |err| break :finish err;
        exercise(a, other, .{ .arch = .x86_64, .os = .linux }, null, .reject_generators) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}
