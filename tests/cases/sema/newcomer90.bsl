// 保留两位小数：别的语言的十几种写法，都说到这里怎么写
import std.core.fmt;
import std.core.math;
import std.io;

pub fn main() void {
    const x: f64 = 3.14159;
    io.println(x.toFixed(2)); // #error(S012): digits after the point are part of the text: $"{x:.2}"
    io.println(fmt.format_float(x, 2)); // #error(S012): digits after the point are part of the text
    io.println(fmt.fixed(x, 2)); // #error(S012): digits after the point are part of the text
    io.println($"{math.round(x)}"); // #error(S012): it's the builtin '#round(…)'
    io.println($"{#round(x, 2)}"); // #error(S010): two digits after the point are '{x:.2}' in a string
    io.println($"{x:%.2f}"); // #error(S002): the value's own type decides: ':.2'
    io.println($"{x:0.00}"); // #error(S002): digits after the point are written '.2' here
    io.println($"{x:N2}"); // #error(S002): a comma between thousands ',': ':,.2'
    io.println($"{x:#,##0.0}"); // #error(S002): ':,.1'
    io.println($"{x:.2} {x:,.0} {x:08.3}");
}
