// 错误联合包着可选值：返回 null 是成功。错误传播和空值转错误都要执行 errdefer。
// #release
const E = error{ failed, missing };

fn read(mode: u8) E!?u32 {
    if (mode == 0) return null;
    if (mode == 1) return error.failed;
    return 42;
}

fn lookup(mode: u8, state: *u32) E!?u32 {
    defer state.* += 1;
    errdefer |err| {
        if (err != error.failed) #panic("unexpected error");
        state.* += 10;
    }
    const result = read(mode) catch |cause| return cause;
    const value = result orelse return null;
    return value;
}

fn require(mode: u8, rollback: *bool) E!u32 {
    errdefer rollback.* = true;
    return (read(mode) catch |cause| return cause) orelse return error.missing;
}

pub fn main() anyerror!void {
    var state: u32 = 0;
    if ((lookup(0, &state) catch |cause| return cause) != null or state != 1) #panic("null");
    if (lookup(1, &state)) |_| {
        #panic("missing error");
    } else |err| {
        if (err != error.failed or state != 12) #panic("rollback");
    }
    if (lookup(2, &state).!.? != 42 or state != 13) #panic("success");
    var rollback = false;
    const fallback = require(0, &rollback) catch |err| switch (err) {
        error.missing => 7,
        error.failed => return err,
    };
    if (!rollback or fallback != 7) #panic("missing item");
}
