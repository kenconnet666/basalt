// 文件系统的系统部分（fs.bsl 用）：Windows（别的系统的在 fs_os.posix.bsl）

import std.core.mem;
import std.core.time;
import std.core.collections;
import std.sys.win32;
import std.sys;
import ..win32.{Place, place_gone, place_moved, place_of};

pub fn os_lock_os(f: File, kind: LockKind, wait: bool) !bool {
    const h = #ptr_from_int(*anyopaque, f.handle as usize);
    const event = take_event() ?? return error.system_resources;
    defer give_event(event);
    var ov = at_offset(0, quiet(event));
    const flags: u32 = (if (kind == .exclusive) 2 else 0) | (if (wait) 0 else 1); // LOCKFILE_EXCLUSIVE_LOCK / LOCKFILE_FAIL_IMMEDIATELY
    if (LockFileEx(h, flags, 0, 0xFFFFFFFF, 0xFFFFFFFF, &ov) != 0) return true;
    var n: u32 = 0;
    if (GetLastError() == 997 and GetOverlappedResult(h, &ov, &n, 1) != 0) return true; // ERROR_IO_PENDING：事件版打开的文件是 overlapped 的，等它做完
    return if (GetLastError() == 33) false else win_error(); // ERROR_LOCK_VIOLATION：别人占着（wait 是 false 时）
}

