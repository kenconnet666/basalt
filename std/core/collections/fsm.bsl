//*
有限状态机 std.core.fsm（docs/std.md 第 5 节；第十六批，用户 2026-12-12 定做；2026-12-13 定放进 std.core，样子自己定的）。
状态、事件是两个枚举；转移表是类型构造器的编译期实参，在类型里的 comptime 块里查（同一个状态同一个事件写了两条、
父状态成环是编译错误，附注指到造实例的地方），查好是一张 [状态][事件] 的表，fire 就是查一次表——和手写的 switch 一样快。

    const Door = fsm.Machine(State, Event, &.{
        .{ .closed, .open, .opened },
        .{ .opened, .close, .closed },
        .{ .closed, .lock, .locked },
        .{ .locked, .unlock, .closed },
    }, &.{});
    var d = Door.init(.closed);
    _ = d.fire(.open) catch return error.invalid_transition;              // 这个状态下不能发生的事件是 error.invalid_transition，状态不变
    if (d.can(.lock)) …
    const s = Door.next(.closed, .open); // 编译期就知道的转移：不合法是编译错误

层次状态机：第四个参数是父状态 .{ 子, 父 }——子状态没写的事件交给父状态（算表时就继承好），转到复合状态时落到它第一个写的子状态；
当前状态总是叶子，d.is_in(.moving) 问在不在某个复合状态里。d.fire_with(e, &h) 按 UML 的顺序调 h 的 exit(s) / enter(s)：
从当前状态往上退到和目标共同的祖先（不含），换状态，再往下进到目标；自己转到自己是退出再进入。h 没写哪个方法就不调。
*//

// 一条转移 .{ 从哪个状态, 什么事件, 到哪个状态 }：位置元组，.closed 这些按 S / E 落地
pub fn Edge(S: type, E: type) type {
    return #Struct(&[3]#StructField{ .{ .name = "0", .type = S }, .{ .name = "1", .type = E }, .{ .name = "2", .type = S } });
}

// 父状态 .{ 子, 父 }（层次状态机）
pub fn Parent(S: type) type {
    return #Struct(&[2]#StructField{ .{ .name = "0", .type = S }, .{ .name = "1", .type = S } });
}

