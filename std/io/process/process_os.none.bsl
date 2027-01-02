// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）：没有别的进程、命令行、环境变量
import std.core.collections.{RawList};
import std.core.mem;
import builtin;

pub fn os_spawn(cmd: *const Command, overlapped: bool, detached: bool) !Child {
    _ = cmd;
    _ = overlapped;
    _ = detached;
    return error.unsupported;
}

pub fn os_release(c: *Child) void {
    _ = c;
}

pub fn os_try_collect(c: *Child) ?u32 {
    _ = c;
    return null;
}

pub fn os_collect(c: *Child) u32 {
    _ = c;
    return 0;
}

pub fn os_wait_end(c: *Child) void {
    _ = c;
}

pub fn os_ask_to_stop(c: *const Child) bool {
    _ = c;
    return false;
}

pub fn os_kill(c: *Child) void {
    _ = c;
}

// 网页里：宿主接住，不再回到程序里（std/wasm/page.js 的 load：0 是好好走完的）；单片机没有可结束的
pub fn os_exit(code: u8) noreturn {
    if (comptime in_wasm) basalt_exit(code as i32) else #panic("exit: there's no process to end on this target");
}

pub fn os_exit_now(code: u8) noreturn { os_exit(code); }

const in_wasm = builtin.arch == "wasm32" or builtin.arch == "wasm64";
extern fn basalt_exit(code: i32) noreturn;
extern fn basalt_args(buf: [*]u8, cap: usize) usize;

pub fn os_catch_stop() void {}

// 起不了子进程，下面三个类型的方法都走不到：留着样子，一样的代码编得过
pub const Front = struct {
    pub fn begin() Front {
        return .{};
    }

    pub fn tie(_: *const Front, _: *const Child) void {}
    pub fn end(_: *const Front) void {}
};

pub const ExitWatch = struct {
    pub fn open(_: *const Child) ExitWatch {
        return .{};
    }

    pub fn deinit(_: *ExitWatch) void {}

    pub fn exited_within(_: *const ExitWatch, _: *const Child, _: u32) bool {
        return true;
    }
};

// 头一个是程序名，这里没有名字：空的。后面是宿主给的（Node 里跑的测试；网页给的是零个），单片机没有
pub fn os_args(a: mem.Allocator) !Args {
    var bytes: []u8 = &.{};
    if (comptime in_wasm) {
        var buf: [4096]u8 = undefined;
        bytes = mem.dupe(a, u8, buf[0..basalt_args(&buf, buf.len)]);
    }
    var list: RawList([]const u8) = .{};
    list.push(a, "");
    var from: usize = 0;
    for c, i in bytes, [0..) {
        if (c != 0) continue;
        list.push(a, bytes[from..i]);
        from = i + 1;
    }
    return .{ .list = list.to_owned_slice(a), .bytes };
}

pub fn os_cwd(a: mem.Allocator) ![]u8 {
    _ = a;
    return error.unsupported;
}

pub fn os_id() u32 {
    return 0;
}

pub fn os_set_cwd(path: []const u8) !void {
    _ = path;
    return error.unsupported;
}

pub fn os_temp_dir(a: mem.Allocator) ![]u8 {
    _ = a;
    return error.unsupported;
}

pub fn os_exe_path(a: mem.Allocator) !?[]u8 {
    _ = a;
    return error.unsupported;
}

pub fn os_env_var(a: mem.Allocator, name: []const u8) !?[]u8 {
    _ = a;
    _ = name;
    return null;
}

pub fn os_set_env(name: []const u8, value: ?[]const u8) !void {
    _ = name;
    _ = value;
    return error.unsupported;
}

pub fn os_environ(a: mem.Allocator, bytes: *RawList(u8), ends: *RawList(usize)) !void {
    _ = a;
    _ = bytes;
    _ = ends;
}

pub fn os_env_block(a: mem.Allocator, changes: []const EnvVar, out: *RawList(u16)) !void {
    _ = a;
    _ = changes;
    _ = out;
    return error.unsupported;
}

pub fn os_child_id(c: *const Child) u32 {
    _ = c;
    return 0;
}

pub const Terminal = struct {
    pub fn resize(_: *Terminal, _: TermSize) void {}

    pub fn end(_: *Terminal) void {}
};
