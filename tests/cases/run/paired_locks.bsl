// 成对操作由库负责，return 只结束这次回调。
// #release
// #output: locks 10 2 14
import std.io;
import std.thread.sync;

fn increment(counter: *sync.Locked(u32)) void {
    counter.with_lock(|count| => {
        if (count.* >= 10) {
            return;
        }
        count.* += 1;
    });
}

pub fn main() anyerror!void {
    var counter = sync.Locked(u32){ .value = 9 };
    increment(&counter);
    increment(&counter);
    if (!counter.l.try_lock_raw()) {
        return error.locked;
    }
    counter.l.unlock();
    var seen: u32 = 0;
    counter.with_lock(|_| => {
        seen += 1;
    });
    var mutex = sync.Mutex{};
    mutex.with_lock(|| => {
        seen += 1;
        return;
    });
    if (!mutex.try_lock_raw()) {
        return error.locked;
    }
    mutex.unlock();

    var rw = sync.RwLocked(u32){ .value = 1 };
    rw.with_write(|v| => {
        v.* += 1;
    });
    var visits: u32 = 0;
    rw.with_read(|v| => {
        visits = v.*;
    });

    var spin = sync.SpinLock{};
    var ticket = sync.TicketLock{};
    var byte = sync.ByteLock{};
    var recursive = sync.RecursiveMutex{};
    var queue = sync.QueueLock{};
    var flags: u32 = 0;
    for _ in [0..2) {
        spin.with_lock(|| => { visits += 1; });
        ticket.with_lock(|| => { visits += 1; });
        byte.with_lock(|| => { visits += 1; });
        recursive.with_lock(|| => { visits += 1; });
        queue.with_lock(|| => { visits += 1; });
        sync.BitLock(u32, 31).with_lock(&flags, || => { visits += 1; });
    }
    if (flags != 0 or counter.value != 10 or seen != 2 or visits != 14) {
        return error.count;
    }
    io.println($"locks {counter.value} {seen} {visits}");
}
