//*
实体组件系统 std.core.ecs（docs/std.md 第 5 节；第十六批，用户 2026-12-12 定做；2026-12-13 定放进 std.core，样子自己定的）。
组件的种类在造类型时给（一个类型的元组），每种组件一个稀疏集合（密的组件数组 + 实体下标到位置的表，同 EnTT）；
查询是编译期展开的循环：先挑查的几种里最少的那列走，别的几种按表查有没有，一行是和查询一样样子的元组。

    const World = ecs.World(.{ Position, Velocity, Health });
    var w = World{};
    // 用完后调用 w.deinit(a)，提前返回也要释放。
    const e = try w.spawn(a, .{ Position{ .x = 0 }, Velocity{ .dx = 1 } });
    try w.add(a, e, Health{ .hp = 3 });
    for (w.query(.{ *Position, Velocity })) |.{ p, v }| p.x += v.dx;   // *C 给指针（能改），C 给一份拷贝
    for (w.query(.{ ecs.Entity, Health })) |.{ id, h }| …              // ecs.Entity 给实体的句柄
    for (w.query_without(.{*Position}, .{Frozen})) |.{p}| …            // 排除有 Frozen 的

实体是下标加代数：despawn 以后下标重用、代数加一，旧的句柄 alive() 是 false，在它上面 add / get 报错或者给 null。
遍历时别增删正在查的那几种组件（删一个会把最后一个挪到它的位置上）：要删的先记下来，遍历完再删。只给一个线程用。
*//

import std.core.mem;
import std.core.collections.{List};

// 实体的句柄：下标 + 代数（下标重用时代数加一，旧的句柄就失效了）
pub const Entity = struct {
    index: u32,
    gen: u32,
};

// 一种组件的存储（稀疏集合）：entities、data 是密的、一一对应，sparse 是实体下标 → 在密的数组里的位置 + 1（0 是没有）
pub const Store(C: type) = struct {
    entities: List(u32) = .{},
    data: List(C) = .{},
    sparse: List(u32) = .{},

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        self.entities.deinit(a);
        self.data.deinit(a);
        self.sparse.deinit(a);
    }

    pub fn len(self: *const Self) usize {
        return self.data.items.len;
    }

    // 实体下标 e 的组件在密的数组里的位置
    pub fn pos(self: *const Self, e: u32) ?usize {
        if (e >= self.sparse.items.len) return null;
        const k = self.sparse.items[e];
        return if (k == 0) null else (k - 1) as usize;
    }

    // 有了就换掉
    pub fn put(self: *Self, a: mem.Allocator, e: u32, v: C) mem.Error!void {
        if (self.pos(e)) |k| {
            self.data.items[k] = v;
            return;
        }
        while (self.sparse.items.len <= e) (self.sparse.push(a, 0) catch |err| return err);
        self.entities.push(a, e) catch |err| return err;
        self.data.push(a, v) catch |err| return err;
        self.sparse.items[e] = self.data.items.len as u32;
    }

    // 最后一个挪到删掉的位置上；没有是 false
    pub fn remove(self: *Self, e: u32) bool {
        const k = self.pos(e) orelse return false;
        _ = self.entities.swap_remove(k);
        _ = self.data.swap_remove(k);
        if (k < self.entities.items.len) self.sparse.items[self.entities.items[k]] = (k + 1) as u32;
        self.sparse.items[e] = 0;
        return true;
    }
};

// 每种组件一个 Store，字段名同元组的 "0"、"1"……
fn Stores(comptime cs: $T) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    for (#fields(T), 0..) |f, i| fs[i] = .{ .name = f.name, .type = Store(#field(cs, f.name)), .default = .{} };
    return #Struct(&fs);
}

