// 五台机器跑一个小 Raft（选主、复制日志、提交，状态落盘），在模拟的网络里随便停电、断线、拔网线、丢数据报（std.md 第 3.3 节，io.SimIo）。
// 看三件事：一个任期只有一个主、谁应用的第几条都一样、最后都追得上；二十个种子，同一个种子每次一样
// #not: wasm32（模拟的 Io 要切栈，wasm 没有）
// #output: 20 runs, 0 wrong
import std.io;
import std.core.collections.{HashMap, List};
import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.random.{Random};
import std.core.time;

const Entry = struct { term: u32, cmd: []const u8 };

const Msg = union(enum) {
    ask: struct { term: u32, from: usize, last: usize, last_term: u32 },
    vote: struct { term: u32, from: usize, yes: bool },
    append: struct { term: u32, from: usize, prev: usize, prev_term: u32, commit: usize, entries: []const Entry },
    appended: struct { term: u32, from: usize, ok: bool, upto: usize },
    submit: struct { cmd: []const u8 },
};

const Saved = struct { term: u32 = 0, voted: ?usize = null, log: []const Entry = &.{} };

const Role = enum { follower, candidate, leader };

/// 谁当了主、应用了第几条：测试看的
const Watch = struct {
    led: Fn(usize, u32) void,
    applied: Fn(usize, usize, []const u8) void,
};

