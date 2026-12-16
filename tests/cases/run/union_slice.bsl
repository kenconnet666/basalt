// #release
// #output: union slice ok
// 常量切片背后的数组含有大小、对齐不同的联合载荷。外层也是全局常量。
import std.io;

const Value = union(enum) { empty, byte: u8, number: u64, text: []const u8 };
const Entry = struct { before: u8, value: Value, after: u16 };
const Group = struct { entries: []const Entry };
const items = [_]Entry{
    .{ .before = 1, .value = .{ .byte = 255 }, .after = 1000 },
    .{ .before = 2, .value = .{ .number = 0x123456789abcdef0 }, .after = 1001 },
    .{ .before = 3, .value = .{ .text = "basalt" }, .after = 1002 },
    .{ .before = 4, .value = .empty, .after = 1003 },
};
const groups = [_]Group{.{ .entries = &items }};

@inline(.never)
fn verify(entries: []const Entry) anyerror!void {
    if (entries.len != 4) return error.length;
    for v, i in entries, [0..) {
        if (v.before != i + 1 or v.after != 1000 + i) return error.adjacent;
        const ok = switch (v.value) {
            .empty => i == 3,
            .byte => |x| i == 0 and x == 255,
            .number => |x| i == 1 and x == 0x123456789abcdef0,
            .text => |x| i == 2 and x == "basalt",
        };
        if (!ok) return error.payload;
    }
}

pub fn main() anyerror!void {
    // 让验证函数在运行时真正读取底层数组，避免优化器把整段校验折成常量。
    verify(#black_box(groups[0].entries)) catch |err| return err;
    io.println("union slice ok");
}
