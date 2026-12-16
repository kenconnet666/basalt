// 子进程和本进程的系统部分（process.bsl 用）：Windows（别的系统的在 process_os.posix.bsl）

import std.core.mem;
import std.heap;
import std.core.collections.{List};

// ---------------------------------------------------------------- 接口：起、等、结束

// 起子进程；overlapped：父进程这头的管道是 overlapped 的（事件版接完成端口）；detached：后台的服务（不进作业、自己一个控制台）
pub fn os_spawn(cmd: *const Command, overlapped: bool, detached: bool) ProcessError!Child {
    return spawn_windows(cmd, overlapped, detached);
}

// 后台进程起好以后：句柄当场放掉
pub fn os_release(c: Child) void {
    _ = CloseHandle(#ptr_from_int(*anyopaque, c.handle as usize));
}

pub fn os_try_wait(c: *Child) ?u32 {
    if (WaitForSingleObject(#ptr_from_int(*anyopaque, c.handle as usize), 0) != 0) return null;
    return finish_windows(c);
}

pub fn os_wait(c: *Child) u32 {
    _ = WaitForSingleObject(#ptr_from_int(*anyopaque, c.handle as usize), 0xFFFFFFFF);
    return finish_windows(c);
}

// 整个作业（它起的进程一起）
pub fn os_kill(c: *Child) void {
    _ = TerminateJobObject(#ptr_from_int(*anyopaque, c.job as usize), 1);
}

// 不收掉子进程、限时等它结束：等进程句柄
pub const ExitWatch = struct {
    pidfd: i32 = -1,

    pub fn open(c: *const Child) ExitWatch {
        _ = c;
        return .{};
    }

    pub fn deinit(self: *ExitWatch) void {
        _ = self;
    }

    // 在 ms 毫秒里结束了是 true
    pub fn exited_within(self: *const ExitWatch, c: *const Child, ms: u32) bool {
        _ = self;
        return WaitForSingleObject(#ptr_from_int(*anyopaque, c.handle as usize), ms) == 0;
    }
};

// ---------------------------------------------------------------- 接口：本进程

// GetCommandLineW 按 MSVC 运行时的规矩分开（和 spawn 拼的正好反过来；不用 CommandLineToArgvW：它在 shell32 里，链接了每个程序启动时都要载）
pub fn os_args(a: mem.Allocator) mem.Error!Args {
    const w = GetCommandLineW();
    var n: usize = 0;
    while (w[n] != 0) n += 1;
    const len = WideCharToMultiByte(65001, 0, w, n as i32, null, 0, null, null);
    const line = mem.alloc(a, u8, len as usize) catch |err| return err;
    _ = WideCharToMultiByte(65001, 0, w, n as i32, line.ptr, len, null, null);
    const exit_value: mem.Error!Args = split_command_line(a, line);
    mem.free(a, line);
    return exit_value;
}

pub fn os_cwd(a: mem.Allocator) mem.Error![]u8 {
    var w: [32768]u16 = undefined;
    const n = GetCurrentDirectoryW(w.len as u32, &w);
    if (n == 0 or n >= w.len) return mem.dupe(a, u8, ".");
    var long: [1024]u16 = undefined;
    return utf8_of(a, long_form(w[0..n], &long));
}

// 8.3 的短名字（C:\Users\LIONHE~1\…：用户名长过 8 个字符时 TEMP 默认就是这样，GitHub 的 Windows 机器也是）换成长名字：
// 装了文件过滤驱动（杀毒软件）时短名字的每次文件操作都要逐级展开（2026-12-14 量的：一次多 2.5～3.5 ms），之后拼出来的路径都跟着吃亏。
// 没有 ~ 的原样（不多一次系统调用），展开不了也原样。w 后面要有 0（GetCurrentDirectoryW / GetTempPathW 写好的）
fn long_form(w: []u16, out: *[1024]u16) []const u16 {
    if (!w.contains('~')) return w;
    const n = GetLongPathNameW(w.ptr, out, out.len as u32);
    if (n == 0 or n >= out.len) return w;
    return out[0..n];
}

pub fn os_set_cwd(path: []const u8) ProcessError!void {
    const a = heap.gpa();
    var w: List(u16) = .{};
    const failed_with: ?ProcessError = finish: {
        append_wide(a, path, &w, true) catch |err| break :finish err;
        if (SetCurrentDirectoryW(w.items.ptr) == 0) break :finish error.not_found;
        break :finish null;
    };
    w.deinit(a);
    if (failed_with) |failure| return failure;
}

// GetTempPathW（按 TMP、TEMP、USERPROFILE 的先后），短名字换成长名字（long_form），去掉结尾的 \
pub fn os_temp_dir(a: mem.Allocator) mem.Error![]u8 {
    var w: [261]u16 = undefined;
    const n = GetTempPathW(w.len as u32, &w);
    if (n == 0 or n >= w.len) return mem.dupe(a, u8, ".");
    var long: [1024]u16 = undefined;
    var p = long_form(w[0..n], &long);
    if (p.len > 1 and (p[^1] == '\\' or p[^1] == '/')) p = p[0..^1];
    return utf8_of(a, p);
}

pub fn os_exe_path(a: mem.Allocator) mem.Error!?[]u8 {
    var w: [32768]u16 = undefined;
    const n = GetModuleFileNameW(null, &w, w.len as u32);
    if (n == 0 or n >= w.len) return null;
    return utf8_of(a, w[0..n]) catch |err| return err;
}

// ---------------------------------------------------------------- 接口：环境变量

pub fn os_env_var(a: mem.Allocator, name: []const u8) mem.Error!?[]u8 {
    if (name.len > 32767 * 3) return null; // UTF-16 的一个码元至多占三个 UTF-8 字节
    var local: [256]u16 = undefined;
    const wname = if (name.len < local.len) local[0..] else mem.alloc(a, u16, name.len + 1) catch |err| return err;
    const outcome: mem.Error!?[]u8 = finish: {
        const n = MultiByteToWideChar(65001, 8, name.ptr, name.len as i32, wname.ptr, (wname.len - 1) as i32);
        if (n <= 0) break :finish null;
        wname[n as usize] = 0;
        var wval: [32768]u16 = undefined;
        // 空值与变量不存在都返回 0。前者要给空切片，后者才是 null。
        SetLastError(0);
        const len = GetEnvironmentVariableW(wname.ptr, &wval, wval.len as u32);
        if (len == 0) {
            if (GetLastError() != 0) break :finish null;
            break :finish mem.alloc(a, u8, 0) catch |err| break :finish err;
        }
        if (len >= wval.len) break :finish null;
        break :finish utf8_of(a, wval[0..len]) catch |err| break :finish err;
    };
    if (name.len >= local.len) mem.free(a, wname);
    return outcome;
}

pub fn os_set_env(name: []const u8, value: ?[]const u8) ProcessError!void {
    const a = heap.gpa();
    var wname: List(u16) = .{};
    append_wide(a, name, &wname, true) catch |err| { wname.deinit(a); return err; };
    var wval: List(u16) = .{};
    const failed_with: ?ProcessError = finish: {
        if (value) |v| (append_wide(a, v, &wval, true) catch |err| break :finish err);
        if (SetEnvironmentVariableW(wname.items.ptr, if (value != null) wval.items.ptr else null) == 0) {
            const e = GetLastError();
            if (e == 203 and value == null) break :finish null; // 已经不存在，与 unsetenv 一致
            if (e == 8 or e == 14) break :finish error.out_of_memory;
            if (e == 87) break :finish error.invalid_argument;
            break :finish error.system_resources;
        }
        break :finish null;
    };
    wval.deinit(a);
    wname.deinit(a);
    if (failed_with) |failure| return failure;
}

// 一项一个 "名字=值" 接到 bytes 后面，ends 记每项的 [开头, 末尾)；"=C:" 这类记各个盘的当前目录的隐藏项不算
pub fn os_environ(a: mem.Allocator, bytes: *List(u8), ends: *List(usize)) mem.Error!void {
    const block = GetEnvironmentStringsW() orelse return;
    const failed_with: ?mem.Error = finish: {
        var i: usize = 0;
        while (block[i] != 0) {
            var n: usize = 0;
            while (block[i + n] != 0) n += 1;
            if (block[i] != '=') {
                const len = WideCharToMultiByte(65001, 0, block + i, n as i32, null, 0, null, null);
                const start = bytes.items.len;
                bytes.ensure_capacity(a, start + len as usize) catch |err| break :finish err;
                _ = WideCharToMultiByte(65001, 0, block + i, n as i32, bytes.items.ptr + start, len, null, null);
                bytes.items = bytes.items.ptr[0 .. start + len as usize];
                ends.push(a, start) catch |err| break :finish err;
                ends.push(a, bytes.items.len) catch |err| break :finish err;
            }
            i += n + 1;
        }
        break :finish null;
    };
    _ = FreeEnvironmentStringsW(block);
    if (failed_with) |failure| return failure;
}

// UTF-16 → 新分配的 UTF-8
fn utf8_of(a: mem.Allocator, w: []const u16) mem.Error![]u8 {
    const len = WideCharToMultiByte(65001, 0, w.ptr, w.len as i32, null, 0, null, null);
    const out = mem.alloc(a, u8, len as usize) catch |err| return err;
    _ = WideCharToMultiByte(65001, 0, w.ptr, w.len as i32, out.ptr, len, null, null);
    return out;
}

// ---------------------------------------------------------------- 起进程（CreateProcessW、作业、管道）

const StartupInfo = struct { // STARTUPINFOEXW
    cb: u32,
    reserved: ?*anyopaque,
    desktop: ?*anyopaque,
    title: ?*anyopaque,
    x: u32,
    y: u32,
    x_size: u32,
    y_size: u32,
    x_chars: u32,
    y_chars: u32,
    fill: u32,
    flags: u32,
    show_window: u16,
    reserved2_len: u16,
    reserved2: ?*anyopaque,
    std_input: ?*anyopaque,
    std_output: ?*anyopaque,
    std_error: ?*anyopaque,
    attributes: ?[*]u8, // lpAttributeList
};

const ProcessInfo = struct { process: ?*anyopaque, thread: ?*anyopaque, pid: u32, tid: u32 };
const SecurityAttributes = struct { len: u32, descriptor: ?*anyopaque, inherit: i32 };

var pipe_serial: u32 = 0;

// 一个标准流的两头：child 给子进程（可继承），parent 是父进程这头（管道才有）
const Ends = struct { child: ?*anyopaque, parent: ?*anyopaque };

fn spawn_windows(cmd: *const Command, overlapped: bool, detached: bool) ProcessError!Child {
    const a = heap.gpa();
    var line: List(u16) = .{};
    command_line(a, cmd.argv, &line) catch |err| { line.deinit(a); return err; };
    var dir_w: List(u16) = .{};
    if (cmd.cwd) |d| (append_wide(a, d, &dir_w, true) catch |err| { dir_w.deinit(a); line.deinit(a); return err; });
    var app_w: List(u16) = .{};
    if (cmd.program) |p| (append_wide(a, p, &app_w, true) catch |err| { app_w.deinit(a); dir_w.deinit(a); line.deinit(a); return err; });
    var ends: [3]Ends = .{ .{ .child = null, .parent = null }, .{ .child = null, .parent = null }, .{ .child = null, .parent = null } };
    const release: Fn() void = || => { for (0..3) |i| {
        if (ends[i].child) |h| _ = CloseHandle(h); // 子进程那头：起完（或者失败）都不要了
    } };;
    const rollback: Fn() void = || => { for (0..3) |i| {
        if (ends[i].parent) |h| _ = CloseHandle(h);
    } };;
    const modes = [3]Stdio{ cmd.stdin, cmd.stdout, cmd.stderr };
    for (0..3) |i| ends[i] = std_end(modes[i], i, overlapped) catch |err| { rollback(); release(); app_w.deinit(a); dir_w.deinit(a); line.deinit(a); return err; };
    // 只让子进程继承这几个句柄
    var handles: [3]?*anyopaque = .{ null, null, null };
    var count: usize = 0;
    for (0..3) |i| {
        if (ends[i].child) |h| {
            handles[count] = h;
            count += 1;
        }
    }
    // 创建进程时直接进作业。先挂起再分配的话，父进程中途被停会留下一个永远挂起、占着 exe 的子进程。
    const job = if (detached) null else CreateJobObjectW(null, null) orelse { rollback(); release(); app_w.deinit(a); dir_w.deinit(a); line.deinit(a); return error.system_resources; };
    const rollback_next: Fn() void = || => { if (job) |j| _ = CloseHandle(j); };
    const attr_count: u32 = if (detached) 1 else 2;
    var attr_size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, attr_count, 0, &attr_size);
    const attrs = mem.alloc(a, u8, attr_size) catch { rollback_next(); rollback(); release(); app_w.deinit(a); dir_w.deinit(a); line.deinit(a); return error.out_of_memory; };
    if (InitializeProcThreadAttributeList(attrs.ptr, attr_count, 0, &attr_size) == 0) { mem.free(a, attrs); rollback_next(); rollback(); release(); app_w.deinit(a); dir_w.deinit(a); line.deinit(a); return error.system_resources; };
    const outcome: ProcessError!Child = finish: {
        if (count > 0 and UpdateProcThreadAttribute(attrs.ptr, 0, 0x20002, &handles, count * 8, null, null) == 0) break :finish error.system_resources; // PROC_THREAD_ATTRIBUTE_HANDLE_LIST
        const jobs = [1]?*anyopaque{job};
        if (!detached and UpdateProcThreadAttribute(attrs.ptr, 0, 0x2000d, &jobs, #size_of(usize), null, null) == 0) break :finish error.system_resources; // PROC_THREAD_ATTRIBUTE_JOB_LIST
        var si = #zero(StartupInfo);
        si.cb = #size_of(StartupInfo) as u32;
        si.flags = 0x100; // STARTF_USESTDHANDLES
        si.std_input = ends[0].child;
        si.std_output = ends[1].child;
        si.std_error = ends[2].child;
        si.attributes = attrs.ptr;
        var pi = #zero(ProcessInfo);
        // 后台进程不进作业：CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP，
        // 加 CREATE_BREAKAWAY_FROM_JOB 脱离父进程所在的作业（作业不许时拒绝访问：不脱离再起一次）
        const base: u32 = 0x80000 | 0x400; // EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT
        var flags: u32 = if (detached) base | 0x08000000 | 0x200 | 0x01000000 else base;
        const dir: ?[*]const u16 = if (cmd.cwd != null) dir_w.items.ptr else null;
        const app: ?[*]const u16 = if (cmd.program != null) app_w.items.ptr else null;
        var ok = CreateProcessW(app, line.items.ptr, null, null, if (count > 0) 1 else 0, flags, null, dir, &si, &pi);
        if (ok == 0 and detached and GetLastError() == 5) {
            flags &= ~(0x01000000 as u32);
            ok = CreateProcessW(app, line.items.ptr, null, null, if (count > 0) 1 else 0, flags, null, dir, &si, &pi);
        }
        if (ok == 0) {
            const e = GetLastError();
            if (e == 2 or e == 3 or e == 267) break :finish error.not_found; // FILE_NOT_FOUND / PATH_NOT_FOUND / DIRECTORY
            if (e == 5) break :finish error.access_denied;
            if (e == 87 or e == 193) break :finish error.invalid_argument; // INVALID_PARAMETER / BAD_EXE_FORMAT
            break :finish error.system_resources;
        }
        if (detached) {
            _ = CloseHandle(pi.thread);
            break :finish Child{ .handle = #int_from_ptr(pi.process.?) as i64, .job = -1 };
        }
        _ = CloseHandle(pi.thread);
        var c = Child{ .handle = #int_from_ptr(pi.process.?) as i64, .job = #int_from_ptr(job.?) as i64 };
        if (ends[0].parent) |h| c.stdin = File{ .handle = #int_from_ptr(h) as i64 };
        if (ends[1].parent) |h| c.stdout = File{ .handle = #int_from_ptr(h) as i64 };
        if (ends[2].parent) |h| c.stderr = File{ .handle = #int_from_ptr(h) as i64 };
        break :finish c;
    };
    DeleteProcThreadAttributeList(attrs.ptr);
    mem.free(a, attrs);
    if (outcome) |_| {} else |_| { rollback_next(); rollback(); }
    release();
    app_w.deinit(a);
    dir_w.deinit(a);
    line.deinit(a);
    return outcome;
}

// 空的、INVALID_HANDLE_VALUE 都算没有
fn no_handle(h: ?*anyopaque) bool {
    const p = h orelse return true;
    return #int_from_ptr(p) == ~(0 as usize);
}

// 第 which 个标准流（0 是 stdin）给子进程的那头：跟着父进程的复制一份可继承的，不要的开 NUL，管道建一对
fn std_end(mode: Stdio, which: usize, overlapped: bool) ProcessError!Ends {
    var sa = SecurityAttributes{ .len = #size_of(SecurityAttributes) as u32, .descriptor = null, .inherit = 1 };
    const input = which == 0;
    switch (mode) {
        .inherit => {
            const mine = GetStdHandle(if (which == 0) 0xFFFFFFF6 else if (which == 1) 0xFFFFFFF5 else 0xFFFFFFF4); // STD_INPUT / OUTPUT / ERROR_HANDLE
            if (no_handle(mine)) return .{ .child = null, .parent = null };
            var dup: ?*anyopaque = null;
            const me = GetCurrentProcess();
            if (DuplicateHandle(me, mine, me, &dup, 0, 1, 2) == 0) return .{ .child = null, .parent = null }; // DUPLICATE_SAME_ACCESS；复制不了（不是真句柄）就不给
            return .{ .child = dup, .parent = null };
        },
        .ignore => {
            const nul = [_]u16{ 'N', 'U', 'L', 0 };
            const h = CreateFileW(&nul, if (input) 0x80000000 else 0x40000000, 3, &sa, 3, 0, null); // GENERIC_READ / WRITE，共享读写，OPEN_EXISTING
            if (no_handle(h)) return error.system_resources;
            return .{ .child = h, .parent = null };
        },
        .pipe => {
            // \\.\pipe\basalt-<pid>-<序号>：父进程这头建命名管道，子进程那头按名字打开
            var name: [64]u16 = undefined;
            pipe_name(&name);
            var open_mode: u32 = if (input) 0x2 else 0x1; // 父进程写给子进程的 stdin：PIPE_ACCESS_OUTBOUND；读子进程的输出：INBOUND
            open_mode |= 0x80000; // FILE_FLAG_FIRST_PIPE_INSTANCE
            if (overlapped) open_mode |= 0x40000000; // FILE_FLAG_OVERLAPPED
            const parent = CreateNamedPipeW(&name, open_mode, 0, 1, 65536, 65536, 0, null); // PIPE_TYPE_BYTE | PIPE_WAIT
            if (no_handle(parent)) return error.system_resources;
            const child = CreateFileW(&name, if (input) 0x80000000 else 0x40000000, 0, &sa, 3, 0, null);
            if (no_handle(child)) {
                _ = CloseHandle(parent);
                return error.system_resources;
            }
            return .{ .child, .parent };
        },
    }
}

// \\.\pipe\basalt-<pid>-<序号>，以 0 结尾
fn pipe_name(buf: *[64]u16) void {
    const prefix = "\\\\.\\pipe\\basalt-";
    var n: usize = 0;
    for (prefix) |ch| {
        buf[n] = ch;
        n += 1;
    }
    n = put_number(buf, n, GetCurrentProcessId() as u64);
    buf[n] = '-';
    n += 1;
    n = put_number(buf, n, #atomic_rmw(&pipe_serial, .add, 1, .relaxed) as u64);
    buf[n] = 0;
}

fn put_number(buf: *[64]u16, at: usize, v: u64) usize {
    var digits: [20]u16 = undefined;
    var k: usize = 0;
    var x = v;
    while (true) {
        digits[k] = '0' + #trunc(u16, x % 10);
        k += 1;
        x /= 10;
        if (x == 0) break;
    }
    var n = at;
    while (k > 0) {
        k -= 1;
        buf[n] = digits[k];
        n += 1;
    }
    return n;
}

fn command_line(a: mem.Allocator, argv: []const []const u8, out: *List(u16)) ProcessError!void {
    var line: List(u8) = .{};
    const failed_with: ?ProcessError = finish: {
        append_command_line(a, argv, &line) catch |err| break :finish err;
        append_wide(a, line.items, out, true) catch |err| break :finish err;
        break :finish null;
    };
    line.deinit(a);
    if (failed_with) |failure| return failure;
}

// UTF-8 → UTF-16 接到 out 后面（zero：再接一个 0）
fn append_wide(a: mem.Allocator, s: []const u8, out: *List(u16), zero: bool) ProcessError!void {
    if (s.len > 0) {
        const n = MultiByteToWideChar(65001, 8, s.ptr, s.len as i32, null, 0);
        if (n <= 0) return error.invalid_argument;
        const tmp = mem.alloc(a, u16, n as usize) catch return error.out_of_memory;
        _ = MultiByteToWideChar(65001, 8, s.ptr, s.len as i32, tmp.ptr, n);
        out.append_slice(a, tmp) catch { mem.free(a, tmp); return error.out_of_memory; };
        mem.free(a, tmp);
    }
    if (zero) out.push(a, 0) catch return error.out_of_memory;
}

extern fn CreateProcessW(app: ?[*]const u16, line: [*]u16, psa: ?*anyopaque, tsa: ?*anyopaque, inherit: i32, flags: u32, env: ?*anyopaque, cwd: ?[*]const u16, si: *StartupInfo, pi: *ProcessInfo) i32;
extern fn InitializeProcThreadAttributeList(list: ?[*]u8, count: u32, flags: u32, size: *usize) i32;
extern fn UpdateProcThreadAttribute(list: [*]u8, flags: u32, attr: usize, value: *const anyopaque, size: usize, prev: ?*anyopaque, ret: ?*anyopaque) i32;
extern fn DeleteProcThreadAttributeList(list: [*]u8) void;
extern fn CreateJobObjectW(sa: ?*anyopaque, name: ?[*]const u16) ?*anyopaque;
extern fn TerminateJobObject(job: ?*anyopaque, code: u32) i32;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern fn GetExitCodeProcess(h: ?*anyopaque, code: *u32) i32;
extern fn GetStdHandle(which: u32) ?*anyopaque;
extern fn GetCurrentProcess() ?*anyopaque;
extern fn GetCurrentProcessId() u32;
extern fn DuplicateHandle(src_process: ?*anyopaque, src: ?*anyopaque, dst_process: ?*anyopaque, dst: *?*anyopaque, access: u32, inherit: i32, options: u32) i32;
extern fn CreateNamedPipeW(name: [*]const u16, open_mode: u32, pipe_mode: u32, instances: u32, out_size: u32, in_size: u32, timeout: u32, sa: ?*SecurityAttributes) ?*anyopaque;
extern fn CreateFileW(name: [*]const u16, access: u32, share: u32, sa: ?*SecurityAttributes, disposition: u32, flags: u32, template: ?*anyopaque) ?*anyopaque;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn GetLastError() u32;
extern fn SetLastError(code: u32) void;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: ?[*]u16, cap: i32) i32;
extern fn SetCurrentDirectoryW(path: [*]const u16) i32;
extern fn GetEnvironmentStringsW() ?[*]u16;
extern fn FreeEnvironmentStringsW(block: [*]u16) i32;
extern fn SetEnvironmentVariableW(name: [*]const u16, value: ?[*]const u16) i32;
extern fn GetEnvironmentVariableW(name: [*]const u16, buf: [*]u16, size: u32) u32;
extern fn WideCharToMultiByte(cp: u32, flags: u32, src: [*]const u16, n: i32, dst: ?[*]u8, cap: i32, def: ?*anyopaque, used: ?*i32) i32;
extern fn GetCommandLineW() [*]const u16;
extern fn GetCurrentDirectoryW(size: u32, buf: [*]u16) u32;
extern fn GetTempPathW(size: u32, buf: [*]u16) u32;
extern fn GetLongPathNameW(short: [*]const u16, long: [*]u16, len: u32) u32;
extern fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, size: u32) u32;
