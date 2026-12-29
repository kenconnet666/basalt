// 四元数从两个方向、三根轴来：转过去正好落在那个方向上；相反的方向、四种分支都对
// #output: between ok
// #output: axes ok
import std.core.math;
import std.io;

const V = math.Vec3;

fn same(a: V, b: V) bool {
    return math.length(a - b) < 0.0002;
}

pub fn main() void {
    var ok = true;
    const ways = [_]V{ .{ 1, 0, 0 }, .{ 0, 2, 0 }, .{ -3, 0, 0 }, .{ 0, 0, -1 }, .{ 1, 1, 1 }, .{ -1, -1, -1 }, .{ 0, -4, 0 }, .{ 0.2, -0.9, 0.4 } };
    for a in ways {
        for b in ways { ok = ok and same(math.quat_rotate(math.quat_between(a, b), math.normalize(a)), math.normalize(b)); }
    }
    io.println($"between {if (ok) "ok" else "bad"}");
    ok = true;
    for axis in ways {
        for deg in [_]f32{ 0, 35, 120, 180, 250 } {
            const q = math.quat_axis_angle(axis, math.radians(deg));
            const x = math.quat_rotate(q, .{ 1, 0, 0 });
            const y = math.quat_rotate(q, .{ 0, 1, 0 });
            const z = math.quat_rotate(q, .{ 0, 0, 1 });
            const back = math.quat_from_axes(x, y, z);
            const p = V{ 0.3, -1.2, 2 };
            ok = ok and same(math.quat_rotate(back, p), math.quat_rotate(q, p));
            ok = ok and same(math.quat_to_mat3(q) * p, math.quat_rotate(q, p));
        }
    }
    io.println($"axes {if (ok) "ok" else "bad"}");
}