pub fn os_sync_file(f: File) !void {
    if (FlushFileBuffers(#ptr_from_int(*anyopaque, f.handle as usize)) == 0) return win_write_error();
}

// NTFS 的日志按先后记着改名、新建，要马上在盘上得写着打开那个文件夹冲一次；没有写的权限、别的文件系统不认的就算了（同 RocksDB）
pub fn os_sync_dir(path: []const u8) !void {
    var wide: WidePath = undefined;
    const w = try wide_path(path, &wide);
    const h = CreateFileW(w, 0x40000000, 7, null, 3, 0x02000000, null); // GENERIC_WRITE，OPEN_EXISTING，BACKUP_SEMANTICS
    if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) {
        if (GetLastError() == 5) return;
        return win_error();
    }
    defer _ = CloseHandle(h.!);
    _ = FlushFileBuffers(h.!);
}

pub fn os_file_len(f: File) !u64 {
    var n: i64 = 0;
    if (GetFileSizeEx(#ptr_from_int(*anyopaque, f.handle as usize), &n) == 0) return win_error();
    return n as u64;
}

pub fn os_set_file_len(f: File, n: u64) !void {
    const end = n as i64;
    const h = #ptr_from_int(*anyopaque, f.handle as usize);
    if (SetFileInformationByHandle(h, 6, &end, 8) != 0) return; // FileEndOfFileInfo
    if (GetLastError() != 5) return win_write_error();
    // 追加打开的只有“接在末尾写”的权限，改不了长度（Linux 的 O_APPEND 可以）：另开一个能写的句柄来改
    const w = ReOpenFile(h, 0x40000000, 7, 0) ?? return win_write_error(); // GENERIC_WRITE；读写删都共享，同打开时的
    if (#int_from_ptr(w) == 0xFFFFFFFFFFFFFFFF) return win_write_error();
    defer _ = CloseHandle(w);
    if (SetFileInformationByHandle(w, 6, &end, 8) == 0) return win_write_error();
}

pub fn os_sleep_thread(d: time.Duration) void {
    win32.sleep_ns(d.ns);
}

pub fn os_close_file(f: File) void {
    place_gone(f.handle);
    _ = CancelIoEx(#ptr_from_int(*anyopaque, f.handle as usize), null); // 别的线程正在读它（管道）：不先撤掉，CloseHandle 要等到读完
    _ = CloseHandle(#ptr_from_int(*anyopaque, f.handle as usize));
}

pub fn os_read_sync(f: File, buf: []u8) !usize {
    if (place_of(f.handle)) |x| return in_place(f, &x, #int_from_ptr(buf.ptr), buf.len, false);
    var got: u32 = 0;
    const n = #min(buf.len, 0x40000000) as u32;
    if (ReadFile(#ptr_from_int(*anyopaque, f.handle as usize), buf.ptr, n, &got, null) == 0) {
        const e = GetLastError();
        if (e == 109) return 0; // ERROR_BROKEN_PIPE：管道的另一头关了，算读完
        if (e == 995 or e == 6) return error.closed; // ERROR_OPERATION_ABORTED、ERROR_INVALID_HANDLE：这头关了
        return error.read_failed;
    }
    return got as usize;
}

pub fn os_write_sync(f: File, data: []const u8) !usize {
    if (place_of(f.handle)) |x| return in_place(f, &x, #int_from_ptr(data.ptr), data.len, true);
    var put: u32 = 0;
    const n = #min(data.len, 0x40000000) as u32;
    if (WriteFile(#ptr_from_int(*anyopaque, f.handle as usize), data.ptr, n, &put, null) == 0) return win_write_error();
    return put as usize;
}

// 事件循环打开的（overlapped，没有自己的位置）：从它记着的地方接着
fn in_place(f: File, x: *const Place, addr: usize, len: usize, is_write: bool) !usize {
    const n = try transfer(f, addr, len, if (is_write and x.append) 0xFFFFFFFFFFFFFFFF else x.pos, is_write); // 两半都是 0xFFFFFFFF：接在末尾
    place_moved(f.handle, x.born, n);
    return n;
}

// 同步打开的句柄，按位置读写会把顺序读写的位置挪到读写完的地方（Linux 的 pread / pwrite 不动它）：记下来，做完放回去（同 Go）
fn position(f: File) i64 {
    var at: i64 = 0;
    return if (SetFilePointerEx(#ptr_from_int(*anyopaque, f.handle as usize), 0, &at, 1) == 0) -1 else at;
}

fn put_back(f: File, at: i64) void {
    if (at >= 0) _ = SetFilePointerEx(#ptr_from_int(*anyopaque, f.handle as usize), at, null, 0);
}

pub fn os_read_at_sync(f: File, buf: []u8, offset: u64) !usize {
    if (f.positional or place_of(f.handle) != null) return transfer(f, #int_from_ptr(buf.ptr), buf.len, offset, false);
    const at = position(f);
    defer put_back(f, at);
    var ov = at_offset(offset, null);
    var got: u32 = 0;
    const n = #min(buf.len, 0x40000000) as u32;
    if (ReadFile(#ptr_from_int(*anyopaque, f.handle as usize), buf.ptr, n, &got, &ov) == 0) {
        if (GetLastError() == 38) return 0; // ERROR_HANDLE_EOF
        return error.read_failed;
    }
    return got as usize;
}

pub fn os_write_at_sync(f: File, data: []const u8, offset: u64) !usize {
    if (f.positional or place_of(f.handle) != null) return transfer(f, #int_from_ptr(data.ptr), data.len, offset, true);
    const at = position(f);
    defer put_back(f, at);
    var ov = at_offset(offset, null);
    var put: u32 = 0;
    const n = #min(data.len, 0x40000000) as u32;
    if (WriteFile(#ptr_from_int(*anyopaque, f.handle as usize), data.ptr, n, &put, &ov) == 0) return win_write_error();
    return put as usize;
}

fn at_offset(offset: u64, event: ?*anyopaque) Overlapped {
    return .{
        .internal = 0,
        .internal_high = 0,
        .offset = #trunc(u32, offset),
        .offset_high = #trunc(u32, offset >> 32),
        .event
    };
}

// 只按位置读写的（OpenOptions.positional，句柄是 overlapped 的）：不碰文件位置、不排队。在缓存里的当场就做完；
// 没做完的等各自的事件——等文件句柄的话，别的线程的那次做完了也会醒
fn transfer(f: File, addr: usize, len: usize, offset: u64, is_write: bool) !usize {
    const h = #ptr_from_int(*anyopaque, f.handle as usize);
    const event = take_event() ?? return error.system_resources;
    defer give_event(event);
    var ov = at_offset(offset, quiet(event));
    const n = #min(len, 0x40000000) as u32;
    var done: u32 = 0;
    const ok = if (is_write) WriteFile(h, #ptr_from_int([*]const u8, addr), n, &done, &ov)
        else ReadFile(h, #ptr_from_int([*]u8, addr), n, &done, &ov);
    if (ok != 0) return done as usize;
    if (GetLastError() == 997 and GetOverlappedResult(h, &ov, &done, 1) != 0) return done as usize; // ERROR_IO_PENDING
    const e = GetLastError();
    if (is_write) return win_write_error();
    if (e == 38 or e == 109) return 0; // ERROR_HANDLE_EOF、ERROR_BROKEN_PIPE：读到头了
    return if (e == 995 or e == 6) error.closed else error.read_failed; // ERROR_OPERATION_ABORTED、ERROR_INVALID_HANDLE：这头关了
}

// 句柄接在完成端口上时（事件版打开的文件），做完了只叫醒等这个事件的，不往端口投：ov 在这里的栈上，投过去的是旧栈，
// 循环当成自己的操作去收就崩（等别人放锁的 lock 撞到的，2026-12-30）。照 GetQueuedCompletionStatus 的文档把最低位置 1
fn quiet(event: *anyopaque) *anyopaque {
    return #ptr_from_int(*anyopaque, #int_from_ptr(event) | 1);
}

// 用完的事件留着给下一次：建、关各是一个系统调用。最多留 64 个，多的关掉
var spare_events: [64]?*anyopaque = #splat([64]?*anyopaque, null);

fn take_event() ?*anyopaque {
    const from = GetCurrentThreadId() as usize / 4; // 线程号都是 4 的倍数；各从各的格子找起，少碰到一起
    for i in [0..spare_events.len) {
        const slot = &spare_events[(from + i) % spare_events.len];
        if (#atomic_load(slot, .relaxed) == null) continue;
        if (#atomic_rmw(slot, .xchg, null, .acquire)) |e| return e;
    }
    return CreateEventW(null, 1, 0, null);
}

fn give_event(e: *anyopaque) void {
    const from = GetCurrentThreadId() as usize / 4;
    for i in [0..spare_events.len) {
        const slot = &spare_events[(from + i) % spare_events.len];
        if (#atomic_cmpxchg(slot, null, e, .release, .relaxed) == null) return;
    }
    _ = CloseHandle(e);
}

pub fn os_open_file(path: []const u8, opts: OpenOptions, overlapped: bool) !File {
    var wide: WidePath = undefined;
    const w = try wide_path(path, &wide);
    var access: u32 = 0;
    if (opts.read) access |= 0x80000000; // GENERIC_READ
    if (opts.append) access |= 0x0004 else if (opts.write) access |= 0x40000000; // FILE_APPEND_DATA / GENERIC_WRITE
    var disposition: u32 = 3; // OPEN_EXISTING
    if (opts.create and opts.exclusive) {
        disposition = 1; // CREATE_NEW
    } else if (opts.create and opts.truncate) {
        disposition = 2; // CREATE_ALWAYS
    } else if (opts.create) {
        disposition = 4; // OPEN_ALWAYS
    } else if (opts.truncate) {
        disposition = 5; // TRUNCATE_EXISTING
    }
    var flags: u32 = 0x80 | 0x02000000; // NORMAL | BACKUP_SEMANTICS（目录也能开）
    if (overlapped) flags |= 0x40000000; // FILE_FLAG_OVERLAPPED
    const h = CreateFileW(w, access, 7, null, disposition, flags, null);
    if (h == null) return win_error(); // 共享读写删
    if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error(); // INVALID_HANDLE_VALUE
    return File{ .handle = #int_from_ptr(h) as i64 };
}

pub fn os_stat_path(path: []const u8) !Stat {
    var wide: WidePath = undefined;
    const w = try wide_path(path, &wide);
    var d: FileAttributeData = undefined;
    if (GetFileAttributesExW(w, 0, &d) == 0) return win_error();
    return stat_of(&d);
}

// FileAttributeData、FindData 里都有的那几样
fn stat_of(d: *const $T) Stat {
    const ft = ((d.write_high as u64) << 32) | (d.write_low as u64); // 1601 年起的 100 纳秒
    return .{
        .size = ((d.size_high as u64) << 32) | (d.size_low as u64),
        .is_dir = d.attributes & 0x10 != 0,
        .modified_ns = ((ft as i64) - 116444736000000000) * 100
    };
}

pub fn os_touch_path(path: []const u8, at: ?i64) !void {
    var wide: WidePath = undefined;
    const w = try wide_path(path, &wide);
    // FILE_WRITE_ATTRIBUTES，共享读写删，OPEN_EXISTING，FILE_FLAG_BACKUP_SEMANTICS（目录也行）
    const h = CreateFileW(w, 0x100, 7, null, 3, 0x02000000, null) ?? return win_error();
    defer _ = CloseHandle(h);
    if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
    var when: u64 = 0;
    if (at) |ns| {
        const since = ns as i128 + 11644473600000000000; // 1601 年起；更早的写不下
        if (since < 0) return error.invalid_argument;
        when = (since / 100) as u64;
    } else GetSystemTimeAsFileTime(&when);
    if (SetFileTime(h, null, null, &when) == 0) return win_error();
}

pub fn os_delete_path(path: []const u8) !void {
    var wide: WidePath = undefined;
    const w = try wide_path(path, &wide);
    if (DeleteFileW(w) != 0) return;
    const e = GetLastError();
    if (e != 5) return win_error_code(e);
    if (RemoveDirectoryW(w) != 0) return; // 目录：DeleteFileW 给 ACCESS_DENIED
    const d = GetLastError();
    return win_error_code(if (d == 267) e else d); // 不是目录（真的没权限）报原来的；目录不空报 not_empty
}

pub fn os_rename_path(from: []const u8, to: []const u8) !void {
    var wf: WidePath = undefined;
    var wt: WidePath = undefined;
    const a = try wide_path(from, &wf);
    const b = try wide_path(to, &wt);
    // REPLACE_EXISTING（同 Rust 的 fs::rename、C 版的 os_rename）。不加 WRITE_THROUGH：它等改名落到磁盘才返回，一次几十毫秒
    // （2026-12-14 量的：编译器把每个模块的目标文件换进缓存时一个多 40 ms）；POSIX 的 rename 也不刷盘，要落盘的另外 sync
    if (MoveFileExW(a, b, 1) != 0) return;
    const e = GetLastError();
    if ((e == 5 or e == 32) and replace_open(a, b)) return; // ACCESS_DENIED / SHARING_VIOLATION：多半是有人开着 to
    return win_error_code(e);
}

// to 正被别人开着（开的时候都带着 FILE_SHARE_DELETE）时 MoveFileExW 换不上去，十次有九次报没权限；照 POSIX 的语义再换一次
// （FileRenameInfoEx，Windows 10 1709 起的 NTFS；Rust 的 fs::rename 也是这样）：开着旧的接着读旧的，之后打开的是新的
fn replace_open(from: [*]const u16, to: [*]const u16) bool {
    // DELETE，共享读写删，OPEN_EXISTING，OPEN_REPARSE_POINT（符号链接改它自己的名字）| BACKUP_SEMANTICS（目录也行）
    const h = CreateFileW(from, 0x0001_0000, 7, null, 3, 0x0220_0000, null) ?? return false;
    if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return false;
    defer _ = CloseHandle(h);
    var info: RenameInfo = undefined;
    info.flags = 1 | 2; // REPLACE_IF_EXISTS | POSIX_SEMANTICS；只读的文件照旧换不掉
    info.root = null;
    var n: usize = 0;
    while (to[n] != 0) {
        if (n + 1 == info.name.len) return false;
        info.name[n] = to[n];
        n += 1;
    }
    info.name[n] = 0;
    info.len = (n * 2) as u32;
    return SetFileInformationByHandle(h, 22, &info, #size_of(RenameInfo) as u32) != 0; // FileRenameInfoEx
}

// FILE_RENAME_INFO；名字有多长以 len 为准
const RenameInfo = struct { flags: u32, root: ?*anyopaque, len: u32, name: WidePath };

// 移进回收站：shell32 的 SHFileOperationW（FO_DELETE 加 FOF_ALLOWUNDO）。shell32 用到时才载：链进来的话每个程序启动都要载它。
// 不弹确认、不弹进度、出错不弹框。要完整的路径、不带 \\?\ 前缀，后面两个 0（它收的是一串路径）
pub fn os_trash_path(path: []const u8) !void {
    if (path.len < 3 or path[1] != ':') return error.invalid_path;
    var buf: [4096]u16 = undefined;
    const z = win32.wide_z(buf[0 .. buf.len - 1], path) ?? return error.invalid_path;
    for *ch in z { if (ch.* == '/') ch.* = '\\'; }
    buf[z.len + 1] = 0;
    if (GetFileAttributesW(buf[0..].ptr) == 0xFFFF_FFFF) return win_error();
    var lib = sys.Library.open("shell32.dll") catch return error.unsupported;
    defer lib.deinit();
    const run = lib.symbol(*fn (*ShFileOp) i32, "SHFileOperationW") ?? return error.unsupported;
    var op = ShFileOp{
        .window = null, .func = 3, .from = buf[0..].ptr, .to = null, // FO_DELETE
        .flags = 0x0040 | 0x0010 | 0x0004 | 0x0400, // ALLOWUNDO | NOCONFIRMATION | SILENT | NOERRORUI
        .aborted = 0, .mappings = null, .title = null
    };
    const code = run(&op);
    if (code == 0 and op.aborted == 0) return;
    // 它自己的一套错误码（多数是 DE_ 开头的老编号）：只分出最常见的两种
    if (code == 5 or code == 0x78) return error.access_denied; // ACCESS_DENIED / DE_ACCESSDENIEDSRC
    if (code == 2 or code == 3 or code == 0x7C) return error.not_found; // DE_INVALIDFILES
    return error.unsupported;
}

// SHFILEOPSTRUCTW（64 位上照平常的对齐）
const ShFileOp = struct {
    window: ?*anyopaque, func: u32, from: [*]const u16, to: ?[*]const u16, flags: u16, aborted: i32,
    mappings: ?*anyopaque, title: ?[*]const u16
};

pub fn os_make_dir_path(path: []const u8) !void {
    var wide: WidePath = undefined;
    const w = try wide_path(path, &wide);
    if (CreateDirectoryW(w, null) == 0) return win_error();
}

pub fn os_watch_open_path(path: []const u8) !i64 {
    var wide: WidePath = undefined;
    const w = try wide_path(path, &wide);
    const flags: u32 = 0x02000000 | 0x40000000; // FILE_FLAG_BACKUP_SEMANTICS（打开目录）、FILE_FLAG_OVERLAPPED
    const h = CreateFileW(w, 1, 7, null, 3, flags, null);
    if (h == null) return win_error(); // FILE_LIST_DIRECTORY，共享读写删，OPEN_EXISTING
    if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
    return #int_from_ptr(h) as i64;
}

pub fn os_watch_add_path(fd: i64, path: []const u8) !i32 {
    _ = fd;
    _ = path;
    return error.invalid_path;
}

// 阻塞着等下一批变化
pub fn os_watch_read_sync(h: i64, buf: []u8, recursive: bool, within: ?time.Duration) !usize {
    var ov: Overlapped = #zero(Overlapped);
    ov.event = CreateEventW(null, 1, 0, null) ?? return win_error();
    defer _ = CloseHandle(ov.event);
    try watch_submit(h, buf, recursive, &ov);
    var got: u32 = 0;
    const dir = #ptr_from_int(*anyopaque, h as usize);
    const late = if (within) |d| WaitForSingleObject(ov.event.!, (d.ns / 1_000_000) as u32) != 0 else false; // 0：来了
    if (late) _ = CancelIoEx(dir, &ov);
    if (GetOverlappedResult(dir, &ov, &got, 1) == 0) return if (late) error.timed_out else win_error();
    return got as usize;
}

// 让系统从现在起就记变化：目录打开以后，第一次 ReadDirectoryChangesW 才给它配记录用的缓冲（大小、连不连子目录也跟那一次），之前的变化都丢。
// 这里先读一次、马上撤掉，缓冲就留着了；撤掉以前正好来了变化的，给出它写进 buf 的字节数
pub fn os_watch_begin(h: i64, buf: []u8, recursive: bool) !usize {
    var ov: Overlapped = #zero(Overlapped);
    const event = CreateEventW(null, 1, 0, null) ?? return win_error();
    defer _ = CloseHandle(event);
    ov.event = quiet(event); // 接在完成端口上的句柄（事件版的）这次不往端口上报
    try watch_submit(h, buf, recursive, &ov);
    const dir = #ptr_from_int(*anyopaque, h as usize);
    _ = CancelIoEx(dir, &ov);
    var got: u32 = 0;
    return if (GetOverlappedResult(dir, &ov, &got, 1) != 0) got as usize else 0; // 撤掉了的算失败
}

fn watch_submit(h: i64, buf: []u8, recursive: bool, ov: *Overlapped) !void {
    const ok = ReadDirectoryChangesW(
        #ptr_from_int(*anyopaque, h as usize), buf.ptr, #min(buf.len, 0x10000) as u32, if (recursive) 1 else 0,
        watch_filter, null, ov, null
    );
    if (ok == 0 and GetLastError() != 997) return win_error(); // ERROR_IO_PENDING
}

pub fn os_read_dir_path(a: mem.Allocator, path: []const u8) ![]DirEntry {
    var out = collections.List(DirEntry).init(a);
    errdefer {
        for e in out.items { mem.free(a, e.name); }
        out.deinit();
    }
    var pat: [4096]u8 = undefined; // path\*
    if (path.len + 2 > pat.len) return error.invalid_path;
    mem.copy(pat[0..path.len], path);
    pat[path.len] = '\\';
    pat[path.len + 1] = '*';
    var wide: WidePath = undefined;
    const w = try wide_path(pat[0 .. path.len + 2], &wide);
    var fd: FindData = undefined;
    const h = FindFirstFileW(w, &fd) ?? return win_error();
    if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
    defer _ = FindClose(h);
    while (true) {
        var name: [1040]u8 = undefined;
        const n = WideCharToMultiByte(65001, 0, &fd.name, -1, &name, 1040, null, null);
        if (n > 1) {
            const s = name[0 .. (n - 1) as usize];
            if (s != "." and s != "..") {
                const copy = mem.dupe(a, u8, s);
                out.push(.{ .name = copy, .is_dir = fd.attributes & 0x10 != 0, .stat = stat_of(&fd) });
            }
        }
        if (FindNextFileW(h, &fd) == 0) break;
    }
    return out.to_owned_slice();
}

pub fn os_real_path(a: mem.Allocator, path: []const u8) ![]u8 {
    var wide: WidePath = undefined;
    const w = try wide_path(path, &wide);
    // 只问名字（不要读写的权限），共享读写删，OPEN_EXISTING，FILE_FLAG_BACKUP_SEMANTICS（目录也行）
    const h = CreateFileW(w, 0, 7, null, 3, 0x02000000, null) ?? return win_error();
    if (#int_from_ptr(h) == 0xFFFFFFFFFFFFFFFF) return win_error();
    defer _ = CloseHandle(h);
    var name: WidePath = undefined;
    const n = GetFinalPathNameByHandleW(h, &name, name.len as u32, 0) as usize; // 规整过的名字、带盘符
    if (n == 0) return win_error();
    if (n >= name.len) return error.invalid_path;
    var buf: [3 * 4096]u8 = undefined;
    const m = WideCharToMultiByte(65001, 0, &name, n as i32, &buf, buf.len as i32, null, null);
    if (m <= 0) return error.invalid_path;
    // 给的是 \\?\C:\… 或者 \\?\UNC\机器\共享\…：去掉前缀，分隔符换成 /
    var s = buf[0 .. m as usize];
    if (s.starts_with("\\\\?\\UNC\\")) {
        s = s[6..];
        s[0] = '\\';
    } else if (s.starts_with("\\\\?\\")) {
        s = s[4..];
    }
    for *c in s { if (c.* == '\\') c.* = '/'; }
    return mem.dupe(a, u8, s);
}

pub fn os_unlock_file(f: File) void {
    var ov: Overlapped = #zero(Overlapped);
    _ = UnlockFileEx(#ptr_from_int(*anyopaque, f.handle as usize), 0, 0xFFFFFFFF, 0xFFFFFFFF, &ov);
}

// ---------------------------------------------------------------- 路径和错误

const WidePath = [4096]u16;
// UTF-8 → 以 0 结尾的 UTF-16（Windows）；绝对路径（C:\…）加 \\?\，斜杠换成反斜杠、去掉 . 和 .. 这样的段
// （\\?\ 下 Windows 不再规范化路径：不认 /，. 和 .. 当成名字；同 Rust 的 GetFullPathNameW、Zig 的 wToPrefixedFileW）
fn wide_path(path: []const u8, buf: *WidePath) ![*]const u16 {
    var start: usize = 0;
    const absolute = (path.len >= 3 and path[1] == ':' and (path[2] == '\\' or path[2] == '/'));
    if (absolute) {
        buf[0] = '\\';
        buf[1] = '\\';
        buf[2] = '?';
        buf[3] = '\\';
        start = 4;
    }
    if (path.len == 0) return error.invalid_path;
    const z = win32.wide_z(buf[start..], path) ?? return error.invalid_path;
    var end = start + z.len;
    if (absolute) end = start + drop_dot_segments(buf[start..end]);
    buf[end] = 0;
    return buf[0..].ptr;
}

// p 是 C:… 这样的绝对路径（UTF-16）：分隔符都换成 \、连着的并成一个，去掉 . 段，.. 退掉前一段（退不过盘符），原地改；新长度
fn drop_dot_segments(p: []u16) usize {
    var w: usize = 2; // 盘符 C: 留着
    var i: usize = 2;
    while (i < p.len) {
        while (i < p.len and (p[i] == '\\' or p[i] == '/')) i += 1;
        const s = i;
        while (i < p.len and p[i] != '\\' and p[i] != '/') i += 1;
        const len = i - s;
        if (len == 0 or (len == 1 and p[s] == '.')) continue;
        if (len == 2 and p[s] == '.' and p[s + 1] == '.') {
            while (w > 2 and p[w - 1] != '\\') w -= 1;
            if (w > 2) w -= 1;
            continue;
        }
        p[w] = '\\';
        w += 1;
        for k in [s..i) { // w 不超过 s：往前挪不会盖掉还没读的
            p[w] = p[k];
            w += 1;
        }
    }
    if (w == 2) { // 只剩盘符：C:\
        p[2] = '\\';
        w = 3;
    }
    return w;
}

fn win_error() anyerror {
    return win_error_code(GetLastError());
}

fn win_error_code(e: u32) anyerror {
    if (e == 2 or e == 3) return error.not_found; // FILE_NOT_FOUND / PATH_NOT_FOUND
    if (e == 5 or e == 32) return error.access_denied; // ACCESS_DENIED / SHARING_VIOLATION
    if (e == 80 or e == 183) return error.already_exists; // FILE_EXISTS / ALREADY_EXISTS
    if (e == 112) return error.no_space; // DISK_FULL
    if (e == 123 or e == 161) return error.invalid_path; // INVALID_NAME / BAD_PATHNAME
    if (e == 267) return error.not_dir; // DIRECTORY
    if (e == 145) return error.not_empty; // DIR_NOT_EMPTY
    return error.read_failed;
}

fn win_write_error() anyerror {
    const e = GetLastError();
    if (e == 112) return error.no_space;
    if (e == 109 or e == 232) return error.broken_pipe; // BROKEN_PIPE / NO_DATA：管道的另一头关了
    return error.write_failed;
}

const Overlapped = struct { internal: u64, internal_high: u64, offset: u32, offset_high: u32, event: ?*anyopaque };
const FileAttributeData = struct {
    attributes: u32,
    create_low: u32,
    create_high: u32,
    access_low: u32,
    access_high: u32,
    write_low: u32,
    write_high: u32,
    size_high: u32,
    size_low: u32,
};
const FindData = struct { // WIN32_FIND_DATAW
    attributes: u32,
    create_low: u32,
    create_high: u32,
    access_low: u32,
    access_high: u32,
    write_low: u32,
    write_high: u32,
    size_high: u32,
    size_low: u32,
    reserved0: u32,
    reserved1: u32,
    name: [260]u16,
    alt_name: [14]u16,
};

extern fn LockFileEx(h: ?*anyopaque, flags: u32, reserved: u32, low: u32, high: u32, ov: *Overlapped) i32;
extern fn UnlockFileEx(h: ?*anyopaque, reserved: u32, low: u32, high: u32, ov: *Overlapped) i32;
extern fn CreateEventW(attributes: ?*anyopaque, manual: i32, set: i32, name: ?*anyopaque) ?*anyopaque;
extern fn CancelIoEx(h: ?*anyopaque, ov: ?*Overlapped) i32;
extern fn WaitForSingleObject(h: *anyopaque, ms: u32) u32;
extern fn GetOverlappedResult(h: ?*anyopaque, ov: *Overlapped, n: *u32, wait: i32) i32;
extern fn CreateFileW(
    name: [*]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque
) ?*anyopaque;
extern fn CloseHandle(h: ?*anyopaque) i32;
extern fn GetFinalPathNameByHandleW(h: ?*anyopaque, out: [*]u16, n: u32, flags: u32) u32;
extern fn GetSystemTimeAsFileTime(out: *u64) void;
extern fn SetFileTime(h: ?*anyopaque, created: ?*const u64, accessed: ?*const u64, written: ?*const u64) i32;
extern fn ReadFile(h: ?*anyopaque, buf: [*]u8, n: u32, got: *u32, ov: ?*Overlapped) i32;
extern fn WriteFile(h: ?*anyopaque, data: [*]const u8, n: u32, put: *u32, ov: ?*Overlapped) i32;
extern fn SetFilePointerEx(h: ?*anyopaque, off: i64, out: ?*i64, from: u32) i32;
extern fn FlushFileBuffers(h: ?*anyopaque) i32;
extern fn ReOpenFile(h: *anyopaque, access: u32, share: u32, flags: u32) ?*anyopaque;
extern fn GetFileSizeEx(h: ?*anyopaque, size: *i64) i32;
extern fn SetFileInformationByHandle(h: ?*anyopaque, class: i32, info: *const anyopaque, size: u32) i32;
extern fn GetLastError() u32;
extern fn GetCurrentThreadId() u32;
extern fn GetFileAttributesW(path: [*]const u16) u32;
extern fn GetFileAttributesExW(name: [*]const u16, level: i32, out: *FileAttributeData) i32;
extern fn DeleteFileW(name: [*]const u16) i32;
extern fn RemoveDirectoryW(name: [*]const u16) i32;
extern fn MoveFileExW(from: [*]const u16, to: [*]const u16, flags: u32) i32;
extern fn CreateDirectoryW(name: [*]const u16, sa: ?*anyopaque) i32;
extern fn FindFirstFileW(pattern: [*]const u16, out: *FindData) ?*anyopaque;
extern fn FindNextFileW(h: ?*anyopaque, out: *FindData) i32;
extern fn FindClose(h: ?*anyopaque) i32;
extern fn WideCharToMultiByte(
    cp: u32, flags: u32, src: [*]const u16, n: i32, dst: [*]u8, cap: i32, def: ?*anyopaque, used: ?*i32
) i32;
extern fn ReadDirectoryChangesW(
    h: ?*anyopaque, buf: [*]u8, len: u32, subtree: i32, filter: u32, got: ?*u32, ov: *Overlapped, routine: ?*anyopaque
) i32;

// 只读地映射前 n 个字节；视图自己拿着文件，映射的句柄、文件都能马上关
pub fn os_map_file(f: File, n: usize) ![*]const u8 {
    const h = CreateFileMappingW(
        #ptr_from_int(*anyopaque, f.handle as usize), null, 2, 0, 0, null
    ) ?? return win_error(); // PAGE_READONLY
    defer _ = CloseHandle(h);
    return (MapViewOfFile(h, 4, 0, 0, n) ?? return win_error()) as [*]const u8; // FILE_MAP_READ
}

pub fn os_unmap_file(bytes: []const u8) void {
    _ = UnmapViewOfFile(bytes.ptr as *const anyopaque);
}

extern fn CreateFileMappingW(
    h: ?*anyopaque, sa: ?*anyopaque, protect: u32, high: u32, low: u32, name: ?[*]const u16
) ?*anyopaque;
extern fn MapViewOfFile(h: ?*anyopaque, access: u32, high: u32, low: u32, n: usize) ?*anyopaque;
extern fn UnmapViewOfFile(p: *const anyopaque) i32;
