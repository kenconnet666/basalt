//*
检查完的程序 → 目标文件：几个线程各领模块、每个模块一个 LLVM 模块；LLVM 的诊断和优化备注；GPU 的模块链成一个产物。
*//

import .live;
import std.core.c;
import std.core.mem;
import std.core.text.{LineIndex};
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList, Set};
import std.thread.sync;
import basalt.platform.target as platform;
import basalt.front.checker.{World};
import basalt.llvm.emit;
import basalt.llvm.llvm;
import basalt.llvm.spirv;
import basalt.llvm.target;
import basalt.platform.toolchain;
import std.thread;
import basalt.front.hir;
import basalt.front.load;

// 一条优化备注：位置是调试信息里的 .bsl，行列从 1 数（列按码点）
pub const Remark = struct {
    kind: u8, // 0 做了、1 没做、2 分析
    pass: []const u8, // inline、loop-vectorize、slp-vectorizer、loop-unroll
    file: []const u8,
    line: u32,
    col: u32,
    message: []const u8,

    /// 翻成写代码的人用得上的一句：循环做成了几个一算，或者差一点——原因是他改得动的那几种。别的（内联、循环里有调用、
    /// 不知道转几圈）看了也没事可做，是 null；要看全的用命令行的 --remarks
    pub fn plain(self: *const Remark, a: mem.Allocator) ?[]const u8 {
        if (self.pass != "loop-vectorize") return null;
        if (self.kind == 0) {
            const width = self.message.after("vectorization width: ").before(",");
            return if (width.len == 0) null else fmt.alloc_print(a, $"vectorized: {width} at a time");
        }
        for x in [_][2][]const u8{
            .{
                "safe to reorder floating-point",
                "not vectorized: floats added in another order can differ in the last digits; "
                    ++ "if that's fine here, put '@float_mode(.fast)' on the function"
            },
            .{
                "unsafe dependent memory operations",
                "not vectorized: what one round writes here, a later one reads"
            },
            .{
                "cannot identify array bounds",
                "not vectorized: the place comes from the data (xs[at[i]]), so two rounds may touch the same one"
            }
        } { if (self.message.contains(x[0])) return x[1]; }
        return null;
    }
};

// 收备注（几个生成线程同时报）：keep 不空时只留这些文件的（file_key），only 不空时只留这个 pass 的
pub const RemarkList = struct {
    a: mem.Allocator,
    lock: sync.Mutex = .{},
    keep: Set([]const u8) = .{},
    only: []const u8 = "",
    list: RawList(Remark) = .{},
};

// 一个模块的 LLVM 诊断（emit_module 装到它的 context 上）：错数下来，备注转给 remarks
const LlvmDiag = struct { path: []const u8, remarks: ?*RemarkList, errors: u32 = 0 };

fn on_llvm_error(user: ?*anyopaque, severity: i32, message: [*:0]const u8) void {
    const d = user.! as *LlvmDiag;
    if (severity == 0) d.errors += 1;
    io.eprintln($"{if (severity == 0) "error" else "warning"}: {d.path}: {c.span(message)}");
}

fn on_remark(
    user: ?*anyopaque, kind: i32, pass: [*:0]const u8, file: [*:0]const u8, line: u32, col: u32, message: [*:0]const u8
) void {
    const r = (user.! as *LlvmDiag).remarks.!;
    const p: []const u8 = c.span(pass);
    if (r.only.len != 0 and p != r.only) return;
    var g = r.lock.lock();
    defer g.deinit();
    const f: []const u8 = c.span(file);
    if (r.keep.len() != 0) {
        var tmp = mem.Arena.init(r.a);
        defer tmp.deinit();
        if (!r.keep.contains(io.path.absolute(tmp.allocator(), f).!)) return;
    }
    r.list.push(r.a, .{
        .kind = kind as u8,
        .pass = mem.dupe(r.a, u8, p),
        .file = mem.dupe(r.a, u8, f),
        .line,
        .col,
        .message = mem.dupe(r.a, u8, c.span(message))
    });
}

