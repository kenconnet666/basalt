// 按 IANA 的名字找时区（docs/std.md 第 3.5 节）：io.time_zone(a, "America/New_York") 给 std.core.time 的 Zone。
// 读系统的时区数据（Linux / macOS 的 tzdata、Windows 带的 ICU），所以在 std.io；Zone、TZif 和 POSIX TZ 规则的解析在 std.core.time（拆包时挪的，std.md 第 0.3 节）。
// 读数据的那一半按系统分开写（build.md 第 1 节的按目标挑实现）：tz_source.windows.bsl、tz_source.bsl（别的系统）

import std.core.mem;
import std.core.time;

// 按名字找时区（IANA 的名字；找不到、名字不对是 not_found，数据坏了是 bad_data）
pub fn time_zone(a: mem.Allocator, name: []const u8) !time.Zone {
    if (!zone_name_ok(name)) return error.not_found;
    return zone_source(a, name); // 按系统：tz_source.windows.bsl（ICU）、tz_source.bsl（TZif）
}

// 只认字母、数字和 / _ - +，不许 ..、不许 / 开头（名字拼进路径）
fn zone_name_ok(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '/' or name[0] == '.') return false;
    for ch, i in name, [0..) {
        const ok = (ch >= 'a' and ch <= 'z')
            or (ch >= 'A' and ch <= 'Z')
            or (ch >= '0' and ch <= '9')
            or ch == '/'
            or ch == '_'
            or ch == '-'
            or ch == '+';
        if (!ok) return false;
        if (ch == '/' and i + 1 < name.len and name[i + 1] == '.') return false;
    }
    return true;
}
