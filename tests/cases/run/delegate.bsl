// 组合：@delegate 生成转发方法（syntax.md 第 12.2 节）：按接口转发（带默认实现）、按名字转发、自己写了的不生成（覆盖）、
// 转发出来的就是这个类型自己的方法：满足接口、能转成接口值
// #output: invalidate: true
// #output: resize: 10 24
// #output: tint: 7
// #output: rect via iface: 10 24
// #output: area via default: 240
import std.core.io;

const Rect = struct { w: f32, h: f32 };

const Widget = struct {
    bounds: Rect,
    dirty: bool = false,

    pub fn invalidate(self: *Widget) void {
        self.dirty = true;
    }
    pub fn resize(self: *Widget, w: f32, h: f32) void {
        self.bounds = .{ .w = w, .h = h };
    }
    pub fn rect(self: *const Widget) Rect {
        return self.bounds;
    }
};

const Layoutable = interface {
    fn invalidate(self: *Self) void;
    fn resize(self: *Self, w: f32, h: f32) void;
    fn rect(self: *const Self) Rect;

    fn area(self: *const Self) f32 {
        const r = self.rect();
        return r.w * r.h;
    }
};

const Icon = struct {
    tint: u32 = 0,

    pub fn set_tint(self: *Icon, c: u32) void {
        self.tint = c;
    }
};

const Button = struct {
    base: Widget @delegate(Layoutable),
    icon: Icon @delegate(.{.set_tint}),
    label: []const u8,

    pub fn resize(self: *Button, w: f32, h: f32) void { // 自己写了：不生成，转发的是这个
        self.base.resize(w, if (h < 24) 24 else h);
    }
};

fn grow(l: Layoutable) void {
    l.resize(10, 5);
}

pub fn main() void {
    var b = Button{ .base = .{ .bounds = .{ .w = 1, .h = 1 } }, .icon = .{}, .label = "ok" };
    b.invalidate();
    io.println(if (b.base.dirty) "invalidate: true" else "invalidate: false");
    b.resize(10, 5);
    io.println($"resize: {b.base.bounds.w} {b.base.bounds.h}");
    b.set_tint(7);
    io.println($"tint: {b.icon.tint}");

    const l = &b as Layoutable;
    grow(l);
    const r = l.rect();
    io.println($"rect via iface: {r.w} {r.h}");
    io.println($"area via default: {l.area()}");
}
