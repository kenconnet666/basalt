//*
大块内存是谁要的：进程里 4 KB 以上的块（系统分配器的，和 Gpa 的 64 KB 页）加起来超过 256 MB 以后，每要够 256 KB 记一次调用栈，
放掉时减掉；`basalt heap <进程号>` 从外面读出来，看内存一直涨是谁在要——已经涨起来了的进程也能看，不用重开。

2026-12-22 自己定的：平时只多一次原子加（小程序永远走不到记录那步）；记的是块、不是每次分配——区（Arena）、列表变大、Gpa 拿页
最后都是要一大块，谁在要就是谁在涨。小于 4 KB 的零碎不算。
调用栈由运行时的 bs_capture_stack 抓（std/diag/runtime/frames.bsl）：按名字引用，运行时不用反过来 import 这里（那样最小的程序也会带上线程、堆）。
*//
import builtin;
import .system.{os_alloc, os_free};

pub const min_block: usize = 4096; // 比它小的不管
pub const depth = 24; // 一个调用栈最多记几层（开头两三层是这里和分配器自己的，看的时候去掉）

extern fn bs_capture_stack(pcs: [*]usize, max: u32, skip: u32) u32;
extern fn bs_failing() bool;

// 进程正在报 panic / 崩溃（std/diag/runtime 立的标记）：不记了，也不去等锁——出事的线程可能就是拿着锁的那个
fn failing() bool {
    if (comptime builtin.os == .none) {
        return false;
    } else {
        return bs_failing();
    }
}

/// 一处要内存的地方：调用栈一样的算一处
pub const Site = struct {
    pcs: [depth]usize,
    count: usize, // pcs 里有几个
    live: usize, // 现在还占着的字节
    blocks: usize, // 现在还占着几块
    total: usize, // 一共要过多少字节
};

pub const Block = struct { addr: usize, size: usize, site: usize }; // addr 是 0：空位；size 是它代表的字节（连同没记的那些）

/// 读的人（别的进程）照这个布局读：改了布局就换 version
pub const Owners = struct {
    magic: u64 = 0x53_52_45_4e_57_4f_53_42, // "BSOWNERS"
    version: usize = 2,
    held: usize = 0, // 现在占着的大块一共多少字节（没记的也算）
    from: usize = 256 * 1024 * 1024, // held 超过它才开始记
    step: usize = 256 * 1024, // 每要够这么多才记一次，这段时间要的都算在那一处头上：抓一次栈几微秒，每块都抓时编译器慢了 12%（12-22 量的）
    pending: usize = 0, // 上次记以后又要了多少
    lock: usize = 0,
    sites: ?[*]Site = null,
    site_count: usize = 0,
    blocks: ?[*]Block = null,
    block_slots: usize = 0, // 2 的幂
    block_count: usize = 0,
    missed: usize = 0, // 没地方记的字节（调用栈的种类太多了）
};

/// `basalt heap` 按名字（std.core.mem.owners.state）从调试信息、符号表里找它
pub var state: Owners = .{};

pub const max_sites = 8192;

/// 从占了多少字节起开始记；0：从头记
pub fn record_from(bytes: usize) void {
    #atomic_store(&state.from, bytes, .relaxed);
}

