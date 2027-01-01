// 第九十四批（2026-12-31）：给算出来的指针又取地址；名字在两个已经 import 的模块里都有；
// 切片当定长数组看；lambda 的参数本来就是指针；登记过的几个叫法里挑一字不差的（读 git 版本库的工具里撞见的）
import std.core.mem;
import std.core.collections.{PriorityQueue};
import std.io;
import ._modules.lib.{Point};
import ._modules.twin.{Shape};

const Box = struct {
    at: Point = .{ .x = 1 },
    shape: Shape = .{},

    fn where(self: *const Box) *const Point { return &self.at; }
};

fn reach(p: *const Point) i32 { return p.x; }

fn soft(m: *const Mark) void { _ = m; } // #error(S001): '._modules.lib' and '._modules.twin' each export one; add it to the names imported from the one you mean

fn sum(x: *const [4]u8) u32 { return x[0]; }

// read_bytes 是 take 的别名，read_byte 是 byte 的：两个都对得上时给一字不差的
fn size(bytes: []const u8) !u64 {
    var r = io.BytesReader.init(bytes);
    _ = try r.read_byte(); // #error(S012): did you mean 'byte'?
    return try r.read_uleb(); // #error(S012): did you mean 'uleb'?
}

fn soonest() void {
    var q = PriorityQueue(Point).init(|*a, b| => a.x < b.x); // #error(S005): 'a' is a *const Point already, drop the '*'
    defer q.deinit(mem.c_allocator());
}

pub fn main() void {
    const text: []const u8 = "abcdefgh";
    _ = sum(text[0..4]); // #error(S002): pass '&text[0..4].*'
    _ = sum(&text[0..4]); // #error(S016): a slice seen as an array of a known length is 'text[0..4].*': take the address of that
    _ = sum(&text[0..4].*);
    const all: []const u8 = &text[2..]; // #error(S016): a slice points at its items already: drop the '&'
    _ = all;
    _ = size(text) catch 0;
    soonest();
    const b = Box{};
    _ = reach(&b.where()); // #error(S002): it's a pointer already: drop the '&'
    _ = reach(b.where());
    _ = reach(b.at); // #error(S002): pass its address: '&b.at'
    _ = b.shape;
}

// 类型又取一次类型（表、结构体自己就是类型）
fn again() void {
    const x: #TypeOf(Point).Row = undefined; // #error(S018): 'Point' is a type already, so '#TypeOf(Point)' is just 'type': write 'Point' itself
    _ = x;
}
