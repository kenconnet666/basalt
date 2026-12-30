// 残缺的程序：打字打到一半的样子，编译器自己不能崩（tools/check/mutate.py 随机改程序翻出来的，缩到最短）
import std.core.math;
import std.io;

@flags const Empty = enum(u8) {};

fn no_members(e: Empty) void {
    switch (e) { else => {} } // #error(S002): test them with '.name'
}

fn spread(p: *[2]u32) void {
    .value.* += 1; // #error(S002): needs a single-item pointer
    _ = p;
}

// 两个常量互相指着：编译期取值不转圈
const Node = struct { name: []const u8, next: *const Node };
const left = Node{ .name = "left", .next = &right };
const right = Node{ .name = "right", .next = &left };
const round = $"{left.next.next.name}"; // #error(S019)

const M2 = #Matrix(2, 2, i32);
fn mats() M2 {} // #error(S014)
const turned = comptime #transpose(comptime mats());

fn halves(on: bool) void {
    io.println($"a" ++ if (on) $"b"); // #error(S002)
}

const Grow(T: type) = struct { next: =*Grow(*T) }; // #error(P001)

// 名字删掉了、还没重新打：找它的用处时不能原地转圈
fn unnamed() void {
    var = 0; // #error(P001)
    const = 1; // #error(P001)
}

// 坏掉的那一句里用着的 import、私有的函数：不跟着说没用到
fn only_there() u32 { return 1; }

fn half_typed() void {
    er if (math.min(only_there(), 2) > 0) |s| s else 0; // #error(P001)
}