const Node = struct {
    a: mem.Allocator, // 一个区：活到节点停
    fs: io.Io,
    sock: io.UdpSocket,
    me: usize,
    peers: []const io.Address,
    watch: Watch,
    rng: Random,
    term: u32 = 0,
    voted: ?usize = null,
    log: List(Entry),
    role: Role = .follower,
    votes: usize = 0,
    commit: usize = 0, // 前几条提交了
    done: usize = 0, // 前几条应用了
    shown: usize = 0, // 里面不空的几条
    next: []usize,
    match: []usize,
    wake: time.Instant,

    fn init(a: mem.Allocator, fs: io.Io, me: usize, peers: []const io.Address, seed: u64, watch: Watch) !Node {
        var n = Node{
            .a, .fs, .me, .peers, .watch, .sock = try io.UdpSocket.bind(fs, peers[me]), .rng = Random.init(seed),
            .log = List(Entry).init(a), .next = mem.alloc(a, usize, peers.len), .match = mem.alloc(a, usize, peers.len),
            .wake = time.Instant.now()
        };
        errdefer n.sock.close(fs);
        if (io.read_file(fs, a, "raft.json")) |text| {
            const s = try json.parse(Saved, a, text);
            n.term = s.term;
            n.voted = s.voted;
            n.log.append_slice(s.log);
        } else |e| {
            if (e != error.not_found) return e;
        }
        n.rest();
        return n;
    }

    fn run(self: *Node) !void {
        defer self.sock.close(self.fs);
        var buf: [65536]u8 = undefined;
        while (true) {
            if (self.wake.is_past()) {
                if (self.role == .leader) self.beat() else try self.stand();
                continue;
            }
            const d = self.sock.recv_from_within(self.fs, &buf, self.wake.left()) catch |e| {
                if (e == error.timed_out) continue;
                return e;
            };
            const m = json.parse(Msg, self.a, mem.dupe(self.a, u8, buf[0..d.len])) catch continue;
            try self.hear(m);
        }
    }

    // 多久没听到主的消息就自己站出来
    fn rest(self: *Node) void {
        self.wake = time.Instant.now() + .from_ms(150 + self.rng.below(150));
    }

    fn save(self: *Node) !void {
        const text = try json.to_text(self.a, Saved{ .term = self.term, .voted = self.voted, .log = self.log.items });
        try io.write_atomic(self.fs, self.a, "raft.json", text, true);
    }

    fn send(self: *Node, to: usize, m: Msg) void {
        const text = json.to_text(self.a, m) catch return;
        _ = self.sock.send_to(self.fs, text, self.peers[to]) catch {};
    }

    fn last_term(self: *const Node) u32 {
        return if (self.log.last()) |e| e.term else 0;
    }

    fn stand(self: *Node) !void {
        self.term += 1;
        self.role = .candidate;
        self.voted = self.me;
        self.votes = 1;
        try self.save();
        self.rest();
        for i in [0..self.peers.len) {
            if (i != self.me) self.send(i, .{ .ask = .{ .term = self.term, .from = self.me, .last = self.log.items.len, .last_term = self.last_term() } });
        }
    }

    // 主：给每个从发它缺的（没有缺的就是心跳）
    fn beat(self: *Node) void {
        self.wake = time.Instant.now() + .from_ms(50);
        for i in [0..self.peers.len) { if (i != self.me) self.feed(i); }
    }

    fn feed(self: *Node, i: usize) void {
        const prev = self.next[i];
        const upto = #min(self.log.items.len, prev + 20);
        self.send(i, .{ .append = .{
            .term = self.term, .from = self.me, .prev, .prev_term = if (prev == 0) 0 else self.log.items[prev - 1].term,
            .commit = self.commit, .entries = self.log.items[prev..upto]
        } });
    }

    // 见到更新的任期：退下来
    fn follow(self: *Node, term: u32) !void {
        if (term <= self.term) return;
        self.term = term;
        self.voted = null;
        self.role = .follower;
        try self.save();
        self.rest();
    }

    fn hear(self: *Node, m: Msg) !void {
        switch (m) {
            .ask => |x| {
                try self.follow(x.term);
                const newer = x.last_term > self.last_term() or (x.last_term == self.last_term() and x.last >= self.log.items.len);
                const yes = x.term == self.term and newer and (self.voted ?? x.from) == x.from;
                if (yes) {
                    self.voted = x.from;
                    try self.save();
                    self.rest();
                }
                self.send(x.from, .{ .vote = .{ .term = self.term, .from = self.me, .yes } });
            },
            .vote => |x| {
                try self.follow(x.term);
                if (self.role != .candidate or x.term != self.term or !x.yes) return;
                self.votes += 1;
                if (self.votes * 2 <= self.peers.len) return;
                self.role = .leader;
                self.log.push(.{ .term = self.term, .cmd = "" }); // 空的一条：前任留下的只能跟着这一任的一起提交（论文 5.4.2）
                try self.save();
                for *n in self.next { n.* = self.log.items.len; }
                for *n in self.match { n.* = 0; }
                self.watch.led(self.me, self.term);
                self.beat();
            },
            .append => |x| {
                try self.follow(x.term);
                if (x.term < self.term) return self.send(x.from, .{ .appended = .{ .term = self.term, .from = self.me, .ok = false, .upto = 0 } });
                self.role = .follower;
                self.rest();
                const fits = x.prev <= self.log.items.len and (x.prev == 0 or self.log.items[x.prev - 1].term == x.prev_term);
                if (fits) {
                    var changed = false;
                    for e, i in x.entries, [x.prev..) {
                        if (i < self.log.items.len) {
                            if (self.log.items[i].term == e.term) continue;
                            self.log.truncate(i);
                        }
                        self.log.push(e);
                        changed = true;
                    }
                    if (changed) try self.save();
                    self.commit = #max(self.commit, #min(x.commit, x.prev + x.entries.len));
                    self.apply();
                }
                self.send(x.from, .{ .appended = .{
                    .term = self.term, .from = self.me, .ok = fits, .upto = if (fits) x.prev + x.entries.len else #min(x.prev, self.log.items.len)
                } });
            },
            .appended => |x| {
                try self.follow(x.term);
                if (self.role != .leader or x.term != self.term) return;
                if (!x.ok) {
                    self.next[x.from] = if (x.upto < self.next[x.from]) x.upto else self.next[x.from] -| 1;
                    return self.feed(x.from);
                }
                self.match[x.from] = #max(self.match[x.from], x.upto);
                self.next[x.from] = self.match[x.from];
                self.agree();
                if (self.next[x.from] < self.log.items.len) self.feed(x.from);
            },
            .submit => |x| {
                if (self.role != .leader) return;
                for e in self.log.items { if (e.cmd == x.cmd) return; } // 客户端重发的
                self.log.push(.{ .term = self.term, .cmd = x.cmd });
                try self.save();
                self.beat();
            },
        }
    }

    // 过半的都有了、又是这一任的：提交
    fn agree(self: *Node) void {
        var n = self.log.items.len;
        while (n > self.commit) : (n -= 1) {
            if (self.log.items[n - 1].term != self.term) return;
            var have: usize = 1;
            for m, i in self.match, [0..) { if (i != self.me and m >= n) have += 1; }
            if (have * 2 <= self.peers.len) continue;
            self.commit = n;
            return self.apply();
        }
    }

    fn apply(self: *Node) void {
        while (self.done < self.commit) : (self.done += 1) {
            const cmd = self.log.items[self.done].cmd;
            if (cmd.len == 0) continue;
            self.watch.applied(self.me, self.shown, cmd);
            self.shown += 1;
        }
    }
};

// ---------------------------------------------------------------- 折腾它

const count = 5;

