// 时区的数据：Windows 上问系统带的 ICU（tz.bsl 的另一半；别的系统的在 tz_source.bsl）

import std.core.mem;
import std.core.time;
import std.core.collections;
import std.sys;

// 系统带的 ICU（icu.dll，Windows 10 1903 起都有），运行时载进来：从它要每次变换的时刻和偏移
pub fn zone_source(a: mem.Allocator, name: []const u8) !time.Zone {
    var lib = sys.Library.open("icu.dll") catch return error.not_found;
    const canonical = lib.symbol(*fn ([*]const u16, i32, [*]u16, i32, ?*i8, *i32) i32, "ucal_getCanonicalTimeZoneID");
    if (canonical == null) { lib.deinit(); return error.not_found; }
    const open = lib.symbol(*fn ([*]const u16, i32, ?[*:0]const u8, i32, *i32) ?*anyopaque, "ucal_open");
    if (open == null) { lib.deinit(); return error.not_found; }
    const close = lib.symbol(*fn (*anyopaque) void, "ucal_close");
    if (close == null) { lib.deinit(); return error.not_found; }
    const set_millis = lib.symbol(*fn (*anyopaque, f64, *i32) void, "ucal_setMillis");
    if (set_millis == null) { lib.deinit(); return error.not_found; }
    const get = lib.symbol(*fn (*anyopaque, i32, *i32) i32, "ucal_get");
    if (get == null) { lib.deinit(); return error.not_found; }
    const next = lib.symbol(*fn (*anyopaque, i32, *f64, *i32) i8, "ucal_getTimeZoneTransitionDate");
    if (next == null) { lib.deinit(); return error.not_found; }
    var wname: [65]u16 = undefined;
    for ch, i in name, [0..) { wname[i] = ch as u16; } // 名字只有 ASCII（zone_name_ok 查过）
    wname[name.len] = 0;
    var status: i32 = 0;
    var canon: [128]u16 = undefined;
    _ = canonical(&wname, name.len as i32, &canon, canon.len as i32, null, &status);
    if (status > 0) { lib.deinit(); return error.not_found; }; // U_ILLEGAL_ARGUMENT_ERROR：没有这个时区
    const cal = open(&wname, name.len as i32, null, 1, &status);
    if (cal == null) { lib.deinit(); return error.not_found; } // UCAL_GREGORIAN
    if (status > 0) { close(cal); lib.deinit(); return error.not_found; };
    const first: f64 = -2208988800000.0; // 1900-01-01
    const last: f64 = 7258118400000.0; // 2200-01-01
    var times: collections.List(i64) = .{};
    var offs: collections.List(i32) = .{};
    set_millis(cal, first, &status);
    offs.push(a, (get(cal, 15, &status) + get(cal, 16, &status)) / 1000) catch { offs.deinit(a); times.deinit(a); close(cal); lib.deinit(); return error.out_of_memory; }; // ZONE_OFFSET + DST_OFFSET（毫秒）
    var when: f64 = 0;
    while (times.items.len < 20000) {
        if (next(cal, 0, &when, &status) == 0 or status > 0 or when >= last) break; // UCAL_TZ_TRANSITION_NEXT
        set_millis(cal, when, &status);
        times.push(a, #floor(when / 1000.0) as i64) catch { offs.deinit(a); times.deinit(a); close(cal); lib.deinit(); return error.out_of_memory; };
        offs.push(a, (get(cal, 15, &status) + get(cal, 16, &status)) / 1000) catch { offs.deinit(a); times.deinit(a); close(cal); lib.deinit(); return error.out_of_memory; };
    }
    if (status > 0) { offs.deinit(a); times.deinit(a); close(cal); lib.deinit(); return error.bad_data; };
    const ts = times.to_owned_slice(a) catch { offs.deinit(a); times.deinit(a); close(cal); lib.deinit(); return error.out_of_memory; };
    const os = offs.to_owned_slice(a) catch { mem.free(a, ts); offs.deinit(a); times.deinit(a); close(cal); lib.deinit(); return error.out_of_memory; };
    const outcome: !time.Zone = .{ .a, .times = ts, .offsets = os };
    if (outcome) |_| {} else |_| { mem.free(a, ts); }
    offs.deinit(a);
    times.deinit(a);
    close(cal);
    lib.deinit();
    return outcome;
}
