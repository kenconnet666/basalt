// L7：engine.svg_path、engine.tri_mesh（移植自 C++ 引擎的 src/core/data/svg_path.cpp、src/core/math/tri_mesh.cpp），测试照那边的四个搬：
// SVG 路径的相对命令和连写的数字、圆弧切成三次曲线、图形元素；立方体网格的体积、面积、封闭、转 f32、缩放、标记
// #test
// #output: ok   SVG 路径：相对命令、省略命令字母、H / V、闭合、连写的数字
// #output: ok   SVG 路径：半圆的圆弧切成两段三次曲线，终点准确、中点在圆上；连写的标志位
// #output: ok   SVG 图形：圆、带圆角的矩形、折线和多边形、线段按文档顺序
// #output: ok   三角网格：立方体的体积、面积、封闭、相对原点转 f32、缩放
// #output: 4 passed, 0 failed
import std.core.mem;
import std.core.testing;
import std.core.{List};
import engine.math.{Vec2d, RVec3};
import engine.svg_path.{Cmd, Problem};
import engine.svg_path;
import engine.tri_mesh.{TriMesh};

// 同 doctest 的 Approx：相对误差在 1e-5 以内（都很小时按绝对误差）
fn approx(x: f64, y: f64) bool {
    return #abs(x - y) <= 1e-5 * #max(1.0, #max(#abs(x), #abs(y)));
}

fn v2(x: f64, y: f64) Vec2d {
    return .{ .x, .y };
}

test "SVG 路径：相对命令、省略命令字母、H / V、闭合、连写的数字" {
    const a = testing.allocator();
    var c: List(Cmd) = .{};
    svg_path.parse_path(a, "m21 21-4.34-4.34M3 6h18v2H3z", &c, null) catch |err| { c.deinit(a); return err; };
    #expect(c.items.len == 7) catch |err| { c.deinit(a); return err; };
    #expect(approx(c.items[1].p[0].x, 16.66) and approx(c.items[1].p[0].y, 16.66)) catch |err| { c.deinit(a); return err; };
    #expect(c.items[3] == Cmd{ .op = .line, .p = .{ v2(21, 6), Vec2d{}, Vec2d{} } }) catch |err| { c.deinit(a); return err; };
    #expect(c.items[4] == Cmd{ .op = .line, .p = .{ v2(21, 8), Vec2d{}, Vec2d{} } }) catch |err| { c.deinit(a); return err; };
    #expect(c.items[6].op == .close) catch |err| { c.deinit(a); return err; };
    var dense: List(Cmd) = .{};
    svg_path.parse_path(a, "M.5.5l1e1-1", &dense, null) catch |err| { dense.deinit(a); c.deinit(a); return err; };
    #expect(approx(dense.items[1].p[0].x, 10.5) and approx(dense.items[1].p[0].y, -0.5)) catch |err| { dense.deinit(a); c.deinit(a); return err; };
    var broken: List(Cmd) = .{};
    const failed_with: ?anyerror = finish: {
        var where = Problem{};
        if (svg_path.parse_path(a, "M1 2 L3", &broken, &where)) |_| {
            #expect(false) catch |err| break :finish err;
        } else |e| {
            #expect(e == error.bad_path) catch |err| break :finish err;
        }
        #expect(where.at == 7) catch |err| break :finish err; // 少了 y：停在结尾
        break :finish null;
    };
    broken.deinit(a);
    dense.deinit(a);
    c.deinit(a);
    if (failed_with) |failure| return failure;
}