fn remark_less(x: *const Remark, y: *const Remark) bool {
    if (x.file != y.file) return mem.less(x.file, y.file);
    if (x.line != y.line) return x.line < y.line;
    if (x.col != y.col) return x.col < y.col;
    if (x.pass != y.pass) return mem.less(x.pass, y.pass);
    return mem.less(x.message, y.message);
}

// 排好序、去掉一样的（泛型实例、贴进来的 fn 同一处报几次），拷进 a
pub fn sorted_remarks(a: mem.Allocator, list: []Remark) []Remark {
    list.sort_by(remark_less);
    var out = List(Remark).init(a);
    for r, i in list, [0..) {
        if (i != 0 and !remark_less(&list[i - 1], &r)) continue;
        out.push(.{
            .kind = r.kind,
            .pass = mem.dupe(a, u8, r.pass),
            .file = mem.dupe(a, u8, r.file),
            .line = r.line,
            .col = r.col,
            .message = mem.dupe(a, u8, r.message)
        });
    }
    return out.to_owned_slice();
}

// 几个模块同时生成（build.md 第 4.3 节）：工作线程各有自己的 LLVMContext（每个模块一个）、TargetMachine 和 arena，
// 从一个原子的下标里领模块，大的先领（最长任务先做：大模块最后才开始的话，别的线程早闲了还得等它）；检查完的 World 只读。
// 结果按模块的顺序排（链接的顺序和串行时一样，和领的先后无关）
pub const Work = struct {
    a: mem.Allocator,
    l: ?*const emit.Llvm = null, // llvm-c 和中间层（有模块要 LLVM 生成时才载，Builder.load_llvm）
    w: *World,
    opts: Options,
    cpu: platform.Cpu, // --cpu= 的档（resolve_cpu 定好的）
    thin: bool, // 出 ThinLTO 的 bitcode（release 档、不插桩）
    fuzz_target: ?*hir.Function, // basalt fuzz 的模糊测试块
    cov: *const Coverage, // --coverage
    pgo: Pgo = .{},
    obj_dir: []const u8,
    own_dir: []const u8, // 这个程序自己的
    cache: Cache,
    remarks: ?*RemarkList = null, // 收优化备注：不用缓存，优化时装上收备注的处理
    remarks_only: bool = false, // 只为收备注优化一遍（S032 的查、语言服务）：不出目标文件
    tr: Trace = .{}, // --time-trace
    next: u32 = 0,
    order: []const u32 = &.{}, // 领模块的先后：要生成的函数体大的在前
    failed: bool = false,
    results: []?[]const u8 = &.{}, // 每个模块的目标文件（从 a 分配）
    made: []const ?[]const u8 = &.{}, // 这些模块上次的还能用，不用再生成（live.bsl；空的：都生成）
};

