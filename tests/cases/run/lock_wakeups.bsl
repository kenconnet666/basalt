// 等待和叫醒对得上（std.md 第 2.2 节）：两处时序上出过的错，各用一段专门去撞那个时序的代码守着。
// #not: wasm32（wasm32-wasip1 没有线程）
// 1. RwLock（写优先）：读者看到“有写者在等”去睡，这时那个写者已经拿到、写完、放掉了——以前读者等在 state 上，
//    它又变回原来的值、叫醒错过了，别的线程都走完以后没人再叫（锁空着、读者一直睡）。
// 2. Barrier：重复用、线程比 parties 多时，晚到一步的线程以前会把自己算进下一轮却不等就过去。每一轮过去的应该正好 parties 个。
// #output: rwlock 20000 rounds, reader never left asleep
// #output: barrier 4000 rounds, every round let exactly 3 through
// #release
import std.io;
import std.core.mem;
import std.core.time;
import std.thread;
import std.thread.sync;

const Race = struct {
    rw: sync.RwLock = .{},
    round: u32 = 0, // 主线程加一：读的、写的各做一次
    done_read: u32 = 0,
    done_write: u32 = 0,
    stop: u32 = 0,

    fn run(self: *Race, write: bool) void {
        var seen: u32 = 0;
        while (#atomic_load(&self.stop, .seq_cst) == 0) {
            const r = #atomic_load(&self.round, .seq_cst);
            if (r == seen) {
                #spin_hint();
                continue;
            }
            seen = r;
            if (write) {
                var g = self.rw.write();
                g.deinit();
                #atomic_store(&self.done_write, r, .seq_cst);
            } else {
                var g = self.rw.read();
                g.deinit();
                #atomic_store(&self.done_read, r, .seq_cst);
            }
        }
    }
};

@allow(.deinit) fn rwlock_rounds(a: mem.Allocator, rounds: u32) !bool {
    var race = Race{};
    var reader = try thread.spawn(a, .{}, Race.run, .{ &race, false }); errdefer reader.deinit();
    var writer = try thread.spawn(a, .{}, Race.run, .{ &race, true });
    for round in [1..rounds + 1) {
        #atomic_store(&race.round, round, .seq_cst);
        const start = time.Instant.now();
        while (#atomic_load(&race.done_read, .seq_cst) != round or #atomic_load(&race.done_write, .seq_cst) != round) {
            #spin_hint();
            if (start.elapsed().ns > 5_000_000_000) {
                io.println($"rwlock stuck at round {round}: read {race.done_read} write {race.done_write}");
                return false; // 睡死的线程等不回来：不 join，直接结束
            }
        }
    }
    #atomic_store(&race.stop, 1, .seq_cst);
    reader.join();
    writer.join();
    return true;
}

const rounds_max: usize = 4000;

// 六个线程抢 3 × 4000 张票，拿到一张去屏障等一次：一轮正好用掉三张（三个不同的线程），票是 3 的倍数，最后不会剩下凑不齐的
const Gate = struct {
    barrier: sync.Barrier = .{ .parties = 3 },
    tickets: i32 = 3 * (rounds_max as i32),
    passed: [rounds_max + 8]u32 = #zero([rounds_max + 8]u32), // 每一轮过去了几个（屏障出错时轮数会多出来几轮）

    fn run(self: *Gate) void {
        while (#atomic_rmw(&self.tickets, .sub, 1, .seq_cst) > 0) {
            const r = self.barrier.wait() as usize;
            if (r < self.passed.len) _ = #atomic_rmw(&self.passed[r], .add, 1, .relaxed);
        }
    }
};

fn barrier_rounds(a: mem.Allocator) !usize {
    var gate = Gate{};
    var ts: [6]thread.Thread(void) = undefined;
    for i in [0..6) { ts[i] = try thread.spawn(a, .{}, Gate.run, .{&gate}); }
    for i in [0..6) { ts[i].join(); }
    var bad: usize = 0;
    for n, i in gate.passed, [0..) { if (n != (if (i < rounds_max) 3 as u32 else 0)) bad += 1; }
    return bad;
}

pub fn main() !void {
    const a = mem.c_allocator();
    if (try rwlock_rounds(a, 20000)) io.println("rwlock 20000 rounds, reader never left asleep");
    const bad = try barrier_rounds(a);
    if (bad == 0) io.println($"barrier {rounds_max} rounds, every round let exactly 3 through")
    else io.println($"barrier: {bad} rounds let a different number through");
}
