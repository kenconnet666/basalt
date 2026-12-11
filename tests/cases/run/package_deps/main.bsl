// 依赖的包（build.md 第 1、2 节）："deps" 的本地目录；只看得见它 index.bsl 导出的（pub 的、pub import 转出的模块）；
// 依赖的依赖和应用要的是同一个就只有一份
// #output: mathx 7 7 101 101 27 12
import std.core.io;
import mathx;
import mathx.{value};
import mathx.inner;
import geo.{area};

pub fn main() void {
    io.println($"mathx {mathx.value()} {value()} {inner.deep()} {mathx.inner.deep()} {area(3)} {mathx.uses_geo()}");
}
