// 时区的数据：安卓（tz.bsl 的另一半；别的 POSIX 系统读 /usr/share/zoneinfo，在 tz_source.bsl）。安卓没有那个目录：
// 全部的区打包在一个 tzdata 文件里（bionic 的格式，std.core.time.android_tzdata_entry 拆），照 bionic 找它的那几处

import std.core.mem;
import std.core.time;
import .fs;

const places = [_][]const u8{
    "/apex/com.android.tzdata/etc/tz/tzdata", // Android 10 起：tzdata 的 APEX（能随 Google Play 更新）
    "/apex/com.android.runtime/etc/tz/tzdata",
    "/system/usr/share/zoneinfo/tzdata", // Android 9 以前
};

pub fn zone_source(a: mem.Allocator, name: []const u8) time.ZoneError!time.Zone {
    for (places) |path| {
        const data = fs.read_file(fs.blocking(), a, path) catch continue;
        const tzif = time.android_tzdata_entry(data, name) orelse { mem.free(a, data); return error.not_found; };
        const exit_value: time.ZoneError!time.Zone = time.parse_tzif(a, tzif);
        mem.free(a, data);
        return exit_value;
    }
    return error.not_found;
}
