//*
热重载（basalt run --hot，syntax.md 第 20 节）：程序里一个线程等编译器送来的补丁（自己定的：不从外面注入——Windows 的远程线程、
Linux 的 ptrace 都不要，两个平台一样）。只有 builtin.hot 的构建读进这个文件（load.Program.hot），std.sys.startup 在进程开头调 bs_hot_start。
环境变量 BASALT_HOT 是放补丁的文件夹；编译器链好 patch-N.dll / .so 以后写 patch-N.txt（先写临时文件再改名，看得见就是写完了）：
  dll <补丁的路径>
  fn <名字>        换成补丁里的这个函数：exe 里的入口、以前各补丁里它的入口都改成跳到新的
  revert <名字>    改回 exe 里原来的那版（以前补过、这次又和原来一样了）
  reload <名字>    装完调它（on_reload；在这个线程上调，和别的线程一样要自己同步）
做完写 patch-N.done：ok，或者 error: 原因（编译器打出来）。
改入口同 Windows 的热补丁：开发档的函数入口前留 16 字节、入口留 2 字节的空指令（patchable-function-prefix / entry，codegen 的 hot）；
前面 16 字节写 jmp [rip+2] 和 8 字节的目标地址（地址 8 字节对齐，再换目标是一次原子写），入口的 2 字节原子地换成跳到前面的短跳转。
别的线程照跑：正在跑旧函数的跑完旧的，下次调进来就是新的；改回原来的把入口的 2 字节换回空指令。旧补丁不卸载（存着的函数指针照样能用）。
*//
import builtin;
import std.core.mem;
import std.core.c;
import std.core.fmt;
import std.core.time;
import std.core.collections.{List};
import std.io;
import std.io.process;
import std.thread;
import std.sys.{Library};
import .runtime.streams;
import .safe_point;

const nop: u16 = 0x9066; // 66 90：两字节的空指令（小端读成 0x9066）
const jmp_back: u16 = 0xeeeb; // EB EE：跳到前面 16 字节
const jmp_far = [8]u8{ 0xff, 0x25, 0x02, 0x00, 0x00, 0x00, 0xcc, 0xcc }; // jmp [rip+2]：读前面第 8 字节起的地址

export fn bs_hot_start() void {
    streams.unbuffer_stdout(); // 一边跑一边看：输出重定向到文件时也马上写出去
    const a = mem.c_allocator();
    const dir = (process.env_var(a, "BASALT_HOT") catch null) ?? return;
    var t = thread.spawn(a, .{ .name = "basalt-hot" }, serve, .{dir}) catch return;
    t.detach();
}

// 一个函数名的一个入口：exe 里原来的那版（base），或者某个补丁里的
const Entry = struct { name: []const u8, addr: [*]u8, base: bool };
const Fresh = struct { name: []const u8, addr: [*]u8 }; // 补丁里的新入口

const Patcher = struct {
    a: mem.Allocator,
    program: Library,
    entries: List(Entry),

    // 这个名字在 exe 里原来的那版（第一次碰到时记下；新加的函数 exe 里没有，是 null）
    fn base(self: *Patcher, name: []const u8) ?[*]u8 {
        for e in self.entries.items {
            if (e.base and e.name == name) return e.addr;
        }
        const b = symbol(&self.program, self.a, name) ?? return null;
        self.entries.push(.{ .name = mem.dupe(self.a, u8, name), .addr = b, .base = true });
        return b;
    }

    // 照一个请求打补丁，回复写进 done。先装补丁、找好每个新入口、查每个要改的旧入口都留了补丁位：有一处不行就整个不动、回错误；
    // 都行就先回 ok 再改入口、调 on_reload（程序可能一跑到新代码就结束了，回复要在那之前写好）
    fn apply(self: *Patcher, request: []const u8, done: []const u8) void {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const al = arena.allocator();
        var lib: ?Library = null;
        var fns = List(Fresh).init(al);
        defer fns.deinit();
        var reverts = List([]const u8).init(al);
        defer reverts.deinit();
        var reload: ?*fn () void = null;
        var err: ?[]const u8 = null;
        for raw in request.split("\n") {
            if (err != null) break;
            const line = raw.trim_end();
            if (line.starts_with("dll ")) {
                lib = Library.open(line[4..]) catch {
                    var buf: [256]u8 = undefined;
                    err = fmt.alloc_print(al, $"can't load {line[4..]}: {Library.open_error(&buf)}");
                    continue;
                };
            } else if (line.starts_with("fn ")) {
                const name = line[3..];
                const f = (if (lib) |*l| symbol(l, al, exported(al, name)) else null) ?? {
                    err = fmt.alloc_print(al, $"the patch has no function '{name}'");
                    continue;
                };
                _ = self.base(name);
                for e in self.entries.items {
                    if (e.name == name and !patchable(e.addr))
                        err = fmt.alloc_print(
                            al, $"'{name}' has no room for a patch at its entry (built without --hot?)"
                        );
                }
                fns.push(.{ .name, .addr = f });
            } else if (line.starts_with("revert ")) {
                reverts.push(line[7..]);
            } else if (line.starts_with("reload ")) {
                const name = line[7..];
                const f = (if (lib) |*l| symbol(l, al, exported(al, name))
                    else null) ?? symbol(&self.program, al, name);
                if (f) |p| reload = p as *fn () void;
            }
        }
        const reply = if (err) |e| fmt.alloc_print(al, $"error: {e}\n") else "ok\n";
        io.write_atomic(io.blocking(), al, done, reply) catch {};
        if (err != null) return;
        safe_point.hand_over(|| => {
            for f in fns.items {
                const count = self.entries.items.len; // 这次加的新入口不用改
                for e in self.entries.items[0..count] {
                    if (e.name == f.name) _ = jump(e.addr, f.addr);
                }
                self.entries.push(.{ .name = mem.dupe(self.a, u8, f.name), .addr = f.addr, .base = false });
            }
            for name in reverts.items {
                const b = self.base(name) ?? continue;
                for e in self.entries.items {
                    if (!e.base and e.name == name) _ = jump(e.addr, b);
                }
                unjump(b);
            }
            if (reload) |f| f();
        });
    }
};

