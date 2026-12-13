// 库定义的属性（syntax.md 第 6 节）：名字要是结构体类型；值要是编译期常量、字段写全（没写参数时各字段要有默认值）；
// 只挂在类型、字段、枚举成员、联合变体、函数上
const Range = struct {
    min: i32,
    max: i32 = 10,
};
const Kind = enum { a, b };
var counter: i32 = 0;

@Kind // #error(S025): a library-defined attribute is a struct type
fn not_struct() void {}

@nope // #error(S025): unknown attribute '@nope'
fn unknown() void {}

@Range // #error: min
fn missing_field() void {}

@Range(.{ .min = 1 }, .{ .min = 2 }) // #error(S025): takes one value
fn two_values() void {}

@Range(.{ .min = counter }) // #error(S019): compile-time constant
fn not_constant() void {}

@Range(.{ .min = 1 }) // #error(S025): goes on a type, a field
var tagged: i32 = 0;

@Range(.{ .min = 1, .max = 2 })
fn fine() void {}
