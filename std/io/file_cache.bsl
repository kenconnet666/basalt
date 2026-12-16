//*
文件系统的缓存（常驻的服务反复读同一批文件、问同一批路径：读文件、stat、列目录的结果都记下来）。
Windows 上 stat 一个文件要 0.3～0.4 ms、开一个读一个 0.6～0.7 ms（杀毒软件的文件过滤；正常是十几微秒，2026-12-13 量的），
常驻的编译器没改的小程序每次光这些就要二三十毫秒。

    var files = io.FileCache.init(a);
    files.watch(fs, "src");                        // src 下面（连子目录）没有变化通知就不再碰文件系统
    const text = try files.read(fs, "src/main.bsl");  // 归缓存：别放、别改
    ...
    files.sweep();                                 // 没人再用换下来的旧内容时（比如一次请求做完）

- 读文件按大小和修改时间认：stat 一下，没变就给上次读的，变了重读；stat、列目录也记下来（不存在也记）。
- watch(dir) 以后，dir 下面的条目在没有变化通知时直接给，一次文件系统都不碰：每个监视的目录一个线程等变化（io.Watcher），
  下面有任何变化（含系统的缓冲满了）就把这个目录的代数加一，代数对不上的条目下次重新 stat。粒度是整个目录（自己定的）：
  改了文件以后的第一次照旧 stat 一遍，之后没改的都不碰。通知是异步来的：存盘以后马上读可能还是旧的——常驻的编译器
  收到请求以前隔着起客户端的进程（几十毫秒），够了；要严格的话照 watchman 往目录里写个 cookie 文件、等它的通知（没做）。
  没监视的目录照旧每次 stat；监视不了的系统（macOS 还没做文件监视）也是。
- 给出去的内容、目录的条目归缓存：变了以后换下来的旧的留到 sweep 才放（调用方保证那时没人再用）。
- 不加锁：查询只给一个线程用（监视的线程只动代数）；监视的线程跟着进程（deinit 不停它们，常驻的服务一直用到退出）
*//

import .path.{case_insensitive};
import std.core.mem;
import std.heap;
import std.core.fmt;
import std.core.time;
import std.thread;
import std.core.collections.{List, HashMap};

