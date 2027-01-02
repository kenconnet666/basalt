// 子进程和本进程的系统部分（process.bsl 用）：Windows（别的系统的在 process_os.posix.bsl）

import std.core.mem;
import std.core.text;
import std.core.text.ascii;
import std.heap;
import std.core.collections.{RawList};
import std.core.sort;
import std.sys.win32;
import std.thread.sync;
import ..fs.{File};
import ..win32.{collect_windows, plain_file, tie_job};

// ---------------------------------------------------------------- 接口：起、等、结束

// 起子进程；overlapped：父进程这头的管道是 overlapped 的（事件版接完成端口）；detached：后台的服务（不进作业、自己一个控制台）
pub fn os_spawn(cmd: *const Command, overlapped: bool, detached: bool) !Child {
    return spawn_windows(cmd, overlapped, detached);
}

// 后台进程起好以后：句柄当场放掉
pub fn os_release(c: *Child) void {
    _ = CloseHandle(#ptr_from_int(*anyopaque, c.handle as usize));
    if (c.job != -1) _ = CloseHandle(#ptr_from_int(*anyopaque, c.job as usize));
}

pub fn os_collect(c: *Child) u32 { return collect_windows(c); }

pub fn os_try_collect(c: *Child) ?u32 {
    if (WaitForSingleObject(#ptr_from_int(*anyopaque, c.handle as usize), 0) != 0) return null;
    return collect_windows(c);
}

pub fn os_wait_end(c: *Child) void {
    _ = WaitForSingleObject(#ptr_from_int(*anyopaque, c.handle as usize), 0xFFFFFFFF);
}

// 整个作业（它起的进程一起）
pub fn os_ask_to_stop(c: *const Child) bool {
    const pid = GetProcessId(c.handle as isize);
    var asked = close_windows(pid);
    if (c.own_group and c.terminal == null) asked = ctrl_break(pid) or asked;
    return asked;
}

// 给那一组发 Ctrl+Break（Ctrl+C 不行：新的进程组一起来就不理它）。要和它在同一个控制台里才发得到：这边是窗口程序、没有控制台的，
// 它用的是自己那个藏着的，进去喊一声再出来（一个进程同时只能在一个控制台里，几个线程一起来的排着）
var console_lock: sync.Mutex = .{};

// 这个进程在不在一个控制台里（藏着的、伪终端的也算）
fn has_console() bool { return GetConsoleCP() != 0; }

fn ctrl_break(pid: u32) bool {
    var g = console_lock.lock();
    defer g.deinit();
    if (GenerateConsoleCtrlEvent(1, pid) != 0) return true;
    if (has_console() or AttachConsole(pid) == 0) return false;
    defer _ = FreeConsole();
    return GenerateConsoleCtrlEvent(1, pid) != 0;
}

// 它最外面的几个窗口都叫关（同点右上角的叉）；有没有窗口。user32 按名字找：不为这个让每个程序都链它
fn close_windows(pid: u32) bool {
    const lib = [_]u16{ 'u', 's', 'e', 'r', '3', '2', '.', 'd', 'l', 'l', 0 };
    const user = LoadLibraryW(&lib) ?? return false;
    var x = Closing{
        .pid,
        .owner = #bit_cast(Closing.Owner, GetProcAddress(user, "GetWindowThreadProcessId") ?? return false),
        .post = #bit_cast(Closing.Post, GetProcAddress(user, "PostMessageW") ?? return false)
    };
    const each = #bit_cast(Closing.Each, GetProcAddress(user, "EnumWindows") ?? return false);
    _ = each(Closing.one, &x);
    return x.found;
}

const Closing = struct {
    pid: u32,
    owner: Owner,
    post: Post,
    found: bool = false,

    const Owner = *fn (?*anyopaque, *u32) u32;
    const Post = *fn (?*anyopaque, u32, usize, isize) i32;
    const Each = *fn (*fn (?*anyopaque, ?*anyopaque) i32, ?*anyopaque) i32;

    fn one(window: ?*anyopaque, ctx: ?*anyopaque) i32 {
        const x = ctx.! as *Closing;
        var pid: u32 = 0;
        _ = x.owner(window, &pid);
        if (pid == x.pid and x.post(window, 0x10, 0, 0) != 0) x.found = true; // WM_CLOSE
        return 1;
    }
};

extern fn GenerateConsoleCtrlEvent(event: u32, group: u32) i32;
extern fn AttachConsole(pid: u32) i32;
extern fn FreeConsole() i32;
extern fn GetConsoleCP() u32;
extern fn LoadLibraryW(name: [*]const u16) ?*anyopaque;

pub fn os_kill(c: *Child) void {
    _ = TerminateJobObject(#ptr_from_int(*anyopaque, c.job as usize), 1);
    _ = TerminateProcess(#ptr_from_int(*anyopaque, c.handle as usize), 1); // 没放进作业的（打包的应用不让）
}

extern fn bs_flush_stdout() void;
@link_name("exit") extern fn c_exit(code: i32) noreturn;

pub fn os_exit(code: u8) noreturn {
    c_exit(code as i32);
}

// 马上结束本进程：TerminateProcess 不跑 DLL 的卸载通知、不拿加载器锁和堆锁（ExitProcess 会）
pub fn os_exit_now(code: u8) noreturn {
    bs_flush_stdout();
    _ = TerminateProcess(GetCurrentProcess(), code as u32);
    unreachable;
}

// 控制台的事件（Ctrl+C、Ctrl+Break、关窗口、注销、关机）改由我们处理：系统另起一个线程叫 on_console
pub fn os_catch_stop() void {
    _ = SetConsoleCtrlHandler(on_console, 1);
}

fn on_console(kind: u32) i32 {
    if (!note_stop()) return 0; // 又来一次：交给默认的，马上结束
    // 关窗口这些：一返回系统就结束进程，等主线程收完尾自己退（最多几秒）
    if (kind >= 2) Sleep(0xffff_ffff);
    return 1;
}

// 前台的子进程跑着的时候：Ctrl+C、Ctrl+Break 归它（同一个控制台，它自己也收到），这边只当没看见
pub const Front = struct {
    pub fn begin() Front {
        _ = SetConsoleCtrlHandler(on_key, 1);
        return .{};
    }

    // 这个进程没了（外面强行结束的也算），它跟着结束：不然留下一个没人管的，占着端口和文件
    pub fn tie(_: *const Front, c: *const Child) void { tie_job(c.job, true); }

    pub fn end(_: *const Front) void {
        _ = SetConsoleCtrlHandler(on_key, 0);
    }
};

fn on_key(kind: u32) i32 {
    return if (kind < 2) 1 else 0;
}

// SetConsoleCtrlHandler(null, 1) 设过、或者继承来的：没有查它的接口，看进程参数里的 ConsoleFlags（64 位的布局）。
// ntdll 的函数按名字取：链接时不一定带它的导入库
fn ignores_ctrl_c() bool {
    const ntdll = [_]u16{ 'n', 't', 'd', 'l', 'l', 0 };
    const p = GetProcAddress(GetModuleHandleW(&ntdll) ?? return false, "RtlGetCurrentPeb") ?? return false;
    const params = #ptr_from_int(*const usize, (p as *fn () usize)() + 0x20).*;
    return #ptr_from_int(*const u32, params + 0x18).* & 1 != 0;
}

extern fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn GetModuleHandleW(name: [*:0]const u16) ?*anyopaque;
extern fn SetConsoleCtrlHandler(f: ?*fn (u32) i32, add: i32) i32;
extern fn Sleep(ms: u32) void;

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
pub fn os_args(a: mem.Allocator) !Args {
    const w = GetCommandLineW();
    var n: usize = 0;
    while (w[n] != 0) n += 1;
    const line = text.from_utf16(a, w[0..n]);
    defer mem.free(a, line);
    return split_command_line(a, line);
}

// 先问要多长再在堆上要（栈上放 32K 个 u16 在协程的小栈上会溢出：协程里 panic 打调用栈时就要它）
pub fn os_cwd(a: mem.Allocator) ![]u8 {
    const need = GetCurrentDirectoryW(0, null); // 带结尾的 0
    if (need == 0) return mem.dupe(a, u8, ".");
    const w = mem.alloc(a, u16, need);
    defer mem.free(a, w);
    const n = GetCurrentDirectoryW(need, w.ptr);
    if (n == 0 or n >= need) return mem.dupe(a, u8, ".");
    var long: [1024]u16 = undefined;
    return text.from_utf16(a, long_form(w[0..n], &long));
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

pub fn os_id() u32 {
    return GetCurrentProcessId();
}

pub fn os_set_cwd(path: []const u8) !void {
    const a = heap.gpa();
    var w: RawList(u16) = .{};
    defer w.deinit(a);
    try append_wide(a, path, &w, true);
    if (SetCurrentDirectoryW(w.items.ptr) == 0) return error.not_found;
}

// GetTempPathW（按 TMP、TEMP、USERPROFILE 的先后），短名字换成长名字（long_form），去掉结尾的 \
pub fn os_temp_dir(a: mem.Allocator) ![]u8 {
    var w: [261]u16 = undefined;
    const n = GetTempPathW(w.len as u32, &w);
    if (n == 0 or n >= w.len) return mem.dupe(a, u8, ".");
    var long: [1024]u16 = undefined;
    var p = long_form(w[0..n], &long);
    if (p.len > 1 and (p[^1] == '\\' or p[^1] == '/')) p = p[0..^1];
    return text.from_utf16(a, p);
}

pub fn os_exe_path(a: mem.Allocator) !?[]u8 {
    var w: [32768]u16 = undefined;
    const n = GetModuleFileNameW(null, &w, w.len as u32);
    if (n == 0 or n >= w.len) return null;
    return text.from_utf16(a, w[0..n]);
}

// ---------------------------------------------------------------- 接口：环境变量

pub fn os_env_var(a: mem.Allocator, name: []const u8) !?[]u8 {
    if (name.len > 32767 * 3) return null; // UTF-16 的一个码元至多占三个 UTF-8 字节
    var local: [256]u16 = undefined;
    const wname = if (name.len < local.len) local[0..] else mem.alloc(a, u16, name.len + 1);
    defer if (name.len >= local.len) mem.free(a, wname);
    _ = win32.wide_z(wname, name) ?? return null;
    var wval: [32768]u16 = undefined;
    // 空值与变量不存在都返回 0。前者要给空切片，后者才是 null。
    SetLastError(0);
    const len = GetEnvironmentVariableW(wname.ptr, &wval, wval.len as u32);
    if (len == 0) {
        if (GetLastError() != 0) return null;
        return mem.alloc(a, u8, 0);
    }
    if (len >= wval.len) return null;
    return text.from_utf16(a, wval[0..len]);
}

pub fn os_set_env(name: []const u8, value: ?[]const u8) !void {
    const a = heap.gpa();
    var wname: RawList(u16) = .{};
    defer wname.deinit(a);
    try append_wide(a, name, &wname, true);
    var wval: RawList(u16) = .{};
    defer wval.deinit(a);
    if (value != null) (try append_wide(a, value, &wval, true));
    if (SetEnvironmentVariableW(wname.items.ptr, if (value != null) wval.items.ptr else null) == 0) {
        const e = GetLastError();
        if (e == 203 and value == null) return; // 已经不存在，与 unsetenv 一致
        if (e == 8 or e == 14) return error.out_of_memory;
        if (e == 87) return error.invalid_argument;
        return error.system_resources;
    }
}

// 一项一个 "名字=值" 接到 bytes 后面，ends 记每项的 [开头, 末尾)；"=C:" 这类记各个盘的当前目录的隐藏项不算
pub fn os_environ(a: mem.Allocator, bytes: *RawList(u8), ends: *RawList(usize)) !void {
    const block = GetEnvironmentStringsW() ?? return;
    var i: usize = 0;
    while (block[i] != 0) {
        var n: usize = 0;
        while (block[i + n] != 0) n += 1;
        if (block[i] != '=') {
            ends.push(a, bytes.items.len);
            const entry = text.from_utf16(a, block[i .. i + n]);
            defer mem.free(a, entry);
            bytes.append_slice(a, entry);
            ends.push(a, bytes.items.len);
        }
        i += n + 1;
    }
    _ = FreeEnvironmentStringsW(block);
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

fn spawn_windows(cmd: *const Command, overlapped: bool, detached: bool) !Child {
    const a = heap.gpa();
    var line: RawList(u16) = .{};
    defer line.deinit(a);
    try command_line(a, cmd, &line);
    var dir_w: RawList(u16) = .{};
    defer dir_w.deinit(a);
    if (cmd.cwd) |d| try append_wide(a, d, &dir_w, true);
    var app_w: RawList(u16) = .{};
    defer app_w.deinit(a);
    const own = cmd.program != null and !is_batch(cmd.program); // 批处理是 cmd.exe 来跑的（command_line）
    if (own) try append_wide(a, cmd.program.!, &app_w, true);
    var env_w: RawList(u16) = .{};
    defer env_w.deinit(a);
    if (cmd.env.len != 0) try os_env_block(a, cmd.env, &env_w);
    var ends: [3]Ends = .{
        .{ .child = null, .parent = null },
        .{ .child = null, .parent = null },
        .{ .child = null, .parent = null }
    };
    defer {
        for i in [0..3) {
            if (ends[i].child) |h| _ = CloseHandle(h); // 子进程那头：起完（或者失败）都不要了
        }
    }
    errdefer {
        for i in [0..3) {
            if (ends[i].parent) |h| _ = CloseHandle(h);
        }
    }
    var term: ?*Terminal = null;
    errdefer if (term) |t| t.end();
    if (cmd.terminal) |size| { // 管道接的是 conhost，不是子进程：子进程的标准流留空，它自己用控制台
        for i in [0..2) { ends[i] = try std_end(.pipe, i, overlapped); }
        term = try open_terminal(size, ends[0].child, ends[1].child);
        for i in [0..2) {
            _ = CloseHandle(ends[i].child);
            ends[i].child = null;
        }
    } else {
        const modes = [3]Stdio{ cmd.stdin, cmd.stdout, cmd.stderr.alone() };
        for i in [0..3) { if (i != 2 or !(cmd.stderr is .stdout)) ends[i] = try std_end(modes[i], i, overlapped); }
        if (cmd.stderr is .stdout) if (ends[1].child) |h| { ends[2].child = inheritable(h); };
    }
    // 只让子进程继承这几个句柄
    var handles: [3]?*anyopaque = .{ null, null, null };
    var count: usize = 0;
    for i in [0..3) {
        if (ends[i].child) |h| {
            handles[count] = h;
            count += 1;
        }
    }
    // 创建进程时直接进作业。先挂起再分配的话，父进程中途被停会留下一个永远挂起、占着 exe 的子进程。
    const job = if (detached) null else CreateJobObjectW(null, null) ?? return error.system_resources;
    errdefer {
        if (job != null) _ = CloseHandle(job);
    }
    const jobs = [1]?*anyopaque{job};
    const attrs = try attributes(a, handles[0..count], if (detached) null else &jobs, term);
    defer end_attributes(a, attrs);
    var si = #zero(StartupInfo);
    si.cb = #size_of(StartupInfo) as u32;
    si.flags = 0x100; // STARTF_USESTDHANDLES（伪终端里也要：不写的话父进程的标准流是管道时会漏给它）
    si.std_input = ends[0].child;
    si.std_output = ends[1].child;
    si.std_error = ends[2].child;
    si.attributes = attrs.ptr;
    var pi = #zero(ProcessInfo);
    // 后台进程不进作业：CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP，
    // 加 CREATE_BREAKAWAY_FROM_JOB 脱离父进程所在的作业（作业不许时拒绝访问：不脱离再起一次）
    const base: u32 = 0x80000 | 0x400; // EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT
    var flags: u32 = if (detached) base | 0x08000000 | 0x200 | 0x01000000
        else if (cmd.own_group) base | 0x200
        else base;
    // 窗口程序（自己没有控制台）起命令行工具：不说的话系统给它开一个黑窗口，一闪一闪的。它自己有窗口的照样显示
    if (!detached and cmd.terminal == null and !has_console()) flags |= 0x08000000; // CREATE_NO_WINDOW
    const dir: ?[*]const u16 = if (cmd.cwd != null) dir_w.items.ptr else null;
    const app: ?[*]const u16 = if (own) app_w.items.ptr else null;
    const env: ?*anyopaque = if (cmd.env.len != 0) env_w.items.ptr as *anyopaque else null;
    // 这个进程不理 Ctrl+C 时（起它的人让它别理：Git Bash 的后台任务、CREATE_NEW_PROCESS_GROUP）子进程跟着不理，伪终端里的 shell 就按不动了：
    // 起的这一下恢复成默认的（同 POSIX 那边的 POSIX_SPAWN_SETSIGDEF）
    const deaf = cmd.terminal != null and ignores_ctrl_c();
    if (deaf) _ = SetConsoleCtrlHandler(null, 0);
    defer {
        if (deaf) _ = SetConsoleCtrlHandler(null, 1);
    }
    var ok = CreateProcessW(app, line.items.ptr, null, null, if (count > 0) 1 else 0, flags, env, dir, &si, &pi);
    if (ok == 0 and detached and GetLastError() == 5) {
        flags &= ~(0x01000000 as u32);
        ok = CreateProcessW(app, line.items.ptr, null, null, if (count > 0) 1 else 0, flags, env, dir, &si, &pi);
    }
    if (ok == 0 and !detached and GetLastError() == 5) {
        // 打包的应用（商店版的 pwsh.exe、python.exe 是它的别名）不许创建时就放进作业，拒绝访问：只有这种先挂起、放进去、再放行
        const plain = try attributes(a, handles[0..count], null, term);
        defer end_attributes(a, plain);
        si.attributes = plain.ptr;
        ok = CreateProcessW(app, line.items.ptr, null, null, if (count > 0) 1 else 0, flags | 0x4, env, dir, &si, &pi); // CREATE_SUSPENDED
        if (ok != 0) {
            _ = AssignProcessToJobObject(job, pi.process); // 放不进去也照跑：结束它时单独结束（os_kill）
            _ = ResumeThread(pi.thread);
        }
    }
    if (ok == 0) {
        const e = GetLastError();
        if (e == 2 or e == 3 or e == 267) return error.not_found; // FILE_NOT_FOUND / PATH_NOT_FOUND / DIRECTORY
        if (e == 5) return error.access_denied;
        if (e == 87 or e == 193) return error.invalid_argument; // INVALID_PARAMETER / BAD_EXE_FORMAT
        if (e == 206) return error.args_too_long; // FILENAME_EXCED_RANGE：整条命令超过 32767 个字
        return error.system_resources;
    }
    if (detached) {
        _ = CloseHandle(pi.thread);
        return Child{ .handle = #int_from_ptr(pi.process.!) as i64, .job = -1 };
    }
    _ = CloseHandle(pi.thread);
    var c = Child{
        .handle = #int_from_ptr(pi.process.!) as i64,
        .job = #int_from_ptr(job.!) as i64,
        .own_group = cmd.own_group
    };
    if (ends[0].parent) |h| c.stdin = File{ .handle = #int_from_ptr(h) as i64 };
    if (ends[1].parent) |h| c.stdout = File{ .handle = #int_from_ptr(h) as i64 };
    if (ends[2].parent) |h| c.stderr = File{ .handle = #int_from_ptr(h) as i64 };
    if (term) |t| {
        t.follow(pi.process);
        c.terminal = t;
    }
    return c;
}

// 给 CreateProcessW 的几样扩展属性：只继承哪几个句柄、进哪个作业、用哪个伪终端。handles、jobs 里存的是地址，要活到进程起好；end_attributes 放掉
fn attributes(a: mem.Allocator, handles: []const ?*anyopaque, jobs: ?*const [1]?*anyopaque, term: ?*Terminal) ![]u8 {
    var size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 3, 0, &size);
    const list = mem.alloc(a, u8, size);
    if (InitializeProcThreadAttributeList(list.ptr, 3, 0, &size) == 0) {
        mem.free(a, list);
        return error.system_resources;
    }
    errdefer end_attributes(a, list);
    if (handles.len != 0) try set_attribute(list, 0x20002, &handles[0], handles.len * #size_of(usize)); // PROC_THREAD_ATTRIBUTE_HANDLE_LIST
    if (jobs) |j| try set_attribute(list, 0x2000d, j, #size_of(usize)); // PROC_THREAD_ATTRIBUTE_JOB_LIST
    if (term) |t| try set_attribute(list, 0x20016, t.console.!, #size_of(usize)); // PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE：值就是句柄自己
    return list;
}

fn set_attribute(list: []u8, which: usize, value: *const anyopaque, size: usize) !void {
    if (UpdateProcThreadAttribute(list.ptr, 0, which, value, size, null, null) == 0) return error.system_resources;
}

fn end_attributes(a: mem.Allocator, list: []u8) void {
    DeleteProcThreadAttributeList(list.ptr);
    mem.free(a, list);
}

// 给 CreateProcessW 的环境：一项一个 "名字=值\0"，末尾再一个 0；要按名字排好、不分大小写（文档要求的）
pub fn os_env_block(a: mem.Allocator, changes: []const EnvVar, out: *RawList(u16)) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const entries = try child_env(arena.allocator(), changes);
    sort.sort_by(arena.allocator(), entries, env_before);
    for x in entries { try append_wide(a, x, out, true); }
    if (entries.len == 0) out.push(a, 0); // 一项也没有：两个 0
    out.push(a, 0);
}

// "名字=值" 的名字
fn env_name(entry: []const u8) []const u8 {
    return entry[0 .. entry.index_of_byte('=') ?? entry.len];
}

fn env_before(x: *const []const u8, y: *const []const u8) bool {
    const p = env_name(x.*);
    const q = env_name(y.*);
    for i in [0..#min(p.len, q.len)) {
        const u = ascii.to_upper(p[i]);
        const v = ascii.to_upper(q[i]);
        if (u != v) return u < v;
    }
    return p.len < q.len;
}

// 空的、INVALID_HANDLE_VALUE 都算没有
fn no_handle(h: ?*anyopaque) bool {
    const p = h ?? return true;
    return #int_from_ptr(p) == ~(0 as usize);
}

// 复制一份子进程能继承的；复制不了是空的
fn inheritable(h: *anyopaque) ?*anyopaque {
    var dup: ?*anyopaque = null;
    const me = GetCurrentProcess();
    return if (DuplicateHandle(me, h, me, &dup, 0, 1, 2) == 0) null else dup; // DUPLICATE_SAME_ACCESS
}

// 是磁盘上的文件，而且打开时写了 FILE_FLAG_OVERLAPPED。kernel32 没有问这个的，ntdll 的按名字取（mingw 默认不链它）
fn overlapped_file(h: *anyopaque) bool {
    if (GetFileType(h) != 1) return false; // FILE_TYPE_DISK
    const ntdll = [_]u16{ 'n', 't', 'd', 'l', 'l', 0 };
    const p = GetProcAddress(
        GetModuleHandleW(ntdll[0..].ptr as [*:0]const u16) ?? return false, "NtQueryInformationFile"
    ) ?? return false;
    const ask = #bit_cast(*fn (*anyopaque, *[2]usize, *u32, u32, u32) i32, p);
    var status: [2]usize = undefined;
    var mode: u32 = 0;
    return ask(h, &status, &mode, 4, 16) == 0 and mode & 0x30 == 0; // FileModeInformation；FILE_SYNCHRONOUS_IO_ALERT / NONALERT
}

// 第 which 个标准流（0 是 stdin）给子进程的那头：跟着父进程的复制一份可继承的，不要的开 NUL，管道建一对
fn std_end(mode: Stdio, which: usize, overlapped: bool) !Ends {
    var sa = SecurityAttributes{ .len = #size_of(SecurityAttributes) as u32, .descriptor = null, .inherit = 1 };
    const input = which == 0;
    switch (mode) {
        .inherit => {
            const mine = GetStdHandle(if (which == 0) 0xFFFFFFF6 else if (which == 1) 0xFFFFFFF5 else 0xFFFFFFF4); // STD_INPUT / OUTPUT / ERROR_HANDLE
            if (no_handle(mine)) return .{ .child = null, .parent = null };
            return .{ .child = inheritable(mine.!), .parent = null }; // 复制不了的当没有
        },
        .file => |f| {
            const h = #ptr_from_int(*anyopaque, f.handle as usize);
            // 事件循环打开的（overlapped）没有自己的位置，孩子照普通的写会失败：换一个普通的，输出接在末尾、输入从头
            // （从循环里起的已经换好了，位置也接得上：evented_os.windows.bsl 的 ev_lend；这是 spawn_detached 的）
            const lent = if (!overlapped_file(h)) null
                else plain_file(f, if (input) 0x80000000 else 0x0004, 0) ?? return error.closed; // GENERIC_READ / FILE_APPEND_DATA
            defer if (lent) |x| { _ = CloseHandle(#ptr_from_int(*anyopaque, x.handle as usize)); };
            const given = if (lent) |x| #ptr_from_int(*anyopaque, x.handle as usize) else h;
            return .{ .child = inheritable(given) ?? return error.closed, .parent = null };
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
    for ch in prefix {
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

// 没另外给 program 时系统从这一行的头一个词找程序，tools/x.exe 这种正斜杠的相对路径它不认（./tools/x.exe、tools\x.exe 都认）：换成反斜杠
fn command_line(a: mem.Allocator, cmd: *const Command, out: *RawList(u16)) !void {
    var line: RawList(u8) = .{};
    defer line.deinit(a);
    const batch = if (cmd.argv.len != 0) is_batch(cmd.program ?? cmd.argv[0]) else false;
    if (batch or cmd.line != null) { // 写全路径：只写 cmd.exe 的话先找当前目录，那里放一个同名的就起了它
        var dir: [260]u16 = undefined;
        out.push(a, '"');
        out.append_slice(a, dir[0..#min(GetSystemDirectoryW(&dir, 260) as usize, dir.len)]);
        for c in "\\cmd.exe\"" { out.push(a, c as u16); }
    }
    if (batch) {
        try append_batch_line(a, cmd.program ?? cmd.argv[0], cmd.argv[1..], &line);
        return append_wide(a, line.items, out, true);
    }
    var first: usize = 0;
    if (cmd.line == null and cmd.program == null and cmd.argv.len != 0) {
        const name = cmd.argv[0].replace(a, "/", "\\");
        defer mem.free(a, name);
        try append_command_line(a, &.{name}, &line);
        first = 1;
        if (cmd.argv.len > 1) line.push(a, ' ');
    }
    // cmd 不照 MSVC 的规矩拆参数：/s 只去掉最外面一对引号，里面的原样是命令（\" 反而会多出反斜杠）；/d 不跑注册表里的 AutoRun
    if (cmd.line) |whole| {
        line.append_slice(a, " /d /s /c \"");
        line.append_slice(a, whole);
        line.push(a, '"');
        return append_wide(a, line.items, out, true);
    }
    try append_command_line(a, cmd.argv[first..], &line);
    try append_wide(a, line.items, out, true);
}

// UTF-8 → UTF-16 接到 out 后面（zero：再接一个 0）
fn append_wide(a: mem.Allocator, s: []const u8, out: *RawList(u16), zero: bool) !void {
    if (s.len > 0) {
        const tmp = mem.alloc(a, u16, s.len + 1);
        defer mem.free(a, tmp);
        out.append_slice(a, win32.wide_z(tmp, s) ?? return error.invalid_argument);
    }
    if (zero) out.push(a, 0);
}

extern fn CreateProcessW(
    app: ?[*]const u16, line: [*]u16, psa: ?*anyopaque, tsa: ?*anyopaque, inherit: i32, flags: u32, env: ?*anyopaque,
    cwd: ?[*]const u16, si: *StartupInfo, pi: *ProcessInfo
) i32;
extern fn InitializeProcThreadAttributeList(list: ?[*]u8, count: u32, flags: u32, size: *usize) i32;
extern fn UpdateProcThreadAttribute(
    list: [*]u8, flags: u32, attr: usize, value: *const anyopaque, size: usize, prev: ?*anyopaque, ret: ?*anyopaque
) i32;
extern fn DeleteProcThreadAttributeList(list: [*]u8) void;
extern fn CreateJobObjectW(sa: ?*anyopaque, name: ?[*]const u16) ?*anyopaque;
extern fn AssignProcessToJobObject(job: ?*anyopaque, process: ?*anyopaque) i32;
extern fn ResumeThread(thread: ?*anyopaque) u32;
extern fn TerminateJobObject(job: ?*anyopaque, code: u32) i32;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;
extern fn GetStdHandle(which: u32) ?*anyopaque;
extern fn GetCurrentProcess() ?*anyopaque;
extern fn TerminateProcess(h: ?*anyopaque, code: u32) i32;
extern fn GetCurrentProcessId() u32;
extern fn DuplicateHandle(
    src_process: ?*anyopaque, src: ?*anyopaque, dst_process: ?*anyopaque, dst: *?*anyopaque, access: u32, inherit: i32,
    options: u32
) i32;
extern fn CreateNamedPipeW(
    name: [*]const u16, open_mode: u32, pipe_mode: u32, instances: u32, out_size: u32, in_size: u32, timeout: u32,
    sa: ?*SecurityAttributes
) ?*anyopaque;
extern fn CreateFileW(
    name: [*]const u16, access: u32, share: u32, sa: ?*SecurityAttributes, disposition: u32, flags: u32,
    template: ?*anyopaque
) ?*anyopaque;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn GetFileType(h: *anyopaque) u32;
extern fn GetLastError() u32;
extern fn SetLastError(code: u32) void;
extern fn SetCurrentDirectoryW(path: [*]const u16) i32;
extern fn GetEnvironmentStringsW() ?[*]u16;
extern fn FreeEnvironmentStringsW(block: [*]u16) i32;
extern fn SetEnvironmentVariableW(name: [*]const u16, value: ?[*]const u16) i32;
extern fn GetEnvironmentVariableW(name: [*]const u16, buf: [*]u16, size: u32) u32;
extern fn GetCommandLineW() [*]const u16;
extern fn GetCurrentDirectoryW(size: u32, buf: ?[*]u16) u32;
extern fn GetSystemDirectoryW(buf: [*]u16, size: u32) u32;
extern fn GetTempPathW(size: u32, buf: [*]u16) u32;
extern fn GetLongPathNameW(short: [*]const u16, long: [*]u16, len: u32) u32;
extern fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, size: u32) u32;

pub fn os_child_id(c: *const Child) u32 {
    return GetProcessId(c.handle as isize);
}

extern fn GetProcessId(h: isize) u32;

// ---------------------------------------------------------------- 伪终端（Command.terminal）

// 控制台是另一个进程（conhost）：它画的从一根管道来，按键从另一根管道去。子进程结束了 conhost 还在、管道不断，读的那头会一直等；
// 所以挂一个等子进程的回调（系统的线程池），它一结束就关掉控制台——剩下没画完的送完，管道断开，读到结尾（和 POSIX 一样）。
pub const Terminal = struct {
    lock: sync.Mutex = .{}, // 换大小和关掉可能同时
    console: ?*anyopaque, // HPCON；关掉了是 null
    waiting: ?*anyopaque = null, // 等子进程的那个回调

    pub fn resize(self: *Terminal, size: TermSize) void {
        self.lock.with_lock(|| => {
            if (self.console) |h| _ = ResizePseudoConsole(h, coord(size));
        });
    }

    // 不在锁里关：Windows 11 24H2 以前它要等剩下的输出被读走才返回
    fn close(self: *Terminal) void {
        var g = self.lock.lock();
        const h = mem.replace(&self.console, null);
        g.deinit();
        if (h) |x| ClosePseudoConsole(x);
    }

    // 子进程一结束就关掉控制台
    fn follow(self: *Terminal, process: ?*anyopaque) void {
        if (RegisterWaitForSingleObject(&self.waiting, process, ended, self, 0xFFFFFFFF, 0x8 | 0x10) == 0) // WT_EXECUTEONLYONCE | WT_EXECUTELONGFUNCTION
            self.waiting = null;
    }

    // 子进程结束以后收掉（没起成的也是）；在关进程的句柄以前叫。输出没读完又没人在读的先关掉 Child.stdout，不然这里可能等着
    pub fn end(self: *Terminal) void {
        if (self.waiting) |w| _ = UnregisterWaitEx(w, #ptr_from_int(*anyopaque, 0xFFFFFFFFFFFFFFFF)); // 回调在跑的等它返回
        self.close();
        mem.destroy(heap.gpa(), self);
    }
};

fn ended(ctx: ?*anyopaque, timed_out: u8) void {
    _ = timed_out;
    const t = ctx.! as *Terminal;
    t.close();
}

// 开一个：input 是 conhost 读按键的那头，output 是它写画面的那头（它自己复制一份，起完子进程就能关）
fn open_terminal(size: TermSize, input: ?*anyopaque, output: ?*anyopaque) !*Terminal {
    var h: ?*anyopaque = null;
    if (CreatePseudoConsole(coord(size), input, output, 0, &h) < 0) return error.system_resources;
    const t = mem.create(heap.gpa(), Terminal);
    t.* = .{ .console = h };
    return t;
}

// COORD 按值传：4 个字节，低的一半是列
fn coord(size: TermSize) u32 {
    return #max(1, size.cols) as u32 | #max(1, size.rows) as u32 << 16;
}

extern fn CreatePseudoConsole(size: u32, input: ?*anyopaque, output: ?*anyopaque, flags: u32, h: *?*anyopaque) i32;
extern fn ResizePseudoConsole(h: ?*anyopaque, size: u32) i32;
extern fn ClosePseudoConsole(h: ?*anyopaque) void;
extern fn RegisterWaitForSingleObject(
    wait: *?*anyopaque, h: ?*anyopaque, callback: *fn (?*anyopaque, u8) void, ctx: ?*anyopaque, ms: u32, flags: u32
) i32;
extern fn UnregisterWaitEx(wait: ?*anyopaque, done: ?*anyopaque) i32;
