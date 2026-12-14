// 时区的数据：Windows 以外读系统的 tzdata（tz.bsl 的另一半；Windows 的在 tz_source.windows.bsl）

import std.core.mem;
import std.core.fmt;
import std.core.time;
import .fs;
import .process;

// 系统的 tzdata（TZif，RFC 8536；TZDIR 或者 /usr/share/zoneinfo），解析在 std.core.time
pub fn zone_source(a: mem.Allocator, name: []const u8) time.ZoneError!time.Zone {
    const dir = (process.env_var(a, "TZDIR") catch return error.out_of_memory) orelse (mem.dupe(a, u8, "/usr/share/zoneinfo") catch return error.out_of_memory);
    defer mem.free(a, dir);
    const path = fmt.alloc_print(a, $"{dir}/{name}") catch return error.out_of_memory;
    defer mem.free(a, path);
    const data = fs.read_file(fs.blocking(), a, path) catch return error.not_found;
    defer mem.free(a, data);
    return time.parse_tzif(a, data);
}
