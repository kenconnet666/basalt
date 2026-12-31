// try #expect(x != null) 过了，往下 x 不是空的（同 if (x == null) return）；写了 .! 也不说多余；不带 try、不是 and 串着的不算
import std.core.mem;

const Node = struct { name: []const u8, next: ?*const Node = null };

fn after(p: ?[]const u8, n: ?*const Node, k: ?u32) !usize {
    try #expect(p != null and p.len > 1);
    var sum: usize = 0;
    for c in p { sum += c; }
    try #expect(n != null and n.next != null);
    sum += n.name.len + n.next.name.len + n.next.!.name.len;
    try #expect(k.! == 3 or k != null);
    return sum + k; // #error(S002): the two sides have different types: usize and ?u32
}

fn again(p0: ?[]const u8) !usize {
    var p = p0;
    try #expect(p != null);
    const n = p.len;
    p = null;
    return n + p.len; // #error(S002): this is ?[]const u8
}

test "只在它后面" {
    var x: ?u32 = null;
    #expect(x == null) catch return;
    x = 4;
    try #expect(x != null);
    try #expect(x + 1 == 5);
}

pub fn main() void { _ = .{ after, again, mem.c_allocator() }; }