test "SVG 路径：半圆的圆弧切成两段三次曲线，终点准确、中点在圆上；连写的标志位" {
    const a = testing.allocator();
    var c: List(Cmd) = .{};
    // 从 (2, 12) 到 (22, 12)、半径 10 的上半圆（sweep = 1：y 向下时顺时针，经过 (12, 2)）
    svg_path.parse_path(a, "M2 12a10 10 0 0 1 20 0", &c, null) catch |err| { c.deinit(a); return err; };
    #expect(c.items.len == 3) catch |err| { c.deinit(a); return err; };
    #expect(c.items[2].p[2] == v2(22, 12)) catch |err| { c.deinit(a); return err; };
    #expect(approx(c.items[1].p[2].x, 12) and approx(c.items[1].p[2].y, 2)) catch |err| { c.deinit(a); return err; };
    var packed: List(Cmd) = .{};
    const failed_with: ?anyerror = finish: {
        svg_path.parse_path(a, "M2 12a10 10 0 0120 0", &packed, null) catch |err| break :finish err;
        #expect(packed.items.len == c.items.len) catch |err| break :finish err;
        for (packed.items, 0..) |x, i| (#expect(x == c.items[i]) catch |err| break :finish err);
        break :finish null;
    };
    packed.deinit(a);
    c.deinit(a);
    if (failed_with) |failure| return failure;
}

test "SVG 图形：圆、带圆角的矩形、折线和多边形、线段按文档顺序" {
    const a = testing.allocator();
    var c: List(Cmd) = .{};
    const failed_with: ?anyerror = finish: {
        svg_path.parse_shapes(a,
            \\<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="10" /><rect width="18" height="11" x="3" y="11" rx="2" />
            \\<polyline points="1 2 3 4"/><polygon points="0,0 1,0 1,1"/><line x1="0" y1="1" x2="5" y2="6"/></svg>
            , &c, null) catch |err| break :finish err;
        #expect(c.items.len == 6 + 10 + 2 + 4 + 2) catch |err| break :finish err;
        #expect(c.items[0] == Cmd{ .op = .move, .p = .{ v2(22, 12), Vec2d{}, Vec2d{} } }) catch |err| break :finish err;
        #expect(c.items[6] == Cmd{ .op = .move, .p = .{ v2(5, 11), Vec2d{}, Vec2d{} } }) catch |err| break :finish err; // 圆角矩形从上边的圆角之后开始
        #expect(c.items[17] == Cmd{ .op = .line, .p = .{ v2(3, 4), Vec2d{}, Vec2d{} } }) catch |err| break :finish err;
        #expect(c.items[21].op == .close) catch |err| break :finish err;
        #expect(c.items[23] == Cmd{ .op = .line, .p = .{ v2(5, 6), Vec2d{}, Vec2d{} } }) catch |err| break :finish err;
        break :finish null;
    };
    c.deinit(a);
    if (failed_with) |failure| return failure;
}

test "三角网格：立方体的体积、面积、封闭、相对原点转 f32、缩放" {
    const a = testing.allocator();
    var m = TriMesh{};
    for (0..8) |i| (m.add_vertex(a, .{ .x = ((i & 1) * 2) as f64, .y = (((i >> 1) & 1) * 2) as f64, .z = (((i >> 2) & 1) * 2) as f64 }) catch |err| { m.deinit(a); return err; });
    // 六个面，从外面看逆时针
    const f = [12][3]u32{ .{ 0, 2, 1 }, .{ 1, 2, 3 }, .{ 4, 5, 6 }, .{ 5, 7, 6 }, .{ 0, 1, 4 }, .{ 1, 5, 4 }, .{ 2, 6, 3 }, .{ 3, 6, 7 }, .{ 0, 4, 2 }, .{ 2, 4, 6 }, .{ 1, 3, 5 }, .{ 3, 7, 5 } };
    for (f) |t| (m.add_triangle(a, t[0], t[1], t[2], 0) catch |err| { m.deinit(a); return err; });
    #expect(approx(m.volume(), 8)) catch |err| { m.deinit(a); return err; };
    #expect(approx(m.area(), 24)) catch |err| { m.deinit(a); return err; };
    #expect(m.is_closed(a) catch |err| { m.deinit(a); return err; }) catch |err| { m.deinit(a); return err; };
    #expect(m.bounds().max == RVec3{ .x = 2, .y = 2, .z = 2 }) catch |err| { m.deinit(a); return err; };
    const local = m.positions_local(a, null, .{ .x = 1, .y = 1, .z = 1 }) catch |err| { m.deinit(a); return err; };
    const failed_with: ?anyerror = finish: {
        #expect(local[0] == -1.0 and local[21] == 1.0) catch |err| break :finish err;
        m.scale(0.001); // 毫米转米
        #expect(approx(m.volume() * 1e9, 8)) catch |err| break :finish err;
        m.indices.items = m.indices.items[0..^3]; // 拿掉一个三角形：不封闭
        #expect(!(m.is_closed(a) catch |err| break :finish err)) catch |err| break :finish err;
        m.add_triangle(a, 0, 1, 2, 7) catch |err| break :finish err;
        #expect(m.tag(m.triangle_count() - 1) == 7) catch |err| break :finish err;
        #expect(m.tag(0) == 0) catch |err| break :finish err;
        break :finish null;
    };
    mem.free(a, local);
    m.deinit(a);
    if (failed_with) |failure| return failure;
}
