// 组合约束里两个接口有同名的方法：用哪个的默认实现看不出来，报 S027（实例化时查，报在 where 上）
const A = interface {
    fn go(self: *const Self) u32;
};
const B = interface {
    fn go(self: *const Self) u32;
    fn stop(self: *const Self) u32;
};
const S = struct {
    fn go(self: *const S) u32 {
        _ = self;
        return 1;
    }
    fn stop(self: *const S) u32 {
        _ = self;
        return 2;
    }
};

fn both(x: *const $T) u32 where T: A + B { // #error(S027): both have a method 'go'
    return x.go() + x.stop();
}

pub fn main() void {
    const s = S{};
    _ = both(&s);
}
