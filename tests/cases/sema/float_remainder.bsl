// 浮点没有 '%'：报错说怎么写
pub fn main() void {
    const a: f32 = 2.5;
    _ = a % 1; // #error(S002): for floats write 'x.wrap(y)'
}
