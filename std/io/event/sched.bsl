//*
事件版（evented.bsl）和确定性模拟（sim.bsl）共用的调度骨架（2026-12-14 并成一份，用户定的）：就绪队列的一项、计时器、等 futex 的、
跑就绪的一项、叫醒等着的、在协程里等一个操作、取消一个协程。并发的单元都是有栈协程（用户 2026-12-17 定只留有栈协程）。
两边不同的留在各自那里：就绪队列（事件版先来先跑，模拟能按种子随机挑）、真的系统调用和模拟的（start）、撤掉在等的（cancel_wait）、
不在循环里时怎么阻塞地做。W 是循环放在 Op.sys 里的那块（EvOp、SimOp）：要有 op、fiber 这两个字段
*//

import std.core.co;
import std.core.collections.{RawList};
import std.thread.sync;
import ..fs.{canceled_res, cancelable};

// 就绪队列里的一项：一个有栈协程
pub const Ready = struct {
    fiber: *co.Fiber,
};

// 在睡的：到期的先叫醒，一样时先睡的先
pub const Timer(W: type) = struct {
    deadline: u64,
    seq: u64,
    op: *W,

    pub fn less(a: *const Self, b: *const Self) bool {
        if (a.deadline != b.deadline) return a.deadline < b.deadline;
        return a.seq < b.seq;
    }
};

// 在等 futex 的
pub const Waiter(W: type) = struct { addr: *const u32, op: *W };

// futex_wake：等 addr 的从 list 里拿掉、交给 wake（all 是假时只叫醒一个）；不在循环里等的照系统的 futex 叫醒（事件版、模拟共用）
pub fn wake_waiters(W: type, list: *RawList(Waiter(W)), addr: *const u32, all: bool, wake: Fn(*W) void) void {
    var i: usize = 0;
    while (i < list.items.len) {
        if (list.items[i].addr != addr) {
            i += 1;
            continue;
        }
        wake(list.remove(i).op);
        if (!all) break;
    }
    sync.futex_wake(addr, all);
}

// 取消了的 e 在等能取消的 futex：从 list 里拿掉、结果记成 canceled，给 true（交给调用方叫醒）；不是的给 false，接着等
pub fn give_up(W: type, list: *RawList(Waiter(W)), e: *W) bool {
    const w = if (e.op.req is .futex_wait x) x else return false;
    if (!w.cancelable or !stop_waiting(W, list, e)) return false; // 刚叫醒、还没轮到它跑：当是叫醒的
    e.op.res = .canceled;
    return true;
}

// e 不等 futex 了（取消了、到时间了）：从 list 里拿掉；已经叫醒了、不在里面的给 false
pub fn stop_waiting(W: type, list: *RawList(Waiter(W)), e: *W) bool {
    const i = list.items.index_where(|x| => x.op == e) ?? return false;
    _ = list.remove(i);
    return true;
}

// 跑就绪的一项：恢复它，做完了（不是主协程的）收掉、live 减一
pub fn run(r: Ready, main: *co.Fiber, live: *usize) void {
    const f = r.fiber;
    f.resume();
    if (f.is_done() and f != main) {
        live.* -= 1;
        f.destroy();
    }
}

// 等 e 的那个协程（e 做完了）：清掉它在等的，给出它的就绪项
pub fn woken(W: type, e: *W) Ready {
    const f = e.fiber.!;
    f.sched = null;
    return .{ .fiber = f };
}

// 在循环的有栈协程 fib 里等 e：取消了、操作响应取消的直接给 canceled；不然发起，要等的让出（做完时叫醒）。
// 不在协程里（fib 是 null）给 false：由循环阻塞地做
pub fn park(W: type, e: *W, fib: ?*co.Fiber, start: Fn(*W) bool) bool {
    const f = fib ?? return false;
    sync.check_free_to_wait();
    const op = e.op;
    if (f.canceled and cancelable(op.req)) {
        op.res = canceled_res(op.req);
        return true;
    }
    e.fiber = f;
    if (!start(e)) return true;
    f.sched = e;
    co.park();
    return true;
}

// 取消一个协程（Io.spawn 给的句柄）：置上标记，在等的交给 cancel_wait 撤
pub fn cancel(W: type, unit: *anyopaque, cancel_wait: Fn(*W) void) void {
    const f = unit as *co.Fiber;
    if (f.canceled or f.is_done()) return;
    f.canceled = true;
    if (f.sched) |p| cancel_wait(p as *W);
}
