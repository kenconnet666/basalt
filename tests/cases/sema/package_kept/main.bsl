// 别的包的文件里有这个名字、它的 index.bsl 没转出来：说在哪个文件、要它转出（2026-12-31；原来只说没有）
import inner;
import inner.{Hidden}; // #error(S012): 'inner.part.a' has it, but 'inner' doesn't pass it on: add it to the 'pub import' lines of its index.bsl

pub fn main() void {
    const a = inner.One{};
    _ = a.x;
    _ = Hidden{};
}