// 补丁里导出的名字：带逗号的换过（native/hot.cpp 的 export_function）
fn exported(a: mem.Allocator, name: []const u8) []const u8 {
    return if (builtin.os == .windows and name.contains(",")) name.replace(a, ",", "`") else name;
}

fn symbol(lib: *const Library, a: mem.Allocator, name: []const u8) ?[*]u8 {
    const z = c.dupe_z(a, name);
    const p = lib.symbol(*u8, z) ?? return null;
    return p as [*]u8;
}

fn serve(dir: []const u8) void {
    const a = mem.c_allocator();
    var p = Patcher{ .a, .program = Library.program() catch return, .entries = List(Entry).init(a) };
    var watcher: ?io.Watcher = io.Watcher.init(io.blocking(), a, dir, .{}) catch null;
    var n: u32 = 1;
    while (true) : (n += 1) {
        const path = fmt.alloc_print(a, $"{dir}/patch-{n}.txt");
        const done = fmt.alloc_print(a, $"{dir}/patch-{n}.done");
        defer mem.free(a, path);
        defer mem.free(a, done);
        const request = wait_for(a, path, &watcher);
        defer mem.free(a, request);
        p.apply(request, done);
    }
}

// 等到请求的文件出现（编译器写完才改成这个名字），整个读进来：监视着放补丁的文件夹；系统没有监视的（macOS）每 50 ms 看一次
fn wait_for(a: mem.Allocator, path: []const u8, watcher: *?io.Watcher) []u8 {
    while (true) {
        if (io.read_file(io.blocking(), a, path)) |bytes| return bytes else |_| {}
        if (watcher.*) |*w| {
            if (w.next(io.blocking())) |_| continue else |_| {}
            w.deinit(io.blocking());
            watcher.* = null;
        }
        thread.sleep(time.Duration.from_ms(50));
    }
}

// 入口留了补丁位（空指令，或者以前改过的跳转）
fn patchable(entry: [*]u8) bool {
    const cur = #atomic_load(entry as *u16, .acquire);
    return cur == nop or cur == jmp_back;
}

// 入口改成跳到 to；入口不是留的空指令（也不是以前改过的跳转）时不动、返回 false
fn jump(entry: [*]u8, to: [*]u8) bool {
    const pre = entry - 16;
    if (!protect(pre, 18, true)) return false;
    defer {
        _ = protect(pre, 18, false);
        flush(pre, 18);
    }
    const cur = #atomic_load(entry as *u16, .acquire);
    if (cur != nop and cur != jmp_back) return false;
    if (cur == nop) mem.copy(pre[0..8], &jmp_far);
    #atomic_store((pre + 8) as *u64, #int_from_ptr(to) as u64, .seq_cst);
    if (cur == nop) #atomic_store(entry as *u16, jmp_back, .seq_cst);
    return true;
}

// 入口换回空指令（跑回原来的代码）
fn unjump(entry: [*]u8) void {
    if (!protect(entry, 2, true)) return;
    if (#atomic_load(entry as *u16, .acquire) == jmp_back) #atomic_store(entry as *u16, nop, .seq_cst);
    _ = protect(entry, 2, false);
    flush(entry, 2);
}

// [p, p + n) 能写（on）/ 改回只读可执行
fn protect(p: [*]u8, n: usize, on: bool) bool {
    if (builtin.os == .windows) {
        var old: u32 = 0;
        return VirtualProtect(p, n, if (on) 0x40 else 0x20, &old) != 0; // PAGE_EXECUTE_READWRITE / PAGE_EXECUTE_READ
    } else {
        const page = sysconf(if (builtin.os == .macos) 29 else 30) as usize; // _SC_PAGESIZE
        const lo = #int_from_ptr(p) & ~(page - 1);
        const hi = (#int_from_ptr(p) + n + page - 1) & ~(page - 1);
        return mprotect(#ptr_from_int(*anyopaque, lo), hi - lo, if (on) 7 else 5) == 0; // PROT_READ | PROT_WRITE | PROT_EXEC / PROT_READ | PROT_EXEC
    }
}

// x86_64 的指令缓存同数据一致，只有 Windows 要说一声（文档要求改了代码就调）
fn flush(p: [*]u8, n: usize) void {
    if (builtin.os == .windows) _ = FlushInstructionCache(GetCurrentProcess(), p, n);
}

extern fn VirtualProtect(p: [*]u8, n: usize, protect: u32, old: *u32) i32;
extern fn FlushInstructionCache(process: *anyopaque, p: [*]u8, n: usize) i32;
extern fn GetCurrentProcess() *anyopaque;
extern fn mprotect(p: *anyopaque, n: usize, prot: i32) i32;
extern fn sysconf(name: i32) isize;
