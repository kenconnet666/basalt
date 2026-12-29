// sema/modules.bsl 用的模块
pub const Point = struct {
    x: i32,
    pub fn move(self: *Point, d: i32) void { self.x += d; }
    fn reset(self: *Point) void { self.x = 0; }
};

pub const limit: i32 = 10;

pub fn twice(x: i32) i32 { return x * 2; }

@allow(.unused) fn secret() i32 { return 42; }

pub const Mark = struct { on: bool = true };
