//*
确定性模拟的 Io（std.md 第 3.3 节，第十五批；做法自己定的，思路同 FoundationDB 的模拟、TigerBeetle 的 VOPR、Tokio 的 turmoil）：

    var sim = io.SimIo.init(a, .{ .seed = 7 });
    defer sim.deinit();
    sim.inject(.{ .op = .write, .path = "log", .after = 2, .err = error.no_space });
    try sim.run(serve, .{ sim.io(), a });

和 io.Evented 一样在一个线程上跑有栈协程和无栈任务（同样的代码两边都能跑），不同的是：
- 时间是虚拟的：sleep 挂一个计时器，所有的都在等时时钟直接跳到最早到期的那个（睡一小时也是一下）；run 里 time.Instant.now() 读虚拟的时钟，
  所以看时间的测试（谁先到、等超时、用了多久）在这里跑得快、结果每次一样，能进 CI；
- 就绪的先后：.seed 是 0 时先来先跑，不是 0 时按种子随机挑（换几个种子跑，找依赖先后的错；同一个种子每次一样）；
- 文件在内存里（用户 2026-12-12 定）：open / 读写 / stat / delete / rename / make_dir / read_dir / 文件锁都经 Io 接口落到这里的
  一棵树上，不碰磁盘；put_file 先放好要读的、file_data 看写了什么；路径照 / 和 \ 一样、. 和 .. 规范化，相对路径从根算；
- 能注入故障（inject）：匹配的文件操作前 after 次照常，之后 times 次（0 是一直）返回给的错误。
run_blocking 交来的就地跑；子进程照阻塞版（它的管道是真的句柄，读写照阻塞版做）。
还没有：网络（连接、收发返回 net_failed）、文件监视（access_denied）；别的线程 futex_wake 叫不醒这里等着的。
边界同事件版：run 在 f 返回时返回，还挂着的协程、任务不管；还有没做完的时 deinit 是错；所有的都在等、又没有计时器时是死锁（panic）。
*//

import std.core.mem;
import std.core.math.time;
import std.core.concurrent.co;
import std.core.concurrent.sync;
import std.core.collections.{List, PriorityQueue, HashMap};

// 在这个线程上跑着的模拟（io.current() 给它）
threadlocal var running: ?*SimIo = null;

pub fn running_sim() ?*SimIo {
    return running;
}

const Timer = struct { deadline: u64, seq: u64, op: *SimOp };

fn timer_less(a: *const Timer, b: *const Timer) bool {
    if (a.deadline != b.deadline) return a.deadline < b.deadline;
    return a.seq < b.seq;
}

const Waiter = struct { addr: *const u32, op: *SimOp };

const SimReady = struct { fiber: ?*co.Fiber, frame: ?*anyopaque, task: ?*SimTask };

// 交给模拟跑的一个无栈任务（同事件版的 TaskUnit：取消时连子任务一起）
const SimTask = struct {
    root: *anyopaque,
    canceled: bool,
    wait: ?*SimOp,
    done: *fn (?*anyopaque) void,
    ctx: ?*anyopaque,
    parent: ?*SimTask,
    first_child: ?*SimTask,
    prev: ?*SimTask,
    next: ?*SimTask,
};

// 放在 Op.sys 里的一块：谁在等、在等什么（取消时照它撤）
const SimOp = struct {
    op: *Op,
    fiber: ?*co.Fiber,
    frame: ?*anyopaque,
    task: ?*SimTask,
    timer: bool, // 在睡：取消时作废计时器、马上叫醒
    seq: u64,
};

