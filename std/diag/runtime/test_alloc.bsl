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

const Block = struct {
    ptr: [*]u8,
    size: usize,
    alignment: usize,
    pcs: [8]usize = #zero([8]usize),
    depth: u32 = 0,

    fn describe(self: *const Block, out: *Buffer) void {
        var frame = #zero(FrameInfo);
        var name: []const u8 = "?";
        for pc in self.pcs[0..self.depth] {
            if (pc == 0) continue;
            frame.resolve(pc);
            name = frame.function();
            if (!frame.runtime() and (name.len < 4 or name[0..4] != "std.")) break;
        }
        out.text("  ");
        out.number(self.size);
        if (frame.line > 0) {
            out.text(" bytes allocated at ");
            out.text(frame.path());
            out.text(":");
            out.number(frame.line as u32);
            out.text(" (");
            out.text(name);
            out.text(")\n");
        } else {
            out.text(" bytes allocated in ");
            out.text(name);
            out.text("\n");
        }
    }
};

const Ledger = struct {
    items: ?[*]Block = null,
    count: usize = 0,
    capacity: usize = 0,
    bytes: usize = 0,

    fn add(self: *Ledger, b: *const Block) bool {
        const total = #checked_add(self.bytes, b.size) ?? return false;
        if (self.count == self.capacity) {
            const cap = if (self.capacity == 0) 64 else #checked_mul(self.capacity, 2) ?? return false;
            const len = #checked_mul(cap, #size_of(Block)) ?? return false;
            const raw: ?[*]u8 = if (self.items) |p| p as [*]u8 else null;
            const grown = streams.resize(raw, self.count * #size_of(Block), len) ?? return false;
            self.items = grown as [*]Block;
            self.capacity = cap;
        }
        self.items.![self.count] = b.*;
        self.count += 1;
        self.bytes = total;
        return true;
    }

    // 表已经从状态上摘下，符号化、输出回调和释放都在锁外
    fn finish(self: *const Ledger) bool {
        const items = self.items ?? return false;
        defer streams.release(items as [*]u8);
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
};

const State = struct {
    lock: Lock = .{},
    closed: bool = false,
    // 这个测试 panic 了：跳过了清理，它起的线程可能还在跑。没还的块就留着（收走的话那些线程踩空），再要的照给，再还的照收，都不记
    abandoned: bool = false,
    ledger: Ledger = .{},

    fn finish(self: *State, panicked: bool, close: bool) bool {
        self.lock.enter();
        const records = self.ledger;
        self.ledger = .{};
        self.closed = close;
        self.abandoned = panicked;
        self.lock.leave();
        if (!panicked) return records.finish();
        if (records.items) |x| streams.release(x as [*]u8); // 只放掉记录的表
        return false;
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
    if (recorded or abandoned) return p;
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

export fn bs_test_free(state: *anyopaque, p: [*]u8, size: usize, align: usize) void {
    const d = state as *State;
    d.lock.enter();
    const records = &d.ledger;
    var i = records.count;
    while (i != 0) {
        i -= 1;
        const b = &records.items.![i];
        if (b.ptr != p) continue;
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
        records.bytes -= size;
        records.count -= 1;
        if (i != records.count) b.* = records.items.![records.count];
        d.lock.leave();
        bs_sys_free(p, size, align);
        return;
    }
    const abandoned = d.abandoned;
    d.lock.leave();
    if (abandoned) return bs_sys_free(p, size, align); // 测试 panic 以前要的、以后要的，记录都没有了
    bs_panic("freeing memory this allocator doesn't own (freed twice, or allocated by another allocator)", "?", 0);
}
