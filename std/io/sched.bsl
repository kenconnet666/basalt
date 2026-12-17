//*
事件版（evented.bsl）和确定性模拟（sim.bsl）共用的调度骨架（2026-12-14 并成一份，用户定的）：无栈任务的单元（结构化的取消、取消的句柄）、
就绪队列的一项、计时器、等 futex 的、跑就绪的一项、叫醒等着的、发起一个操作时在哪等、取消一个单元。
两边不同的留在各自那里：就绪队列（事件版先来先跑，模拟能按种子随机挑）、真的系统调用和模拟的（start）、撤掉在等的（cancel_wait）、
不在循环里时怎么阻塞地做。W 是循环放在 Op.sys 里的那块（EvOp、SimOp）：要有 op、fiber、frame、task 这几个字段
*//

import std.core.mem;
import std.core.co;
import .fs.{canceled_res, cancelable};

//*
交给循环跑的一个无栈任务：根帧、取消的标记、正在等的操作（取消时照它撤）；根帧做完时调 done(ctx)。
结构化的取消：在一个任务里起的任务挂在它下面（parent / 子任务的链表），取消它时连子任务一起取消；子任务做完时摘下来，
父任务先做完的话子任务成了没有父任务的
*//
pub const Task(W: type) = struct {
    root: *anyopaque,
    done: *fn (?*anyopaque) void,
    ctx: ?*anyopaque,
    canceled: bool = false,
    wait: ?*W = null,
    parent: ?*Self = null,
    first_child: ?*Self = null,
    prev: ?*Self = null, // 同一个父任务的子任务链表
    next: ?*Self = null,

    // 新的任务单元：在 parent 里起的挂在它下面（它已经取消了的话，起来的也是取消了的）
    pub fn create(a: mem.Allocator, root: *anyopaque, done: *fn (?*anyopaque) void, ctx: ?*anyopaque, parent: ?*Self) !*Self {
        const t = try mem.create(a, Self);
        t.* = .{ .root, .done, .ctx };
        if (parent != null) {
            t.parent = parent;
            t.next = parent.first_child;
            if (parent.first_child) |c| c.prev = t;
            parent.first_child = t;
            t.canceled = parent.canceled;
        }
        return t;
    }

    // 取消用的句柄：有栈协程是 Fiber 的地址，任务单元是它的地址加 1（都至少按 8 对齐）
    pub fn handle(self: *Self) *anyopaque {
        return #ptr_from_int(*anyopaque, #int_from_ptr(self) + 1);
    }

    // 句柄是任务单元的给出它，是有栈协程的给 null
    pub fn of(unit: *anyopaque) ?*Self {
        const at = #int_from_ptr(unit);
        if (at & 1 == 0) return null;
        return #ptr_from_int(*Self, at - 1);
    }

    // 做完：从父任务的子任务链表里摘下来；它自己的子任务成了没有父任务的
    pub fn unlink(self: *Self) void {
        if (self.parent) |p| {
            if (self.prev) |a| {
                a.next = self.next;
            } else {
                p.first_child = self.next;
            }
            if (self.next) |b| b.prev = self.prev;
        }
        var c = self.first_child;
        while (c) |x| {
            x.parent = null;
            c = x.next;
        }
    }

    // 取消它和它下面的子任务（一路往下）：还没取消的置上标记，在等的交给 cancel_wait 撤
    pub fn cancel(self: *Self, cancel_wait: Fn(*W) void) void {
        if (!self.canceled) {
            self.canceled = true;
            if (self.wait) |w| cancel_wait(w);
        }
        var c = self.first_child;
        while (c) |x| {
            const next = x.next; // 取消可能叫醒它，但它做完要轮到它跑才摘：先拿下一个
            x.cancel(cancel_wait);
            c = next;
        }
    }
};

// 就绪队列里的一项：一个有栈协程，或者一个无栈任务停着的帧（和它的任务单元）
pub const Ready(W: type) = struct {
    fiber: ?*co.Fiber = null,
    frame: ?*anyopaque = null,
    task: ?*Task(W) = null,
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

// 跑就绪的一项：有栈协程恢复它（做完了收掉）；任务恢复它停着的帧（cur_task 这时指着它），根帧做完了收掉任务单元、调它的 done。
// 收掉的时候 live 减一
pub fn run(W: type, a: mem.Allocator, r: Ready(W), main: *co.Fiber, cur_task: *?*Task(W), live: *usize) void {
    if (r.fiber) |f| {
        f.resume();
        if (f.is_done() and f != main) {
            live.* -= 1;
            f.destroy();
        }
        return;
    }
    const t = r.task.!;
    cur_task.* = t;
    #coro_resume(r.frame.!);
    cur_task.* = null;
    if (#coro_done(t.root)) {
        live.* -= 1;
        t.unlink();
        const done = t.done;
        const ctx = t.ctx;
        mem.destroy(a, t);
        done(ctx);
    }
}

// 等 e 的那一方的就绪项（e 做完了）：有栈协程清掉它在等的，任务清掉单元在等的
pub fn woken(W: type, e: *W) Ready(W) {
    if (e.fiber) |f| {
        f.sched = null;
        return .{ .fiber = f };
    }
    if (e.task) |t| t.wait = null;
    return .{ .frame = e.frame, .task = e.task };
}

// 发起 e 的操作：op 带着停着的帧、又有在循环里跑着的任务（task）时，那个任务挂起等它——任务已经取消了、操作响应取消的直接给 canceled；
// 发起了、要等的记下任务在等它，返回 true（做完时接着跑那个任务）。别的交给 here（在调用的地方等完），返回 false
pub fn submit(W: type, e: *W, task: ?*Task(W), start: Fn(*W) bool, here: Fn(*W) void) bool {
    const op = e.op;
    if (op.frame) |h| {
        if (task != null) {
            if (task.canceled and cancelable(op.req)) {
                op.res = canceled_res(op.req);
                return false;
            }
            e.frame = h;
            e.task = task;
            if (!start(e)) return false;
            task.wait = e;
            return true;
        }
    }
    here(e);
    return false;
}

// 在循环的有栈协程 fib 里等 e：取消了、操作响应取消的直接给 canceled；不然发起，要等的让出（做完时叫醒）。
// 不在协程里（fib 是 null）给 false：由循环阻塞地做
pub fn park(W: type, e: *W, fib: ?*co.Fiber, start: Fn(*W) bool) bool {
    const f = fib;
    if (f == null) return false;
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

// 取消一个单元（句柄：有栈协程或者任务单元）：置上标记，在等的交给 cancel_wait 撤；任务连子任务一起（已经取消了的不再走）
pub fn cancel(W: type, unit: *anyopaque, cancel_wait: Fn(*W) void) void {
    if (Task(W).of(unit)) |t| {
        if (!t.canceled) t.cancel(cancel_wait);
        return;
    }
    const f = unit as *co.Fiber;
    if (f.canceled or f.is_done()) return;
    f.canceled = true;
    if (f.sched) |p| cancel_wait(p as *W);
}