fn sim_op(op: *Op) *SimOp {
    if (#size_of(SimOp) > #size_of(OpSys)) #compile_error("io.SimIo: SimOp doesn't fit in Op.sys");
    return &op.sys as *SimOp;
}

// 注入的故障匹配哪种操作
pub const FaultOp = enum { open, read, write, stat, delete, rename, make_dir, read_dir, lock, any };

pub const Fault = struct {
    op: FaultOp,
    path: []const u8 = "", // 路径里有这一段的（空是哪个都算；切片要活得比模拟久）
    after: u32 = 0, // 前几次照常
    times: u32 = 1, // 之后失败几次（0 是一直失败）
    err: FsError,
    seen: u32 = 0, // 匹配过几次（内部）
};

pub const SimIo = struct {
    a: mem.Allocator,
    stack_size: usize,
    seed: u64,
    rng: u64,
    now_ns: u64, // 虚拟的时钟
    ready: List(SimReady),
    timers: PriorityQueue(Timer),
    waiters: List(Waiter),
    dead_timers: HashMap(u64, bool), // 被取消了的计时器（按序号）
    faults: List(Fault),
    nodes: HashMap([]const u8, *Node), // 规范化的路径 → 文件 / 目录（键和节点归模拟管）
    handles: HashMap(i64, Handle), // 打开着的内存文件
    orphans: List(*Node), // 删掉了、还有句柄开着的（最后一个句柄关掉时放）
    next_handle: i64,
    live: usize, // spawn / spawn_task 起的还没做完的
    seq: u64,
    cur_task: ?*SimTask,
    steps: u64, // 跑了几步（恢复了几次协程、任务）

    pub const Options = struct {
        seed: u64 = 0, // 0：就绪的先来先跑；别的：按种子随机挑
        stack_size: usize = 256 * 1024, // spawn 起的协程的栈
        start_ns: u64 = 1_000_000_000, // 虚拟的时钟从哪开始
    };

    pub fn init(a: mem.Allocator, opts: Options) SimIo {
        return .{
            .a,
            .stack_size = opts.stack_size,
            .seed = opts.seed,
            .rng = opts.seed,
            .now_ns = opts.start_ns,
            .ready = .{},
            .timers = PriorityQueue(Timer).init(timer_less),
            .waiters = .{},
            .dead_timers = .{},
            .faults = .{},
            .nodes = .{},
            .handles = .{},
            .orphans = .{},
            .next_handle = sim_handles,
            .live = 0,
            .seq = 0,
            .cur_task = null,
            .steps = 0,
        };
    }

    pub fn deinit(self: *SimIo) void {
        if (self.live != 0) #panic("io.SimIo.deinit: coroutines or tasks are still running (wait for their group first)");
        self.ready.deinit(self.a);
        self.timers.deinit(self.a);
        self.waiters.deinit(self.a);
        self.dead_timers.deinit(self.a);
        self.faults.deinit(self.a);
        var hs = self.handles.iter();
        while (hs.next()) |e| mem.free(self.a, e.value.path);
        self.handles.deinit(self.a);
        var it = self.nodes.iter();
        while (it.next()) |e| {
            self.free_node(e.value);
            mem.free(self.a, e.key);
        }
        self.nodes.deinit(self.a);
        for (self.orphans.items) |n| self.free_node(n);
        self.orphans.deinit(self.a);
    }

    pub fn io(self: *SimIo) Io {
        return self as Io;
    }

    // 虚拟的现在
    pub fn now(self: *const SimIo) time.Instant {
        return .{ .ns = self.now_ns };
    }

    // 加一条故障（按加的先后匹配）
    pub fn inject(self: *SimIo, f: Fault) void {
        self.faults.push(self.a, f) catch #panic("io.SimIo: out of memory");
    }

    // 在一个协程里跑 f(args…) 到它返回（同 Evented.run；async fn 当任务跑）；期间 time.Instant.now() 读虚拟的时钟
    pub fn run(self: *SimIo, f: $F, args: $A) ResultOf(F) {
        if (comptime co.is_task(#return_type(F))) {
            if (ResultOf(F) == void) {
                self.run(SimTaskMain(F, A).main, .{ self.io(), self.a, f, args });
            } else {
                return self.run(SimTaskMain(F, A).main, .{ self.io(), self.a, f, args });
            }
        } else {
            var main = co.spawn(.{ .stack_size = 1024 * 1024 }, f, args) catch #panic("io.SimIo.run: out of memory for the main coroutine");
            defer main.deinit();
            const outer = running;
            running = self;
            defer running = outer;
            const clock = time.virtual_clock;
            time.virtual_clock = &self.now_ns;
            defer time.virtual_clock = clock;
            self.push_ready(.{ .fiber = main.fiber.?, .frame = null, .task = null });
            self.loop(main.fiber.?);
            if (#return_type(F) == void) {
                return;
            } else {
                return main.result();
            }
        }
    }

    // 跑就绪的；都在等时时钟跳到最早的计时器、叫醒同一时刻到期的
    fn loop(self: *SimIo, main: *co.Fiber) void {
        while (!main.is_done()) {
            while (self.ready.items.len > 0) {
                const r = self.next_ready();
                self.run_ready(r, main);
            }
            if (main.is_done()) return;
            const first = self.timers.peek() orelse #panic("io.SimIo: everything is waiting and no timer can wake it (a deadlock)");
            if (first.deadline > self.now_ns) self.now_ns = first.deadline;
            while (self.timers.peek()) |t| {
                if (t.deadline > self.now_ns) break;
                _ = self.timers.pop();
                if (self.dead_timers.remove(t.seq) != null) continue; // 被取消时已经叫醒了
                self.wake(t.op);
            }
        }
    }

    // 下一个跑谁：先来先跑，或者按种子随机挑（splitmix64）
    fn next_ready(self: *SimIo) SimReady {
        if (self.seed == 0) return self.ready.remove(0);
        self.rng +%= 0x9e3779b97f4a7c15;
        var z = self.rng;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        z ^= z >> 31;
        return self.ready.remove((z % (self.ready.items.len as u64)) as usize);
    }

    fn run_ready(self: *SimIo, r: SimReady, main: *co.Fiber) void {
        self.steps += 1;
        if (r.fiber) |f| {
            f.resume();
            if (f.is_done() and f != main) {
                self.live -= 1;
                f.destroy();
            }
            return;
        }
        const t = r.task.?;
        self.cur_task = t;
        #coro_resume(r.frame.?);
        self.cur_task = null;
        if (#coro_done(t.root)) {
            self.live -= 1;
            unlink(t);
            const done = t.done;
            const ctx = t.ctx;
            mem.destroy(self.a, t);
            done(ctx);
        }
    }

    fn push_ready(self: *SimIo, r: SimReady) void {
        self.ready.push(self.a, r) catch #panic("io.SimIo: out of memory");
    }

    fn on_sim(self: *SimIo) bool {
        const cur = running orelse return false;
        return cur == self;
    }

    fn me(self: *SimIo) ?*co.Fiber {
        if (!self.on_sim()) return null;
        return co.current();
    }

    // 注入的故障：匹配的第 after 次以后、times 次以内给 err
    fn fault(self: *SimIo, op: FaultOp, path: []const u8) ?FsError {
        for (self.faults.items) |*f| {
            if (f.op != .any and f.op != op) continue;
            if (f.path.len > 0 and path.index_of(f.path) == null) continue;
            f.seen += 1;
            if (f.seen <= f.after) continue;
            if (f.times != 0 and f.seen > f.after + f.times) continue;
            return f.err;
        }
        return null;
    }

    // ---------------------------------------------------------------- 内存里的文件系统

    // 先放好一个文件（缺的上层目录一起建；已经有了就换掉内容）：测试准备要读的
    pub fn put_file(self: *SimIo, path: []const u8, data: []const u8) void {
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        var i: usize = 0;
        while (i < key.len) : (i += 1) { // 上层目录
            if (key[i] != '/' or i == 0) continue;
            if (!self.nodes.contains(key[0..i])) self.add_node(key[0..i], true);
        }
        const n = self.nodes.get(key) orelse blk: {
            self.add_node(key, false);
            break :blk self.nodes.get(key).?;
        };
        n.data.clear();
        n.data.append_slice(self.a, data) catch #panic("io.SimIo: out of memory");
        n.modified_ns = self.stamp();
    }

    // 一个文件现在的内容（没有、是目录是 null）：测试看写了什么
    pub fn file_data(self: *SimIo, path: []const u8) ?[]const u8 {
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        const n = self.nodes.get(key) orelse return null;
        if (n.is_dir) return null;
        return n.data.items;
    }

    fn add_node(self: *SimIo, key: []const u8, is_dir: bool) void {
        const n = mem.create(self.a, Node) catch #panic("io.SimIo: out of memory");
        n.* = .{ .is_dir, .modified_ns = self.stamp() };
        const k = mem.dupe(self.a, u8, key) catch #panic("io.SimIo: out of memory");
        self.nodes.put(self.a, k, n) catch #panic("io.SimIo: out of memory");
    }

    // 上一层是不是在、是目录（根总在）
    fn parent_ok(self: *SimIo, key: []const u8) FsError!void {
        const p = parent(key);
        if (is_root(p)) return;
        const n = self.nodes.get(p) orelse return error.not_found;
        if (!n.is_dir) return error.not_dir;
    }

    fn has_children(self: *SimIo, key: []const u8) bool {
        var it = self.nodes.iter();
        while (it.next()) |e| {
            if (parent(e.key) == key) return true;
        }
        return false;
    }

    fn handle(self: *SimIo, f: File) ?*Handle {
        return self.handles.get_ptr(f.handle);
    }

    fn path_of(self: *SimIo, f: File) []const u8 {
        const h = self.handle(f) orelse return "";
        return h.path;
    }

    // 读：按偏移或者接着位置读，返回读了几个
    fn mem_read(self: *SimIo, h: *Handle, buf: []u8, offset: u64) FsError!usize {
        _ = self;
        if (!h.read) return error.access_denied;
        const data = h.node.data.items;
        const at = if (offset == no_offset) h.pos else offset;
        if (at >= data.len) return 0;
        const n = #min(buf.len, data.len - (at as usize));
        mem.copy(buf[0..n], data[(at as usize) .. (at as usize) + n]);
        if (offset == no_offset) h.pos = at + n;
        return n;
    }

    // 写：append 的接在末尾，别的按偏移或者接着位置写（中间空出来的补 0）
    fn mem_write(self: *SimIo, h: *Handle, src: []const u8, offset: u64) FsError!usize {
        if (!h.write) return error.access_denied;
        const d = &h.node.data;
        const at: usize = if (h.append) d.items.len else if (offset == no_offset) h.pos as usize else offset as usize;
        const end = at + src.len;
        while (d.items.len < end) d.push(self.a, 0) catch return error.no_space;
        mem.copy(d.items[at..end], src);
        if (offset == no_offset) h.pos = end;
        h.node.modified_ns = self.stamp();
        return src.len;
    }

    // ---------------------------------------------------------------- Io 的方法

    pub fn open(self: *SimIo, path: []const u8, opts: OpenOptions) FsError!File {
        if (self.fault(.open, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (is_root(key)) return error.is_dir;
        var n = self.nodes.get(key);
        if (n) |x| {
            if (x.is_dir) return error.is_dir;
            if (opts.create and opts.exclusive) return error.already_exists;
            if (opts.truncate) {
                x.data.clear();
                x.modified_ns = self.stamp();
            }
        } else {
            if (!opts.create) return error.not_found;
            try self.parent_ok(key);
            self.add_node(key, false);
            n = self.nodes.get(key);
        }
        const id = self.next_handle;
        self.next_handle += 1;
        const shown = mem.dupe(self.a, u8, path) catch return error.out_of_memory;
        self.handles.put(self.a, id, .{ .node = n.?, .path = shown, .read = opts.read, .write = opts.write or opts.append, .append = opts.append }) catch {
            mem.free(self.a, shown);
            return error.out_of_memory;
        };
        return .{ .handle = id };
    }

    pub fn close(self: *SimIo, f: File) void {
        const h = self.handle(f) orelse { // 不是这里开的（子进程的管道）
            close_file(f);
            return;
        };
        if (h.lock != null) self.unlock_file(f);
        const n = h.node;
        mem.free(self.a, h.path);
        _ = self.handles.remove(f.handle);
        for (self.orphans.items, 0..) |o, i| { // 删掉了的：最后一个句柄关了就放
            if (o != n or self.open_somewhere(n)) continue;
            _ = self.orphans.swap_remove(i);
            self.free_node(n);
            break;
        }
    }

    // 修改时间：虚拟的现在
    fn stamp(self: *const SimIo) i64 {
        return self.now_ns as i64;
    }

    fn free_node(self: *SimIo, n: *Node) void {
        n.data.deinit(self.a);
        mem.destroy(self.a, n);
    }

    pub fn stat(self: *SimIo, path: []const u8) FsError!Stat {
        if (self.fault(.stat, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (is_root(key)) return .{ .size = 0, .is_dir = true, .modified_ns = 0 };
        const n = self.nodes.get(key) orelse return error.not_found;
        return .{ .size = n.data.items.len as u64, .is_dir = n.is_dir, .modified_ns = n.modified_ns };
    }

    pub fn delete(self: *SimIo, path: []const u8) FsError!void {
        if (self.fault(.delete, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (is_root(key)) return error.access_denied;
        const n = self.nodes.get(key) orelse return error.not_found;
        if (n.is_dir and self.has_children(key)) return error.not_empty;
        const e = self.nodes.remove_entry(key).?;
        mem.free(self.a, e.key);
        if (self.open_somewhere(e.value)) { // 还开着它的句柄照样读写（同 Linux 删掉打开着的文件），关最后一个时才放
            self.orphans.push(self.a, e.value) catch #panic("io.SimIo: out of memory");
        } else {
            self.free_node(e.value);
        }
    }

    pub fn touch(self: *SimIo, path: []const u8) FsError!void {
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        const n = self.nodes.get(key) orelse return error.not_found;
        n.modified_ns = self.stamp();
    }

    // 改名：目标已经有了就换掉（目标是不空的目录时 not_empty）；目录连下面的一起挪
    pub fn rename(self: *SimIo, from: []const u8, to: []const u8) FsError!void {
        if (self.fault(.rename, from)) |e| return e;
        const a = self.a;
        const src = norm(a, from);
        defer mem.free(a, src);
        const dst = norm(a, to);
        defer mem.free(a, dst);
        const n = self.nodes.get(src) orelse return error.not_found;
        if (src == dst) return;
        try self.parent_ok(dst);
        if (self.nodes.get(dst)) |old| {
            if (old.is_dir != n.is_dir) return if (old.is_dir) error.is_dir else error.not_dir;
            if (old.is_dir and self.has_children(dst)) return error.not_empty;
            try self.delete(to);
        }
        var moving: List([]const u8) = .{}; // 它和它下面的（按旧的键）
        defer moving.deinit(a);
        var it = self.nodes.iter();
        while (it.next()) |e| {
            if (e.key == src or (e.key.len > src.len and e.key.starts_with(src) and e.key[src.len] == '/')) moving.push(a, e.key).!;
        }
        for (moving.items) |old_key| {
            const e = self.nodes.remove_entry(old_key).?;
            const k = mem.alloc(a, u8, dst.len + old_key.len - src.len) catch #panic("io.SimIo: out of memory");
            mem.copy(k[0..dst.len], dst);
            mem.copy(k[dst.len..], old_key[src.len..]);
            self.nodes.put(a, k, e.value) catch #panic("io.SimIo: out of memory");
            mem.free(a, e.key);
        }
    }

    pub fn make_dir(self: *SimIo, path: []const u8) FsError!void {
        if (self.fault(.make_dir, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (is_root(key) or self.nodes.contains(key)) return error.already_exists;
        try self.parent_ok(key);
        self.add_node(key, true);
    }

    // 目录里的条目（按名字排，结果每次一样）；名字从 a 分配，用完 free_dir
    pub fn read_dir(self: *SimIo, a: mem.Allocator, path: []const u8) FsError![]DirEntry {
        if (self.fault(.read_dir, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (!is_root(key)) {
            const n = self.nodes.get(key) orelse return error.not_found;
            if (!n.is_dir) return error.not_dir;
        }
        var out: List(DirEntry) = .{};
        errdefer {
            for (out.items) |d| mem.free(a, d.name);
            out.deinit(a);
        }
        var it = self.nodes.iter();
        while (it.next()) |e| {
            if (parent(e.key) != key) continue;
            const name = e.key[(if (key.len == 0) 0 else if (key == "/") 1 else key.len + 1)..];
            const copy = mem.dupe(a, u8, name) catch return error.out_of_memory;
            out.push(a, .{ .name = copy, .is_dir = e.value.is_dir }) catch {
                mem.free(a, copy);
                return error.out_of_memory;
            };
        }
        out.items.sort_by(|x, y| mem.less(x.name, y.name));
        return out.to_owned_slice(a) catch return error.out_of_memory;
    }

    // 文件锁：同一个文件上 exclusive 只有一个、shared 能有几个；wait 时在节点的字上等（futex，别的单元解锁时叫醒）
    pub fn lock_file(self: *SimIo, f: File, kind: LockKind, wait: bool) bool {
        const h = self.handle(f) orelse return if (wait) blocking().lock_file(f, kind, true) else blocking().lock_file(f, kind, false);
        if (self.fault(.lock, h.path) != null) return false;
        if (h.lock) |k| {
            if (k == kind) return true;
            self.unlock_file(f); // 换种类：先放掉自己的
        }
        const n = h.node;
        while (true) {
            const free = if (kind == .exclusive) !n.exclusive and n.shared == 0 else !n.exclusive;
            if (free) break;
            if (!wait) return false;
            const seen = n.lock_seq;
            self.io().futex_wait(&n.lock_seq, seen);
        }
        if (kind == .exclusive) n.exclusive = true else n.shared += 1;
        h.lock = kind;
        return true;
    }

    pub fn unlock_file(self: *SimIo, f: File) void {
        const h = self.handle(f) orelse {
            blocking().unlock_file(f);
            return;
        };
        const k = h.lock orelse return;
        if (k == .exclusive) h.node.exclusive = false else h.node.shared -= 1;
        h.lock = null;
        h.node.lock_seq +%= 1;
        self.futex_wake(&h.node.lock_seq, true);
    }

    // 还有句柄开着这个节点（删掉以后照样能读写）
    fn open_somewhere(self: *SimIo, n: *Node) bool {
        var it = self.handles.iter();
        while (it.next()) |e| {
            if (e.value.node == n) return true;
        }
        return false;
    }

    pub fn spawn(self: *SimIo, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        const f = co.spawn_raw(.{ .stack_size = self.stack_size }, start, ctx) catch return error.out_of_memory;
        self.live += 1;
        self.push_ready(.{ .fiber = f, .frame = null, .task = null });
        return f;
    }

    // 句柄是任务单元的地址加 1（同事件版）；在模拟跑的任务里起的挂在那个任务下面
    pub fn spawn_task(self: *SimIo, frame: *anyopaque, done: *fn (?*anyopaque) void, ctx: ?*anyopaque) SpawnError!?*anyopaque {
        const t = mem.create(self.a, SimTask) catch return error.out_of_memory;
        t.* = .{ .root = frame, .canceled = false, .wait = null, .done, .ctx, .parent = null, .first_child = null, .prev = null, .next = null };
        if (self.on_sim()) {
            if (self.cur_task) |p| {
                t.parent = p;
                t.next = p.first_child;
                if (p.first_child) |c| c.prev = t;
                p.first_child = t;
                t.canceled = p.canceled;
            }
        }
        self.live += 1;
        self.push_ready(.{ .fiber = null, .frame, .task = t });
        return #ptr_from_int(*anyopaque, #int_from_ptr(t) + 1);
    }

    pub fn cancel(self: *SimIo, unit: *anyopaque) void {
        const at = #int_from_ptr(unit);
        if (at & 1 != 0) {
            self.cancel_task(#ptr_from_int(*SimTask, at - 1));
            return;
        }
        const f = unit as *co.Fiber;
        if (f.canceled or f.is_done()) return;
        f.canceled = true;
        if (f.sched) |p| self.cancel_wait(p as *SimOp);
    }

    fn cancel_task(self: *SimIo, t: *SimTask) void {
        if (!t.canceled) {
            t.canceled = true;
            if (t.wait) |w| self.cancel_wait(w);
        }
        var c = t.first_child;
        while (c) |x| {
            const next = x.next;
            self.cancel_task(x);
            c = next;
        }
    }

    // 在睡的作废计时器、马上叫醒（等 futex 的不响应取消）
    fn cancel_wait(self: *SimIo, e: *SimOp) void {
        if (!e.timer) return;
        self.dead_timers.put(self.a, e.seq, true) catch #panic("io.SimIo: out of memory");
        e.op.res = .canceled;
        self.wake(e);
    }

    pub fn futex_wake(self: *SimIo, addr: *const u32, all: bool) void {
        var i: usize = 0;
        while (i < self.waiters.items.len) {
            if (self.waiters.items[i].addr != addr) {
                i += 1;
                continue;
            }
            const w = self.waiters.remove(i);
            self.wake(w.op);
            if (!all) break;
        }
        sync.futex_wake(addr, all); // 不在模拟里等的
    }

    pub fn tcp_listen(self: *SimIo, addr: Address) NetError!Socket {
        _ = self;
        _ = addr;
        return error.net_failed;
    }

    pub fn local_listen(self: *SimIo, path: []const u8) NetError!Socket {
        _ = self;
        _ = path;
        return error.net_failed;
    }

    pub fn udp_bind(self: *SimIo, addr: Address) NetError!Socket {
        _ = self;
        _ = addr;
        return error.net_failed;
    }

    pub fn close_socket(self: *SimIo, s: Socket) void {
        _ = self;
        _ = s;
    }

    pub fn watch_open(self: *SimIo, path: []const u8) FsError!i64 {
        _ = self;
        _ = path;
        return error.access_denied;
    }

    pub fn process_spawn(self: *SimIo, cmd: *const Command) ProcessError!Child {
        _ = self;
        return blocking().process_spawn(cmd);
    }

    pub fn process_kill(self: *SimIo, c: *Child) void {
        _ = self;
        blocking().process_kill(c);
    }

    // ---------------------------------------------------------------- 等的操作

    pub fn submit(self: *SimIo, op: *Op) bool {
        const e = sim_op(op);
        e.* = .{ .op, .fiber = null, .frame = null, .task = null, .timer = false, .seq = 0 };
        if (op.frame) |h| {
            if (self.on_sim()) {
                if (self.cur_task) |t| {
                    if (t.canceled and cancels(op.req)) {
                        op.res = canceled_res(op.req);
                        return false;
                    }
                    e.frame = h;
                    e.task = t;
                    if (!self.start(e)) return false;
                    t.wait = e;
                    return true;
                }
            }
        }
        self.wait_here(e);
        return false;
    }

    // 在模拟的有栈协程里让出；别的线程上（不在模拟里）照阻塞版做
    fn wait_here(self: *SimIo, e: *SimOp) void {
        const op = e.op;
        if (self.me()) |fib| {
            if (fib.canceled and cancels(op.req)) {
                op.res = canceled_res(op.req);
                return;
            }
            e.fiber = fib;
            if (!self.start(e)) return;
            fib.sched = e;
            co.park();
            return;
        }
        if (self.on_sim() and self.cur_task != null) #panic("io.SimIo: a task waited with a blocking call; await the _op version");
        op.res = do_blocking(op.req);
    }

    fn wake(self: *SimIo, e: *SimOp) void {
        if (e.fiber) |f| {
            f.sched = null;
            self.push_ready(.{ .fiber = f, .frame = null, .task = null });
        } else {
            if (e.task) |t| t.wait = null;
            self.push_ready(.{ .fiber = null, .frame = e.frame, .task = e.task });
        }
    }

    // 开始一个操作：要等的返回 true（到时 wake），马上有结果的填好 op.res 返回 false
    fn start(self: *SimIo, e: *SimOp) bool {
        const op = e.op;
        switch (op.req) {
            .sleep => |d| {
                self.seq += 1;
                e.seq = self.seq;
                e.timer = true;
                self.timers.push(self.a, .{ .deadline = self.now_ns +| d.ns, .seq = e.seq, .op = e }) catch #panic("io.SimIo: out of memory");
                op.res = .done;
                return true;
            },
            .futex_wait => |w| {
                op.res = .done;
                if (#atomic_load(w.addr, .acquire) != w.expect) return false;
                self.waiters.push(self.a, .{ .addr = w.addr, .op = e }) catch #panic("io.SimIo: out of memory");
                return true;
            },
            .read => |r| {
                const h = self.handle(r.f) orelse {
                    op.res = do_blocking(op.req); // 不是这里开的（子进程的管道）
                    return false;
                };
                op.res = if (self.fault(.read, h.path)) |err| .{ .n = err } else .{ .n = self.mem_read(h, r.buf, r.offset) };
                return false;
            },
            .write => |w| {
                const h = self.handle(w.f) orelse {
                    op.res = do_blocking(op.req);
                    return false;
                };
                op.res = if (self.fault(.write, h.path)) |err| .{ .n = err } else .{ .n = self.mem_write(h, w.data, w.offset) };
                return false;
            },
            .call, .process_wait => {
                op.res = do_blocking(op.req);
                return false;
            },
            .accept, .connect, .local_accept, .local_connect => op.res = .{ .sock = error.net_failed },
            .recv, .send, .send_to => op.res = .{ .sent = error.net_failed },
            .recv_from => op.res = .{ .dgram = error.net_failed },
            .watch_read => op.res = .{ .n = error.access_denied },
        }
        return false;
    }
};

// 内存里的一个文件或目录
const Node = struct {
    is_dir: bool,
    data: List(u8) = .{},
    modified_ns: i64,
    exclusive: bool = false, // 文件锁
    shared: u32 = 0,
    lock_seq: u32 = 0, // 解锁时加一、叫醒等锁的
};

// 一个打开着的内存文件
const Handle = struct {
    node: *Node,
    path: []u8, // 打开时写的路径（故障按它匹配）
    pos: u64 = 0,
    read: bool,
    write: bool,
    append: bool,
    lock: ?LockKind = null,
};

// 内存文件的句柄从这开始编（避开真的句柄：子进程的管道照样是真的）
const sim_handles: i64 = 0x51_0000_0000;

// 路径规范化：\ 换成 /，去掉 . 和空段，.. 退一层；开头的 / 留着（绝对路径），盘符照留；根是 "" 或 "/"
fn norm(a: mem.Allocator, path: []const u8) []u8 {
    var parts: List([]const u8) = .{};
    defer parts.deinit(a);
    var start: usize = 0;
    for (0 .. path.len + 1) |i| {
        if (i < path.len and path[i] != '/' and path[i] != '\\') continue;
        const s = path[start..i];
        start = i + 1;
        if (s.len == 0 or s == ".") continue;
        if (s == ".." and parts.items.len > 0 and parts.items[parts.items.len - 1] != "..") {
            _ = parts.pop();
            continue;
        }
        parts.push(a, s).!;
    }
    var out: List(u8) = .{};
    if (path.len > 0 and (path[0] == '/' or path[0] == '\\')) out.push(a, '/').!;
    for (parts.items, 0..) |s, i| {
        if (i > 0) out.push(a, '/').!;
        out.append_slice(a, s).!;
    }
    return out.to_owned_slice(a).!;
}

fn parent(key: []const u8) []const u8 {
    var i = key.len;
    while (i > 0) {
        i -= 1;
        if (key[i] == '/') return if (i == 0) "/" else key[0..i];
    }
    return "";
}

fn is_root(key: []const u8) bool {
    return key.len == 0 or key == "/" or (key.len == 2 and key[1] == ':');
}

// 取消时给结果的（同事件版：futex、call、等子进程不响应取消）
fn cancels(req: Req) bool {
    return switch (req) {
        .futex_wait, .call, .process_wait => false,
        else => true,
    };
}

fn unlink(t: *SimTask) void {
    if (t.parent) |p| {
        if (t.prev) |a| {
            a.next = t.next;
        } else {
            p.first_child = t.next;
        }
        if (t.next) |b| b.prev = t.prev;
    }
    var c = t.first_child;
    while (c) |x| {
        x.parent = null;
        c = x.next;
    }
}

// run 收 async fn：主协程把它当任务起起来、等它做完
const SimTaskMain(F: type, A: type) = struct {
    fn main(io: Io, a: mem.Allocator, f: F, args: A) ResultOf(F) {
        const fut = future(io, a, f, args) catch #panic("io.SimIo.run: out of memory for the task");
        if (ResultOf(F) == void) {
            fut.wait();
        } else {
            return fut.wait();
        }
    }
};
