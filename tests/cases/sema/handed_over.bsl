// 自己的类型也有 to_owned_slice：用它交出去就不算漏放（提示里建议的就是这么写）；没交出去的照样提醒
import std.core.collections.{List};
import std.core.mem;

const Page = struct {
    lines: List(u8),

    pub fn init(a: mem.Allocator) Page { return .{ .lines = .init(a) }; }
    pub fn deinit(self: *Page) void { self.lines.deinit(); }
    pub fn add(self: *Page, x: u8) void { self.lines.push(x); }
    pub fn to_owned_slice(self: *Page) []u8 { return self.lines.to_owned_slice(); }
};

pub fn made(a: mem.Allocator) []u8 {
    var p = Page.init(a);
    p.add(1);
    return p.to_owned_slice();
}

pub fn lost(a: mem.Allocator) usize {
    var p = Page.init(a); // #error(S106): 'p' has a 'deinit' but is never released: call 'p.deinit(…)' on every exit, or hand it over ('p.to_owned_slice()' hands over what's in it)
    p.add(1);
    return p.lines.len();
}

pub fn main() void {
    const a = mem.c_allocator();
    mem.free(a, made(a));
    _ = lost(a);
}
