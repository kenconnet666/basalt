// 按类型分支的 switch：没有对上的、重复的、带捕获的
fn size(T: type) usize {
    return switch (T) { // #error(S021): no prong for bool: add it, or an 'else'
        i32 => 4,
        i32, i64 => 8, // #error(S003): i32 is already handled by an earlier prong
        f32 => |x| 4 // #error(S002): a switch on a type has nothing to capture
    };
}

pub fn main() void {
    _ = size(bool);
}
