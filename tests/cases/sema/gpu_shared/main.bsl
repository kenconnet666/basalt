// 两边共用的写在计算核的包里，宿主直接引用；入口在宿主这边不能调
import std.io;
import .kernels.blur.{blur, Settings, weight};

pub fn main() void {
    const s = Settings{ .radius = 2, .amount = 0.5 };
    io.println($"{weight(3, s)}");
    blur(undefined, s); // #error(S025): 'blur' runs on the GPU: load it by name and dispatch it
}
