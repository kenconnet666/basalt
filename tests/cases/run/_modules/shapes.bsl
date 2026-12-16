// run/modules.bsl 用的模块：用 geo 的类型和函数
import .geo;

pub const Rect = struct {
    min: geo.Vec2,
    max: geo.Vec2,

    pub fn area(self: Rect) i32 {
        const d = self.max.sub(self.min);
        _ = geo.dot(d, d);
        return d.x * d.y;
    }

    pub fn width(self: Rect) i32 { return self.max.x - self.min.x; }
};
