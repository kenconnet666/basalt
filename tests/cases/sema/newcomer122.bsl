// 照会用的人写真程序撞出来的（2027-01-01）：问大模型、会调工具的小助手
import std.core.json;

@json.tag("type") // #error(S012): which kind it is goes inside the object when the union says so
const Event = union(enum) { text: struct { text: []const u8 }, done };

pub fn main() void {
    const e: Event = .done;
    _ = e;
}
