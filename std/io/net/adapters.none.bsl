// 没有系统的目标：没有网卡
import std.core.collections.{List};
import std.core.mem;

pub fn list_links(a: mem.Allocator, out: *List(OwnAddress)) void {
    _ = a;
    _ = out;
}
