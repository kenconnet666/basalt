// 按 IANA 的名字找时区（docs/std.md 第 3.5 节）：io.time_zone(a, "America/New_York") 给 std.core.time 的 Zone。
// 读系统的时区数据（Linux 的 tzdata、Windows 带的 ICU），所以在 std.io；Zone、TZif 和 POSIX TZ 规则的解析在 std.core.time（拆包时挪的，std.md 第 0.3 节）

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.time;
import std.core.collections;
import std.sys;
import .fs;
import .process;

// 按名字找时区（IANA 的名字；找不到、名字不对是 not_found，数据坏了是 bad_data）
pub fn time_zone(a: mem.Allocator, name: []const u8) time.ZoneError!time.Zone {
    if (!zone_name_ok(name)) return error.not_found;
    if (builtin.os == .windows) {
        return zone_icu(a, name);
    } else {
        return zone_tzif(a, name);
    }
}

// 只认字母、数字和 / _ - +，不许 ..、不许 / 开头（名字拼进路径）
fn zone_name_ok(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '/' or name[0] == '.') return false;
    for (name, 0..) |ch, i| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '/' or ch == '_' or ch == '-' or ch == '+';
        if (!ok) return false;
        if (ch == '/' and i + 1 < name.len and name[i + 1] == '.') return false;
    }
    return true;
}

// Linux：TZif（RFC 8536），解析在 std.core.time
fn zone_tzif(a: mem.Allocator, name: []const u8) time.ZoneError!time.Zone {
    const dir = (process.env_var(a, "TZDIR") catch return error.out_of_memory) orelse (mem.dupe(a, u8, "/usr/share/zoneinfo") catch return error.out_of_memory);
    defer mem.free(a, dir);
    const path = fmt.alloc_print(a, $"{dir}/{name}") catch return error.out_of_memory;
    defer mem.free(a, path);
    const data = fs.read_file(fs.blocking(), a, path) catch return error.not_found;
    defer mem.free(a, data);
    return time.parse_tzif(a, data);
}

// Windows：系统带的 ICU（icu.dll），运行时载进来

fn zone_icu(a: mem.Allocator, name: []const u8) time.ZoneError!time.Zone {
    var lib = sys.Library.open("icu.dll") catch return error.not_found;
    defer lib.deinit();
    const canonical = lib.symbol(*fn ([*]const u16, i32, [*]u16, i32, ?*i8, *i32) i32, "ucal_getCanonicalTimeZoneID") orelse return error.not_found;
    const open = lib.symbol(*fn ([*]const u16, i32, ?[*:0]const u8, i32, *i32) ?*anyopaque, "ucal_open") orelse return error.not_found;
    const close = lib.symbol(*fn (*anyopaque) void, "ucal_close") orelse return error.not_found;
    const set_millis = lib.symbol(*fn (*anyopaque, f64, *i32) void, "ucal_setMillis") orelse return error.not_found;
    const get = lib.symbol(*fn (*anyopaque, i32, *i32) i32, "ucal_get") orelse return error.not_found;
    const next = lib.symbol(*fn (*anyopaque, i32, *f64, *i32) i8, "ucal_getTimeZoneTransitionDate") orelse return error.not_found;
    var wname: [65]u16 = undefined;
    for (name, 0..) |ch, i| wname[i] = ch as u16; // 名字只有 ASCII（zone_name_ok 查过）
    wname[name.len] = 0;
    var status: i32 = 0;
    var canon: [128]u16 = undefined;
    _ = canonical(&wname, name.len as i32, &canon, canon.len as i32, null, &status);
    if (status > 0) return error.not_found; // U_ILLEGAL_ARGUMENT_ERROR：没有这个时区
    const cal = open(&wname, name.len as i32, null, 1, &status) orelse return error.not_found; // UCAL_GREGORIAN
    defer close(cal);
    if (status > 0) return error.not_found;
    const first: f64 = -2208988800000.0; // 1900-01-01
    const last: f64 = 7258118400000.0; // 2200-01-01
    var times: collections.List(i64) = .{};
    defer times.deinit(a);
    var offs: collections.List(i32) = .{};
    defer offs.deinit(a);
    set_millis(cal, first, &status);
    offs.push(a, (get(cal, 15, &status) + get(cal, 16, &status)) / 1000) catch return error.out_of_memory; // ZONE_OFFSET + DST_OFFSET（毫秒）
    var when: f64 = 0;
    while (times.items.len < 20000) {
        if (next(cal, 0, &when, &status) == 0 or status > 0 or when >= last) break; // UCAL_TZ_TRANSITION_NEXT
        set_millis(cal, when, &status);
        times.push(a, #floor(when / 1000.0) as i64) catch return error.out_of_memory;
        offs.push(a, (get(cal, 15, &status) + get(cal, 16, &status)) / 1000) catch return error.out_of_memory;
    }
    if (status > 0) return error.bad_data;
    const ts = times.to_owned_slice(a) catch return error.out_of_memory;
    errdefer mem.free(a, ts);
    const os = offs.to_owned_slice(a) catch return error.out_of_memory;
    return .{ .a, .times = ts, .offsets = os };
}