const World = struct {
    a: mem.Allocator,
    sim: *io.SimIo,
    hosts: [count]*io.SimHost = undefined,
    peers: [count]io.Address = undefined,
    leaders: HashMap(u32, usize) = .{}, // 任期 → 谁
    truth: List([]const u8), // 应用过的
    reach: [count]usize = #splat([count]usize, 0),
    rng: Random,
    group: *io.Group,
    wrong: u32 = 0,

    fn led(self: *World, who: usize, term: u32) void {
        if (self.leaders.get(term)) |other| {
            if (other != who) self.say($"two leaders in term {term}: {other} and {who}");
        }
        self.leaders.put(self.a, term, who);
    }

    fn applied(self: *World, who: usize, at: usize, cmd: []const u8) void {
        self.reach[who] = #max(self.reach[who], at + 1);
        if (at < self.truth.items.len) {
            if (self.truth.items[at] != cmd) self.say($"node {who} applied {cmd} at {at}, others {self.truth.items[at]}");
        } else self.truth.push(mem.dupe(self.a, u8, cmd));
    }

    fn say(self: *World, s: fmt.Interp) void {
        self.wrong += 1;
        io.println(s);
    }

    fn start(self: *World, i: usize) !void {
        try self.group.spawn(node, .{ self, i, self.hosts[i].io(), self.rng.next() });
    }
};

fn node(w: *World, i: usize, fs: io.Io, seed: u64) void {
    var arena = mem.Arena.init(w.a);
    defer arena.deinit();
    const watch = Watch{ .led = |who, term| => w.led(who, term), .applied = |who, at, cmd| => w.applied(who, at, cmd) };
    var n = Node.init(arena.allocator(), fs, i, &w.peers, seed, watch) catch |e| {
        if (e != error.canceled) w.say($"node {i} can't start: {e}");
        return;
    };
    n.run() catch |e| { if (e != error.canceled) w.say($"node {i} stopped: {e}"); };
}

// 客户端：每 40 毫秒给所有的发一条，没应用的过一会儿重发
fn client(w: *World, fs: io.Io, total: usize) void {
    const s = io.UdpSocket.bind(fs, io.Address.parse("0.0.0.0").!) catch return;
    defer s.close(fs);
    var i: usize = 0;
    while (w.truth.items.len < total) : (i += 1) {
        const cmd = fmt.alloc_print(w.a, $"set x{i % total}");
        defer mem.free(w.a, cmd);
        const text = json.to_text(w.a, Msg{ .submit = .{ .cmd } }) catch return;
        defer mem.free(w.a, text);
        for p in w.peers { _ = s.send_to(fs, text, p) catch {}; }
        fs.sleep(.from_ms(40)) catch return;
    }
}

fn play(sim: *io.SimIo, a: mem.Allocator, seed: u64) !u32 {
    var g = io.Group.init(sim.io(), a); errdefer g.deinit();
    var w = World{ .a, .sim, .truth = List([]const u8).init(a), .rng = Random.init(seed), .group = &g };
    for *h, i in &w.hosts, [0..) {
        const name = fmt.alloc_print(a, $"n{i}");
        defer mem.free(a, name);
        h.* = sim.host(name);
        w.peers[i] = h.*.address(7000);
    }
    for i in [0..count) { try w.start(i); }
    try g.spawn(client, .{ &w, sim.host("client").io(), 60 as usize });
    const fs = sim.io();
    for _ in [0..40) { // 折腾
        try fs.sleep(.from_ms(w.rng.below(400)));
        const x = w.rng.below(count) as usize;
        const y = w.rng.below(count) as usize;
        switch (w.rng.below(4)) {
            0 => {
                w.hosts[x].crash();
                try fs.sleep(.from_ms(w.rng.below(300)));
                w.hosts[x] = w.hosts[x].restart();
                try w.start(x);
            },
            1 => { if (x != y) sim.cut(w.hosts[x], w.hosts[y]); },
            2 => sim.heal(w.hosts[x], w.hosts[y]),
            else => {
                w.hosts[x].unplug();
                try fs.sleep(.from_ms(w.rng.below(600)));
                w.hosts[x].plug();
            },
        }
    }
    for x in w.hosts { for y in w.hosts { sim.heal(x, y); } }
    const calm = time.Instant.now();
    while (calm.elapsed().secs() < 30.0) {
        try fs.sleep(.from_ms(100));
        if (w.reach[0..].all(|r| => r == 60)) break;
    }
    for r, i in w.reach, [0..) { if (r != 60) w.say($"node {i} only got to {r} of 60"); }
    g.cancel();
    g.wait();
    for c in w.truth.items { mem.free(a, c); }
    w.truth.deinit();
    w.leaders.deinit(a);
    return w.wrong;
}

pub fn main() !void {
    const a = mem.c_allocator();
    var bad: u32 = 0;
    for seed in [1 as u64 .. 21) {
        var sim = io.SimIo.init(a, .{ .seed, .latency = .from_ms(3), .jitter = .from_ms(15), .loss = 0.05 });
        defer sim.deinit();
        bad += (try sim.run(play, .{ &sim, a, seed }));
    }
    io.println($"20 runs, {bad} wrong");
}
