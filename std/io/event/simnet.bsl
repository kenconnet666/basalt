//*
模拟的网络和机器（io.SimIo 的另一半；std.md 第 3.3 节，2026-12-29，做法自己定的，思路同 Tokio 的 turmoil、FoundationDB 的模拟）。
TCP、UDP、本地套接字都在内存里：一段话在路上走 .latency（再加 0～.jitter 的随机），UDP 按 .loss 丢。几台机器的写法：

    const db = sim.host("db");               // 10.0.0.1，有自己的磁盘；io.lookup、http 的地址里能写 db
    const web = sim.host("web");             // 10.0.0.2
    try g.spawn(serve_db, .{db.io()});       // 拿谁的 Io 就是在谁上跑
    sim.cut(db, web);  …  sim.heal(db, web); // 两台之间的线断了、接上（一台和谁都断：web.unplug()、web.plug()）
    db.crash();                              // 停电：没落盘的没了，别人不知道它没了
    const again = db.restart();              // 重新开机：同一个名字、地址、磁盘

照真的样子做的：
- 流不保证一次收到一整条：发 100 字节、对面可能分两次收（种子不是 0 时故意切开），发多了（64 KiB 没收走）要等；
- 线断了：连的一直试，二十秒算了；已经连着的发出去的话等线接上才到，十五分钟到不了算断了；UDP 就是丢了；
- 停电：连着它的读的那边什么也听不到（没有限时的就一直等下去），给它发的等它重新开机以后才知道 connection_reset；
- kill（进程死了、机器还在）：系统替它关连接，对面马上知道。
SimNet 只管状态：操作从 start 进来，有了结果的放进 done，SimIo 收去叫醒；时间由 SimIo 拨。
*//

import std.core.fmt;
import std.core.mem;
import std.core.time;
import std.core.collections.{HashMap, List, PriorityQueue, RawList};
import ..fs.{DirEntry, File, Io, LockKind, Op, OpenOptions, Req, SendToReq, Stat, canceled_res, cancelable, failed_res};
import ..net.{Address, Datagram, Socket};
import ..process.{Child, Command};

const first_socket: i64 = 0x52_0000_0000; // 句柄从这里编，和真的、内存文件的错开
const window: usize = 64 * 1024; // 发出去、对面还没收走的最多这么多，再发就等
const backlog_most: usize = 128;
const again_ns: u64 = 1_000_000_000; // 线断着时隔多久再试一次
const dial_ns: u64 = 20_000_000_000; // 一直连不上，多久算了
const lost_ns: u64 = 900_000_000_000; // 一直送不到，多久算断了

// 一台机器。没分机器的（直接用 sim.io() 的）都在第 0 台上：地址不挑
pub const Machine = struct {
    id: u32,
    name: []u8,
    ip: Address,
    root: []u8, // 它的磁盘在模拟的树里的哪（/hosts/db）；第 0 台是空的
    alone: bool = false, // 拔了网线
    dark: bool = false, // 停着电
};

// 在路上的一段
const Parcel = struct {
    at: u64, // 几时到
    what: What,
};

const What = union(enum) { data: []u8, end, reset, letter: Letter };

const Letter = struct { from: Address, data: []u8 };

// 正在连：对面的电话响着、被挂了、接了；at 是下一步在什么时候
const Dial = struct {
    at: u64,
    start: u64,
    step: enum { ringing, refused, answered },
};

const Kind = enum { listener, stream, dgram };

const Sock = struct {
    id: i64,
    kind: Kind,
    here: *Machine,
    there: *Machine, // 连接的另一头在哪台上
    local: Address,
    remote: Address,
    path: []const u8 = "", // 本地套接字：在哪个路径上听、连的是哪个
    dial: ?Dial = null,
    peer: i64 = 0, // 连接的另一头
    backlog: RawList(i64) = .{}, // 连进来、还没 accept 的
    way: RawList(Parcel) = .{}, // 往这边来、还没到的
    inbox: RawList(u8) = .{}, // 到了、还没收走的（taken 以前的收走了）
    taken: usize = 0,
    letters: RawList(Letter) = .{},
    owed: usize = 0, // 发出去、对面还没收走的
    last_at: u64 = 0, // 发出去的最后一段几时到：后面的不能赶到前面去
    ended: bool = false, // 对面写完了
    finished: bool = false, // 自己写完了
    broken: ?anyerror = null,
    lost_since: ?u64 = null, // 给不在了的那头发过话，在等它的回音
    retrying: bool = false,
    waiting: RawList(*SimOp) = .{},
};

