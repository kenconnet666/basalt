// std.core.ecs 的编译期检查：组件写了两遍、用了不是这个 World 的组件（加、查询）；错在库里套着的实例里，附注一层层指回这里
import std.core.mem;
import std.core.ecs;

const Position = struct { x: f32 };
const Velocity = struct { dx: f32 };
const Other = struct {};
const Missing = struct {};

const Twice = ecs.World(.{ Position, Velocity, Position }); // #error(S029): component 'Position' is listed twice
const Game = ecs.World(.{ Position, Velocity });

pub fn main() void {
    const a = mem.c_allocator();
    var t = Twice{};
    t.deinit(a);
    var w = Game{};
    const e = w.spawn(a, .{Position{ .x = 1 }}) catch {
        w.deinit(a);
        return;
    };
    w.add(a, e, Other{}) catch {}; // #error(S029): 'Other' isn't one of its components
    for .{ p, o } in (w.query(.{ *Position, Missing })) { // #error(S029): 'Missing' isn't one of its components
        _ = p;
        _ = o;
    }
    w.deinit(a);
}
