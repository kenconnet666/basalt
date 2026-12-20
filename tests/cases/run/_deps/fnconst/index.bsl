// 依赖包里的 pub const 初值放着本包没导出的函数的地址（回归：应用没用到这个常量时，函数的体没人查，生成时报“Global is external, but doesn't have external linkage”）
pub const Table = struct { f: *const fn () i32 };

fn answer() i32 {
    return 42;
}

pub const table = Table{ .f = answer };

pub fn one() i32 {
    return 1;
}
