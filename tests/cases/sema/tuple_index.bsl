// 元组按下标取：要编译期就知道；直接写数的写 .0；越了界说有几个。inline for 去掉 inline
fn f(k: usize) void {
    const t: .{ u8, f32 } = .{ 1, 2 };
    _ = t[k]; // #error(S019): which one has to be known while compiling
    _ = t[0]; // #error(S002): a tuple's elements are taken with '.0'
    const five = 5;
    _ = t[five]; // #error(S007): has 2 elements, there is no number 5
    inline for x in t { _ = x; } // #error(P001): leave 'inline' out
    var v: #Tuple(u8, f32) = undefined; // #error(S001): 'types.TupleOf(&.{ A, B })'
    _ = &v;
}

pub fn main() void { f(1); }
