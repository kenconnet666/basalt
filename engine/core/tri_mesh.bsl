//*
三角网格（移植自 C++ 引擎的 src/core/math/tri_mesh.{h,cpp}）：系统之间交换网格的唯一格式（CAD 网格化的结果、布尔运算、物理静态几何、
导航、渲染缓冲）。扁平数组：和 Manifold 的 MeshGL64 同布局，给 meshoptimizer / Embree 时借用（指针 + 步长）。
要 f32 的消费方（Jolt 形状、Recast、GPU）用 positions_local(原点) 取相对区域原点的坐标。

和 C++ 不同的（自己定的）：网格拥有三个列表，要分配器（add_* / deinit 传进来）；positions_local 给了任务池才并行。
*//

import std.core.mem;
import std.thread.tasks;
import std.core.{List, HashMap};
import engine.core.math.{RVec3, Aabbd};

pub const TriMesh = struct {
    positions: List(f64) = .{}, // x0 y0 z0 x1 y1 z1 …
    indices: List(u32) = .{}, // 每 3 个一个三角形，从外面看逆时针
    tags: List(u32) = .{}, // 可选：每个三角形一个标记（材质、导航区域、来源面）；空表示没有

    pub fn deinit(self: *TriMesh, a: mem.Allocator) void {
        self.positions.deinit(a);
        self.indices.deinit(a);
        self.tags.deinit(a);
    }

    pub fn vertex_count(self: *const TriMesh) usize {
        return self.positions.items.len / 3;
    }

    pub fn triangle_count(self: *const TriMesh) usize {
        return self.indices.items.len / 3;
    }

    pub fn vertex(self: *const TriMesh, i: usize) RVec3 {
        const p = self.positions.items;
        return .{ .x = p[3 * i], .y = p[3 * i + 1], .z = p[3 * i + 2] };
    }

    pub fn add_vertex(self: *TriMesh, a: mem.Allocator, p: RVec3) mem.Error!void {
        const xyz = [_]f64{ p.x, p.y, p.z };
        self.positions.append_slice(a, xyz[0..]) catch |err| return err;
    }

    // 加一个三角形；tag 不是 0（或者已经有标记）时补齐前面的标记
    pub fn add_triangle(self: *TriMesh, a: mem.Allocator, x: u32, y: u32, z: u32, tag: u32) mem.Error!void {
        const tri = [_]u32{ x, y, z };
        self.indices.append_slice(a, tri[0..]) catch |err| return err;
        if (self.tags.items.len > 0 or tag != 0) {
            while (self.tags.items.len < self.triangle_count() - 1) (self.tags.push(a, 0) catch |err| return err);
            self.tags.push(a, tag) catch |err| return err;
        }
    }

    pub fn tag(self: *const TriMesh, triangle: usize) u32 {
        return if (triangle < self.tags.items.len) self.tags.items[triangle] else 0;
    }

    pub fn bounds(self: *const TriMesh) Aabbd {
        var b = Aabbd{};
        for (0..self.vertex_count()) |i| b.expand(self.vertex(i));
        return b;
    }

    // 相对原点的 f32 坐标（x y z 扁平，调用方 mem.free）；给了任务池、顶点多时并行转换
    pub fn positions_local(self: *const TriMesh, a: mem.Allocator, pool: ?*tasks.Pool, origin: RVec3) mem.Error![]f32 {
        const out = mem.alloc(a, f32, self.positions.items.len) catch |err| return err;
        const src = self.positions.items;
        const n = self.vertex_count();
        const each: Fn(tasks.Range) void = |r| => {
            for (r.start..r.end) |i| {
                out[3 * i] = (src[3 * i] - origin.x) as f32;
                out[3 * i + 1] = (src[3 * i + 1] - origin.y) as f32;
                out[3 * i + 2] = (src[3 * i + 2] - origin.z) as f32;
            }
        };
        if (pool) |p| tasks.parallel_for(p, n, .{ .min_range = 16384 }, each) else each(.{ .start = 0, .end = n });
        return out;
    }

    // 每个顶点乘一个系数（毫米转米传 0.001）
    pub fn scale(self: *TriMesh, factor: f64) void {
        for (self.positions.items) |*v| v.* *= factor;
    }

    // 体积（封闭网格，散度定理）
    pub fn volume(self: *const TriMesh) f64 {
        var v: f64 = 0;
        for (0..self.triangle_count()) |t| {
            const c = self.corners(t);
            v += c[0] ⋅ (c[1] × c[2]);
        }
        return v / 6;
    }

    pub fn area(self: *const TriMesh) f64 {
        var s: f64 = 0;
        for (0..self.triangle_count()) |t| {
            const c = self.corners(t);
            s += ((c[1] - c[0]) × (c[2] - c[0])).length() / 2;
        }
        return s;
    }

    // 每条边都正好被两个三角形共用、方向相反（封闭、可定向）
    pub fn is_closed(self: *const TriMesh, a: mem.Allocator) mem.Error!bool {
        // 有向边 (a, b) 出现一次，它的反向 (b, a) 也要正好出现一次
        var edges: HashMap(u64, u32) = .{};
        const outcome: mem.Error!bool = finish: {
            const ix = self.indices.items;
            for (0..self.triangle_count()) |t| {
                for (0..3) |k| {
                    const e = edge_key(ix[3 * t + k], ix[3 * t + (k + 1) % 3]);
                    if (edges.get_ptr(e)) |n| n.* += 1 else edges.put(a, e, 1) catch |err| break :finish err;
                }
            }
            var it = edges.iter();
            while (it.next()) |en| {
                if (en.value != 1) break :finish false;
                const back = edges.get(edge_key((en.key & 0xFFFFFFFF) as u32, (en.key >> 32) as u32)) orelse break :finish false;
                if (back != 1) break :finish false;
            }
            break :finish edges.len() > 0;
        };
        edges.deinit(a);
        return outcome;
    }

    fn corners(self: *const TriMesh, t: usize) [3]RVec3 {
        const ix = self.indices.items;
        return .{ self.vertex(ix[3 * t]), self.vertex(ix[3 * t + 1]), self.vertex(ix[3 * t + 2]) };
    }
};

fn edge_key(x: u32, y: u32) u64 {
    return ((x as u64) << 32) | y;
}