const Call = struct {
    at: u64,
    seq: u64,
    sock: i64,
    retry: bool,

    fn sooner(a: *const Call, b: *const Call) bool {
        return if (a.at != b.at) a.at < b.at else a.seq < b.seq;
    }
};

pub const SimNet = struct {
    a: mem.Allocator,
    latency: u64,
    jitter: u64,
    loss: f64,
    chop: bool, // 收发故意只做一部分
    rng: u64,
    now_ns: u64,
    machines: RawList(*Machine) = .{},
    cuts: RawList([2]u32) = .{},
    socks: HashMap(i64, *Sock) = .{},
    next_id: i64 = first_socket,
    next_port: u16 = 49152,
    calls: PriorityQueue(Call),
    seq: u64 = 0,
    done: RawList(*SimOp) = .{},

    pub fn init(
        a: mem.Allocator, latency: time.Duration, jitter: time.Duration, loss: f64, seed: u64, now_ns: u64
    ) SimNet {
        var n = SimNet{
            .a, .latency = latency.ns, .jitter = jitter.ns, .loss, .chop = seed != 0,
            .rng = seed ^ 0x6e65_7477_6f72_6b21, .now_ns, .calls = PriorityQueue(Call).init(Call.sooner)
        };
        _ = n.add_machine("");
        return n;
    }

    pub fn deinit(self: *SimNet) void {
        const all = self.handles(null);
        for h in all { self.drop(self.socks.get(h).!); }
        mem.free(self.a, all);
        self.socks.deinit(self.a);
        for m in self.machines.items {
            mem.free(self.a, m.name);
            mem.free(self.a, m.root);
            mem.destroy(self.a, m);
        }
        self.machines.deinit(self.a);
        self.cuts.deinit(self.a);
        self.calls.deinit(self.a);
        self.done.deinit(self.a);
    }

    pub fn add_machine(self: *SimNet, name: []const u8) *Machine {
        const m = mem.create(self.a, Machine);
        const id = self.machines.items.len as u32;
        m.* = .{
            .id, .name = mem.dupe(self.a, u8, name),
            .ip = if (id == 0) Address.localhost(0)
                else Address.ip4(10, (id >> 16) as u8, (id >> 8 & 255) as u8, (id & 255) as u8, 0),
            .root = if (id == 0) mem.dupe(self.a, u8, "") else fmt.alloc_print(self.a, $"/hosts/{name}")
        };
        self.machines.push(self.a, m);
        return m;
    }

    pub fn machine(self: *const SimNet, name: []const u8) ?*Machine {
        for m in self.machines.items { if (m.id != 0 and m.name == name) return m; }
        return null;
    }

    // 从 from 看，这个地址是哪台机器
    fn place(self: *const SimNet, from: *Machine, to: Address) *Machine {
        if (is_loopback(to)) return from;
        for m in self.machines.items { if (m.id != 0 and same_ip(m.ip, to)) return m; }
        return self.machines.items[0];
    }

    fn linked(self: *const SimNet, x: *Machine, y: *Machine) bool {
        if (x == y) return true;
        if (x.dark or y.dark or x.alone or y.alone) return false;
        for c in self.cuts.items { if (c == pair(x, y)) return false; }
        return true;
    }

    pub fn cut(self: *SimNet, x: *Machine, y: *Machine) void {
        if (self.linked(x, y) and x != y) self.cuts.push(self.a, pair(x, y));
    }

    pub fn heal(self: *SimNet, x: *Machine, y: *Machine) void {
        const p = pair(x, y);
        self.cuts.retain(|c| => c != p);
    }

    fn delay(self: *SimNet) u64 {
        return self.latency + if (self.jitter == 0) 0 else scramble(&self.rng) % (self.jitter + 1);
    }

    // 能做 n 个，这次做几个：种子不是 0 时一半的时候只做一部分
    fn some(self: *SimNet, n: usize) usize {
        if (!self.chop or n < 2) return n;
        const r = scramble(&self.rng);
        return if (r & 1 == 0) n else 1 + ((r >> 1) % n) as usize;
    }

    fn call_at(self: *SimNet, at: u64, sock: i64, retry: bool = false) void {
        self.seq += 1;
        self.calls.push(self.a, .{ .at, .seq = self.seq, .sock, .retry });
    }

    // ---------------------------------------------------------------- SimIo 用的

    // 最近的一件事在什么时候
    pub fn next_at(self: *const SimNet) ?u64 {
        return (self.calls.peek() ?? return null).at;
    }

    // 到 now 为止该到的都到
    pub fn advance(self: *SimNet, now: u64) void {
        self.now_ns = now;
        while (self.calls.peek()) |c| {
            if (c.at > now) break;
            self.calls.pop();
            const s = self.socks.get(c.sock) ?? continue;
            if (c.retry) s.retrying = false;
            self.arrive(s);
        }
    }

    // 在 m 上开始一个套接字的操作：马上有结果的填好、返回 false；要等的返回 true。path 是本地套接字的（规整过的）
    pub fn start(self: *SimNet, e: *SimOp, m: *Machine, path: []const u8) bool {
        switch (e.op.req) {
            .connect => |c| e.sock = self.dial(m, c.to, ""),
            .local_connect => e.sock = self.dial(m, Address.localhost(0), path),
            .accept, .local_accept => |s| e.sock = s.handle,
            .recv, .recv_from => |r| e.sock = r.s.handle,
            .send => |r| e.sock = r.s.handle,
            .send_to => |r| {
                e.op.res = .{ .sent = self.send_letter(r) };
                return false;
            },
            else => {},
        }
        const s = self.socks.get(e.sock) ?? {
            fail(e.op, error.net_failed); // 关了的
            return false;
        };
        if (self.attempt(s, e)) return false;
        s.waiting.push(self.a, e);
        return true;
    }

    // 不等了（到时间了、取消了）
    pub fn give_up(self: *SimNet, e: *SimOp, why: anyerror) void {
        fail(e.op, why);
        self.done.push(self.a, e);
        const s = self.socks.get(e.sock) ?? return;
        s.waiting.retain(|w| => w != e);
        if (s.dial != null) self.close(s.id); // 没连成；那头也许已经接了
    }

    pub fn listen(self: *SimNet, m: *Machine, addr: Address, path: []const u8) !Socket {
        const at = if (path.len == 0) try self.bind(m, addr, .listener) else addr;
        const s = self.add(.listener, m, at);
        s.path = mem.dupe(self.a, u8, path);
        return .{ .handle = s.id };
    }

    pub fn bind_udp(self: *SimNet, m: *Machine, addr: Address) !Socket {
        return .{ .handle = self.add(.dgram, m, try self.bind(m, addr, .dgram)).id };
    }

    pub fn close(self: *SimNet, h: i64) void {
        const s = self.socks.get(h) ?? return;
        for x in s.backlog.items { self.close(x); }
        if (s.peer != 0) {
            // 还有没读的就关：对面知道是断了，不是好好说完的
            if (s.inbox.items.len > s.taken) self.post(s, .reset) else if (!s.finished) self.post(s, .end);
        }
        self.drop(s);
    }

    // 机器停了：它的套接字都没了。silent 是停电，对面不知道；不然系统替它一个个关
    pub fn stop(self: *SimNet, m: *Machine, silent: bool) void {
        const all = self.handles(m);
        defer mem.free(self.a, all);
        for h in all {
            const s = self.socks.get(h) ?? continue; // 跟着监听的那个一起关了
            if (!silent) {
                self.close(h);
                continue;
            }
            const p = self.socks.get(s.peer);
            self.drop(s);
            if (p) |x| { if (x.owed > 0) self.lose(x); } // 有话没送到的那头一直重发，等有回音
        }
    }

    // 注入的故障按什么匹配：哪种操作，out 里写对面的地址和机器名
    pub fn about(self: *const SimNet, req: Req, m: *Machine, out: *List(u8)) FaultOp {
        const h = switch (req) {
            .connect => |c| {
                self.name_to(out, c.to, m);
                return .connect;
            },
            .local_connect => |p| {
                out.append_slice(p);
                return .connect;
            },
            .send_to => |r| {
                self.name_to(out, r.to, m);
                return .send;
            },
            .accept, .local_accept => |s| s.handle,
            .recv, .recv_from => |r| r.s.handle,
            .send => |r| r.s.handle,
            else => 0 as i64,
        };
        if (self.socks.get(h)) |s| {
            if (s.path.len != 0) out.append_slice(s.path)
            else self.name_to(out, if (s.kind == .stream) s.remote else s.local, m);
        }
        return switch (req) {
            .accept, .local_accept => .accept,
            .send => .send,
            else => .recv,
        };
    }

    fn name_to(self: *const SimNet, out: *List(u8), at: Address, m: *Machine) void {
        out.print($"{at} {self.place(m, at).name}");
    }

    // 在等什么（死锁时说）
    pub fn describe(self: *const SimNet, out: *List(u8)) void {
        const all = self.handles(null);
        defer mem.free(self.a, all);
        for h in all {
            const s = self.socks.get(h).!;
            for e in s.waiting.items {
                out.print($"; {s.here.name}{if (s.here.id != 0) " " else ""}");
                out.append_slice(switch (e.op.req) {
                    .accept, .local_accept => "accepts on ",
                    .recv => "reads from ",
                    .recv_from => "receives on ",
                    .send => "writes to ",
                    else => "connects to ",
                });
                if (s.path.len != 0) out.append_slice(s.path)
                else out.print($"{if (s.kind == .stream) s.remote else s.local}");
                if (s.there.id != 0 and s.there != s.here) out.print($" ({s.there.name})");
            }
        }
    }

    // ---------------------------------------------------------------- 不经 Io 的那几样（net.Simulated）

    pub fn address_of(self: *SimNet, s: Socket, remote: bool) !Address {
        const x = self.socks.get(s.handle) ?? return error.net_failed;
        return if (remote) x.remote else x.local;
    }

    pub fn finish_writing(self: *SimNet, s: Socket) void {
        const x = self.socks.get(s.handle) ?? return;
        if (x.finished) return;
        x.finished = true;
        self.post(x, .end);
    }

    pub fn abort(self: *SimNet, s: Socket) void {
        const x = self.socks.get(s.handle) ?? return;
        if (!x.finished) self.post(x, .reset);
        x.finished = true;
        x.broken = error.connection_reset;
        self.stir(x);
    }

    pub fn look_up(self: *SimNet, a: mem.Allocator, host: []const u8, port: u16) ![]Address {
        var at = Address.parse(host) ?? if (host == "localhost") Address.localhost(0)
            else (self.machine(host) ?? return error.address_not_available).ip;
        at.port = port;
        return mem.dupe(a, Address, &.{at});
    }

    // ---------------------------------------------------------------- 套接字

    fn add(self: *SimNet, kind: Kind, m: *Machine, local: Address) *Sock {
        const s = mem.create(self.a, Sock);
        s.* = .{ .id = self.next_id, .kind, .here = m, .there = m, .local, .remote = local };
        self.next_id += 1;
        self.socks.put(self.a, s.id, s);
        return s;
    }

    // m 上的（null 是所有的），按开的先后
    fn handles(self: *const SimNet, m: ?*Machine) []i64 {
        var out = List(i64).init(self.a);
        var it = self.socks.iter();
        while (it.next()) |e| { if (m == null or e.value.here == m) out.push(e.key); }
        out.items.sort();
        return out.to_owned_slice();
    }

    // 拿掉它，还在等它的都给 canceled
    fn drop(self: *SimNet, s: *Sock) void {
        for e in s.waiting.items {
            fail(e.op, error.canceled);
            self.done.push(self.a, e);
        }
        for p in s.way.items { self.free_parcel(p); }
        for l in s.letters.items { mem.free(self.a, l.data); }
        s.waiting.deinit(self.a);
        s.way.deinit(self.a);
        s.letters.deinit(self.a);
        s.inbox.deinit(self.a);
        s.backlog.deinit(self.a);
        mem.free(self.a, s.path);
        self.socks.remove(s.id);
        mem.destroy(self.a, s);
    }

    fn free_parcel(self: *SimNet, p: Parcel) void {
        switch (p.what) {
            .data => |d| mem.free(self.a, d),
            .letter => |l| mem.free(self.a, l.data),
            else => {},
        }
    }

    // 绑在 m 的哪个地址上：端口 0 的挑一个
    fn bind(self: *SimNet, m: *Machine, addr: Address, kind: Kind) !Address {
        var at = addr;
        if (m.id != 0 and !is_any(at) and !is_loopback(at) and !same_ip(at, m.ip)) return error.address_not_available;
        if (at.port != 0) return if (self.taken(m, kind, at)) error.address_in_use else at;
        while (true) {
            at.port = self.fresh_port();
            if (!self.taken(m, kind, at)) return at;
        }
    }

    fn fresh_port(self: *SimNet) u16 {
        const p = self.next_port;
        self.next_port = if (p == 65535) 49152 else p + 1;
        return p;
    }

    fn taken(self: *const SimNet, m: *Machine, kind: Kind, at: Address) bool {
        var it = self.socks.iter();
        while (it.next()) |e| {
            const s = e.value;
            if (s.kind != kind or s.here != m or s.path.len != 0 or s.local.port != at.port or s.local.v6 != at.v6)
                continue;
            if (is_any(s.local) or is_any(at) or same_ip(s.local, at)) return true;
        }
        return false;
    }

    // m 上在 to 听着的（path 不空时按路径找）
    fn bound(self: *const SimNet, m: *Machine, kind: Kind, to: Address, path: []const u8) ?*Sock {
        var it = self.socks.iter();
        while (it.next()) |e| {
            const s = e.value;
            if (s.kind != kind or s.here != m or s.path != path) continue;
            if (path.len != 0) return s;
            if (s.local.port == to.port and s.local.v6 == to.v6 and (is_any(s.local) or same_ip(s.local, to))) return s;
        }
        return null;
    }

    // ---------------------------------------------------------------- 连接

    fn dial(self: *SimNet, m: *Machine, to: Address, path: []const u8) i64 {
        const s = self.add(.stream, m, self.seen_as(m, to));
        s.local.port = self.fresh_port();
        s.remote = to;
        s.there = if (path.len != 0) m else self.place(m, to);
        s.path = mem.dupe(self.a, u8, path);
        s.dial = .{ .at = self.now_ns + self.delay(), .start = self.now_ns, .step = .ringing };
        self.call_at(s.dial.at, s.id);
        return s.id;
    }

    // m 往 to 发时，对面看到的是哪个地址
    fn seen_as(self: *const SimNet, m: *Machine, to: Address) Address {
        _ = self;
        var at = m.ip;
        if (!is_loopback(to)) return at;
        at = to;
        at.port = 0;
        return at;
    }

    // 连的下一步
    fn ring(self: *SimNet, s: *Sock, d: *Dial) void {
        if (!self.linked(s.here, s.there)) {
            if (self.now_ns - d.start >= dial_ns) return self.hang_up(s, error.timed_out);
            d.at = self.now_ns + again_ns;
            return self.call_at(d.at, s.id);
        }
        switch (d.step) {
            .refused => return self.hang_up(s, error.connection_refused),
            .answered => {
                s.dial = null;
                return;
            },
            .ringing => {},
        }
        d.step = .refused;
        if (self.bound(s.there, .listener, s.remote, s.path)) |l| {
            if (l.backlog.items.len < backlog_most) {
                const t = self.add(.stream, s.there, s.remote);
                t.remote = s.local;
                t.there = s.here;
                t.peer = s.id;
                t.path = mem.dupe(self.a, u8, s.path);
                s.peer = t.id;
                d.step = .answered;
                l.backlog.push(self.a, t.id);
                self.stir(l);
            }
        }
        d.at = self.now_ns + self.delay();
        self.call_at(d.at, s.id);
    }

    fn hang_up(self: *SimNet, s: *Sock, why: anyerror) void {
        for e in s.waiting.items {
            fail(e.op, why);
            self.done.push(self.a, e);
        }
        s.waiting.clear();
        self.close(s.id);
    }

    // 往对面发一段
    fn post(self: *SimNet, s: *Sock, what: What) void {
        const at = #max(self.now_ns + self.delay(), s.last_at);
        const p = Parcel{ .at, .what };
        const to = self.socks.get(s.peer) ?? {
            self.free_parcel(p);
            return self.lose(s);
        };
        s.last_at = at;
        to.way.push(self.a, p);
        self.call_at(at, to.id);
    }

    // 那头不在了：过一个来回听到它说不认识这条连接
    fn lose(self: *SimNet, s: *Sock) void {
        if (s.lost_since != null) return;
        s.lost_since = self.now_ns;
        self.call_at(self.now_ns + self.delay() + self.delay(), s.id);
    }

    // 到时候了：路上的收进来，连的走下一步，等着的再试
    fn arrive(self: *SimNet, s: *Sock) void {
        if (s.dial) |*d| {
            if (d.at <= self.now_ns) self.ring(s, d);
            if (!self.socks.contains(s.id)) return;
        }
        const up = s.kind != .stream or self.linked(s.here, s.there);
        if (s.lost_since) |t| {
            if (up) s.broken = error.connection_reset else if (self.now_ns - t > lost_ns) s.broken = error.timed_out
            else self.retry(s);
        }
        while (s.way.items.len > 0 and s.way.items[0].at <= self.now_ns) {
            if (!up) {
                if (self.now_ns - s.way.items[0].at <= lost_ns) {
                    self.retry(s);
                    break;
                }
                if (self.socks.get(s.peer)) |p| { // 一直送不到：发的那头知道断了
                    p.broken = error.timed_out;
                    self.stir(p);
                }
                for p in s.way.items { self.free_parcel(p); }
                s.way.clear();
                break;
            }
            const p = s.way.remove(0);
            switch (p.what) {
                .data => |d| {
                    s.inbox.append_slice(self.a, d);
                    mem.free(self.a, d);
                },
                .letter => |l| s.letters.push(self.a, l),
                .end => s.ended = true,
                .reset => s.broken = error.connection_reset,
            }
        }
        self.stir(s);
    }

    fn retry(self: *SimNet, s: *Sock) void {
        if (s.retrying) return;
        s.retrying = true;
        self.call_at(self.now_ns + again_ns, s.id, true);
    }

    // 等着它的再试一遍，有结果的交出去
    fn stir(self: *SimNet, s: *Sock) void {
        var i: usize = 0;
        while (i < s.waiting.items.len) {
            const e = s.waiting.items[i];
            if (!self.attempt(s, e)) {
                i += 1;
                continue;
            }
            s.waiting.remove(i);
            self.done.push(self.a, e);
        }
    }

    // 现在就有结果的填进 op.res，返回 true
    fn attempt(self: *SimNet, s: *Sock, e: *SimOp) bool {
        const op = e.op;
        switch (op.req) {
            .accept, .local_accept => {
                if (s.backlog.items.len == 0) return false;
                op.res = .{ .sock = Socket{ .handle = s.backlog.remove(0) } };
            },
            .connect, .local_connect => {
                if (s.dial != null) return false;
                op.res = .{ .sock = Socket{ .handle = s.id } };
            },
            .recv => |r| {
                const have = s.inbox.items[s.taken..];
                const n = self.some(#min(have.len, r.buf.len));
                if (n == 0 and r.buf.len != 0) { // 先把到了的读完，再说断了、完了
                    if (s.broken) |x| fail(op, x) else if (s.ended) op.res = .{ .sent = 0 } else return false;
                    return true;
                }
                mem.copy(r.buf[0..n], have[0..n]);
                s.taken += n;
                if (s.taken == s.inbox.items.len) {
                    s.inbox.clear();
                    s.taken = 0;
                }
                op.res = .{ .sent = n };
                if (self.socks.get(s.peer)) |p| {
                    p.owed -= n;
                    self.stir(p);
                }
            },
            .send => |r| {
                if (s.broken) |x| {
                    fail(op, x);
                    return true;
                }
                if (s.finished) {
                    fail(op, error.connection_reset);
                    return true;
                }
                if (s.owed >= window) return false;
                const n = self.some(#min(r.data.len, window - s.owed));
                op.res = .{ .sent = n };
                if (n == 0) return true;
                s.owed += n;
                self.post(s, .{ .data = mem.dupe(self.a, u8, r.data[0..n]) });
            },
            .recv_from => |r| {
                if (s.letters.items.len == 0) return false;
                const l = s.letters.remove(0);
                defer mem.free(self.a, l.data);
                const n = #min(l.data.len, r.buf.len);
                mem.copy(r.buf[0..n], l.data[0..n]);
                op.res = .{ .dgram = Datagram{ .len = n, .from = l.from } };
            },
            else => fail(op, error.net_failed),
        }
        return true;
    }

    // 一个数据报：路断了、丢了、没人收的都不说（UDP 就是这样）；晚发的可能先到
    fn send_letter(self: *SimNet, r: SendToReq) !usize {
        const s = self.socks.get(r.s.handle) ?? return error.net_failed;
        if (s.kind != .dgram or r.data.len > 65507) return error.net_failed;
        const n = r.data.len;
        if (self.loss > 0.0 and (scramble(&self.rng) >> 11) as f64 / 9007199254740992.0 < self.loss) return n;
        const there = self.place(s.here, r.to);
        if (!self.linked(s.here, there)) return n;
        const to = self.bound(there, .dgram, r.to, "") ?? return n;
        var from = s.local;
        if (is_any(from)) {
            from = self.seen_as(s.here, r.to);
            from.port = s.local.port;
        }
        const at = self.now_ns + self.delay();
        var i = to.way.items.len;
        while (i > 0 and to.way.items[i - 1].at > at) i -= 1;
        to.way.insert(self.a, i, .{ .at, .what = .{ .letter = .{ .from, .data = mem.dupe(self.a, u8, r.data) } } });
        self.call_at(at, to.id);
        return n;
    }
};

pub fn fail(op: *Op, why: anyerror) void {
    op.res = failed_res(op.req, why);
}

fn pair(x: *const Machine, y: *const Machine) [2]u32 {
    return .{ #min(x.id, y.id), #max(x.id, y.id) };
}

fn same_ip(a: Address, b: Address) bool {
    return a.v6 == b.v6 and a.ip == b.ip;
}

fn is_any(a: Address) bool {
    return a.ip == #zero([16]u8);
}

fn is_loopback(a: Address) bool {
    return if (a.v6) a.ip == Address.parse("::1").!.ip else a.ip[0] == 127;
}

// splitmix64
pub fn scramble(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

/// 模拟里的一台机器（sim.host("db")）：io() 给在它上面跑的程序，address(80) 是别的机器连它用的
pub const SimHost = struct {
    sim: *SimIo,
    machine: *Machine,
    down: bool = false, // 停了：从这个 Io 走的都是 error.canceled

    pub fn io(self: *SimHost) Io {
        return self as Io;
    }

    pub fn address(self: *const SimHost, port: u16) Address {
        var at = self.machine.ip;
        at.port = port;
        return at;
    }

    pub fn put_file(self: *SimHost, path: []const u8, data: []const u8) void {
        const key = self.on_disk(path);
        defer mem.free(self.sim.a, key);
        self.sim.put_file(key, data);
    }

    pub fn file_data(self: *SimHost, path: []const u8) ?[]const u8 {
        const key = self.on_disk(path);
        defer mem.free(self.sim.a, key);
        return self.sim.file_data(key);
    }

    /// 停电：在等的、以后要做的都是 error.canceled（程序照出错的样子收尾，但什么也碰不着了），文件退回上次 sync 时的样子，
    /// 连着它的不知道它没了
    pub fn crash(self: *SimHost) void {
        self.stop(true);
    }

    /// 进程没了、机器还在：写了的文件都在，系统替它关连接，连着它的马上知道
    pub fn kill(self: *SimHost) void {
        self.stop(false);
    }

    fn stop(self: *SimHost, power: bool) void {
        if (self.down) return;
        self.down = true;
        self.machine.dark = power;
        self.sim.stop_host(self, power);
    }

    /// 重新开起来：名字、地址、磁盘照旧，用返回的这个（旧的那个一直是停着的，它没收完尾的协程碰不到新的）
    pub fn restart(self: *SimHost) *SimHost {
        self.kill();
        self.machine.dark = false;
        return self.sim.add_host(self.machine);
    }

    /// 拔网线：和谁都不通。插回去是 plug
    pub fn unplug(self: *SimHost) void {
        self.machine.alone = true;
    }

    pub fn plug(self: *SimHost) void {
        self.machine.alone = false;
    }

    // 它的路径在模拟的树里是哪（出不了它自己的磁盘）
    pub fn on_disk(self: *const SimHost, path: []const u8) []u8 {
        const inside = norm(self.sim.a, path);
        defer mem.free(self.sim.a, inside);
        var rest = inside as []const u8;
        while (rest == ".." or rest.starts_with("../")) rest = rest[#min(3, rest.len)..];
        while (rest.starts_with("/")) rest = rest[1..];
        return fmt.alloc_print(self.sim.a, $"{self.machine.root}{if (rest.len == 0) "" else "/"}{rest}");
    }

    // ---------------------------------------------------------------- Io：换成自己的路径、自己的地址，交给 sim

    pub fn open(self: *SimHost, path: []const u8, opts: OpenOptions) !File {
        const key = try self.path(path);
        defer mem.free(self.sim.a, key);
        return self.sim.open(key, opts);
    }

    fn path(self: *SimHost, p: []const u8) ![]u8 {
        return if (self.down) error.canceled else self.on_disk(p);
    }

    pub fn close(self: *SimHost, f: File) void {
        self.sim.close(f);
    }

    pub fn submit(self: *SimHost, op: *Op) void {
        if (self.down and cancelable(op.req)) op.res = canceled_res(op.req) else self.sim.submit_on(self, op);
    }

    pub fn spawn(self: *SimHost, start: *fn (?*anyopaque) void, ctx: ?*anyopaque) !?*anyopaque {
        return if (self.down) error.canceled else self.sim.spawn(start, ctx);
    }

    pub fn cancel(self: *SimHost, unit: *anyopaque) void {
        self.sim.cancel(unit);
    }

    pub fn futex_wake(self: *SimHost, addr: *const u32, all: bool) void {
        self.sim.futex_wake(addr, all);
    }

    pub fn tcp_listen(self: *SimHost, addr: Address) !Socket {
        return if (self.down) error.canceled else self.sim.net.listen(self.machine, addr, "");
    }

    pub fn local_listen(self: *SimHost, p: []const u8) !Socket {
        const key = try self.path(p);
        defer mem.free(self.sim.a, key);
        return self.sim.listen_at(self.machine, key);
    }

    pub fn udp_bind(self: *SimHost, addr: Address) !Socket {
        return if (self.down) error.canceled else self.sim.net.bind_udp(self.machine, addr);
    }

    pub fn close_socket(self: *SimHost, s: Socket) void {
        self.sim.close_socket(s);
    }

    pub fn watch_open(self: *SimHost, p: []const u8) !i64 {
        return self.sim.watch_open(p);
    }

    pub fn process_spawn(self: *SimHost, cmd: *const Command) !Child {
        return self.sim.process_spawn(cmd);
    }

    pub fn process_kill(self: *SimHost, c: *Child) void {
        self.sim.process_kill(c);
    }

    pub fn stat(self: *SimHost, p: []const u8) !Stat {
        const key = try self.path(p);
        defer mem.free(self.sim.a, key);
        return self.sim.stat(key);
    }

    pub fn delete(self: *SimHost, p: []const u8) !void {
        const key = try self.path(p);
        defer mem.free(self.sim.a, key);
        return self.sim.delete(key);
    }

    pub fn touch(self: *SimHost, p: []const u8, at: ?i64) !void {
        const key = try self.path(p);
        defer mem.free(self.sim.a, key);
        return self.sim.touch(key, at);
    }

    pub fn rename(self: *SimHost, from: []const u8, to: []const u8) !void {
        const x = try self.path(from);
        defer mem.free(self.sim.a, x);
        const y = self.on_disk(to);
        defer mem.free(self.sim.a, y);
        return self.sim.rename(x, y);
    }

    pub fn sync_dir(self: *SimHost, p: []const u8) !void {
        const key = try self.path(p);
        defer mem.free(self.sim.a, key);
        return self.sim.sync_dir(key);
    }

    pub fn make_dir(self: *SimHost, p: []const u8) !void {
        const key = try self.path(p);
        defer mem.free(self.sim.a, key);
        return self.sim.make_dir(key);
    }

    pub fn read_dir(self: *SimHost, a: mem.Allocator, p: []const u8) ![]DirEntry {
        const key = try self.path(p);
        defer mem.free(self.sim.a, key);
        return self.sim.read_dir(a, key);
    }

    pub fn real_path(self: *SimHost, a: mem.Allocator, p: []const u8) ![]u8 {
        const key = try self.path(p);
        defer mem.free(self.sim.a, key);
        const got = try self.sim.real_path(self.sim.a, key);
        defer mem.free(self.sim.a, got);
        return mem.dupe(a, u8, if (got.len == self.machine.root.len) "/" else got[self.machine.root.len..]);
    }

    pub fn lock_file(self: *SimHost, f: File, kind: LockKind, wait: bool) !bool {
        return if (self.down) error.canceled else self.sim.lock_file(f, kind, wait);
    }

    pub fn file_len(self: *SimHost, f: File) !u64 {
        return if (self.down) error.canceled else self.sim.file_len(f);
    }

    pub fn set_file_len(self: *SimHost, f: File, n: u64) !void {
        return if (self.down) error.canceled else self.sim.set_file_len(f, n);
    }

    pub fn sync_file(self: *SimHost, f: File) !void {
        return if (self.down) error.canceled else self.sim.sync_file(f);
    }

    pub fn unlock_file(self: *SimHost, f: File) void {
        self.sim.unlock_file(f);
    }
};
