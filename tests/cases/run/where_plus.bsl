// 组合约束（第十六批，syntax.md 第 12.1 节）：where T: Named + Sized——同一个参数的几个接口，T 没有的方法用各自接口的默认实现
// #output: box 6 big 3 small
import std.core.io;

const Named = interface {
    fn name(self: *const Self) []const u8;
    fn shout(self: *const Self) []const u8 { // 默认实现
        _ = self;
        return "big";
    }
};

const Sized = interface {
    fn size(self: *const Self) u32;
    fn tag(self: *const Self) []const u8 {
        return if (self.size() > 4) "big" else "small";
    }
};

const Box = struct {
    n: u32,
    fn name(self: *const Box) []const u8 {
        _ = self;
        return "box";
    }
    fn size(self: *const Box) u32 {
        return self.n;
    }
};

fn show(x: *const $T) void where T: Named + Sized {
    io.print($"{x.name()} {x.size()} {x.shout()} ");
}

fn tags(a: *const $T, b: *const T) void where T: Sized + Named {
    io.println($"{a.size() / 2} {b.tag()}");
}

pub fn main() void {
    const b = Box{ .n = 6 };
    show(&b);
    tags(&Box{ .n = 6 }, &Box{ .n = 2 });
}
