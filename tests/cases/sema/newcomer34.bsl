// 照 Rust、Zig 写的：match 分 Ok / Err、Some / None，分支里拆变体，向量的零，三个参数的优先队列

import std.core.math;
import std.core.time;
import std.io;
import std.core.collections.{PriorityQueue};

const Shape = union(enum) { circle: struct { r: f32 }, rect: struct { w: f32, h: f32 }, unit };

fn may_fail(s: []const u8) !i32 {
    if (s.len == 0) return error.empty;
    return s.len as i32;
}

fn may_miss(s: []const u8) ?i32 {
    return if (s.len == 0) null else s.len as i32;
}

fn matched() void {
    switch (may_fail("abc")) { // #error(S002): a value that may be an error is taken apart with 'if (x) |v| … else |e| …'
        Ok(n) => { _ = n; },
        Err(e) => { _ = e; },
    }
    const v = switch (may_miss("ab")) { Some(n) => n, None => 0 }; // #error(S002): an optional is taken apart with 'if (x) |v| … else …'
    _ = v;
}

fn area(s: Shape) f32 {
    return switch (s) {
        Shape.Circle { r } => 3 * r * r, // #error(S002): what it holds is taken apart after the '=>': '.circle => |.{ .r }| …'
        .rect => |w, h| w * h, // #error(S002): a prong has one value to capture, the one the variant holds; its fields are taken apart with '|.{ .w, .h }|'
        Shape.Unit => 1, // #error(S002): a union's prong names a variant: '.unit'
    };
}

fn renamed(s: Shape) f32 {
    return switch (s) {
        Shape.Rect { .w = wide, h } => wide * h, // #error(S002): '.rect => |.{ .w = wide, .h }| …'
        else => 0,
    };
}

fn named(verb: []const u8, row: []const u8, c: u8) ?usize {
    const n: usize = switch (verb) {
        "go" => 1,
        other => other.len, // #error(S001): the prong for everything else is 'else => …' (the value is still 'verb')
    };
    const most = #max(u32); // #error(S010): '#max' picks among values; the largest u32 is 'num.max_of(u32)'
    _ = .{ n, most };
    return row.index_of(c); // #error(S002): expected []const u8, found u8
}

fn found(id: i32) i32 | undefined { // #error(S018): a value that may be missing has the type '?i32'
    return if (id == 0) null else id;
}

const Job = struct { at: i32 };

fn sooner(a: *const Job, b: *const Job) bool {
    return a.at < b.at;
}

fn vectors(x: f32) math.Vec3 {
    const from: math.Vec3 = math.Vec3.zero; // #error(S012): it's written '#zero(math.Vec3)'
    const k = clamp(x, 0, 1); // #error(S001): unknown function 'clamp': numbers and vectors have it as a method: 'x.clamp(lo, hi)'
    var q = PriorityQueue(Job, void, sooner).init(1, .{}); // #error(S010): 'PriorityQueue' takes 1 parameter (T), got 3
    _ = &q;
    _ = area(.{ .unit }); // #error(S002): '.unit' carries no value; write '.unit'
    const ones: math.Vec3 = math.Vec3.one; // #error(S012): it's written '#splat(math.Vec3, 1)'
    return from + ones * #splat(math.Vec3, k);
}

fn order(a: i32, b: i32) Ordering { // #error(S001): unknown type 'Ordering': nothing gives back which of three it is
    return math.order(a, b); // #error(S012): what sorts or keeps an order takes a function 'less(a, b)'
}

fn matched_last(s: Shape) f32 {
    switch (s) { // #error(S014): the result is given with 'return' (a value on the last line isn't returned on its own)
        .circle => |c| c.r,
        .rect => |r| r.w,
        .unit => 0,
    }
}

fn built(r: f32) Shape {
    const v = math.Vec3(1, 2, r); // #error(S011): 'math.Vec3' is a type; initialize it with 'math.Vec3{ 1, 2, r }'
    const w = math.Vec3{ .x = 1, .y = 2, .z = r }; // #error(S002): a vector is initialized by position: 'math.Vec3{ 1, 2, r }'
    _ = v + w;
    return Shape.circle{ .r = r }; // #error(S018): 'circle' is a variant of Shape, not a type
}

const Session = struct {
    minutes: i32,

    pub fn format(self: *const Session, w: io.Writer) !void {
        try w.print($"{self.minutes} min");
    }

    pub fn same(self: Session) @This() { // #error(P001): '@This()' is written 'Self' here
        return self;
    }
};

fn report(sessions: []const Session, wait: time.Duration) void {
    const total = 0;
    for s in sessions {
        total += s.minutes; // #error(S009): 'total' is declared 'const': declare it with 'var' to change it
        io.println(s); // #error(S002): found Session: put the value in one
    }
    _ = time.Duration.from_minutes(2) + wait * 2;
}
