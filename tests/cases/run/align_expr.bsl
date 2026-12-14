// @align 收编译期算得出的值：泛型里按实参（原子要按大小对齐：i386 上 u64 照 C 只按 4，@align(#size_of(T)) 提到 8）
// #output: 8 4 16 true
import std.core.io;

const Boxed(T: type) = struct {
    @align(#size_of(T)) v: T,
};

pub fn main() void {
    io.println($"{#align_of(Boxed(u64))} {#align_of(Boxed(u32))} {#align_of(Boxed(u128))} {#align_of(Boxed(u8)) == 1}");
}