/// 向系统要了一大块（addr 起 size 字节）
pub fn grew(addr: usize, size: usize) void {
    const held = #atomic_rmw(&state.held, .add, size, .relaxed) +% size;
    if (held < #atomic_load(&state.from, .relaxed)) return;
    // 占得越多隔得越远：一处占多少看得出千分之几就够了，几个线程一直要大块的程序不该把时间花在记账上
    const asked = #atomic_load(&state.step, .relaxed);
    const step = if (asked == 1) 1 else #max(asked, held / 256); // 1：每块都记
    if (#atomic_rmw(&state.pending, .add, size, .relaxed) +% size < step) return;
    record(addr, #atomic_rmw(&state.pending, .xchg, 0, .relaxed));
}

/// 还回去了
pub fn shrank(addr: usize, size: usize) void {
    _ = #atomic_rmw(&state.held, .sub, size, .relaxed);
    if (#atomic_load(&noted[bucket(addr)], .relaxed) != 0 and !failing()) forget(addr);
}

// 记过的块各落在哪一格（几块可能落在一格里）：放的时候先看这里，是 0 就肯定没记过，不用拿锁去表里找。
// 大多数块都没记：2027-01-02 以前过了 256 MB 每放一块都拿锁，16 个线程一次十几微秒全花在等它上
var noted: [1 << noted_bits]u16 = #zero([1 << noted_bits]u16);
const noted_bits = 14;

fn bucket(addr: usize) usize {
    return ((addr as u64 >> 12) *% 0x9E37_79B9_7F4A_7C15 >> (64 - noted_bits)) as usize;
}

fn enter() void {
    while (#atomic_rmw(&state.lock, .xchg, 1, .acquire) != 0) {
        while (#atomic_load(&state.lock, .relaxed) != 0) #spin_hint();
    }
}

fn leave() void {
    #atomic_store(&state.lock, 0, .release);
}

// 裸机没有宿主运行时（抓栈的在那里）：一层也抓不到，也就不记
fn capture(pcs: *[depth]usize) usize {
    if (comptime builtin.os == .none) {
        _ = pcs;
        return 0;
    } else {
        return bs_capture_stack(pcs, depth, 0) as usize;
    }
}

@cold
@inline(.never)
fn record(addr: usize, size: usize) void {
    var pcs = #zero([depth]usize);
    const n = capture(&pcs); // 拿锁以前抓：抓的时候不会再来要内存，但可能等别的锁
    if (n == 0 or failing()) return;
    enter();
    defer leave();
    if (!room()) return;
    // 递归深的程序几乎每个栈都不一样：表过半以后只认前面几层，还分得清是谁要的
    const kept = if (state.site_count * 2 < max_sites) n else #min(n, 10);
    for *x in pcs[kept..] { x.* = 0; }
    // 下面累计的两个数用饱和加：32 位的目标上一处要过的总量会过 4 GB，溢出的 panic 正好落在锁里
    const site = find_site(&pcs, kept) ?? { state.missed = state.missed +| size; return; };
    const s = &state.sites.![site];
    s.live += size;
    s.blocks += 1;
    s.total = s.total +| size;
    put(.{ .addr, .size, .site });
    _ = #atomic_rmw(&noted[bucket(addr)], .add, 1, .relaxed);
    #atomic_store(&state.block_count, state.block_count + 1, .relaxed);
}

@cold
@inline(.never)
fn forget(addr: usize) void {
    enter();
    defer leave();
    const blocks = state.blocks ?? return;
    const mask = state.block_slots - 1;
    var i = slot(addr, mask);
    while (blocks[i].addr != addr) {
        if (blocks[i].addr == 0) return; // 开始记以前要的
        i = (i + 1) & mask;
    }
    const s = &state.sites.![blocks[i].site];
    s.live -= blocks[i].size;
    s.blocks -= 1;
    #atomic_store(&state.block_count, state.block_count - 1, .relaxed);
    _ = #atomic_rmw(&noted[bucket(addr)], .sub, 1, .relaxed);
    // 空出来的位置由后面的往前补：不留墓碑
    var hole = i;
    var j = i;
    while (true) {
        j = (j + 1) & mask;
        if (blocks[j].addr == 0) break;
        const home = slot(blocks[j].addr, mask);
        if (((j -% home) & mask) >= ((j -% hole) & mask)) { // 它本来该在 hole 或者更前面
            blocks[hole] = blocks[j];
            hole = j;
        }
    }
    blocks[hole].addr = 0;
}

fn slot(addr: usize, mask: usize) usize {
    const h = (addr as u64 >> 12) *% 0x9e3779b97f4a7c15;
    return #trunc(usize, h >> 20) & mask; // 32 位的目标上 usize 装不下 44 位：只要低位
}

fn put(b: Block) void {
    const blocks = state.blocks.!;
    const mask = state.block_slots - 1;
    var i = slot(b.addr, mask);
    while (blocks[i].addr != 0) i = (i + 1) & mask;
    blocks[i] = b;
}

// 表里还放得下一块（第一次、占到一半时要一张大一倍的）
fn room() bool {
    if (state.sites == null) {
        const p = zeroed(max_sites * #size_of(Site)) ?? return false;
        state.sites = p as [*]Site;
    }
    if (state.block_count * 2 < state.block_slots) return true;
    const slots = #max(state.block_slots * 2, 16384);
    const p = zeroed(slots * #size_of(Block)) ?? return false;
    const old = state.blocks;
    const n = state.block_slots;
    state.blocks = p as [*]Block;
    state.block_slots = slots;
    if (old) |q| {
        for b in q[0..n] { if (b.addr != 0) put(b); }
        os_free(q as [*]u8, n * #size_of(Block), 16);
    }
    return true;
}

// 这个模块独立加载，没有切片的方法（fill 这些）
fn zeroed(n: usize) ?[*]u8 {
    const p = os_alloc(n, 16) ?? return null;
    for *b in p[0..n] { b.* = 0; }
    return p;
}

// 这个调用栈是第几处；新的加进去，满了是 null
fn find_site(pcs: *const [depth]usize, n: usize) ?usize {
    var h: u64 = n as u64;
    for x in pcs[0..n] { h = (h ^ (x as u64)) *% 0x100000001b3; }
    var i = #trunc(usize, h ^ (h >> 29)) % max_sites; // 同上：这里是拿着锁的，panic 了打调用栈又要内存，会等自己手里的锁
    const sites = state.sites.!;
    for _ in [0..max_sites) {
        const s = &sites[i];
        if (s.count == 0) {
            if (state.site_count * 4 >= max_sites * 3) return null;
            s.pcs = pcs.*;
            s.count = n;
            state.site_count += 1;
            return i;
        }
        if (s.count == n and same(&s.pcs, pcs)) return i;
        i = (i + 1) % max_sites;
    }
    return null;
}

fn same(x: *const [depth]usize, y: *const [depth]usize) bool {
    for a, b in x, y { if (a != b) return false; }
    return true;
}

test "大块内存的记录：过了门槛的都记下、记在同一处，表变大以后也找得到；放掉的不再有" {
    if (builtin.os == .wasi or builtin.os == .none) return; // 抓不到栈
    const before = state.from;
    defer record_from(before);
    record_from(0);
    const step = state.step;
    defer #atomic_store(&state.step, step, .relaxed);
    #atomic_store(&state.step, 1, .relaxed); // 每块都记
    var ps: [300]?[*]u8 = undefined;
    for *p in ps[0..] {
        p.* = os_alloc(8192, 16);
        grew(#int_from_ptr(p.*.!), 8192);
    }
    const first = site_of(#int_from_ptr(ps[0].!)); // 别的测试也在要内存：只看自己这几块
    try #expect(first != null);
    for p in ps[0..] { try #expect(site_of(#int_from_ptr(p.!)) == first); }
    for p in ps[0..] { shrank(#int_from_ptr(p.!), 8192); }
    for p in ps[0..] {
        try #expect(site_of(#int_from_ptr(p.!)) == null);
        os_free(p, 8192, 16);
    }
}

fn site_of(addr: usize) ?usize {
    enter();
    defer leave();
    const blocks = state.blocks ?? return null;
    for b in blocks[0..state.block_slots] { if (b.addr == addr) return b.site; }
    return null;
}
