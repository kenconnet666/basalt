// 照新手的写法撞（2026-12-26，做游戏的小程序）：字段的类型直接写花括号、.变体{ … }
import std.io;
import std.core.collections.{Deque};

const State = union(enum) {
    idle,
    walking: struct { speed: f32, target: f32 },
    attacking: { timer: f32 }, // #error(P001): a type made of fields is written 'struct { … }'
    hit: i32,
};

const Save = struct {
    pos: { x: f32, y: f32 }, // #error(P001): a type made of fields is written 'struct { … }'
};

fn run(o: { fast: bool }) bool { // #error(P001): a type made of fields is written 'struct { … }'
    return o.fast;
}

pub fn main() void {
    var s: State = .idle;
    s = .walking{ .speed = 2, .target = 5 }; // #error(P001): a variant with a payload is written '.{ .NAME = PAYLOAD }'
    s = .attacking{ .timer = 1 }; // #error(P001): a variant with a payload is written '.{ .NAME = PAYLOAD }'
    var line: Deque(i32) = .{};
    line.push_back(3); // #error(S010): 'a' is where its memory comes from: 'mem.c_allocator()' in a small program (import std.core.mem)
    line.pop_front(); // 不要返回值：不用写 _ =
    const save = Save{ .pos = .{ .x = 1, .y = 2 } };
    io.println($"{save.pos.x} {run(.{ .fast = true })} {#tag_name(s)}");
}
