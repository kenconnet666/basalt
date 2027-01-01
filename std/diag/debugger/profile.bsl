//*
采样：每隔一会儿看一眼目标进程的每个线程在执行哪、调用栈是什么，看几千次就知道时间花在哪（VTune 的用户态采样也是这样）。
目标不用改、不用重编，发布版一样；对它的影响是每次停几十微秒。

    var p = try profile.record(&d, a, .{ .seconds = 5 });   // d：debugger.observe(a, pid)
    // p.stacks 是一次次的栈（最里层在前），地址在 p.pcs；用完 p.deinit()

2026-12-22 自己定的做法：
- 只看刚才真的用过处理器的线程（停一下、取一次寄存器自己也要它跑一点，不到 os_busy_min 的不算）：Windows 比线程的时钟周期数（QueryThreadCycleTime），Linux 比 schedstat 里跑过的纳秒。睡着的不停它，也不算；
  Linux 还看一眼此刻是不是在跑（停它一下、放开也算它跑的，机器满载时会超过那个数，睡着的就一直采下去）。
- 停住线程只做两件事：取寄存器、把栈整块拷出来；放开以后再在拷贝上展开。代码、异常表按页缓存（它们不变）：展开一层不用再问系统。
- 只记地址，全采完了才查符号。
没有硬件计数器的采样那么细（那个由处理器数够多少次事件触发，还能按缓存没命中来采），但不要驱动、不要管理员。
*//
import builtin;
import std.core.mem;
import std.core.time;
import std.core.collections.{HashMap, RawList};
import std.thread;
import std.thread.sync.{Event};

pub const How = struct {
    seconds: f64 = 5,
    every_us: u32 = 1000,
    depth: usize = 256, // 一个栈最多几层
    stop: ?*Event = null, // 来了就不采了，手上的照样给（Ctrl+C：process.catch_stop()）
    memory: bool = false, // 顺带盯着大块内存（memory.bsl）：占用的线、占得最多的那一刻是谁要的
};

pub const Stack = struct { tid: u32, from: u32, len: u32, at_us: u64 = 0 }; // pcs[from .. from + len]；从开始采起过了多久

pub const Profile = struct {
    arena: mem.Arena,
    pcs: RawList(u64) = .{},
    stacks: RawList(Stack) = .{},
    rounds: u32 = 0, // 看了几轮
    ms: u64 = 0,
    main: u32 = 0, // 主线程
    names: HashMap(u32, []const u8) = .{}, // 采到过的线程叫什么（thread.spawn 的 .name；没起名是空的）
    memory: ?HeapTrace = null, // 盯不了的（不是 basalt 写的、没有符号）是空的
    exports: HashMap(u64, []const u8) = .{}, // 没有符号的地址（系统库）是哪个导出的函数：要读目标的内存，得在它退出以前查

    pub fn deinit(self: *Profile) void {
        if (self.memory) |*m| m.deinit();
        self.arena.deinit();
    }

    pub fn stack(self: *const Profile, s: Stack) []const u64 {
        return self.pcs.items[s.from as usize .. (s.from + s.len) as usize];
    }
};

const stack_max = 1 << 18; // 一次拷多少栈；更深的那几层现读
const relist_ms = 100; // 隔多久重新数一遍线程（数一遍要几毫秒）

/// 采到时间到，或者目标退出
pub fn record(d: *Debugger, a: mem.Allocator, how: How) !Profile {
    var p = Profile{ .arena = mem.Arena.init(a) };
    errdefer p.deinit();
    const k = p.arena.allocator();
    @allow(.deinit) // 在区里
    var used: HashMap(u32, u64) = .{};
    d.view_room = mem.alloc(k, u8, stack_max);
    d.cache_code = true;
    defer {
        d.view = &.{};
        d.view_room = &.{};
        d.cache_code = false;
    }
    var each = mem.Arena.init(a);
    defer each.deinit();
    if (how.memory) p.memory = HeapTrace.open(d, a) catch null;
    const start = time.Instant.now();
    const until = (how.seconds * 1e9) as u64;
    var listed: u64 = 0;
    var searched: u64 = 0; // 上次找新模块的时候
    try os_list_threads(d);
    // Linux 的主线程和进程一个号；别的系统照起的先后数，头一个是它
    if (d.tids.items.len != 0) p.main = if (d.tids.items.contains(d.pid)) d.pid else d.tids.items[0];
    while (true) {
        const now = start.elapsed().ns;
        if (now >= until) break;
        if (how.stop) |x| { if (x.is_set()) break; }
        if (now - listed >= relist_ms * 1_000_000) {
            listed = now;
            os_list_threads(d) catch break;
            if (d.tids.items.len == 0) break; // 退出了
        }
        // 刚起的头一秒里陆续装模块（没有它的异常表就展开不了），以后偶尔有
        if (now - searched >= (if (now < 1_000_000_000) 10_000_000 else 1_000_000_000)) {
            searched = now;
            os_find_modules(d) catch {};
        }
        p.rounds += 1;
        if (p.memory) |*m| m.look(now / 1_000_000);
        for tid in d.tids.items {
            d.tid = tid;
            const n = os_busy(d) ?? continue;
            const before = used.get(tid);
            used.put(k, tid, n);
            if ((before ?? n) + os_busy_min > n) continue; // 睡着的；头一次看见的也不算：不知道刚才有没有在跑
            if (!os_running(d)) continue; // 刚才跑过，这会儿歇着
            each.reset();
            const frames = take(d, each.allocator(), how.depth) ?? continue;
            const from = p.pcs.items.len as u32;
            for *f, i in frames, [0..) {
                p.pcs.push(k, f.pc);
                const at = f.source_pc(i);
                if (has_symbols(d, at) or p.exports.contains(at)) continue;
                p.exports.put(k, at, os_export_name(d, k, at) ?? "");
            }
            p.stacks.push(k, .{ .tid, .from, .len = frames.len as u32, .at_us = now / 1000 });
            if (!p.names.contains(tid)) {
                const name = d.thread_info(k, tid).name;
                // Linux 上没起名的线程叫程序的名字：同主线程一样的不算起过名
                const own = builtin.os == .linux and (tid == d.pid or name == d.thread_info(k, d.pid).name);
                p.names.put(k, tid, if (own) "" else name);
            }
        }
        const spent = start.elapsed().ns - now;
        const every = how.every_us as u64 * 1000;
        if (spent < every) thread.sleep(.{ .ns = every - spent });
    }
    p.ms = start.elapsed().ns / 1_000_000;
    return p;
}

fn has_symbols(d: *const Debugger, pc: u64) bool {
    for l in d.libraries.items { if (l.lo <= pc and pc < l.hi) return true; }
    const m = if (d.mods.items.len == 0) return true else &d.mods.items[0]; // Windows 上第一个是程序自己；别的系统没有这张表，符号在 os_locations 里看
    return pc >= m.base and pc - m.base < m.size as u64;
}

// 停住、拷走、放开，再展开
fn take(d: *Debugger, a: mem.Allocator, max: usize) ?[]StackFrame {
    if (!os_hold(d)) return null;
    const top = os_frame(d) catch { os_release(d); return null; };
    d.view = d.view_room[0..os_copy_stack(d, top.rsp, d.view_room)];
    d.view_base = top.rsp;
    os_release(d);
    return os_unwind(d, a, top, max) catch null;
}
