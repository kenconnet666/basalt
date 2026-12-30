//*
停着的协程各自停在哪（basalt stacks；2026-12-28 自己定的）：写服务的程序里一千个连接是一千个协程，线程只有一个——
线程的栈上只看得见事件循环在等，卡在哪得看协程的。

程序自己记着一张花名册（std.core.co 的 roster：活着的协程串成一条链，还写明 Fiber 里各字段在第几个字节，所以工具和程序不是同一版也读得对）。
把每个线程停一下，抄出每个协程栈顶的几 KB 就放开，展开、查符号在放开以后；停在一样的地方的合成一组。
切换时寄存器压在协程自己的栈上，格子的先后见 std/core/co/context.*.bsl。现在认 x86_64 的 Windows 和 Linux。
*//

import builtin;
import std.core.co;
import std.core.collections.{List, RawList};
import std.core.mem;
import .index.{Debugger, SourceFrame, StackFrame};
import .os.{os_hold, os_list_threads, os_release, os_unwind};

/// 停在同一个地方的几个协程
pub const FiberStacks = struct {
    count: usize,
    at: u64, // 其中一个（Debugger.select_coroutine 切过去看它的变量）
    started: bool, // 还没跑过的（刚 spawn）只有个入口
    frames: []SourceFrame
};

/// 所有停着的协程，多的在前。程序没用协程、不是这个系统认得的，是空的。结果放在 out 里（给区）
pub fn fiber_stacks(d: *Debugger, @arena out: mem.Allocator, max: usize) ![]FiberStacks {
    const copies = try copy_all(d, out);
    var all = List(FiberStacks).init(out);
    var seen = List([]const u64).init(out);
    const was = .{ d.view, d.view_base, d.cache_code };
    defer { d.view = was.0; d.view_base = was.1; d.cache_code = was.2; }
    d.cache_code = true;
    for *c in copies {
        d.view = c.bytes;
        d.view_base = c.sp;
        const raw = os_unwind(d, out, top_of(c), max) catch continue;
        const pcs = mem.alloc(out, u64, raw.len);
        for *to, f in pcs, raw { to.* = f.pc; }
        const same = seen.items.index_where(|x| => x.eql(pcs));
        if (same) |i| { all.items[i].count += 1; continue; }
        seen.push(pcs);
        all.push(.{ .count = 1, .at = c.at, .started = c.started, .frames = try d.describe(out, raw, max) });
    }
    all.items.sort_by(|a, b| => a.count > b.count);
    return all.items;
}

/// 程序的协程花名册在哪（minidump.write_process 要）；没用协程、没有符号的是 0
pub fn roster_of(d: *Debugger) u64 {
    return if (d.find_global("std.core.co.roster")) |g| g.at.address else 0;
}

// 一个协程停下时的栈顶
const Copy = struct { at: u64, sp: u64, started: bool, bytes: []u8 };

const most_fibers = 100_000;
const top_bytes = 12 << 10; // 抄栈顶的多少：展开、看最里面几层够了，外面的读得到就接着读

fn copy_all(d: *Debugger, @arena out: mem.Allocator) ![]Copy {
    var all = List(Copy).init(out);
    const g = d.find_global("std.core.co.roster") ?? return all.items;
    if (layout == null) return all.items;
    var held = RawList(u32){};
    defer held.deinit(d.a);
    const tid = d.tid;
    defer {
        for t in held.items { d.tid = t; os_release(d); }
        d.tid = tid;
    }
    if (d.observing) { // 从外面看的先停住；自己在调试的、停下时线程都已经停着（重新列会换掉调试用的线程句柄）
        try os_list_threads(d);
        for t in d.tids.items {
            d.tid = t;
            if (os_hold(d)) held.push(d.a, t);
        }
    }
    const roster = read(d, g.at.address, co.Roster) ?? return all.items;
    if (roster.magic != co.Roster{}.magic) return all.items;
    var at = if (roster.first) |f| #int_from_ptr(f) as u64 else 0;
    while (at != 0 and all.items.len < most_fibers) {
        const next = read(d, at + roster.next_at, u64) ?? break;
        if (copy_one(d, out, &roster, at)) |x| all.push(x);
        at = next;
    }
    return all.items;
}

