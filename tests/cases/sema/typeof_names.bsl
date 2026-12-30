// 取一个值的类型：别的语言的写法说这里怎么写
fn hit(x: f32) ?u32 { return if (x > 0) 1 else null; }

pub fn main() void {
    const a: typeof(hit(1)) = null; // #error(S001): unknown type 'typeof': the type of a value is written '#TypeOf(x)'
    const b: decltype(hit(1)) = null; // #error(S001): unknown type 'decltype': the type of a value is written '#TypeOf(x)'
    const c: #TypeOf(hit(1)) = null;
    _ = .{ a, b, c };
}
