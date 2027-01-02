// 照会用的人写终端里的小工具撞到的（2027-01-02）：切片上一字不差有的方法，比这个类型上长得像的先说；从头拿掉几个的写法
import std.core.collections.{List};
import std.heap;

pub fn main() void {
    var xs = List(u32).init(heap.gpa());
    defer xs.deinit();
    xs.append_slice(&.{ 1, 2, 3 });
    xs.swap(0, 1); // #error(S012): List(u32) has no method 'swap': its elements are in '.items' (a slice), write '.items.swap(…)'
    xs.consume(2); // #error(S012): List(u32) has no method 'consume'; did you mean 'remove_range'?
}
