// 装着类型的变量写在类型的位置上：说它是什么、该怎么写（一层层剥类型写成递归；2027-01-01）
fn Inner(T: type) type {
    comptime var R = T;
    while (#type_kind(R) == .optional) { // #error(S018): 'R' is a variable that holds a type
        R = T;
    }
    return R;
}

fn Plain(T: type) type {
    return switch (#type_kind(T)) { .optional, .slice => Plain(#elem(T)), else => T };
}

pub fn main() void {
    const a: Plain(?[]const u8) = 'x';
    const b: Inner(?u8) = 1;
    _ = a;
    _ = b;
}
