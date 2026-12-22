//*
数学（移植自 C++ 引擎的 src/core/math/math.h 里用到的部分）：二维、三维的向量（分量是字段 x y z，运算符照 C++ 的），三维的包围盒。
f64 的一组（Vec2d、RVec3：世界位置、Aabbd）给几何和数据用，f32 的一组（Vec2、Vec3、Aabb）给要 f32 的消费方。
和 std.core.math 的 #Vector 不同：这里的 == 是 bool（@derive(.eq)，放进结构体里照样比），分量按名字取；要 SIMD 的批量运算用 std 的。
*//

@derive(.eq)
pub const Vec2T(T: type) = struct {
    x: T = 0,
    y: T = 0,

    pub fn operator+(a: Self, b: Self) Self {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub fn operator-(a: Self, b: Self) Self {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    pub fn operator*(a: Self, s: T) Self {
        return .{ .x = a.x * s, .y = a.y * s };
    }

    pub fn operator*(a: Self, b: Self) Self {
        return .{ .x = a.x * b.x, .y = a.y * b.y };
    }

    pub fn operator/(a: Self, s: T) Self {
        return .{ .x = a.x / s, .y = a.y / s };
    }

    pub fn operator-(a: Self) Self {
        return .{ .x = -a.x, .y = -a.y };
    }
};

@derive(.eq)
pub const Vec3T(T: type) = struct {
    x: T = 0,
    y: T = 0,
    z: T = 0,

    pub fn operator+(a: Self, b: Self) Self {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }

    pub fn operator-(a: Self, b: Self) Self {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }

    pub fn operator*(a: Self, s: T) Self {
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
    }

    pub fn operator*(a: Self, b: Self) Self {
        return .{ .x = a.x * b.x, .y = a.y * b.y, .z = a.z * b.z };
    }

    pub fn operator/(a: Self, s: T) Self {
        return .{ .x = a.x / s, .y = a.y / s, .z = a.z / s };
    }

    pub fn operator-(a: Self) Self {
        return .{ .x = -a.x, .y = -a.y, .z = -a.z };
    }

    // 逐分量取小 / 取大
    pub fn min(a: Self, b: Self) Self {
        return .{ .x = #min(a.x, b.x), .y = #min(a.y, b.y), .z = #min(a.z, b.z) };
    }

    pub fn max(a: Self, b: Self) Self {
        return .{ .x = #max(a.x, b.x), .y = #max(a.y, b.y), .z = #max(a.z, b.z) };
    }

    pub fn dot(a: Self, b: Self) T {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    pub fn cross(a: Self, b: Self) Self {
        return .{ .x = a.y * b.z - a.z * b.y, .y = a.z * b.x - a.x * b.z, .z = a.x * b.y - a.y * b.x };
    }

    // 点积、叉积也写成运算符（同 std.core.math 的 ⋅ ×，syntax.md 第 6.4 节；和 * 同一级、从左往右）：a ⋅ (b × c)
    pub fn operator⋅(a: Self, b: Self) T { return a.dot(b); }
    pub fn operator×(a: Self, b: Self) Self { return a.cross(b); }

    pub fn length(a: Self) T {
        return #sqrt(a ⋅ a);
    }
};

// 三维的包围盒；空的（什么都没装进去）min 比 max 大
pub const AabbT(T: type) = struct {
    min: Vec3T(T) = .{ .x = 1e30, .y = 1e30, .z = 1e30 },
    max: Vec3T(T) = .{ .x = -1e30, .y = -1e30, .z = -1e30 },

    pub fn is_empty(self: Self) bool {
        return self.min.x > self.max.x or self.min.y > self.max.y or self.min.z > self.max.z;
    }

    pub fn expand(self: *Self, p: Vec3T(T)) void {
        self.min = self.min.min(p);
        self.max = self.max.max(p);
    }

    pub fn expand_box(self: *Self, o: Self) void {
        self.min = self.min.min(o.min);
        self.max = self.max.max(o.max);
    }

    pub fn contains(self: Self, p: Vec3T(T)) bool {
        return p.x >= self.min.x
            and p.y >= self.min.y
            and p.z >= self.min.z
            and p.x <= self.max.x
            and p.y <= self.max.y
            and p.z <= self.max.z;
    }

    pub fn center(self: Self) Vec3T(T) {
        return (self.min + self.max) * 0.5;
    }

    pub fn size(self: Self) Vec3T(T) {
        return self.max - self.min;
    }
};

pub const Vec2 = Vec2T(f32);
pub const Vec3 = Vec3T(f32);
pub const Aabb = AabbT(f32);
pub const Vec2d = Vec2T(f64);
pub const RVec3 = Vec3T(f64); // 世界位置（f64）
pub const Aabbd = AabbT(f64);