// at 那个协程的栈顶；正在跑的、跑完了的是 null
fn copy_one(d: *Debugger, @arena out: mem.Allocator, roster: *const co.Roster, at: u64) ?Copy {
    const state = read(d, at + roster.state_at, u8) ?? return null;
    if (state != roster.suspended and state != roster.created) return null;
    const sp = read(d, at + roster.sp_at, u64) ?? return null;
    const lo = read(d, at + roster.stack_at, u64) ?? return null; // Stack 的头两样：从哪起、多大
    const size = read(d, at + roster.stack_at + 8, u64) ?? return null;
    if (sp < lo or sp >= lo + size) return null;
    const bytes = mem.alloc(out, u8, #min(top_bytes, lo + size - sp) as usize);
    return if (d.read_into(sp, bytes)) .{ .at, .sp, .started = state != roster.created, .bytes } else null;
}

/// 停着的协程 at 的栈（程序停着的时候）
pub fn frames_of(d: *Debugger, @arena out: mem.Allocator, at: u64, max: usize) ![]StackFrame {
    const g = d.find_global("std.core.co.roster") ?? return error.not_found;
    const roster = read(d, g.at.address, co.Roster) ?? return error.not_found;
    const c = copy_one(d, out, &roster, at) ?? return error.not_found;
    return os_unwind(d, out, top_of(&c), max);
}

fn read(d: *Debugger, at: u64, T: type) ?T {
    var v: T = undefined;
    return if (d.read_into(at, (&v as [*]u8)[0..#size_of(T)])) v else null;
}

// 切换时压在栈上的（std/core/co/context*.bsl）：第几格是返回地址、第几格是帧指针，一共几格；别的寄存器放在哪格
// （reg 是 StackFrame.regs 的下标）
const Saved = struct { slot: usize, reg: usize };
const Layout = struct { back: usize, frame: usize, size: usize, regs: []const Saved = &.{} };
const layout: ?Layout = if (builtin.arch == "x86_64" and builtin.os == .windows) .{
    .back = 34, .frame = 33, .size = 35,
    .regs = &.{ // CONTEXT 的先后：rbx 3、rbp 5、rsi 6、rdi 7
        .{ .slot = 26, .reg = 15 }, .{ .slot = 27, .reg = 14 }, .{ .slot = 28, .reg = 13 }, .{ .slot = 29, .reg = 12 },
        .{ .slot = 30, .reg = 6 }, .{ .slot = 31, .reg = 7 }, .{ .slot = 32, .reg = 3 }, .{ .slot = 33, .reg = 5 }
    }
}
    else if (builtin.arch == "x86_64" and builtin.os == .linux) .{
        .back = 7, .frame = 6, .size = 8,
        .regs = &.{ // DWARF 的编号：rbx 3、rbp 6
            .{ .slot = 1, .reg = 15 }, .{ .slot = 2, .reg = 14 }, .{ .slot = 3, .reg = 13 }, .{ .slot = 4, .reg = 12 },
            .{ .slot = 5, .reg = 3 }, .{ .slot = 6, .reg = 6 }
        }
    }
    else if (builtin.arch == "aarch64" and builtin.os == .macos) .{ .back = 11, .frame = 10, .size = 22 } // x30、x29；照帧指针走
    else null;

fn top_of(c: *const Copy) StackFrame {
    const l = layout.!;
    const word = |slot: usize| => if ((slot + 1) * 8 <= c.bytes.len) mem.int_at(u64, c.bytes, slot * 8, .little) else 0;
    var f = StackFrame{ .pc = word(l.back), .rsp = c.sp + l.size as u64 * 8, .rbp = word(l.frame), .past = true };
    for s in l.regs {
        f.regs[s.reg] = word(s.slot);
        f.known |= (1 as u16) << (s.reg as u4);
    }
    if (l.regs.len != 0) { // 栈指针也知道
        const sp_reg: usize = if (builtin.os == .windows) 4 else 7;
        f.regs[sp_reg] = f.rsp;
        f.known |= (1 as u16) << (sp_reg as u4);
    }
    return f;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.time;
import std.io;
import std.thread;
import .index.{observe, open_dump};
import ..minidump;
import std.core.fmt;

test const parked_name = "parked marker fixture";

@inline(.never)
test fn waits_here(n: u32) void {
    co.yield_now() catch return;
    _ = #black_box(n);
}

test "停着协程的目标 parked marker fixture" {
    var args = try io.process.args(testing.allocator());
    defer args.deinit(testing.allocator());
    for x in args.list {
        if (x != parked_name) continue; // 只有下面那个测试单独起它时才等
        var some: [3]co.Coroutine(void) = undefined;
        for *c, i in &some, [0..) {
            c.* = try co.spawn(.{}, waits_here, .{i as u32});
            c.resume();
        }
        defer { for *c in &some { c.deinit(); } }
        var fresh = try co.spawn(.{}, waits_here, .{9 as u32});
        defer fresh.deinit();
        var b: [1]u8 = undefined;
        while ((io.stdin().read(&b) catch 0) != 0) {}
    }
}

test "从外面看停着的协程各停在哪：一样的合在一起，还没跑的另外说（Windows、Linux）" {
    if (layout == null or builtin.os == .macos) return; // macOS 上还不能从外面看
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var child = try io.process.spawn(io.blocking(), .{
        .argv = &.{ (try io.process.exe_path(a)).!, parked_name }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore
    });
    defer _ = child.wait(io.blocking()); // 关掉它的标准输入，它就走到头
    for _ in [0..200) { // 等它起来
        thread.sleep(time.Duration.from_ms(50));
        var d = observe(testing.allocator(), child.id()) catch continue;
        defer d.deinit();
        const all = try fiber_stacks(&d, a, 64);
        if (all.len < 2) continue;
        try #expect(all.len == 2 and all[0].count == 3 and all[0].started and all[1].count == 1 and !all[1].started);
        var here = false;
        for *f in all[0].frames { if (f.loc) |*l| if (l.func.contains("waits_here")) here = true; }
        try #expect(here);
        if (builtin.os != .windows) return;
        // 不带全部内存的转储里也看得到
        const path = fmt.alloc_print(a, $"basalt-out/fibers-{child.id()}.dmp");
        _ = try minidump.write_process(a, child.id(), path, false, roster_of(&d) as usize);
        defer io.blocking().delete(path) catch {};
        var w = try open_dump(testing.allocator(), path);
        defer w.deinit();
        const kept = try fiber_stacks(&w, a, 64);
        try #expect(kept.len == 2 and kept[0].count == 3 and kept[0].frames.len == all[0].frames.len);
        return;
    }
    return error.never_seen;
}