// 查询的一行：和查询一样样子的元组
fn Row(comptime q: $Q) type {
    comptime var fs: [#fields(Q).len]#StructField = undefined;
    for (#fields(Q), 0..) |f, i| fs[i] = .{ .name = f.name, .type = #field(q, f.name) };
    return #Struct(&fs);
}

// 查询里写的 *C / C 是哪种组件
fn Base(A: type) type {
    return if (#type_kind(A) == .pointer) #elem(A) else A;
}

// components：组件类型的元组（.{ Position, Velocity }）
pub const World(comptime components: $T) = struct {
    stores: Stores(components) = .{},
    gens: List(u32) = .{}, // 每个下标现在的代数
    alive_at: List(bool) = .{},
    free: List(u32) = .{}, // despawn 掉、可以重用的下标
    live: usize = 0,

    const n = #fields(T).len;

    comptime {
        for (#fields(T), 0..) |f, i| {
            for (#fields(T), 0..) |g, j| {
                if (i < j and #field(components, f.name) == #field(components, g.name)) #compile_error($"ecs.World: component '{#type_name(#field(components, f.name))}' is listed twice");
            }
        }
    }

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        for (#fields(T)) |f| #field(self.stores, f.name).deinit(a);
        self.gens.deinit(a);
        self.alive_at.deinit(a);
        self.free.deinit(a);
        self.* = .{};
    }

    // 新的实体，带着这些组件（组件的元组，可以是空的 .{}）
    pub fn spawn(self: *Self, a: mem.Allocator, comps: $C) anyerror!Entity {
        var e: Entity = undefined;
        if (self.free.pop()) |i| {
            e = .{ .index = i, .gen = self.gens.items[i] };
            self.alive_at.items[i] = true;
        } else {
            e = .{ .index = self.gens.items.len as u32, .gen = 0 };
            self.gens.push(a, 0) catch |err| return err;
            self.alive_at.push(a, true) catch |err| return err;
        }
        self.live += 1;
        for (#fields(C)) |f| (self.add(a, e, #field(comps, f.name)) catch |err| return err);
        return e;
    }

    // 删掉实体和它的组件；句柄已经失效的什么也不做
    pub fn despawn(self: *Self, a: mem.Allocator, e: Entity) anyerror!void {
        if (!self.alive(e)) return;
        for (#fields(T)) |f| _ = #field(self.stores, f.name).remove(e.index);
        self.gens.items[e.index] += 1;
        self.alive_at.items[e.index] = false;
        self.live -= 1;
        self.free.push(a, e.index) catch |err| return err;
    }

    pub fn alive(self: *const Self, e: Entity) bool {
        return e.index < self.gens.items.len and self.alive_at.items[e.index] and self.gens.items[e.index] == e.gen;
    }

    // 活着的实体有几个
    pub fn len(self: *const Self) usize {
        return self.live;
    }

    // 加上（有了就换掉）；实体失效了是 error.dead_entity
    pub fn add(self: *Self, a: mem.Allocator, e: Entity, v: $V) anyerror!void {
        if (!self.alive(e)) return error.dead_entity;
        self.store(V).put(a, e.index, v) catch |err| return err;
    }

    // 去掉；没有这个组件（或者实体失效了）是 false
    pub fn remove(self: *Self, e: Entity, C: type) bool {
        if (!self.alive(e)) return false;
        return self.store(C).remove(e.index);
    }

    pub fn get(self: *Self, e: Entity, C: type) ?*C {
        if (!self.alive(e)) return null;
        const s = self.store(C);
        const k = s.pos(e.index) orelse return null;
        return &s.data.items[k];
    }

    pub fn has(self: *Self, e: Entity, C: type) bool {
        return self.get(e, C) != null;
    }

    // 有组件 C 的实体有几个
    pub fn count(self: *Self, C: type) usize {
        return self.store(C).len();
    }

    // 组件 C 的存储（C 不是这个 World 的组件是编译错误）
    pub fn store(self: *Self, C: type) *Store(C) {
        const i = comptime index_of(C);
        if (i == n) #compile_error($"ecs.World: '{#type_name(C)}' isn't one of its components");
        return &#field(self.stores, #fields(T)[i].name);
    }

    // 有这几种组件的实体：一行是和 q 一样样子的元组（*C 是指针、C 是拷贝、Entity 是句柄）
    pub fn query(self: *Self, comptime q: $Q) Query(Self, q, .{}) {
        return Query(Self, q, .{}).start(self);
    }

    // 同 query，排除有 not 里任何一种组件的
    pub fn query_without(self: *Self, comptime q: $Q, comptime not: $N) Query(Self, q, not) {
        return Query(Self, q, not).start(self);
    }

    fn index_of(C: type) usize {
        for (#fields(T), 0..) |f, i| {
            if (#field(components, f.name) == C) return i;
        }
        return n;
    }
};

// w.query(…) 的迭代器：start 时挑查的几种组件里最少的那列走；next 里别的几种按表查，排除的查没有
pub const Query(W: type, comptime q: $Q, comptime not: $N) = struct {
    w: *W,
    driver: usize = 0, // 走 q 的第几项（它是组件，不是 Entity）
    i: usize = 0,

    const m = #fields(Q).len;

    pub fn start(w: *W) Self {
        var it = Self{ .w, .driver = m };
        var best: usize = 0;
        for (#fields(Q), 0..) |f, k| {
            const A = #field(q, f.name);
            if (A != Entity) {
                const c = w.count(Base(A));
                if (it.driver == m or c < best) {
                    it.driver = k;
                    best = c;
                }
            }
        }
        if (it.driver == m) #panic("ecs: a query needs at least one component");
        return it;
    }

    pub fn next(self: *Self) ?Row(q) {
        for (#fields(Q), 0..) |f, k| {
            const A = #field(q, f.name);
            if (A != Entity) {
                if (self.driver == k) return self.step(Base(A));
            }
        }
        return null;
    }

    fn step(self: *Self, D: type) ?Row(q) {
        const ents = self.w.store(D).entities.items;
        while (self.i < ents.len) {
            const e = ents[self.i];
            self.i += 1;
            if (self.matches(e)) return self.row(e);
        }
        return null;
    }

    fn matches(self: *Self, e: u32) bool {
        for (#fields(Q)) |f| {
            const A = #field(q, f.name);
            if (A != Entity) {
                if (self.w.store(Base(A)).pos(e) == null) return false;
            }
        }
        for (#fields(N)) |f| {
            if (self.w.store(#field(not, f.name)).pos(e) != null) return false;
        }
        return true;
    }

    fn row(self: *Self, e: u32) Row(q) {
        var r: Row(q) = undefined;
        for (#fields(Q)) |f| {
            const A = #field(q, f.name);
            if (A == Entity) {
                #field(r, f.name) = Entity{ .index = e, .gen = self.w.gens.items[e] };
            } else {
                const s = self.w.store(Base(A));
                const k = s.pos(e).?;
                if (#type_kind(A) == .pointer) {
                    #field(r, f.name) = &s.data.items[k];
                } else {
                    #field(r, f.name) = s.data.items[k];
                }
            }
        }
        return r;
    }
};

import std.core.testing;

const Position = struct { x: f32 };
const Velocity = struct { dx: f32 };
const Health = struct { hp: i32 };
const Frozen = struct {};
const Game = World(.{ Position, Velocity, Health, Frozen });

test "ecs：加组件、查询（指针能改、拷贝不改）、排除、取实体的句柄" {
    const a = testing.allocator();
    var w = Game{};
    const failed_with: ?anyerror = finish: {
        const e1 = w.spawn(a, .{ Position{ .x = 0 }, Velocity{ .dx = 1 } }) catch |err| break :finish err;
        const e2 = w.spawn(a, .{ Position{ .x = 10 }, Velocity{ .dx = 2 }, Frozen{} }) catch |err| break :finish err;
        const e3 = w.spawn(a, .{Position{ .x = 100 }}) catch |err| break :finish err;
        w.add(a, e3, Health{ .hp = 3 }) catch |err| break :finish err;
        for (0..3) |_| {
            for (w.query(.{ *Position, Velocity })) |.{ p, v }| p.x += v.dx;
        }
        #expect(w.get(e1, Position).?.x == 3 and w.get(e2, Position).?.x == 16 and w.get(e3, Position).?.x == 100) catch |err| break :finish err;
        var moved: usize = 0;
        for (w.query_without(.{*Position}, .{Frozen})) |.{ p }| {
            p.x = 0;
            moved += 1;
        }
        #expect(moved == 2 and w.get(e2, Position).?.x == 16) catch |err| break :finish err;
        for (w.query(.{ Entity, Health })) |.{ id, h }| (#expect(id.index == e3.index and h.hp == 3) catch |err| break :finish err);
        #expect(w.count(Position) == 3 and w.has(e3, Health) and !w.has(e1, Health)) catch |err| break :finish err;
        break :finish null;
    };
    w.deinit(a);
    if (failed_with) |failure| return failure;
}

test "ecs：despawn 以后句柄失效，下标重用、代数加一；去掉组件时挪动的那个还找得到" {
    const a = testing.allocator();
    var w = Game{};
    const failed_with: ?anyerror = finish: {
        const e1 = w.spawn(a, .{Health{ .hp = 1 }}) catch |err| break :finish err;
        const e2 = w.spawn(a, .{Health{ .hp = 2 }}) catch |err| break :finish err;
        const e3 = w.spawn(a, .{Health{ .hp = 3 }}) catch |err| break :finish err;
        #expect(w.remove(e1, Health)) catch |err| break :finish err; // e3 挪到 e1 的位置上
        #expect(w.get(e3, Health).?.hp == 3 and w.get(e2, Health).?.hp == 2 and w.get(e1, Health) == null) catch |err| break :finish err;
        w.despawn(a, e2) catch |err| break :finish err;
        #expect(!w.alive(e2) and w.len() == 2 and w.get(e2, Health) == null) catch |err| break :finish err;
        #expect_error(error.dead_entity, w.add(a, e2, Health{ .hp = 9 })) catch |err| break :finish err;
        const e4 = w.spawn(a, .{}) catch |err| break :finish err;
        #expect(e4.index == e2.index and e4.gen == e2.gen + 1 and w.alive(e4) and !w.alive(e2)) catch |err| break :finish err;
        break :finish null;
    };
    w.deinit(a);
    if (failed_with) |failure| return failure;
}
