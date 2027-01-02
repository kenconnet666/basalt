// 写带单位的计算器时撞到的：只说“没有”、没给出路的几处
import std.core.math;
import std.core.text;

pub fn main() void {
    const x: f64 = 2;
    _ = math.F64.pow(x, 0.5); // #error(S012): has no function 'pow': here it's written '#pow(x, y)
    _ = math.F64.pi; // #error(S012): here it's written 'math.pi'
    _ = text.len_of('中'); // #error(S012): 'const d = text.decode(s[i..]);' gives 'd.cp' and 'd.len'
}
