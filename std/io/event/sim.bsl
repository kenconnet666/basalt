//*
确定性模拟的 Io（std.md 第 3.3 节，第十五批；做法自己定的，思路同 FoundationDB 的模拟、TigerBeetle 的 VOPR、Tokio 的 turmoil）：

    var sim = io.SimIo.init(a, .{ .seed = 7 });
    // 用完后调用 sim.deinit()，提前返回也要释放。
    sim.inject(.{ .op = .write, .path = "log", .after = 2, .err = error.no_space });
    try sim.run(serve, .{ sim.io(), a });

和 io.Evented 一样在一个线程上跑有栈协程（同样的代码两边都能跑），不同的是：
- 时间是虚拟的：sleep 挂一个计时器，所有的都在等时时钟直接跳到最早到期的那个（睡一小时也是一下）；run 里 time.Instant.now() 读虚拟的时钟，
  所以看时间的测试（谁先到、等超时、用了多久）在这里跑得快、结果每次一样，能进 CI；
- 就绪的先后：.seed 是 0 时先来先跑，不是 0 时按种子随机挑（换几个种子跑，找依赖先后的错；同一个种子每次一样）；
- 文件在内存里（用户 2026-12-12 定）：open / 读写 / stat / delete / rename / make_dir / read_dir / 文件锁都经 Io 接口落到这里的
  一棵树上，不碰磁盘；put_file 先放好要读的、file_data 看写了什么；路径照 / 和 \ 一样、. 和 .. 规范化，相对路径从根算；
- 网络在内存里（simnet.bsl）：.latency、.jitter、.loss；几台机器（host）、断线（cut / heal）、停电（crash / restart）；
- 能注入故障（inject）：匹配的操作前 after 次照常，之后 times 次（0 是一直）返回给的错误。
run_blocking 交来的就地跑；子进程照阻塞版（它的管道是真的句柄，读写照阻塞版做）。
还没有：文件监视（access_denied）；别的线程 futex_wake 叫不醒这里等着的。
边界同事件版：run 在 f 返回时返回，还挂着的协程不管；还有没做完的时 deinit 是错；所有的都在等、又没有计时器时是死锁（panic）。
*//

import std.core.mem;
import .sched;
import std.core.time;
import std.core.co;
import std.core.collections.{List, HashMap, PriorityQueue, RawList};
import std.thread.sync;
import ..fs.{DirEntry, File, Io, LockKind, Op, OpSys, OpenOptions, Stat, no_offset};
import ..net.{Address, Simulated, Socket, set_simulated};
import ..process.{Child, Command};
import ..fs.{blocking, close_file, do_blocking};

// 在这个线程上跑着的模拟（io.current() 给它）
threadlocal var running: ?*SimIo = null;

pub fn running_sim() ?*SimIo {
    return running;
}

// 计时器、等 futex 的、就绪队列的一项：和事件版共用的调度骨架（sched.bsl）
const Timer = sched.Timer(SimOp);
const Waiter = sched.Waiter(SimOp);
const SimReady = sched.Ready;

// 放在 Op.sys 里的一块：谁在等、在等什么（取消时照它撤）
pub const SimOp = struct {
    op: *Op,
    fiber: ?*co.Fiber,
    host: ?*SimHost, // 从哪台机器的 Io 来的
    timer: bool = false, // 有计时器：在睡，或者限时的收发
    seq: u64 = 0,
    sock: i64 = 0, // 在等哪个套接字
};