pub const FileCache = struct {
    a: mem.Allocator,
    texts: HashMap([]const u8, Text) = .{},
    probes: HashMap([]const u8, Probe) = .{},
    listings: HashMap([]const u8, Listing) = .{},
    roots: List(*Root) = .{},
    retired: List([]u8) = .{},
    retired_dirs: List([]DirEntry) = .{},

    // 一个监视的目录：dir 是比较用的写法（/ 分隔，Windows 上小写）；gen 每来一个变化加一；监视的线程停了 alive 是 false
    const Root = struct { dir: []u8, gen: u64 = 0, alive: bool = true };
    // 记下时它在哪个监视的目录下、那时的代数（不在监视的目录下是 null：每次都重新问）
    const Seen = struct { root: ?*Root, gen: u64 };
    const Text = struct { size: u64, modified_ns: i64, text: []u8, seen: Seen };
    const Probe = struct { st: ?Stat, seen: Seen }; // st 是 null：不存在
    const Listing = struct { entries: []DirEntry, seen: Seen };

    pub fn init(a: mem.Allocator) FileCache {
        return .{ .a };
    }

    pub fn deinit(self: *FileCache) void {
        var t = self.texts.iter();
        while (t.next()) |e| {
            mem.free(self.a, e.key);
            mem.free(self.a, e.value.text);
        }
        self.texts.deinit(self.a);
        var p = self.probes.iter();
        while (p.next()) |e| mem.free(self.a, e.key);
        self.probes.deinit(self.a);
        var l = self.listings.iter();
        while (l.next()) |e| {
            mem.free(self.a, e.key);
            free_dir(self.a, e.value.entries);
        }
        self.listings.deinit(self.a);
        self.sweep();
        self.retired.deinit(self.a);
        self.retired_dirs.deinit(self.a);
        self.roots.deinit(self.a); // 监视的线程还拿着 Root：不放（跟着进程）
    }

    // 监视 dir（连子目录）：之后它下面的条目没有变化通知就不再碰文件系统。已经在监视的目录下面、监视不了的就算了。
    // 确认监视真的生效了才用（同 watchman 的 cookie）：在目录里建一个临时文件再删掉，等监视的线程报上来（最多 1 秒）——
    // Windows 的 ReadDirectoryChangesW 只报第一次调它以后的变化（线程还没调到时改的会丢）、网络盘上可能根本不报；
    // 等不到（只读的目录、不报变化的）就当没监视（照常 stat）
    pub fn watch(self: *FileCache, io: Io, dir: []const u8) void {
        if (self.root_of(dir) != null) return;
        const w = mem.create(self.a, Watcher) catch return;
        w.* = Watcher.init(io, self.a, dir, .{ .recursive = true }) catch {
            mem.destroy(self.a, w);
            return;
        };
        const r = mem.create(self.a, Root) catch return;
        r.* = .{ .dir = comparable(self.a, dir) catch return };
        var t = thread.spawn(self.a, .{ .name = "file watch" }, watch_loop, .{ r, w }) catch {
            r.alive = false;
            return;
        };
        t.detach();
        var name: [64]u8 = undefined;
        const cookie_name = fmt.buf_print(&name, $".basalt-watch-{time.Instant.now().ns}") catch return;
        const cookie = fmt.alloc_print(self.a, $"{dir}/{cookie_name}") catch return;
        finish: {
            var waited: u32 = 0;
            while (#atomic_load(&r.gen, .acquire) == 0) : (waited += 10) {
                if (waited >= 1000) {
                    #atomic_store(&r.alive, false, .release); // 等不到：不用它（线程留着空转）
                    break :finish;
                }
                write_file(io, cookie, "") catch {
                    #atomic_store(&r.alive, false, .release); // 写不了（只读）：确认不了
                    break :finish;
                };
                io.delete(cookie) catch {};
                thread.sleep(time.Duration.from_ms(10));
            }
            self.roots.push(self.a, r) catch break :finish;
        }
        mem.free(self.a, cookie);
    }

    // 整个文件（归缓存：别放、别改）
    pub fn read(self: *FileCache, io: Io, path: []const u8) FsError![]const u8 {
        const old = self.texts.get_ptr(path);
        if (old) |e| {
            if (fresh(e.seen)) return e.text;
        }
        const seen = self.now(path); // 先记代数再 stat：中途来了变化，下次就重新看
        const st = io.stat(path) catch |err| return err;
        if (old) |e| {
            if (e.size == st.size and e.modified_ns == st.modified_ns) {
                e.seen = seen;
                return e.text;
            }
        }
        const text = read_file(io, self.a, path) catch |err| return err;
        if (old) |e| {
            self.retired.push(self.a, e.text) catch return error.out_of_memory;
            e.* = .{ .size = st.size, .modified_ns = st.modified_ns, .text, .seen };
        } else {
            const key = mem.dupe(self.a, u8, path) catch return error.out_of_memory;
            self.texts.put(self.a, key, .{ .size = st.size, .modified_ns = st.modified_ns, .text, .seen }) catch return error.out_of_memory;
        }
        return text;
    }

    // stat（不存在是 not_found，也记下来）
    pub fn stat(self: *FileCache, io: Io, path: []const u8) FsError!Stat {
        if (self.probes.get(path)) |p| {
            if (fresh(p.seen)) return p.st orelse return error.not_found;
        }
        const seen = self.now(path);
        var got: ?Stat = null;
        var failure: ?FsError = null;
        if (io.stat(path)) |st| got = st else |e| failure = e;
        if (failure) |e| {
            if (e != error.not_found) return e; // 别的错不记：下次再问
        }
        if (seen.root != null) {
            if (self.probes.get_ptr(path)) |p| {
                p.* = .{ .st = got, .seen };
            } else {
                const key = mem.dupe(self.a, u8, path) catch return error.out_of_memory;
                self.probes.put(self.a, key, .{ .st = got, .seen }) catch return error.out_of_memory;
            }
        }
        return got orelse return error.not_found;
    }

    pub fn is_file(self: *FileCache, io: Io, path: []const u8) bool {
        const st = self.stat(io, path) catch return false;
        return !st.is_dir;
    }

    pub fn is_dir(self: *FileCache, io: Io, path: []const u8) bool {
        const st = self.stat(io, path) catch return false;
        return st.is_dir;
    }

    // 目录里的条目（归缓存：别放、别改）
    pub fn read_dir(self: *FileCache, io: Io, dir: []const u8) FsError![]const DirEntry {
        const old = self.listings.get_ptr(dir);
        if (old) |l| {
            if (fresh(l.seen)) return l.entries;
        }
        const seen = self.now(dir);
        const entries = io.read_dir(self.a, dir) catch |err| return err;
        if (old) |l| {
            self.retired_dirs.push(self.a, l.entries) catch return error.out_of_memory;
            l.* = .{ .entries, .seen };
        } else {
            const key = mem.dupe(self.a, u8, dir) catch return error.out_of_memory;
            self.listings.put(self.a, key, .{ .entries, .seen }) catch return error.out_of_memory;
        }
        return entries;
    }

    // 放掉文件变了以后换下来的旧内容、旧的目录条目
    pub fn sweep(self: *FileCache) void {
        for (self.retired.items) |t| mem.free(self.a, t);
        self.retired.clear();
        for (self.retired_dirs.items) |d| free_dir(self.a, d);
        self.retired_dirs.clear();
    }

    fn now(self: *FileCache, path: []const u8) Seen {
        const r = self.root_of(path) orelse return .{ .root = null, .gen = 0 };
        return .{ .root = r, .gen = #atomic_load(&r.gen, .acquire) };
    }

    // path 在哪个监视的目录下（按比较用的写法比前缀，到分隔符为止）
    fn root_of(self: *FileCache, path: []const u8) ?*Root {
        for (self.roots.items) |r| {
            if (#atomic_load(&r.alive, .acquire) and under(path, r.dir)) return r;
        }
        return null;
    }
};

// 记下以后监视的目录里没来过变化
fn fresh(s: FileCache.Seen) bool {
    const r = s.root orelse return false;
    return #atomic_load(&r.alive, .acquire) and #atomic_load(&r.gen, .acquire) == s.gen;
}

// 每来一个变化（含 overflow）代数加一；监视不了了就当这个目录不再监视（之后照常 stat）
fn watch_loop(r: *FileCache.Root, w: *Watcher) void {
    const fs = blocking();
    while (true) {
        _ = w.next(fs) catch {
            #atomic_store(&r.alive, false, .release);
            return;
        };
        _ = #atomic_rmw(&r.gen, .add, 1, .seq_cst);
    }
}

// 比较用的写法：/ 分隔，Windows 上小写（路径不分大小写），去掉结尾的 /
fn comparable(a: mem.Allocator, p: []const u8) mem.Error![]u8 {
    const out = mem.dupe(a, u8, p) catch |err| return err;
    for (out) |*c| {
        if (c.* == '\\') c.* = '/';
        if (case_insensitive and c.* >= 'A' and c.* <= 'Z') c.* += 'a' - 'A';
    }
    var n = out.len;
    while (n > 1 and out[n - 1] == '/') n -= 1;
    return out[0..n];
}

// path 是不是 dir（比较用的写法）本身或者它下面的
fn under(path: []const u8, dir: []const u8) bool {
    if (path.len < dir.len) return false;
    for (dir, 0..) |d, i| {
        var c = path[i];
        if (c == '\\') c = '/';
        if (case_insensitive and c >= 'A' and c <= 'Z') c += 'a' - 'A';
        if (c != d) return false;
    }
    return path.len == dir.len or path[dir.len] == '/' or path[dir.len] == '\\';
}

test "文件缓存：没变给同一份；改了重读（监视着的目录等通知，没监视的 stat 看到）；不存在也记下，建出来以后看得到" {
    const a = heap.gpa(); // 监视的线程跟着进程、拿着它的 Root：不用查泄漏的测试分配器
    const fs = blocking();
    const tmp = temp_dir(a) catch |err| return err;
    const dir = fmt.alloc_print(a, $"{tmp}/basalt-file-cache-test") catch |err| { mem.free(a, tmp); return err; };
    blocking().make_path(dir) catch {};
    const f = fmt.alloc_print(a, $"{dir}/a.txt") catch |err| { mem.free(a, dir); mem.free(a, tmp); return err; };
    const g = fmt.alloc_print(a, $"{dir}/b.txt") catch |err| { mem.free(a, f); mem.free(a, dir); mem.free(a, tmp); return err; };
    write_file(fs, f, "one") catch |err| { mem.free(a, g); mem.free(a, f); mem.free(a, dir); mem.free(a, tmp); return err; };
    blocking().delete(g) catch {};
    var c = FileCache.init(a);
    const failed_with: ?anyerror = finish: {
        c.watch(fs, dir);
        const t1 = c.read(fs, f) catch |err| break :finish err;
        #expect(t1 == "one") catch |err| break :finish err;
        #expect((c.read(fs, f) catch |err| break :finish err).ptr == t1.ptr) catch |err| break :finish err; // 没变：同一块
        write_file(fs, f, "three") catch |err| break :finish err;
        var got = c.read(fs, f) catch |err| break :finish err;
        var waited: u32 = 0;
        while (got != "three" and waited < 3000) : (waited += 10) { // 变化通知是异步来的
            thread.sleep(time.Duration.from_ms(10));
            got = c.read(fs, f) catch |err| break :finish err;
        }
        #expect(got == "three") catch |err| break :finish err;
        #expect(!c.is_file(fs, g)) catch |err| break :finish err;
        write_file(fs, g, "x") catch |err| break :finish err;
        var seen = c.is_file(fs, g);
        waited = 0;
        while (!seen and waited < 3000) : (waited += 10) {
            thread.sleep(time.Duration.from_ms(10));
            seen = c.is_file(fs, g);
        }
        #expect(seen) catch |err| break :finish err;
        c.sweep();
        break :finish null;
    };
    c.deinit();
    mem.free(a, g);
    mem.free(a, f);
    mem.free(a, dir);
    mem.free(a, tmp);
    if (failed_with) |failure_value| return failure_value;
}