pub fn compile_all(work: *Work, objs: *RawList([]const u8), al: mem.Allocator, b: *Builder) bool {
    const a = work.a;
    const n = work.w.prog.units.items.len;
    const results = mem.alloc(al, ?[]const u8, n);
    for *r, i in results, [0..) {
        r.* = if (i < work.made.len and work.made[i] != null) mem.dupe(a, u8, work.made[i].!) else null;
    }
    if (work.remarks_only) skip_others(work, al, results);
    work.results = results;
    const verifying = live.verifying(b);
    if (verifying) for *r in results { if (r.*) |x| mem.free(a, x); r.* = null; };
    const want = if (work.opts.dump_ir) 1
        else if (work.opts.jobs != 0) work.opts.jobs as usize
        else #min(thread.cpu_count(), 16); // dump：按模块的先后打
    const count = #max(1, #min(want, n));
    work.order = take_order(al, work.w, results, count > 1);
    if (work.order.len != 0 and !#atomic_load(&work.failed, .acquire)) {
        work.l = b.load_llvm();
        if (work.l == null) return false;
        work.w.types.frozen = true; // 生成的线程只读它
        defer work.w.types.frozen = false;
        in_parallel(work, #min(count, work.order.len), work_loop);
    }
    defer {
        for r in results {
            if (r) |x| mem.free(a, x);
        }
    }
    if (verifying) live.verify(b, results);
    if (b.live) live.remember(b, results); // 有失败的也记：成了的下次不用再来
    if (#atomic_load(&work.failed, .acquire)) return false;
    for r in results {
        if (r.!.len != 0) objs.push(al, mem.dupe(al, u8, r.!)); // 空的：钩子不要这个模块（热重载的补丁里没有改了的函数）
    }
    return true;
}

// 只收备注时：一个用户自己的函数都不放的模块（标准库、下载的包的）不用优化，它们的备注本来就不留。
// 2027-01-01 量的：十个小函数的文件，语言服务收一次从 10.7 s 到 1.5 s（原来九成花在标准库和出目标文件上）
fn skip_others(work: *const Work, al: mem.Allocator, results: []?[]const u8) void {
    const p = work.w.prog;
    const own = mem.alloc(al, bool, results.len);
    for *x, u in own, p.units.items { x.* = !p.packages.items[u.package].external and !u.is_c; }
    const wanted = mem.dupe(al, bool, own);
    for f in work.w.functions.items { if (own[f.unit]) wanted[hir.emit_unit(f)] = true; }
    for *r, on in results, wanted { if (!on and r.* == null) r.* = ""; }
}

// 领模块的先后：一个线程时照模块的顺序；几个线程时按要生成的函数体（源码的长度，泛型实例各算一份）从大到小，一样大的照模块的顺序
const Ranked = struct { weight: u64, unit: u32 };

fn take_order(al: mem.Allocator, w: *const World, have: []const ?[]const u8, by_size: bool) []u32 {
    var todo: RawList(u32) = .{};
    defer todo.deinit(al);
    for r, i in have, [0..) { if (r == null) todo.push(al, i as u32); }
    const order = todo.to_owned_slice(al);
    if (!by_size) return order;
    const n = have.len;
    const ranked = mem.alloc(al, Ranked, n);
    for *r, i in ranked, [0..) { r.* = .{ .weight = 0, .unit = i as u32 }; }
    for f in w.functions.items {
        const body = f.decl.body ?? continue;
        const u = hir.emit_unit(f);
        if (u < n) ranked[u].weight += body.span.end - body.span.begin;
    }
    ranked.sort_by(|x, y| => x.weight > y.weight or (x.weight == y.weight and x.unit < y.unit));
    var at: usize = 0;
    for r in ranked {
        if (have[r.unit as usize] != null) continue;
        order[at] = r.unit;
        at += 1;
    }
    return order;
}

// 起 count - 1 个线程和这个线程一起跑 loop（起不了就少几个）
fn in_parallel(work: *Work, count: usize, loop: *fn (*Work) void) void {
    var threads = List(thread.Thread(void)).init(work.a);
    defer threads.deinit();
    for _ in [1..count) {
        const t = thread.spawn(work.a, .{ .name = "codegen" }, loop, .{work}) catch break;
        threads.push(t);
    }
    loop(work);
    for *t in threads.items { t.join(); }
}

fn work_loop(work: *Work) void {
    const own = if (work.tr.ext) |x| x.time_trace_begin(500, "basalt") == 1 else false; // 新起的线程各记各的，结束时交给主线程的
    const api = &work.l.!.api;
    var machines: [2]?*llvm.TargetMachine = .{ null, null }; // 选指令按 O0 的、按 O2 的：用到才建
    while (true) {
        if (work.opts.cancel) |stop| {
            if (#atomic_load(stop, .acquire)) #atomic_store(&work.failed, true, .release);
        }
        const i = #atomic_rmw(&work.next, .add, 1, .relaxed);
        if (i >= work.order.len or #atomic_load(&work.failed, .acquire)) break;
        const k = work.order[i];
        var arena = mem.Arena.init(work.a);
        const al = arena.allocator();
        const obj = fmt.alloc_print(al, $"{work.obj_dir}/{work.w.prog.units.items[k].prefix}.o");
        work.tr.begin(al, "module", work.w.prog.units.items[k].prefix);
        const fast = optimizes(work, k);
        const tm = &machines[if (fast) 1 else 0];
        if (tm.* == null) tm.* = target.machine(api, work.opts.target, work.cpu.name.ptr, fast) catch null;
        const made = if (tm.*) |x| compile_module(work, al, x, k, obj, fast) else null;
        if (made) |got| {
            work.results[k] = mem.dupe(work.a, u8, got);
        } else {
            #atomic_store(&work.failed, true, .release);
        }
        work.tr.end();
        arena.deinit();
    }
    for x in machines { if (x) |tm| api.dispose_target_machine(tm); }
    if (own) work.tr.ext.!.time_trace_thread_end();
}

// 按 O2 编：发布档；开发档里的标准库和点了名的包（load.optimizes）。
// run --hot 的照旧 O0：函数一个个换，内联进别处的换不掉
fn optimizes(work: *const Work, unit: u32) bool {
    const p = work.w.prog;
    return work.opts.release
        or (!work.opts.hot and !work.opts.target.is_gpu() and load.optimizes(p, p.units.items[unit].package));
}

// 一个模块：生成、校验，缓存里有就用缓存的目标文件，没有再优化、出目标文件、放进缓存（各自的 LLVMContext）；给出要链的目标文件。
// obj：--emit-llvm 时 IR 写在它旁边（这时不用缓存：要的是优化完的 IR）
fn compile_module(
    work: *const Work, al: mem.Allocator, tm: *llvm.TargetMachine, unit: u32, obj: []const u8, fast: bool
) ?[]const u8 {
    const a = work.a;
    const api = &work.l.!.api;
    const w = work.w;
    const opts = work.opts;
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    const path = w.prog.units.items[unit].path;
    const name_z = c.dupe_z(a, path);
    defer c.free_z(a, name_z);
    const m = api.module_create_with_name_in_context(name_z.ptr, ctx);
    defer api.dispose_module(m);
    target.prepare(api, m, tm);
    const td = api.create_target_data_layout(tm);
    defer api.dispose_target_data(td);
    const gpu = opts.target.is_gpu(); // GPU：不做运行时检查（没地方报）、先不出调试信息
    var e = emit.Emitter.init(api, a, w, m, td, .{
        .checks = (!opts.release or opts.checks) and !gpu,
        .optimized = fast,
        .err_trace = !gpu,
        .debug_info = !gpu,
        .sanitize = opts.sanitize,
        .fuzz_target = work.fuzz_target,
        .coverage = work.cov.units,
        .hot = opts.hot,
        .library = opts.library,
        .benches = opts.benches,
        .platform = opts.target,
        .cpu = work.cpu
    });
    defer e.deinit();
    work.tr.begin(al, "emit IR", "");
    e.emit_unit(unit);
    work.tr.end();
    if (e.off_target.items.len != 0 or e.unsupported.items.len != 0) {
        for u in e.off_target.items { io.eprintln($"error[S033]: {path}: {u} (the target is {opts.target.name()})"); }
        for u in e.unsupported.items {
            io.eprintln($"error: {path}: the self-hosted backend can't generate this yet: {u}");
        }
        return null;
    }
    // --coverage：插了计数的函数写成覆盖映射、计数降成计数器（中间层）
    if (opts.coverage)
        work.l.!.ext.coverage(
            m, e.cov_fns.items.ptr, e.cov_fns.items.len, work.cov.files.ptr, work.cov.files.len, work.cov.profraw
        );
    // PGO：插计数、按数据标权重都在优化以前、同一份没优化的 IR 上（函数的 CFG 校验和两次对得上）；缓存的键在这以后算
    if (opts.pgo_gen) work.l.!.ext.pgo_generate(m, work.pgo.raw);
    if (c.span(work.pgo.data).len != 0) work.l.!.ext.pgo_use(m, work.pgo.data);
    // 钩子要的是每次优化完的模块（热重载）：不用缓存，目标文件写在这个程序自己的文件夹里
    const fresh = opts.on_module != null or work.remarks != null or opts.o2_again or opts.dump_ir; // 要的是这次优化的过程：不用缓存
    const cached = if (fresh) fmt.alloc_print(al, $"{work.own_dir}/{w.prog.units.items[unit].prefix}.o")
        else fmt.alloc_print(
            al,
            $"{work.cache.dir}/{cache_key(al, api, m, if (fast == opts.release) work.cache.salt else fmt.alloc_print(al, $"{work.cache.salt}O2"))}.o"
        );
    if (!opts.emit_llvm and !fresh) {
        if (seen_ok(cached)) return cached;
        if (cache_entry_ok(cached)) {
            io.blocking().touch(cached) catch {}; // 用到了：清理时按最近用到的算
            return cached;
        }
    }
    const shared = !opts.emit_llvm and !fresh; // 别的构建也可能正要这一份：只编一遍
    if (shared) {
        while (!begin_making(cached)) { if (cache_entry_ok(cached)) return cached; }
    }
    defer if (shared) end_making(cached);
    if (shared and cache_entry_ok(cached)) return cached; // 上一次看缓存以后、轮到这里以前别人编好了
    // 校验 IR 放在查缓存后面：键按 IR 的内容算，命中的就是以前校验过、编过的那份（2026-12-13 量过：selfhost 热的构建里校验占 0.5 s）
    var why: ?[*:0]u8 = null;
    const bad = api.verify_module(m, .return_status, &why) != 0;
    if (why) |x| {
        if (bad) io.eprintln($"error: {path}: invalid IR (a compiler bug): {c.span(x)}");
        api.dispose_message(x);
    }
    if (bad) {
        if (opts.emit_llvm) write_ll(a, api, m, obj); // 校验不过的也写出来（没优化的），查后端的问题正要它
        return null;
    }
    const instrument = if (work.fuzz_target != null) work.l.!.ext.fuzzer_coverage else null;
    if (gpu) { // GPU：优化、出码在最后链成一个模块以后（gpu_link）；这里存没优化的 bitcode
        const bc = target.take_buffer(api, a, api.write_bitcode_to_memory_buffer(m)) catch {
            io.eprintln($"error: {path}: writing bitcode failed");
            return null;
        };
        defer mem.free(a, bc);
        if (keep_in_cache(al, cached, bc)) return cached;
        io.eprintln($"error: can't write {cached}");
        return null;
    }
    // LLVM 报的错（后端、内联汇编）当这个模块的错：经 io 打出来（常驻进程转给客户端），这个模块不出目标文件
    var diag = LlvmDiag{ .path, .remarks = work.remarks };
    work.l.!.ext.diagnostics(m, if (work.remarks != null) on_remark else null, on_llvm_error, &diag);
    defer work.l.!.ext.diagnostics(m, null, null, null); // 不再引用 diag
    // 不进 ThinLTO 的模块（load.Unit.native）出本机的目标文件
    const thin = work.thin and !w.prog.units.items[unit].native;
    const optimized = target.optimize(api, m, tm, .{
        .release = fast,
        .merge = opts.release,
        .thin_lto = thin,
        .sanitize = opts.sanitize,
        .instrument
    });
    optimized catch {
        io.eprintln($"error: {path}: the optimizer failed");
        return null;
    };
    if (diag.errors != 0) return null;
    if (work.remarks_only) return "";
    if (opts.dump_ir) {
        const text = api.print_module_to_string(m) ?? return "";
        if (w.prog.units.items.len > 1) io.println($"; ---- module {w.prog.units.items[unit].prefix}");
        io.print(c.span(text));
        api.dispose_message(text);
        return "";
    }
    if (opts.o2_again and opts.release) {
        const shrunk = target.o2_again(api, al, m, tm);
        if (shrunk.len != 0) {
            io.eprintln($"error: o2-again: a second -O2 still shrinks {w.prog.units.items[unit].prefix}:\n{shrunk}");
            return null;
        }
    }
    if (opts.hot) target.expose_hot(api, m);
    if (opts.on_module) |h| {
        if (!h.f(h.ctx, unit, work.l.!, m)) return ""; // 这个模块不出目标文件
    }
    if (!thin and (opts.target.os == .linux or opts.target.os == .android)) {
        target.elf_init_arrays(api, m) catch {
            io.eprintln($"error: {path}: emitting ELF initialization arrays failed");
            return null;
        };
    }
    if (!thin and work.thin and opts.target.os != .macos) target.split_sections(api, m); // 链接时丢掉没人引用的；Mach-O 本来就按符号切
    if (opts.emit_llvm) write_ll(a, api, m, obj);
    // ThinLTO：“目标文件”是带摘要的 bitcode，后端在链接时（lld）
    work.tr.begin(al, "emit object", "");
    const bytes = (if (thin) target.take_buffer(api, a, work.l.!.ext.thin_bitcode(m))
        else target.emit_object(api, a, m, tm)) catch {
        io.eprintln($"error: {path}: emitting the object file failed");
        work.tr.end();
        return null;
    };
    defer work.tr.end();
    defer mem.free(a, bytes);
    if (diag.errors != 0) return null;
    if (fresh) { // 这次的目标文件：换成新的
        io.write_atomic(io.blocking(), al, cached, bytes) catch {
            io.eprintln($"error: can't write {cached}");
            return null;
        };
        return cached;
    }
    if (keep_in_cache(al, cached, bytes)) return cached;
    io.eprintln($"error: can't write {cached}");
    return null;
}

// GPU（syntax.md 第 19.2 节）：各模块的 bitcode 在进程里链成一个模块（SPIR-V 没有链接器的说法）；入口（带 hlsl.shader 的）以外的函数、
// 全局变量改成内部的，函数标 alwaysinline（去掉 noinline / optnone）；跑 O2——Vulkan 的逻辑寻址要句柄、指针都是 SSA，
// 内联、SROA 以后 SPIR-V 的后端才收得下（存储缓冲的句柄当参数传给别的函数时后端会崩，2026-12-14 试过）；出 .spv
pub fn gpu_link(
    a: mem.Allocator, al: mem.Allocator, lib: *emit.Llvm, opts: Options, objs: []const []const u8, spv: []const u8
) bool {
    const api = &lib.api;
    const ctx = api.context_create();
    defer api.context_dispose(ctx);
    var dest: ?*llvm.Module = null;
    defer {
        if (dest) |m| api.dispose_module(m);
    }
    for o in objs {
        const bytes = io.read_file(io.blocking(), al, o) catch {
            io.eprintln($"error: can't read {o}");
            return false;
        };
        const buf = api.create_memory_buffer_with_memory_range_copy(bytes.ptr, bytes.len, "module");
        var m: ?*llvm.Module = null;
        if (api.parse_bitcode_in_context2(ctx, buf, &m) != 0 or m == null) {
            io.eprintln($"error: {o}: can't read the bitcode (a compiler bug)");
            api.dispose_memory_buffer(buf);
            return false;
        }
        if (dest == null) {
            dest = m;
        } else if (api.link_modules2(dest, m) != 0) { // 链完 m 就没了
            io.eprintln($"error: linking the GPU modules failed (a compiler bug)");
            api.dispose_memory_buffer(buf);
            return false;
        }
        api.dispose_memory_buffer(buf);
    }
    const m = dest ?? return false;
    const inline_kind = api.get_enum_attribute_kind_for_name("alwaysinline", 12);
    const noinline_kind = api.get_enum_attribute_kind_for_name("noinline", 8);
    const optnone_kind = api.get_enum_attribute_kind_for_name("optnone", 7);
    const fn_index: u32 = 0xFFFF_FFFF; // LLVMAttributeFunctionIndex
    var f = api.get_first_function(m);
    while (f) |fx| : (f = api.get_next_function(fx)) {
        if (api.is_declaration(fx) != 0) continue;
        if (api.get_string_attribute_at_index(fx, fn_index, "hlsl.shader", 11) != null) continue; // 入口
        if (api.get_function_call_conv(fx) == 91) continue; // AMD 的入口（amdgpu_kernel）
        api.set_linkage(fx, .internal);
        api.remove_enum_attribute_at_index(fx, fn_index, noinline_kind);
        api.remove_enum_attribute_at_index(fx, fn_index, optnone_kind);
        api.add_attribute_at_index(fx, fn_index, api.create_enum_attribute(ctx, inline_kind, 0));
    }
    var g = api.get_first_global(m);
    while (g) |gx| : (g = api.get_next_global(gx)) {
        if (api.is_declaration(gx) == 0) api.set_linkage(gx, .internal);
    }
    const amd = opts.target.arch == .amdgcn;
    const cpu: [*:0]const u8 = if (amd and opts.cpu.len != 0) c.dupe_z(al, opts.cpu).ptr
        else if (amd) opts.target.cpu()
        else ""; // AMD：gfx 号
    // SPIR-V 不按 O2 选指令：没有寄存器、没有指令可挑，那一档多出来的机器级优化反而出不合法的模块（公共子表达式提到前面的块时
    // 插在 OpSelectionMerge 和分支之间）。IR 这一层照样优化过
    const tm = target.machine(api, opts.target, cpu, amd) catch {
        io.eprintln($"error: no {opts.target.name()} target in LLVM (the toolchain's libLLVM was built without it)");
        return false;
    };
    if (!amd) target.short_indices(api, al, m);
    target.optimize(api, m, tm, .{
        .release = true,
        .merge = true,
        .thin_lto = false,
        .sanitize = 0,
        .instrument = null
    }) catch {
        io.eprintln($"error: the optimizer failed on the GPU module");
        return false;
    };
    if (!amd) target.prepare(api, m, tm);
    if (!amd) target.structure(api, m, tm) catch {
        io.eprintln($"error: structuring the GPU module's control flow failed");
        return false;
    };
    defer api.dispose_target_machine(tm);
    var why: ?[*:0]u8 = null;
    const bad = api.verify_module(m, .return_status, &why) != 0;
    if (why) |x| {
        if (bad) io.eprintln($"error: invalid GPU IR (a compiler bug): {c.span(x)}");
        api.dispose_message(x);
    }
    if (bad) return false;
    io.blocking().make_path(io.path.parent(spv)) catch {};
    if (opts.emit_llvm) write_ll(a, api, m, spv);
    const raw = target.emit_object(api, a, m, tm) catch {
        io.eprintln($"error: emitting the GPU code failed");
        return false;
    };
    defer mem.free(a, raw);
    if (amd) return amd_code_object(al, raw, spv);
    const bytes = spirv.tidy(a, raw);
    defer mem.free(a, bytes);
    io.write_atomic(io.blocking(), al, spv, bytes) catch {
        io.eprintln($"error: can't write {spv}");
        return false;
    };
    return true;
}

// AMD 的 GPU：LLVM 出的是可重定位的 ELF，ld.lld -shared 链成 HSA 的代码对象（.hsaco：HIP 的 hipModuleLoad 认的，同 clang --offload-arch）
fn amd_code_object(al: mem.Allocator, obj: []const u8, out: []const u8) bool {
    const cc = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? {
        io.eprintln($"error: linking the AMD GPU code object needs {no_clang}");
        return false;
    };
    const tmp = fmt.alloc_print(al, $"{out}.o");
    io.blocking().make_path(io.path.parent(out)) catch {};
    io.write_atomic(io.blocking(), al, tmp, obj) catch {
        io.eprintln($"error: can't write {tmp}");
        return false;
    };
    defer io.blocking().delete(tmp) catch {};
    const lld = fmt.alloc_print(al, $"{io.path.parent(cc.path)}/ld.lld{io.path.exe_suffix}");
    return run_tool(
        al,
        &.{ lld, "-shared", "--no-undefined", "-o", out, tmp },
        "linking the AMD GPU code object (ld.lld)"
    );
}

// @vectorize(.require)（release 档）：有这种循环的模块照“一个模块一个目标文件”的管线另外优化一遍（不出目标文件，只为收向量化的备注；
// ThinLTO 的构建在链接时才向量化，那时拿不到备注），这个位置要有“向量化了”的备注，没有的报 S032、附上 LLVM 说的原因
pub fn vector_check(work: *const Work, al: mem.Allocator) bool {
    const w = work.w;
    var rs = RemarkList{ .a = al, .only = "loop-vectorize" };
    var vw = work.*;
    vw.thin = false;
    vw.remarks = &rs;
    vw.remarks_only = true;
    // 额外的向量化检查复用同一生成路径，诊断只输出主构建的一份。
    vw.opts.on_module = null;
    vw.opts.emit_llvm = false;
    const api = &work.l.!.api;
    const tm = target.machine(api, work.opts.target, work.cpu.name.ptr, true) catch return false;
    defer api.dispose_target_machine(tm);
    var done_units = List(u32).init(al);
    defer done_units.deinit();
    for s in w.vectorize_required.items {
        if (done_units.items.contains(s.unit)) continue;
        done_units.push(s.unit);
        if (compile_module(&vw, al, tm, s.unit, "", true) == null) return false;
    }
    var bad = false;
    for s in w.vectorize_required.items {
        const u = w.prog.units.items[s.unit];
        const lines = LineIndex.init(al, u.text);
        const line = lines.line_of(s.begin);
        const col = lines.col_of(s.begin);
        var done = false;
        var missed = false;
        var why = List([]const u8).init(al); // 翻得成人话的用人话
        for r in rs.list.items { // 做成了的备注在循环的位置；原因常在循环里那条指令的位置（同一行）
            if (r.line != line or io.path.absolute(al, r.file).! != u.key) continue;
            if (r.kind == 0 and r.col == col) done = true;
            if (r.kind == 1 and r.col == col) missed = true;
            if (r.kind != 0
                    and !r.message.starts_with("loop not vectorized (Force")
                    and r.message != "loop not vectorized") {
                const say = r.plain(al) ?? r.message;
                if (!why.items.contains(say)) why.push(say);
            }
        }
        if (done or !missed) { why.deinit(); continue; }; // 没有备注：循环整个算掉了、展开没了、函数内联后删了——没有要向量化的循环，不算错
        bad = true;
        var reasons = List(u8).init(al);
        for x in why.items { reasons.append_slice(fmt.alloc_print(al, $"\n  {x}")); }
        io.eprintln($"{u.path}:{line}:{col}: error[S032]: '@vectorize(.require)': this loop wasn't vectorized{reasons.items}");
        reasons.deinit();
        why.deinit();
    }
    return !bad;
}

fn write_ll(a: mem.Allocator, api: *const llvm.Api, m: *llvm.Module, obj: []const u8) void {
    const name = fmt.alloc_print(a, $"{obj[0 .. ^2]}.ll");
    const ll = c.dupe_z(a, name);
    var err: ?[*:0]u8 = null;
    if (api.print_module_to_file(m, ll.ptr, &err) != 0) io.eprintln($"warning: can't write {name}")
    else io.eprintln($"LLVM IR: {name}");
    if (err) |x| api.dispose_message(x);
    c.free_z(a, ll);
    mem.free(a, name);
}

// --objects：目标文件拷出去（前面加序号：缓存里的名字是内容的哈希，次序照链接的次序）
pub fn copy_objects(al: mem.Allocator, objs: []const []const u8, dir: []const u8) bool {
    var blk = io.blocking();
    blk.make_path(dir) catch {};
    for o, i in objs, [0..) {
        const bytes = io.read_file(blk, al, o) catch {
            io.eprintln($"error: can't read {o}");
            return false;
        };
        const to = fmt.alloc_print(al, $"{dir}/{i:03}.o");
        io.write_file(blk, to, bytes) catch {
            io.eprintln($"error: can't write {to}");
            return false;
        };
    }
    io.println($"{objs.len} object file{if (objs.len == 1) "" else "s"} in {dir}");
    return true;
}