fn sim_op(op: *Op) *SimOp {
    if (#size_of(SimOp) > #size_of(OpSys)) #compile_error("io.SimIo: SimOp doesn't fit in Op.sys");
    return &op.sys as *SimOp;
}

const commit_every = 5_000_000_000; // 文件系统隔多久自己提交一次新建、改名这些（纳秒）
const sector = 512; // 盘一次写一个扇区：断电时一个扇区要么是新的、要么是旧的

// 注入的故障匹配哪种操作（后四种是套接字的）
pub const FaultOp = enum {
    open, read, write, stat, delete, rename, make_dir, read_dir, lock, sync, connect, accept, recv, send, any
};

pub const Fault = struct {
    op: FaultOp,
    // 路径里有这一段的（空是哪个都算；切片要活得比模拟久）。机器 db 的文件是 /hosts/db/…；套接字看对面的地址和机器名，"10.0.0.1:80 db"
    path: []const u8 = "",
    after: u32 = 0, // 前几次照常
    times: u32 = 1, // 之后失败几次（0 是一直失败）
    err: anyerror,
    seen: u32 = 0, // 匹配过几次（内部）
};

// 一步新建、改名、删除：key 是改过以后（删掉的是原来）的路径
const Change = struct { at: u64, key: []u8, what: ChangeKind };

const ChangeKind = union(enum) { made, gone: *Node, moved: struct { from: []u8, replaced: ?*Node } };

pub const SimIo = struct {
    a: mem.Allocator,
    stack_size: usize,
    seed: u64,
    rng: u64,
    now_ns: u64, // 虚拟的时钟
    wall: i64, // now_ns 是 0 时墙上是哪一刻（1970 年起的毫秒）
    ready: RawList(SimReady),
    timers: PriorityQueue(Timer),
    waiters: RawList(Waiter),
    dead_timers: HashMap(u64, bool), // 被取消了的计时器（按序号）
    faults: RawList(Fault),
    nodes: HashMap([]const u8, *Node), // 规范化的路径 → 文件 / 目录（键和节点归模拟管）
    handles: HashMap(i64, Handle), // 打开着的内存文件
    orphans: RawList(*Node), // 删掉了、还有句柄开着的（最后一个句柄关掉时放）
    changes: RawList(Change) = .{}, // 新建、改名、删除，还没落到盘上的那几步
    next_handle: i64,
    live: usize, // spawn 起的还没做完的
    seq: u64,
    steps: u64, // 跑了几步（恢复了几次协程）
    net: SimNet,
    hosts: RawList(*SimHost),

    pub const Options = struct {
        seed: u64 = 0, // 0：就绪的先来先跑；别的：按种子随机挑
        stack_size: usize = co.roomy_stack, // spawn 起的协程的栈（用到的页才占内存）
        start_ns: u64 = 1_000_000_000, // 虚拟的时钟从哪开始
        start_at: time.DateTime = .{ .year = 2026, .month = 1, .day = 1 }, // 那时墙上是哪一刻：DateTime.now_utc() 跟着走
        latency: time.Duration = comptime .from_ms(1), // 网上的一段话在路上多久
        jitter: time.Duration = comptime .from_ms(0), // 再随机多 0 到这么久（数据报会晚发先到）
        loss: f64 = 0.0, // 数据报丢掉几成（0.1 是一成）；连接的不丢
    };

    pub fn init(a: mem.Allocator, opts: Options) SimIo {
        return .{
            .a,
            .stack_size = opts.stack_size,
            .seed = opts.seed,
            .rng = opts.seed,
            .now_ns = opts.start_ns,
            .wall = opts.start_at.to_unix() * 1000 - (opts.start_ns / 1_000_000) as i64,
            .ready = .{},
            .timers = PriorityQueue(Timer).init(Timer.less),
            .waiters = .{},
            .dead_timers = .{},
            .faults = .{},
            .nodes = .{},
            .handles = .{},
            .orphans = .{},
            .next_handle = sim_handles,
            .live = 0,
            .seq = 0,
            .steps = 0,
            .net = SimNet.init(a, opts.latency, opts.jitter, opts.loss, opts.seed, opts.start_ns),
            .hosts = .{},
        };
    }

    pub fn deinit(self: *SimIo) void {
        if (self.live != 0) #panic("io.SimIo.deinit: coroutines are still running (wait for their group first)");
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
        for *c in self.changes.items { self.forget(c); }
        self.changes.deinit(self.a);
        for n in self.orphans.items { self.free_node(n); }
        self.orphans.deinit(self.a);
        self.net.deinit();
        for h in self.hosts.items { mem.destroy(self.a, h); }
        self.hosts.deinit(self.a);
    }

    pub fn io(self: *SimIo) Io {
        return self as Io;
    }

    /// 一台机器：有自己的地址（10.0.0.1 起）和磁盘，名字能当主机名用。它的 Io 给在它上面跑的程序
    @also_called("node", "add_host", "machine")
    pub fn host(self: *SimIo, name: []const u8) *SimHost {
        if (name.len == 0 or self.net.machine(name) != null) #panic("io.SimIo.host: give every host its own name");
        const m = self.net.add_machine(name);
        if (!self.nodes.contains("/hosts")) self.add_node("/hosts", true);
        self.add_node(m.root, true);
        return self.add_host(m);
    }

    pub fn add_host(self: *SimIo, m: *Machine) *SimHost {
        const h = mem.create(self.a, SimHost);
        h.* = .{ .sim = self, .machine = m };
        self.hosts.push(self.a, h);
        return h;
    }

    /// 两台机器之间的线断了：连着的那些话到不了，数据报丢了
    @also_called("partition", "disconnect")
    pub fn cut(self: *SimIo, x: *const SimHost, y: *const SimHost) void {
        self.net.cut(x.machine, y.machine);
    }

    /// 又接上了：连接的那些话接着送（最多晚一秒，照重发的样子）
    @also_called("repair", "reconnect")
    pub fn heal(self: *SimIo, x: *const SimHost, y: *const SimHost) void {
        self.net.heal(x.machine, y.machine);
    }

    // 机器停了（SimHost.crash / kill）：它在等的都是 canceled，套接字、开着的文件都没了；停电的连没落盘的一起
    pub fn stop_host(self: *SimIo, h: *SimHost, power: bool) void {
        self.net.stop(h.machine, power);
        for t in self.timers.items {
            if (!self.dead_timers.contains(t.seq) and t.op.host == h and t.op.sock == 0) self.cancel_wait(t.op);
        }
        self.close_under(h.machine.root);
        if (power) self.unsynced(h.machine.root);
    }

    // 虚拟的现在
    pub fn now(self: *const SimIo) time.Instant {
        return .{ .ns = self.now_ns };
    }

    // 加一条故障（按加的先后匹配）
    pub fn inject(self: *SimIo, f: Fault) void {
        self.faults.push(self.a, f);
    }

    // 在一个协程里跑 f(args…) 到它返回（同 Evented.run）；期间 time.Instant.now()、DateTime.now_utc() 读虚拟的时钟
    pub fn run(self: *SimIo, f: $F, @like(F) args: $A = .{}) #return_type(F) {
        var main = co.spawn(.{ .stack_size = #max(co.roomy_stack, 1024 * 1024) }, f, args) catch mem.out_of_memory();
        defer main.deinit();
        const outer = running;
        running = self;
        defer running = outer;
        const locks = sync.enter_loop();
        defer sync.leave_loop(locks);
        const clock = time.virtual_clock;
        time.virtual_clock = &self.now_ns;
        defer time.virtual_clock = clock;
        const wall = time.virtual_wall;
        time.virtual_wall = self.wall;
        defer time.virtual_wall = wall;
        const sockets = set_simulated(&self.net as Simulated);
        defer _ = set_simulated(sockets);
        self.push_ready(.{ .fiber = main.fiber.! });
        self.loop(main.fiber.!);
        if (#return_type(F) == void) {
            return;
        } else {
            return main.result();
        }
    }

    // 跑就绪的；都在等时时钟跳到最早的计时器、叫醒同一时刻到期的
    fn loop(self: *SimIo, main: *co.Fiber) void {
        while (true) {
            self.wake_sockets();
            while (self.ready.items.len > 0) {
                const r = self.next_ready();
                self.run_ready(r, main);
                self.wake_sockets();
            }
            if (main.is_done()) return;
            while (self.timers.peek()) |t| { // 取消了的不算：时钟别为它们往前跳
                if (self.dead_timers.remove(t.seq) == null) break;
                self.timers.pop();
            }
            const timer = if (self.timers.peek()) |t| t.deadline else null as ?u64;
            const packet = self.net.next_at();
            if (timer == null and packet == null) self.deadlock();
            self.now_ns = #max(self.now_ns, #min(timer ?? packet.!, packet ?? timer.!));
            self.net.advance(self.now_ns);
            self.wake_sockets(); // 正好到时间的那一刻收到了：算收到
            while (self.timers.peek()) |t| {
                if (t.deadline > self.now_ns) break;
                self.timers.pop();
                if (self.dead_timers.remove(t.seq) != null) continue; // 被取消时已经叫醒了
                if (t.op.sock == 0) {
                    _ = sched.stop_waiting(SimOp, &self.waiters, t.op); // 限时等锁那类的字
                    self.wake(t.op);
                    continue;
                }
                t.op.timer = false;
                self.net.give_up(t.op, error.timed_out);
            }
        }
    }

    // 套接字的操作有了结果的：叫醒，限时的计时器作废
    fn wake_sockets(self: *SimIo) void {
        for e in self.net.done.items {
            if (e.timer) self.dead_timers.put(self.a, e.seq, true);
            self.wake(e);
        }
        self.net.done.clear();
    }

    fn deadlock(self: *SimIo) noreturn {
        var said = List(u8).init(self.a);
        said.append_slice("io.SimIo: everything is waiting and no timer can wake it (a deadlock)");
        if (self.waiters.items.len > 0) said.print($"; {self.waiters.items.len} on locks, groups or futures");
        self.net.describe(&said);
        #panic(said.to_owned_slice());
    }

    // 下一个跑谁：先来先跑，或者按种子随机挑
    fn next_ready(self: *SimIo) SimReady {
        if (self.seed == 0) return self.ready.remove(0);
        return self.ready.remove((scramble(&self.rng) % (self.ready.items.len as u64)) as usize);
    }

    fn run_ready(self: *SimIo, r: SimReady, main: *co.Fiber) void {
        self.steps += 1;
        sched.run(r, main, &self.live);
    }

    fn push_ready(self: *SimIo, r: SimReady) void {
        self.ready.push(self.a, r);
    }

    fn on_sim(self: *SimIo) bool {
        const cur = running ?? return false;
        return cur == self;
    }

    fn me(self: *SimIo) ?*co.Fiber {
        if (!self.on_sim()) return null;
        return co.current();
    }

    // 注入的故障：匹配的第 after 次以后、times 次以内给 err
    fn fault(self: *SimIo, op: FaultOp, path: []const u8) ?anyerror {
        for *f in self.faults.items {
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
        var i: usize = 0;
        while (i < key.len) : (i += 1) { // 上层目录
            if (key[i] != '/' or i == 0) continue;
            if (!self.nodes.contains(key[0..i])) self.add_node(key[0..i], true);
        }
        var n: *Node = undefined;
        if (self.nodes.get(key)) |existing| n = existing else {
            self.add_node(key, false);
            n = self.nodes.get(key).!;
        }
        n.data.clear();
        n.data.append_slice(self.a, data);
        n.modified_ns = self.stamp();
        mem.free(self.a, key);
    }

    // 一个文件现在的内容（没有、是目录是 null）：测试看写了什么
    pub fn file_data(self: *SimIo, path: []const u8) ?[]const u8 {
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        const n = self.nodes.get(key) ?? return null;
        if (n.is_dir) return null;
        return n.data.items;
    }

    fn add_node(self: *SimIo, key: []const u8, is_dir: bool) void {
        const n = mem.create(self.a, Node);
        n.* = .{ .is_dir, .modified_ns = self.stamp() };
        const k = mem.dupe(self.a, u8, key);
        self.nodes.put(self.a, k, n);
    }

    // 上一层是不是在、是目录（根总在）
    fn parent_ok(self: *SimIo, key: []const u8) !void {
        const p = parent(key);
        if (is_root(p)) return;
        const n = self.nodes.get(p) ?? return error.not_found;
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
        const h = self.handle(f) ?? return "";
        return h.path;
    }

    // 读：按偏移或者接着位置读，返回读了几个
    fn mem_read(self: *SimIo, h: *Handle, buf: []u8, offset: u64) !usize {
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
    fn mem_write(self: *SimIo, h: *Handle, src: []const u8, offset: u64) !usize {
        if (!h.write) return error.access_denied;
        const d = &h.node.data;
        const at: usize = if (h.append) d.items.len else if (offset == no_offset) h.pos as usize else offset as usize;
        const end = at + src.len;
        if (d.items.len < end) d.resize(self.a, end, 0);
        mem.copy(d.items[at..end], src);
        if (offset == no_offset) h.pos = end;
        h.node.modified_ns = self.stamp();
        return src.len;
    }

    // ---------------------------------------------------------------- Io 的方法

    pub fn open(self: *SimIo, path: []const u8, opts: OpenOptions) !File {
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
            self.record(key, .made);
            n = self.nodes.get(key);
        }
        const id = self.next_handle;
        self.next_handle += 1;
        const shown = mem.dupe(self.a, u8, path);
        self.handles.put(self.a, id, .{
            .node = n.!,
            .path = shown,
            .read = opts.read,
            .write = opts.write or opts.append,
            .append = opts.append
        });
        return .{ .handle = id, .positional = opts.positional };
    }

    pub fn close(self: *SimIo, f: File) void {
        const h = self.handle(f);
        if (h == null) { // 不是这里开的（子进程的管道）；断电时作废了的不管
            if (!is_ours(f)) close_file(f);
            return;
        }
        if (h.lock != null) self.unlock_file(f);
        const n = h.node;
        mem.free(self.a, h.path);
        self.handles.remove(f.handle);
        for o, i in self.orphans.items, [0..) { // 删掉了的：最后一个句柄关了就放
            if (o != n or self.open_somewhere(n)) continue;
            self.orphans.swap_remove(i);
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
        n.synced.deinit(self.a);
        mem.destroy(self.a, n);
    }

    pub fn stat(self: *SimIo, path: []const u8) !Stat {
        if (self.fault(.stat, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (is_root(key)) return .{ .size = 0, .is_dir = true, .modified_ns = 0 };
        const n = self.nodes.get(key) ?? return error.not_found;
        return .{ .size = n.data.items.len as u64, .is_dir = n.is_dir, .modified_ns = n.modified_ns };
    }

    pub fn delete(self: *SimIo, path: []const u8) !void {
        if (self.fault(.delete, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (is_root(key)) return error.access_denied;
        const n = self.nodes.get(key) ?? return error.not_found;
        if (n.is_dir and self.has_children(key)) return error.not_empty;
        self.record(key, .{ .gone = self.take(key) });
    }

    // 模拟的树里没有链接：规整过的路径就是实际的位置；不在是 not_found
    pub fn real_path(self: *SimIo, a: mem.Allocator, path: []const u8) ![]u8 {
        const key = norm(a, path);
        if (!is_root(key) and !self.nodes.contains(key)) {
            mem.free(a, key);
            return error.not_found;
        }
        return key;
    }

    pub fn touch(self: *SimIo, path: []const u8, at: ?i64) !void {
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        const n = self.nodes.get(key) ?? return error.not_found;
        n.modified_ns = at ?? self.stamp();
    }

    // 改名：目标已经有了就换掉（目标是不空的目录时 not_empty）；目录连下面的一起挪
    pub fn rename(self: *SimIo, from: []const u8, to: []const u8) !void {
        if (self.fault(.rename, from)) |e| return e;
        const a = self.a;
        const src = norm(a, from);
        defer mem.free(a, src);
        const dst = norm(a, to);
        defer mem.free(a, dst);
        const n = self.nodes.get(src) ?? return error.not_found;
        if (src == dst) return;
        try self.parent_ok(dst);
        var replaced: ?*Node = null;
        if (self.nodes.get(dst)) |old| {
            if (old.is_dir != n.is_dir) return if (old.is_dir) error.is_dir else error.not_dir;
            if (old.is_dir and self.has_children(dst)) return error.not_empty;
            replaced = self.take(dst);
        }
        self.move(src, dst);
        self.record(dst, .{ .moved = .{ .from = mem.dupe(a, u8, src), .replaced } });
    }

    // 它和它下面的键都换掉
    fn move(self: *SimIo, src: []const u8, dst: []const u8) void {
        const a = self.a;
        var moving = List([]const u8).init(a);
        defer moving.deinit();
        var it = self.nodes.iter();
        while (it.next()) |e| { if (e.key == src or is_under(e.key, src)) moving.push(e.key); }
        for old_key in moving.items {
            const e = self.nodes.remove_entry(old_key).!;
            const k = mem.alloc(a, u8, dst.len + old_key.len - src.len);
            mem.copy(k[0..dst.len], dst);
            mem.copy(k[dst.len..], old_key[src.len..]);
            self.nodes.put(a, k, e.value);
            mem.free(a, e.key);
        }
    }

    fn take(self: *SimIo, key: []const u8) *Node {
        const e = self.nodes.remove_entry(key).!;
        mem.free(self.a, e.key);
        return e.value;
    }

    // 名字没了的：还开着它的句柄照样读写（同 Linux 删掉打开着的文件），关最后一个时才放
    fn drop(self: *SimIo, n: *Node) void {
        if (self.open_somewhere(n)) self.orphans.push(self.a, n) else self.free_node(n);
    }

    // ---------------------------------------------------------------- 名字几时落到盘上

    // 新建、改名、删除按先后记着：那块盘上哪个文件、哪个文件夹 sync 了，它以前的就都算数（日志文件系统是这样：一次提交连着前面的）；
    // 五秒以前的也算（它们隔几秒自己提交一次）。断电时还没算数的，只有前面几步在（种子是 0 时都不在）
    fn record(self: *SimIo, key: []const u8, what: ChangeKind) void {
        const old = self.changes.items.index_where(|c| => c.at + commit_every > self.now_ns) ?? self.changes.items.len;
        const over = #max(old, self.changes.items.len -| 4095);
        for *c in self.changes.items[0..over] { self.forget(c); }
        self.changes.remove_range(0, over);
        self.changes.push(self.a, .{ .at = self.now_ns, .key = mem.dupe(self.a, u8, key), .what });
    }

    fn commit(self: *SimIo, path: []const u8) void {
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        var kept: usize = 0;
        for c in self.changes.items {
            if (disk_of(c.key) != disk_of(key)) {
                self.changes.items[kept] = c;
                kept += 1;
            } else self.forget(&c);
        }
        self.changes.items = self.changes.items[0..kept];
    }

    fn forget(self: *SimIo, c: *const Change) void {
        mem.free(self.a, c.key);
        switch (c.what) {
            .made => {},
            .gone => |n| self.drop(n),
            .moved => |m| {
                mem.free(self.a, m.from);
                if (m.replaced) |n| self.drop(n);
            },
        }
    }

    // 断电：root 底下没算数的从最后一步往前退
    fn rewind(self: *SimIo, root: []const u8) void {
        var n: usize = 0;
        for c in self.changes.items { if (is_under(c.key, root)) n += 1; }
        if (n == 0) return;
        const stay = if (self.seed == 0) 0 else (scramble(&self.rng) % (n as u64 + 1)) as usize;
        var i = self.changes.items.len;
        while (i != 0) {
            i -= 1;
            const c = self.changes.items[i];
            if (!is_under(c.key, root)) continue;
            n -= 1;
            _ = self.changes.remove(i);
            if (n < stay) self.forget(&c) else self.undo(&c);
        }
    }

    fn undo(self: *SimIo, c: *const Change) void {
        switch (c.what) {
            .made => if (!self.has_children(c.key)) self.drop(self.take(c.key)),
            .gone => |n| self.nodes.put(self.a, mem.dupe(self.a, u8, c.key), n),
            .moved => |m| {
                self.move(c.key, m.from);
                mem.free(self.a, m.from);
                if (m.replaced) |n| self.nodes.put(self.a, mem.dupe(self.a, u8, c.key), n);
            },
        }
        mem.free(self.a, c.key);
    }

    pub fn sync_dir(self: *SimIo, path: []const u8) !void {
        if (self.fault(.sync, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (!is_root(key)) {
            const n = self.nodes.get(key) ?? return error.not_found;
            if (!n.is_dir) return error.not_dir;
        }
        self.commit(path);
    }

    pub fn make_dir(self: *SimIo, path: []const u8) !void {
        if (self.fault(.make_dir, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (is_root(key) or self.nodes.contains(key)) return error.already_exists;
        try self.parent_ok(key);
        self.add_node(key, true);
        self.record(key, .made);
    }

    // 目录里的条目（按名字排，结果每次一样）；名字从 a 分配，用完 free_dir
    pub fn read_dir(self: *SimIo, a: mem.Allocator, path: []const u8) ![]DirEntry {
        if (self.fault(.read_dir, path)) |e| return e;
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        if (!is_root(key)) {
            const n = self.nodes.get(key) ?? return error.not_found;
            if (!n.is_dir) return error.not_dir;
        }
        var out = List(DirEntry).init(a);
        var it = self.nodes.iter();
        while (it.next()) |e| {
            if (parent(e.key) != key) continue;
            const name = e.key[(if (key.len == 0) 0 else if (key == "/") 1 else key.len + 1)..];
            const copy = mem.dupe(a, u8, name);
            out.push(.{
                .name = copy, .is_dir = e.value.is_dir,
                .stat = .{
                    .size = e.value.data.items.len as u64, .is_dir = e.value.is_dir, .modified_ns = e.value.modified_ns
                }
            });
        }
        out.items.sort_by(|x, y| => mem.less(x.name, y.name));
        return out.to_owned_slice();
    }

    pub fn file_len(self: *SimIo, f: File) !u64 {
        const h = self.handle(f) ?? return if (is_ours(f)) error.not_found else blocking().file_len(f);
        return h.node.data.items.len as u64;
    }

    pub fn set_file_len(self: *SimIo, f: File, n: u64) !void {
        const h = self.handle(f) ?? return if (is_ours(f)) error.not_found else blocking().set_file_len(f, n);
        if (!h.write) return error.access_denied;
        if (self.fault(.write, h.path)) |e| return e;
        const d = &h.node.data;
        if (n as usize < d.items.len) d.truncate(n as usize) else d.resize(self.a, n as usize, 0);
        h.node.modified_ns = self.stamp();
    }

    pub fn sync_file(self: *SimIo, f: File) !void {
        const h = self.handle(f) ?? return if (is_ours(f)) error.not_found else blocking().sync_file(f);
        if (self.fault(.sync, h.path)) |e| return e;
        h.node.synced.clear();
        h.node.synced.append_slice(self.a, h.node.data.items);
        self.commit(h.path);
    }

    /// 断电：File.sync 过的都在，开着的句柄全作废。之后照重新启动的程序那样再打开，看它恢复得对不对。
    /// 没落盘的写：种子是 0 时全没了；别的种子照真的盘——每个 512 字节的扇区各自随机写上了或者没写上（写到一半、后写的在而
    /// 先写的不在都有），长度也是。文件的建、删、改名也一样：到它以后的 File.sync、fs.sync_dir 才算数，没算数的只有前面几步在
    /// 一台机器停电用它的 crash（host）
    pub fn power_loss(self: *SimIo) void {
        self.close_under("");
        self.unsynced("");
    }

    // root 底下开着的文件都关了
    fn close_under(self: *SimIo, root: []const u8) void {
        var open_ones = List(i64).init(self.a);
        defer open_ones.deinit();
        var hs = self.handles.iter();
        while (hs.next()) |e| { if (is_under(e.value.path, root)) open_ones.push(e.key); }
        open_ones.items.sort();
        for h in open_ones.items { self.close(.{ .handle = h }); }
    }

    // root 底下的文件变成断电以后盘上的样子
    fn unsynced(self: *SimIo, root: []const u8) void {
        self.rewind(root);
        var changed_ones = List([]const u8).init(self.a);
        defer changed_ones.deinit();
        var it = self.nodes.iter();
        while (it.next()) |e| {
            if (!e.value.is_dir and is_under(e.key, root) and !e.value.data.items.eql(e.value.synced.items))
                changed_ones.push(e.key);
        }
        changed_ones.items.sort(); // 哈希表里的先后不定：照名字来，同一个种子每次一样
        for name in changed_ones.items {
            const n = self.nodes.get(name).!;
            const old = &n.synced;
            const new = n.data.items;
            if (self.seed != 0) {
                const long = if (new.len != old.items.len and self.toss()) new.len else old.items.len;
                old.resize(self.a, long, 0); // 变长了、里面的没写上：读出来是 0
                var at: usize = 0;
                while (at < #min(long, new.len)) : (at += sector) {
                    const end = #min(at + sector, #min(long, new.len));
                    if (!new[at..end].eql(old.items[at..end]) and self.toss())
                        mem.copy(old.items[at..end], new[at..end]);
                }
            }
            n.data.clear();
            n.data.append_slice(self.a, old.items);
        }
    }

    fn toss(self: *SimIo) bool {
        return scramble(&self.rng) & 1 == 0;
    }

    // 文件锁：同一个文件上 exclusive 只有一个、shared 能有几个；wait 时在节点的字上等（futex，别的单元解锁时叫醒）
    pub fn lock_file(self: *SimIo, f: File, kind: LockKind, wait: bool) !bool {
        const h = self.handle(f) ?? return if (is_ours(f)) error.not_found else blocking().lock_file(f, kind, wait);
        if (self.fault(.lock, h.path)) |e| return e;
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
        const h = self.handle(f);
        if (h == null) {
            if (!is_ours(f)) blocking().unlock_file(f);
            return;
        }
        const k = h.lock ?? return;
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

    pub fn spawn(self: *SimIo, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) !?*anyopaque {
        const f = co.spawn_raw(.{ .stack_size = self.stack_size }, start, ctx) catch return error.out_of_memory;
        self.live += 1;
        self.push_ready(.{ .fiber = f });
        return f;
    }

    pub fn cancel(self: *SimIo, unit: *anyopaque) void {
        sched.cancel(SimOp, unit, |e| => self.cancel_wait(e));
    }

    // 在睡的作废计时器、马上叫醒，等套接字、等队列的不等了（等锁的不响应取消）
    fn cancel_wait(self: *SimIo, e: *SimOp) void {
        if (e.sock != 0) return self.net.give_up(e, error.canceled);
        if (e.op.req in .{ .futex_wait }) {
            if (sched.give_up(SimOp, &self.waiters, e)) self.wake_waiter(e);
            return;
        }
        self.dead_timers.put(self.a, e.seq, true);
        e.op.res = .canceled;
        self.wake(e);
    }

    pub fn futex_wake(self: *SimIo, addr: *const u32, all: bool) void {
        sched.wake_waiters(SimOp, &self.waiters, addr, all, |op| => self.wake_waiter(op));
    }

    // 等 futex 的醒了：限时的计时器作废
    fn wake_waiter(self: *SimIo, e: *SimOp) void {
        if (e.timer) self.dead_timers.put(self.a, e.seq, true);
        self.wake(e);
    }

    pub fn tcp_listen(self: *SimIo, addr: Address) !Socket {
        return self.net.listen(self.net.machines.items[0], addr, "");
    }

    pub fn local_listen(self: *SimIo, path: []const u8) !Socket {
        const key = norm(self.a, path);
        defer mem.free(self.a, key);
        return self.listen_at(self.net.machines.items[0], key);
    }

    // 本地套接字：在树里占一个文件（关的时候由 LocalListener 删掉）
    pub fn listen_at(self: *SimIo, m: *Machine, key: []const u8) !Socket {
        if (self.nodes.contains(key)) return error.address_in_use;
        try self.parent_ok(key);
        self.add_node(key, false);
        return self.net.listen(m, Address.localhost(0), key);
    }

    pub fn udp_bind(self: *SimIo, addr: Address) !Socket {
        return self.net.bind_udp(self.net.machines.items[0], addr);
    }

    pub fn close_socket(self: *SimIo, s: Socket) void {
        self.net.close(s.handle);
    }

    pub fn watch_open(self: *SimIo, path: []const u8) !i64 {
        _ = self;
        _ = path;
        return error.access_denied;
    }

    pub fn process_spawn(self: *SimIo, cmd: *const Command) !Child {
        _ = self;
        return blocking().process_spawn(cmd);
    }

    pub fn process_kill(self: *SimIo, c: *Child) void {
        _ = self;
        blocking().process_kill(c);
    }

    // ---------------------------------------------------------------- 等的操作

    // 在模拟的协程里让出；别的线程上（不在模拟里）照阻塞版做
    pub fn submit(self: *SimIo, op: *Op) void {
        self.submit_on(null, op);
    }

    // 从哪台机器的 Io 来的（null：没分机器）
    pub fn submit_on(self: *SimIo, host: ?*SimHost, op: *Op) void {
        const e = sim_op(op);
        e.* = .{ .op, .fiber = null, .host };
        if (sched.park(SimOp, e, self.me(), |x| => self.start(x))) return;
        // 不在 run 里：文件在内存里，马上有结果；别的要等，没有谁来叫醒
        if (op.req in .{ .read, .write }) _ = self.start(e) else op.res = do_blocking(op.req);
    }

    fn wake(self: *SimIo, e: *SimOp) void {
        self.push_ready(sched.woken(SimOp, e));
    }

    // 开始一个操作：要等的返回 true（到时 wake），马上有结果的填好 op.res 返回 false
    fn start(self: *SimIo, e: *SimOp) bool {
        const op = e.op;
        switch (op.req) {
            .sleep => |d| {
                self.set_timer(e, d);
                op.res = .done;
                return true;
            },
            .futex_wait => |w| {
                op.res = .done;
                if (#atomic_load(w.addr, .acquire) != w.expect) return false;
                self.waiters.push(self.a, .{ .addr = w.addr, .op = e });
                if (w.within) |d| self.set_timer(e, d);
                return true;
            },
            .read => |r| {
                const h = self.handle(r.f);
                if (h == null) {
                    op.res = if (is_ours(r.f)) .{ .n = error.not_found } else do_blocking(op.req); // 不是这里开的（子进程的管道）
                    return false;
                }
                op.res = if (self.fault(.read, h.path)) |err| .{ .n = err }
                    else .{ .n = self.mem_read(h, r.buf, r.offset) };
                return false;
            },
            .write => |w| {
                const h = self.handle(w.f);
                if (h == null) {
                    op.res = if (is_ours(w.f)) .{ .n = error.not_found } else do_blocking(op.req);
                    return false;
                }
                op.res = if (self.fault(.write, h.path)) |err| .{ .n = err }
                    else .{ .n = self.mem_write(h, w.data, w.offset) };
                return false;
            },
            .call, .process_wait, .lock => {
                op.res = do_blocking(op.req);
                return false;
            },
            .watch_read => op.res = .{ .n = error.access_denied },
            else => return self.start_socket(e),
        }
        return false;
    }

    fn start_socket(self: *SimIo, e: *SimOp) bool {
        const m = if (e.host) |h| h.machine else self.net.machines.items[0];
        if (self.faults.items.len > 0) {
            var said = List(u8).init(self.a);
            defer said.deinit();
            if (self.fault(self.net.about(e.op.req, m, &said), said.items)) |err| {
                fail(e.op, err);
                return false;
            }
        }
        const key = switch (e.op.req) {
            .local_connect => |p| if (e.host) |h| h.on_disk(p) else norm(self.a, p),
            else => mem.alloc(self.a, u8, 0),
        };
        defer mem.free(self.a, key);
        const within = switch (e.op.req) {
            .connect => |c| c.within,
            .recv, .recv_from => |r| r.within,
            .send => |r| r.within,
            else => null as ?time.Duration,
        };
        if (!self.net.start(e, m, key)) return false;
        if (within) |d| self.set_timer(e, d);
        return true;
    }

    fn set_timer(self: *SimIo, e: *SimOp, d: time.Duration) void {
        self.seq += 1;
        e.seq = self.seq;
        e.timer = true;
        self.timers.push(self.a, .{ .deadline = self.now_ns +| d.ns, .seq = e.seq, .op = e });
    }
};

// 内存里的一个文件或目录
const Node = struct {
    is_dir: bool,
    data: RawList(u8) = .{},
    synced: RawList(u8) = .{}, // 上次落盘（File.sync）时的内容：power_loss 退回到它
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

// 从这里编的号：作废了以后也别拿去问系统（POSIX 上截成 32 位正好是别人的文件）
fn is_ours(f: File) bool {
    return f.handle >= sim_handles and f.handle < sim_handles + 0x1_0000_0000;
}

// 在哪台机器的盘上：/hosts/db；没分机器的是空的
fn disk_of(key: []const u8) []const u8 {
    const rest = key.strip_prefix("/hosts/") ?? return "";
    return key[0 .. key.len - rest.len + (rest.index_of_byte('/') ?? rest.len)];
}

fn is_under(key: []const u8, root: []const u8) bool {
    return root.len == 0 or (key.starts_with(root) and key.len > root.len and key[root.len] == '/');
}

// 路径规范化：\ 换成 /，去掉 . 和空段，.. 退一层；开头的 / 留着（绝对路径），盘符照留；根是 "" 或 "/"
pub fn norm(a: mem.Allocator, path: []const u8) []u8 {
    var parts = List([]const u8).init(a);
    defer parts.deinit();
    var start: usize = 0;
    for i in [0 .. path.len + 1) {
        if (i < path.len and path[i] != '/' and path[i] != '\\') continue;
        const s = path[start..i];
        start = i + 1;
        if (s.len == 0 or s == ".") continue;
        if (s == ".." and parts.items.len > 0 and parts.items[^1] != "..") {
            parts.pop();
            continue;
        }
        parts.push(s);
    }
    var out = List(u8).init(a);
    if (path.len > 0 and (path[0] == '/' or path[0] == '\\')) out.push('/');
    for s, i in parts.items, [0..) {
        if (i > 0) out.push('/');
        out.append_slice(s);
    }
    return out.to_owned_slice();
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