// S、E 是枚举；edges 是转移表，parents 是父状态（没有就是平的状态机）
pub const Machine(S: type, E: type, comptime edges: []const Edge(S, E), comptime parents: []const Parent(S) = &.{}) = struct {
    state: S, // 当前状态（层次状态机里总是叶子）

    pub const State = S;
    pub const Event = E;
    pub const Error = enum { invalid_transition };
    // fire 的结果：从哪到哪（都是叶子）
    pub const Transition = struct { from: S, event: E, to: S };

    const ns = #fields(S).len;
    const ne = #fields(E).len;
    const none = ns; // 父状态表里的“没有”：顶层

    const Problem = enum { ok, duplicate, two_parents, cycle };
    const Plan = struct {
        next: [ns][ne]usize, // 到哪个叶子的下标 + 1；0 是这个事件在这个状态（连同它的父状态）下不能发生
        parent: [ns]usize, // 父状态的下标，none 是顶层
        leaf: [ns]usize, // 转到这个状态时落到哪个叶子（复合状态是它第一个写的子状态，一层层往下）
        depth: [ns]usize,
        problem: Problem,
        at_s: usize, // 出问题的状态、事件（报错用）
        at_e: usize,
    };

    fn all_states() [ns]S {
        var xs: [ns]S = undefined;
        for f, i in #fields(S), [0..) { xs[i] = #field(S, f.name); }
        return xs;
    }

    const states = comptime all_states();
    const plan = comptime build();

    comptime {
        if (plan.problem == .duplicate) {
            #compile_error($"fsm.Machine: state '{#fields(S)[plan.at_s].name}' has two edges on event '{#fields(E)[plan.at_e].name}'");
        } else if (plan.problem == .two_parents) {
            #compile_error($"fsm.Machine: state '{#fields(S)[plan.at_s].name}' is given two parents");
        } else if (plan.problem == .cycle) {
            #compile_error($"fsm.Machine: the parents of state '{#fields(S)[plan.at_s].name}' go round in a cycle");
        }
    }

    pub fn init(s: S) Self {
        return .{ .state = states[plan.leaf[index(s)]] };
    }

    // e 在 from 下转到哪（层次状态机里子状态没写的找父状态的）；不能发生是 null
    pub fn next_of(from: S, e: E) S | null {
        const k = plan.next[index(from)][event_index(e)];
        if (k == 0) return null;
        return states[k - 1];
    }

    // 编译期就知道的转移：不合法是编译错误
    pub fn next(comptime from: S, comptime e: E) S {
        const k = comptime plan.next[index(from)][event_index(e)];
        if (k == 0) #compile_error($"fsm.Machine: event '{#tag_name(e)}' can't happen in state '{#tag_name(from)}'");
        return states[k - 1];
    }

    pub fn can(self: Self, e: E) bool {
        return next_of(self.state, e) != null;
    }

    pub fn fire(self: *Self, e: E) Transition | !Error {
        const to = next_of(self.state, e);
        if (to == null) return error.invalid_transition;
        const t = Transition{ .from = self.state, .event = e, .to };
        self.state = to;
        return t;
    }

    // 同 fire，按 UML 的顺序调 h 的 exit(s: S) / enter(s: S)（有哪个调哪个）：往上退到和目标共同的祖先（不含）、换状态、往下进到目标
    pub fn fire_with(self: *Self, e: E, h: *$H) Transition | !Error {
        const from = index(self.state);
        const k = plan.next[from][event_index(e)];
        if (k == 0) return error.invalid_transition;
        const to = k - 1;
        const top = if (from == to) plan.parent[from] else common(from, to);
        var s = from;
        while (s != top) : (s = plan.parent[s]) {
            if (#has_method(H, "exit")) h.exit(states[s]);
        }
        self.state = states[to];
        var path: [ns]usize = undefined;
        var n: usize = 0;
        var d = to;
        while (d != top) : (d = plan.parent[d]) {
            path[n] = d;
            n += 1;
        }
        while (n > 0) {
            n -= 1;
            if (#has_method(H, "enter")) h.enter(states[path[n]]);
        }
        return Transition{ .from = states[from], .event = e, .to = states[to] };
    }

    // 当前状态是 s，或者在 s 里面（s 是它的祖先）
    pub fn is_in(self: Self, s: S) bool {
        const want = index(s);
        var i = index(self.state);
        while (i != none) : (i = plan.parent[i]) {
            if (i == want) return true;
        }
        return false;
    }

    fn index(s: S) usize {
        for f, i in #fields(S), [0..) {
            if (s == #field(S, f.name)) return i;
        }
        unreachable;
    }

    fn event_index(e: E) usize {
        for f, i in #fields(E), [0..) {
            if (e == #field(E, f.name)) return i;
        }
        unreachable;
    }

    // a、b 共同的祖先（下标；没有是 none）
    fn common(a0: usize, b0: usize) usize {
        var a = a0;
        var b = b0;
        while (plan.depth[a] > plan.depth[b]) a = plan.parent[a];
        while (plan.depth[b] > plan.depth[a]) b = plan.parent[b];
        while (a != b) {
            a = plan.parent[a];
            b = plan.parent[b];
        }
        return a;
    }

    // 查表、算表（编译期跑）：父状态 → 深度 → 每个状态落到的叶子 → 每个状态自己写的转移 → 子状态没写的从父状态继承
    fn build() Plan {
        var p: Plan = undefined;
        p.problem = .ok;
        p.at_s = 0;
        p.at_e = 0;
        var first_child: [ns]usize = undefined;
        for i in [0..ns) { // 先都填上：查出问题提前返回时表也是完整的（报了错，后面用到它的不再连带报错）
            p.parent[i] = none;
            first_child[i] = none;
            p.depth[i] = 0;
            p.leaf[i] = i;
            for j in [0..ne) { p.next[i][j] = 0; }
        }
        for pc in parents {
            const .{ child, par } = pc;
            const c = index(child);
            if (p.parent[c] != none) return fail(p, .two_parents, c, 0);
            p.parent[c] = index(par);
            if (first_child[index(par)] == none) first_child[index(par)] = c;
        }
        for i in [0..ns) {
            var d: usize = 0;
            var j = p.parent[i];
            while (j != none) : (j = p.parent[j]) {
                d += 1;
                if (d > ns) return fail(p, .cycle, i, 0);
            }
            p.depth[i] = d;
        }
        for i in [0..ns) {
            var l = i;
            while (first_child[l] != none) l = first_child[l];
            p.leaf[i] = l;
        }
        var own: [ns][ne]usize = undefined;
        for i in [0..ns) {
            for j in [0..ne) { own[i][j] = 0; }
        }
        for edge in edges {
            const .{ from, ev, to } = edge;
            const i = index(from);
            const j = event_index(ev);
            if (own[i][j] != 0) return fail(p, .duplicate, i, j);
            own[i][j] = p.leaf[index(to)] + 1;
        }
        for i in [0..ns) {
            for j in [0..ne) {
                var s = i;
                p.next[i][j] = 0;
                while (s != none) : (s = p.parent[s]) {
                    if (own[s][j] != 0) {
                        p.next[i][j] = own[s][j];
                        break;
                    }
                }
            }
        }
        return p;
    }

    fn fail(p0: Plan, why: Problem, s: usize, e: usize) Plan {
        var p = p0;
        p.problem = why;
        p.at_s = s;
        p.at_e = e;
        return p;
    }
};

const Door = enum { closed, opened, locked };
const DoorEvent = enum { open, close, lock, unlock };
const DoorMachine = Machine(Door, DoorEvent, &.{
    .{ .closed, .open, .opened },
    .{ .opened, .close, .closed },
    .{ .closed, .lock, .locked },
    .{ .locked, .unlock, .closed },
});

test "状态机：平的转移表，不合法的事件报错、状态不变" {
    var d = DoorMachine.init(.closed);
    const t = d.fire(.open) catch return error.invalid_transition;
    #expect(t.from == .closed and t.to == .opened and d.state == .opened) catch |err| return err;
    #expect(!d.can(.lock) and d.can(.close)) catch |err| return err;
    #expect_error(error.invalid_transition, d.fire(.lock)) catch |err| return err;
    #expect(d.state == .opened) catch |err| return err;
    _ = d.fire(.close) catch return error.invalid_transition;
    _ = d.fire(.lock) catch return error.invalid_transition;
    #expect(d.state == .locked and DoorMachine.next_of(.locked, .open) == null) catch |err| return err;
    #expect(DoorMachine.next(.locked, .unlock) == .closed) catch |err| return err;
}

// 层次：moving 有 walk、run 两个子状态；stop 写在 moving 上，两个子状态都能用；进 moving 落到 walk
const Body = enum { idle, moving, walk, run };
const BodyEvent = enum { go, faster, stop };
const BodyMachine = Machine(Body, BodyEvent, &.{
    .{ .idle, .go, .moving },
    .{ .walk, .faster, .run },
    .{ .run, .faster, .run },
    .{ .moving, .stop, .idle },
}, &.{ .{ .walk, .moving }, .{ .run, .moving } });

const Log = struct {
    buf: [16][]const u8 = undefined,
    n: usize = 0,

    fn enter(self: *Log, s: Body) void {
        self.buf[self.n] = switch (s) {
            .idle => "+idle",
            .moving => "+moving",
            .walk => "+walk",
            .run => "+run",
        };
        self.n += 1;
    }

    fn exit(self: *Log, s: Body) void {
        self.buf[self.n] = switch (s) {
            .idle => "-idle",
            .moving => "-moving",
            .walk => "-walk",
            .run => "-run",
        };
        self.n += 1;
    }
};

test "状态机：层次——子状态继承父状态的转移，进复合状态落到第一个子状态，exit / enter 按 UML 的顺序" {
    var m = BodyMachine.init(.idle);
    var log = Log{};
    _ = m.fire_with(.go, &log) catch return error.invalid_transition; // idle → moving（落到 walk）：-idle +moving +walk
    #expect(m.state == .walk and m.is_in(.moving) and !m.is_in(.idle)) catch |err| return err;
    _ = m.fire_with(.faster, &log) catch return error.invalid_transition; // walk → run：-walk +run（不退 moving）
    _ = m.fire_with(.faster, &log) catch return error.invalid_transition; // run → run：自己转到自己，退出再进入
    _ = m.fire_with(.stop, &log) catch return error.invalid_transition; // stop 写在 moving 上：-run -moving +idle
    const want = [_][]const u8{ "-idle", "+moving", "+walk", "-walk", "+run", "-run", "+run", "-run", "-moving", "+idle" };
    #expect(log.n == want.len) catch |err| return err;
    for w, i in want, [0..) { (#expect(log.buf[i] == w) catch |err| return err); }
    #expect(BodyMachine.init(.moving).state == .walk) catch |err| return err;
}
