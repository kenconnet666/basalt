// 测试分配器的状态按测试隔离，Allocator 可以传到别的线程。运行时不导入完整的堆、锁和日志。
import builtin;
import .frames.{FrameInfo};
import .output.{Buffer};
import .streams;

extern fn bs_sys_alloc(size: usize, align: usize) ?[*]u8;
extern fn bs_sys_free(ptr: ?[*]u8, size: usize, align: usize) void;
extern fn bs_capture_stack(pcs: [*]usize, max: u32, skip: u32) u32;
extern fn bs_panic(msg: [*:0]const u8, file: [*:0]const u8, line: i32) noreturn;
extern fn SwitchToThread() i32;
extern fn sched_yield() i32;

const Lock = struct {
    held: u32 = 0,

    fn enter(self: *Lock) void {
        var spins: u32 = 0;
        while (#atomic_rmw(&self.held, .xchg, 1, .acquire) != 0) {
            while (#atomic_load(&self.held, .relaxed) != 0) {
                if (spins < 64) {
                    #spin_hint();
                    spins += 1;
                } else if (builtin.os == .windows) {
                    _ = SwitchToThread();
                } else {
                    _ = sched_yield();
                }
            }
        }
    }

    fn leave(self: *Lock) void {
        #atomic_store(&self.held, 0, .release);
    }
};

// 调试版填的记号：刚要来的（还没写过就读，读到的不是碰巧的 0）；还回去的（同 std.heap：还拿着它的读出来明显不对，不是时好时坏）
const fresh_byte: u8 = 0xAA;
const freed_byte: u8 = 0xDD;

// 一个栈里头一层用户自己的：at 文件:行 (函数)，没有行号的是 in 函数。全是标准库的（测标准库自己、记下的几层还没出标准库）：
// 最外面的那层，离叫它的人最近（2027-01-02：以前一路退到协程的起点 bs_ctx_start，说了等于没说）
fn place(pcs: []const usize, out: *Buffer) void {
    var frame = #zero(FrameInfo);
    var at: usize = 0;
    for pc in pcs {
        if (pc == 0) continue;
        frame.resolve(pc);
        const f = frame.function();
        if (at != 0 and (starts(f, "std.diag.testing.") or starts(f, "bs_"))) break; // 再往外是跑测试的
        if (at == 0 or !frame.runtime()) at = pc;
        if (!frame.runtime() and !starts(f, "std.")) break;
    }
    if (at != 0) frame.resolve(at);
    const name = if (at == 0) "?" else frame.function();
    if (frame.line > 0) {
        out.text("at ");
        out.text(frame.path());
        out.text(":");
        out.number(frame.line as u32);
        out.text(" (");
        out.text(name);
        out.text(")");
    } else {
        out.text("in ");
        out.text(name);
    }
}

fn starts(s: []const u8, with: []const u8) bool { return s.len >= with.len and s[0..with.len] == with; }

// 放掉了的：在哪要的、在哪放的。只留最近的这么多块，放错时看是不是落在哪一块里头（键、切片没拷一份，底下的缓冲先放了）
const Gone = struct { block: Block = undefined, pcs: [8]usize = undefined, depth: u32 = 0 };
const kept = 256;

const Block = struct {
    ptr: [*]u8,
    size: usize,
    alignment: usize,
    pcs: [8]usize = #zero([8]usize),
    depth: u32 = 0,

    fn describe(self: *const Block, out: *Buffer) void {
        out.text("  ");
        out.number(self.size);
        out.text(" bytes allocated ");
        place(self.pcs[0..self.depth], out);
        out.text("\n");
    }

    fn holds(self: *const Block, p: [*]u8) bool {
        return #int_from_ptr(p) -% #int_from_ptr(self.ptr) < self.size;
    }
};

// 没还的块。items 挨着放（报泄漏时照分配的先后数），slots 按地址找：开放寻址，一格是下标加一（0 是空的），格数是 items 的两倍
const Ledger = struct {
    items: ?[*]Block = null,
    slots: ?[*]u32 = null,
    count: usize = 0,
    capacity: usize = 0,
    bytes: usize = 0,

    // p 的那一格该从哪找起
    fn home(self: *const Ledger, p: [*]u8) usize {
        const key = (#int_from_ptr(p) as u64 >> 4) *% 0x9E37_79B9_7F4A_7C15;
        return (key >> 32) as usize & (self.capacity * 2 - 1);
    }

    // p 在哪一格；没有的话是给它的空格
    fn slot_of(self: *const Ledger, p: [*]u8) usize {
        var at = self.home(p);
        while (self.slots.![at] != 0 and self.items.![self.slots.![at] - 1].ptr != p) {
            at = (at + 1) & (self.capacity * 2 - 1);
        }
        return at;
    }

    fn find(self: *const Ledger, p: [*]u8) ?usize {
        if (self.count == 0) return null;
        const i = self.slots.![self.slot_of(p)];
        return if (i == 0) null else i - 1;
    }

    fn grow(self: *Ledger) bool {
        const cap = if (self.capacity == 0) 64 else #checked_mul(self.capacity, 2) ?? return false;
        const len = #checked_mul(cap, #size_of(Block)) ?? return false;
        const raw: ?[*]u8 = if (self.items) |p| p as [*]u8 else null;
        self.items = (streams.resize(raw, self.count * #size_of(Block), len) ?? return false) as [*]Block;
        const slots = (streams.resize(null, 0, cap * 2 * #size_of(u32)) ?? return false) as [*]u32;
        for i in [0 .. cap * 2) { slots[i] = 0; }
        if (self.slots) |old| streams.release(old as [*]u8);
        self.slots = slots;
        self.capacity = cap;
        for i in [0..self.count) { slots[self.slot_of(self.items[i].ptr)] = i as u32 + 1; }
        return true;
    }

    fn add(self: *Ledger, b: *const Block) bool {
        const total = #checked_add(self.bytes, b.size) ?? return false;
        if (self.count == self.capacity and !self.grow()) return false;
        self.items.![self.count] = b.*;
        self.slots.![self.slot_of(b.ptr)] = self.count as u32 + 1;
        self.count += 1;
        self.bytes = total;
        return true;
    }

    // 去掉第 i 个：它的格子由后面排着的补上（不留“删过”的记号），最后一个块挪到它的位置
    fn remove(self: *Ledger, i: usize) void {
        const slots = self.slots.!;
        const items = self.items.!;
        const mask = self.capacity * 2 - 1;
        self.bytes -= items[i].size;
        var hole = self.slot_of(items[i].ptr);
        var at = hole;
        while (true) {
            at = (at + 1) & mask;
            if (slots[at] == 0) break;
            const from = self.home(items[slots[at] - 1].ptr);
            if ((at -% from) & mask < (at -% hole) & mask) continue; // 它的起点在空格后面：挪过去就找不到了
            slots[hole] = slots[at];
            hole = at;
        }
        slots[hole] = 0;
        self.count -= 1;
        if (i == self.count) return;
        slots[self.slot_of(items[self.count].ptr)] = i as u32 + 1;
        items[i] = items[self.count];
    }

    // 表已经从状态上摘下，符号化、输出回调和释放都在锁外
    fn finish(self: *const Ledger) bool {
        const items = self.items ?? return false;
        defer self.release();
        const report = self.count != 0;
        var out = Buffer{ .stdout = true };
        if (report) {
            streams.flush_stdout();
            out.text("leak: ");
            out.number(self.count);
            out.text(if (self.count == 1) " block (" else " blocks (");
            out.number(self.bytes);
            out.text(" bytes) not freed\n");
        }
        for *b, i in items[0..self.count], [0..) {
            if (report and i < 10) b.describe(&out);
            bs_sys_free(b.ptr, b.size, b.alignment);
        }
        if (report) {
            if (self.count > 10) {
                out.text("  … and ");
                out.number(self.count - 10);
                out.text(" more\n");
            }
            out.flush();
            streams.flush_stdout();
        }
        return report;
    }

    // 只放掉记录的表
    fn release(self: *const Ledger) void {
        if (self.items) |x| streams.release(x as [*]u8);
        if (self.slots) |x| streams.release(x as [*]u8);
    }
};

const State = struct {
    lock: Lock = .{},
    closed: bool = false,
    // 这个测试 panic 了：跳过了清理，它起的线程可能还在跑。没还的块就留着（收走的话那些线程踩空），再要的照给，再还的照收，都不记
    abandoned: bool = false,
    ledger: Ledger = .{},
    gone: ?[*]Gone = null, // 放掉的最近 kept 块，转着圈写；头一次放时才要
    freed: usize = 0, // 一共放过几块

    fn finish(self: *State, panicked: bool, close: bool) bool {
        self.lock.enter();
        const records = self.ledger;
        self.ledger = .{};
        const gone = self.gone;
        self.gone = null;
        self.freed = 0;
        self.closed = close;
        self.abandoned = panicked;
        self.lock.leave();
        if (gone) |x| streams.release(x as [*]u8);
        if (!panicked) return records.finish();
        records.release();
        return false;
    }

    // 放掉第 i 块：挪到放掉的那一圈里
    fn retire(self: *State, i: usize, one: *Gone) void {
        one.block = self.ledger.items.![i];
        self.ledger.remove(i);
        const all = self.gone ?? (streams.resize(null, 0, kept * #size_of(Gone)) ?? return) as [*]Gone;
        self.gone = all;
        all[self.freed % kept] = one.*;
        self.freed += 1;
    }

    // p 落在哪一块里头：放掉的从近到远找，再找还没放的。说不出来是 false
    fn explain(self: *State, p: [*]u8, out: *Buffer) bool {
        self.lock.enter();
        var one: ?Gone = null;
        if (self.gone) |all| {
            for k in [0..#min(self.freed, kept)) {
                const g = &all[(self.freed - 1 - k) % kept];
                if (g.block.holds(p)) { one = g.*; break; }
            }
        }
        if (one == null) {
            for *b in (self.ledger.items ?? #ptr_from_int([*]Block, #align_of(Block)))[0..self.ledger.count] {
                if (b.holds(p)) { one = .{ .block = b.* }; break; }
            }
        }
        self.lock.leave();
        const g = one ?? return false;
        const into = #int_from_ptr(p) - #int_from_ptr(g.block.ptr);
        if (into == 0 and g.depth != 0) {
            out.text("freed twice: ");
            out.number(g.block.size);
        } else {
            out.text("freeing a pointer ");
            out.number(into);
            out.text(" bytes into a block of ");
            out.number(g.block.size);
        }
        out.text(" bytes allocated ");
        place(g.block.pcs[0..g.block.depth], out);
        out.text(if (g.depth == 0) ", still in use"
            else if (into == 0) ", freed the first time "
            else ", which was already freed ");
        if (g.depth != 0) place(g.pcs[0..g.depth], out);
        return true;
    }
};

// 有线程可能在测试结束后还持有接口值。仅为实际使用分配器的测试发放稳定地址，
// 已发的地址保留到进程退出，不复用为别的测试。测试结束时回收变长记录表和所有未归还的块。
const slots_per_slab = 64;
const Slab = struct { prev: ?*Slab, slots: [slots_per_slab]State };
var slabs: ?*Slab = null;
var used: usize = slots_per_slab;
var pool_lock: Lock = .{};
var outside: State = .{};
var pending: State = .{ .closed = true };
var unavailable: State = .{ .closed = true };
threadlocal var current: ?*State = null;

fn fresh_state() *State {
    pool_lock.enter();
    if (used == slots_per_slab) {
        const raw = bs_sys_alloc(#size_of(Slab), #align_of(Slab)) ?? {
            const outcome: *State = &unavailable;
            pool_lock.leave();
            return outcome;
        };
        const slab = raw as *Slab;
        slab.prev = slabs;
        slabs = slab;
        used = 0;
    }
    const state = &slabs.!.slots[used];
    used += 1;
    state.* = .{};
    const outcome: *State = state;
    pool_lock.leave();
    return outcome;
}

pub fn begin() void {
    current = &pending;
}

pub fn finish_test(panicked: bool) bool {
    const state = current ?? return false;
    current = null;
    if (state == &pending or state == &unavailable) return false;
    return state.finish(panicked, true);
}

pub fn finish_input() bool {
    return outside.finish(false, false);
}

export fn bs_test_alloc_state() *anyopaque {
    const state = current ?? return &outside;
    if (state != &pending) return state;
    const saved = fresh_state();
    current = saved;
    return saved;
}

export fn bs_test_alloc(state: *anyopaque, size: usize, align: usize) ?[*]u8 {
    const d = state as *State;
    const p = bs_sys_alloc(size, align) ?? return null;
    var b = Block{ .ptr = p, .size, .alignment = align };
    b.depth = bs_capture_stack(&b.pcs, b.pcs.len as u32, 1);
    d.lock.enter();
    const abandoned = d.abandoned;
    const recorded = !d.closed and d.ledger.add(&b);
    d.lock.leave();
    if (recorded or abandoned) {
        if (builtin.mode == .debug) p[0..size].fill(fresh_byte);
        return p;
    }
    bs_sys_free(p, size, align);
    return null;
}

/// 这个测试正常结束了、分配器关了（std.core.testing 拿到 null 时问：不是内存不够，是有线程没等）
export fn bs_test_alloc_ended(state: *anyopaque) bool {
    const d = state as *State;
    d.lock.enter();
    const ended = d.closed and !d.abandoned and d != &unavailable;
    d.lock.leave();
    return ended;
}

export fn bs_test_resize(state: *anyopaque, p: [*]u8, old: usize, new: usize, align: usize) bool {
    _ = state;
    _ = p;
    _ = old;
    _ = new;
    _ = align;
    return false;
}

fn give_back(p: [*]u8, size: usize, align: usize) void {
    if (builtin.mode == .debug) p[0..size].fill(freed_byte);
    bs_sys_free(p, size, align);
}

export fn bs_test_free(state: *anyopaque, p: [*]u8, size: usize, align: usize) void {
    const d = state as *State;
    var one = Gone{};
    one.depth = bs_capture_stack(&one.pcs, one.pcs.len as u32, 1);
    d.lock.enter();
    if (d.ledger.find(p)) |i| {
        const b = &d.ledger.items.![i];
        if (b.size != size or b.alignment != align) {
            const actual = b.size;
            const alignment = b.alignment;
            d.lock.leave();
            var msg: Buffer = .{};
            if (actual != size) {
                msg.text("freeing ");
                msg.number(size);
                msg.text(" bytes, but the block has ");
                msg.number(actual);
                msg.text(" (free with the size it was allocated with)");
            } else {
                msg.text("freeing with alignment ");
                msg.number(align);
                msg.text(", but the block requires ");
                msg.number(alignment);
            }
            bs_panic(msg.end_z(), "?", 0);
        }
        d.retire(i, &one);
        d.lock.leave();
        return give_back(p, size, align);
    }
    const abandoned = d.abandoned;
    d.lock.leave();
    if (abandoned) return give_back(p, size, align); // 测试 panic 以前要的、以后要的，记录都没有了
    var msg: Buffer = .{};
    if (!d.explain(p, &msg))
        msg.text("freeing memory this allocator never gave out (a literal, a local variable, another allocator's)");
    bs_panic(msg.end_z(), "?", 0);
}
