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
- watch(dir) 以后，dir 下面的条目在它自己没有变化通知时直接给，一次文件系统都不碰：每个监视的目录一个线程等变化（io.Watcher），
  记下变了哪些路径、是第几个变化；条目看过以后它（或者它上面的文件夹被建、删、改名）变过才重新 stat。系统的缓冲满了、
  记的太多了就整个目录重来。2026-12-28 以前目录下有任何变化就全部重来——构建自己往 basalt-out/ 里写也算，下一次几百个文件又问一遍。
  通知是异步来的：存盘以后马上读可能还是旧的——常驻的编译器收到请求以前隔着起客户端的进程（几十毫秒），够了；
  要严格的话照 watchman 往目录里写个 cookie 文件、等它的通知（没做）。
  没监视的目录照旧每次 stat；监视不了的（只读的目录、不报变化的网络盘）也是。
- 给出去的内容、目录的条目归缓存：变了以后换下来的旧的留到 sweep 才放（调用方保证那时没人再用）。
- 几个线程可以一起用（问文件系统的时候不占着锁）；监视的线程跟着进程（deinit 不停它们，常驻的服务一直用到退出）
*//

import ..path.{case_insensitive};
import std.core.mem;
import std.heap;
import std.core.fmt;
import std.core.time;
import std.core.testing;
import std.thread;
import std.thread.sync;
import std.core.collections.{RawList, HashMap};
import ..process.{temp_dir};

pub const FileCache = struct {
    a: mem.Allocator,
    lock: sync.Mutex = .{}, // 管下面这些；读文件、stat 的时候不占着
    texts: HashMap([]const u8, Text) = .{},
    probes: HashMap([]const u8, Probe) = .{},
    listings: HashMap([]const u8, Listing) = .{},
    roots: RawList(*Root) = .{},
    retired: RawList([]u8) = .{},
    retired_dirs: RawList([]DirEntry) = .{},

    // 记下时它在哪个监视的目录下、那时到了第几个变化（不在监视的目录下是 null：每次都重新问）
    const Seen = struct { root: ?*Root, gen: u64 };
    const Text = struct { size: u64, modified_ns: i64, text: []u8, seen: Seen };
    const Probe = struct { st: ?Stat, seen: Seen }; // st 是 null：不存在
    const Listing = struct { entries: []DirEntry, seen: Seen };

    pub fn init(a: mem.Allocator) FileCache {
        return .{ .a };
    }

    @arena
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
        const name = comparable(self.a, dir);
        if (self.covered(dir, name)) {
            mem.free(self.a, name);
            return;
        }
        const w = mem.create(self.a, Watcher);
        w.* = Watcher.init(io, self.a, dir, .{ .recursive = true }) catch {
            mem.destroy(self.a, w);
            mem.free(self.a, name);
            return;
        };
        const r = mem.create(self.a, Root);
        r.* = .{ .dir = name };
        if (thread.spawn(self.a, .{ .name = "file watch" }, watch_loop, .{ self.a, r, w })) |t| {
            var running = t;
            running.detach();
            if (!works(self.a, io, dir, r)) #atomic_store(&r.alive, false, .release); // 线程留着空转
        } else |_| r.alive = false;
        // 不行的也记着：下次不再试（以前每次构建都给只读的包再起一个线程）
        var g = self.lock.lock();
        defer g.deinit();
        self.roots.push(self.a, r);
    }

    // 已经在监视的目录下面，或者试过、监视不了
    fn covered(self: *FileCache, dir: []const u8, name: []const u8) bool {
        var g = self.lock.lock();
        defer g.deinit();
        if (self.root_of(dir) != null) return true;
        for r in self.roots.items { if (r.dir == name) return true; }
        return false;
    }

    // 整个文件（归缓存：别放、别改）
    pub fn read(self: *FileCache, io: Io, path: []const u8) ![]const u8 {
        if (self.fresh_text(path)) |t| return t;
        const seen = self.now(path); // 先记到了第几个变化再 stat：中途来了变化，下次就重新看
        const st = try io.stat(path);
        if (self.same_text(path, st, seen)) |t| return t;
        const text = try read_file(io, self.a, path);
        self.keep_text(path, .{ .size = st.size, .modified_ns = st.modified_ns, .text, .seen });
        return text;
    }

    fn fresh_text(self: *FileCache, path: []const u8) ?[]const u8 {
        var g = self.lock.lock();
        defer g.deinit();
        const old = self.texts.get_ptr(path) ?? return null;
        return if (fresh(&old.seen, path)) old.text else null;
    }

    fn same_text(self: *FileCache, path: []const u8, st: Stat, seen: Seen) ?[]const u8 {
        var g = self.lock.lock();
        defer g.deinit();
        const old = self.texts.get_ptr(path) ?? return null;
        if (old.size != st.size or old.modified_ns != st.modified_ns) return null;
        old.seen = seen;
        return old.text;
    }

    fn keep_text(self: *FileCache, path: []const u8, x: Text) void {
        var g = self.lock.lock();
        defer g.deinit();
        if (self.texts.get_ptr(path)) |old| {
            self.retired.push(self.a, old.text);
            old.* = x;
        } else self.texts.put(self.a, mem.dupe(self.a, u8, path), x);
    }

    // stat（不存在是 not_found，也记下来）
    pub fn stat(self: *FileCache, io: Io, path: []const u8) !Stat {
        if (self.fresh_probe(path)) |p| return p.st ?? return error.not_found;
        const seen = self.now(path);
        var got: ?Stat = null;
        var failure: ?anyerror = null;
        if (io.stat(path)) |st| got = st else |e| failure = e;
        if (failure) |e| {
            if (e != error.not_found) return e; // 别的错不记：下次再问
        }
        if (seen.root != null) self.keep_probe(path, .{ .st = got, .seen });
        return got ?? return error.not_found;
    }

    fn fresh_probe(self: *FileCache, path: []const u8) ?Probe {
        var g = self.lock.lock();
        defer g.deinit();
        const old = self.probes.get_ptr(path) ?? return null;
        return if (fresh(&old.seen, path)) old.* else null;
    }

    fn keep_probe(self: *FileCache, path: []const u8, x: Probe) void {
        var g = self.lock.lock();
        defer g.deinit();
        if (self.probes.get_ptr(path)) |old| old.* = x else self.probes.put(self.a, mem.dupe(self.a, u8, path), x);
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
    pub fn read_dir(self: *FileCache, io: Io, dir: []const u8) ![]const DirEntry {
        if (self.fresh_listing(dir)) |x| return x;
        const seen = self.now(dir);
        const entries = try io.read_dir(self.a, dir);
        self.keep_listing(dir, .{ .entries, .seen });
        return entries;
    }

    fn fresh_listing(self: *FileCache, dir: []const u8) ?[]const DirEntry {
        var g = self.lock.lock();
        defer g.deinit();
        const old = self.listings.get_ptr(dir) ?? return null;
        return if (fresh(&old.seen, dir)) old.entries else null;
    }

    fn keep_listing(self: *FileCache, dir: []const u8, x: Listing) void {
        var g = self.lock.lock();
        defer g.deinit();
        if (self.listings.get_ptr(dir)) |old| {
            self.retired_dirs.push(self.a, old.entries);
            old.* = x;
        } else self.listings.put(self.a, mem.dupe(self.a, u8, dir), x);
    }

    // 放掉文件变了以后换下来的旧内容、旧的目录条目
    pub fn sweep(self: *FileCache) void {
        var g = self.lock.lock();
        defer g.deinit();
        for t in self.retired.items { mem.free(self.a, t); }
        self.retired.clear();
        for d in self.retired_dirs.items { free_dir(self.a, d); }
        self.retired_dirs.clear();
    }

    fn now(self: *FileCache, path: []const u8) Seen {
        var g = self.lock.lock();
        defer g.deinit();
        const r = self.root_of(path) ?? return .{ .root = null, .gen = 0 };
        return .{ .root = r, .gen = #atomic_load(&r.gen, .acquire) };
    }

    // path 在哪个监视的目录下（占着锁调）
    fn root_of(self: *FileCache, path: []const u8) ?*Root {
        for r in self.roots.items {
            if (#atomic_load(&r.alive, .acquire) and below(path, r.dir) != null) return r;
        }
        return null;
    }
};

// 一个监视的目录：dir 是比较用的写法（/ 分隔，Windows 上小写）；监视的线程停了、监视不了 alive 是 false。
// 路径都记哈希：撞了只是多问一次
const Root = struct {
    dir: []u8,
    alive: bool = true,
    @align(8) gen: u64 = 0, // 来过几个变化
    lock: sync.Mutex = .{}, // 管下面三个
    floor: u64 = 0, // 到第几个变化为止的没有逐个记：在那以前看过的都算变了
    touched: HashMap(u64, u64) = .{}, // 变了的路径 → 是第几个变化
    moved: HashMap(u64, u64) = .{}, // 其中新建、删、改名的：它下面的也都算变了

    const most = 8192; // 记的路径多过这么多就从头记

    fn note(self: *Root, a: mem.Allocator, c: Change) void {
        var g = self.lock.lock();
        defer g.deinit();
        const n = self.gen + 1;
        if (c.kind == .overflow or short_name(c.path) or self.touched.len() >= most) {
            self.touched.clear();
            self.moved.clear();
            self.floor = n;
        } else {
            var it = Steps{ .rest = c.path };
            var folder = it.hash;
            var own = it.hash;
            while (it.next()) |h| {
                folder = own;
                own = h;
            }
            self.touched.put(a, own, n);
            if (c.kind != .modified) {
                self.moved.put(a, own, n);
                self.touched.put(a, folder, n); // 它所在的文件夹里多了、少了名字
            }
        }
        #atomic_store(&self.gen, n, .release);
    }

    // rel（相对 dir 的路径）在第 gen 个变化以后变过没有
    fn changed(self: *Root, rel: []const u8, gen: u64) bool {
        if (short_name(rel)) return true;
        var g = self.lock.lock();
        defer g.deinit();
        if (gen < self.floor) return true;
        var it = Steps{ .rest = rel };
        if ((self.moved.get(it.hash) ?? 0) > gen) return true;
        while (it.next()) |h| { if ((self.moved.get(h) ?? 0) > gen) return true; }
        return (self.touched.get(it.hash) ?? 0) > gen;
    }
};

// 从监视的目录往下一段一段走，每走一段给出到这里为止的路径的哈希
const Steps = struct {
    rest: []const u8,
    hash: u64 = 0xcbf2_9ce4_8422_2325, // FNV-1a

    fn next(self: *Steps) ?u64 {
        var i: usize = 0;
        while (i < self.rest.len and (is_sep(self.rest[i])
            or (self.rest[i] == '.' and (i + 1 == self.rest.len or is_sep(self.rest[i + 1]))))) i += 1; // “.” 这一段不算
        self.rest = self.rest[i..];
        if (self.rest.len == 0) return null;
        self.add('/');
        i = 0;
        while (i < self.rest.len and !is_sep(self.rest[i])) : (i += 1) self.add(folded(self.rest[i]));
        self.rest = self.rest[i..];
        return self.hash;
    }

    fn add(self: *Steps, c: u8) void { self.hash = (self.hash ^ c) *% 0x100_0000_01b3; }
};

// 看过以后没变过：直接用。监视的目录里来过别的变化时记着“到这一个为止没它的事”，下次不再往下查
fn fresh(s: *FileCache.Seen, path: []const u8) bool {
    const r = s.root ?? return false;
    if (!#atomic_load(&r.alive, .acquire)) return false;
    const gen = #atomic_load(&r.gen, .acquire);
    if (gen == s.gen) return true;
    if (r.changed(below(path, r.dir) ?? return false, s.gen)) return false;
    s.gen = gen;
    return true;
}

// 监视不了了就当这个目录不再监视（之后照常 stat）
fn watch_loop(a: mem.Allocator, r: *Root, w: *Watcher) void {
    const fs = blocking();
    while (true) {
        const c = w.next(fs) catch {
            #atomic_store(&r.alive, false, .release);
            return;
        };
        r.note(a, c);
    }
}

// 真的会报变化：在目录里建一个临时文件再删掉，等监视的线程报上来（最多 1 秒）
fn works(a: mem.Allocator, io: Io, dir: []const u8, r: *Root) bool {
    const cookie = fmt.alloc_print(a, $"{dir}/.basalt-watch-{time.Instant.now().ns}");
    defer mem.free(a, cookie);
    for turn in [0..1000) {
        if (turn % 10 == 0) {
            write_file(io, cookie, "") catch return false; // 写不了（只读）：确认不了
            io.delete(cookie) catch {};
        }
        thread.sleep(time.Duration.from_ms(1));
        if (#atomic_load(&r.gen, .acquire) != 0) return true;
    }
    return false;
}

// 比较用的写法：/ 分隔，Windows 上小写（路径不分大小写），去掉结尾的 /
fn comparable(a: mem.Allocator, p: []const u8) []u8 {
    var n = p.len;
    while (n > 1 and is_sep(p[n - 1])) n -= 1;
    const out = mem.dupe(a, u8, p[0..n]);
    for *c in out { c.* = if (is_sep(c.*)) '/' else folded(c.*); }
    return out;
}

fn is_sep(c: u8) bool { return c == '/' or (case_insensitive and c == '\\'); }

fn folded(c: u8) u8 { return if (case_insensitive and c >= 'A' and c <= 'Z') c + ('a' - 'A') else c; }

// Windows 8.3 的短名字（PROGRA~1）：和长名字是同一个文件，对不上号
fn short_name(path: []const u8) bool {
    if (!case_insensitive) return false;
    for c, i in path, [0..) {
        if (c == '~' and i + 1 < path.len and path[i + 1] >= '0' and path[i + 1] <= '9') return true;
    }
    return false;
}

// path 是 dir（比较用的写法）本身或者它下面的：给相对 dir 的那一段。带 “..” 的绕得出去，不算
fn below(path: []const u8, dir: []const u8) ?[]const u8 {
    if (path.len < dir.len) return null;
    for d, i in dir, [0..) {
        if ((if (is_sep(path[i])) '/' else folded(path[i])) != d) return null;
    }
    const rel = path[dir.len..];
    if (rel.len != 0 and !is_sep(rel[0]) and dir[^1] != '/') return null; // 根目录 “/” 自己就带着分隔符
    var from: usize = 0;
    while (rel.index_of_from("..", from)) |at| {
        const starts = at == 0 or is_sep(rel[at - 1]);
        if (starts and (at + 2 == rel.len or is_sep(rel[at + 2]))) return null;
        from = at + 2;
    }
    return rel;
}

test "监视的目录里变了哪个就只有它要重新问；多了少了名字，所在的文件夹也算；文件夹改了名，下面的全算" {
    const a = testing.allocator();
    var r = Root{ .dir = mem.dupe(a, u8, "/x") };
    defer {
        mem.free(a, r.dir);
        r.touched.deinit(a);
        r.moved.deinit(a);
    }
    r.note(a, .{ .kind = .modified, .path = "src/a.bsl" }); // 第 1 个
    try #expect(r.changed("/src/a.bsl", 0) and r.changed("src//./a.bsl", 0));
    try #expect(!r.changed("/src/a.bsl", 1)
        and !r.changed("/src/b.bsl", 0)
        and !r.changed("/src", 0)
        and !r.changed("", 0));
    r.note(a, .{ .kind = .created, .path = "src/new.bsl" }); // 2：src 里多了一个
    try #expect(r.changed("/src/new.bsl", 1)
        and r.changed("/src", 1)
        and !r.changed("/src/b.bsl", 1)
        and !r.changed("", 1));
    r.note(a, .{ .kind = .renamed_to, .path = "lib" }); // 3
    try #expect(r.changed("/lib/deep/x.bsl", 2)
        and r.changed("", 2)
        and !r.changed("/library", 2)
        and !r.changed("/src/b.bsl", 0));
    if (case_insensitive) {
        try #expect(r.changed("\\SRC\\A.bsl", 0) and r.changed("/src/ANEW~1.BSL", 3)); // 8.3 的短名字认不出是谁
    }
    r.note(a, .{ .kind = .overflow, .path = "" }); // 4：丢了一些，不知道是哪些
    try #expect(r.changed("/src/b.bsl", 3) and !r.changed("/src/b.bsl", 4));
}

test "哪些路径算在监视的目录下面" {
    try #expect(below("/a/b", "/a/b").! == ""
        and below("/a/b/c.txt", "/a/b").! == "/c.txt"
        and below("/a", "/").! == "a");
    try #expect(below("/a/bc", "/a/b") == null and below("/a", "/a/b") == null);
    try #expect(below("/a/b/../c", "/a/b") == null
        and below("/a/b/..", "/a/b") == null
        and below("/a/b/..c", "/a/b") != null);
    if (case_insensitive) try #expect(below("C:\\X\\y", "c:/x").! == "\\y");
}

test "文件缓存：没变给同一份；改了重读（监视着的目录等通知，没监视的 stat 看到）；不存在也记下，建出来以后看得到" {
    const a = heap.gpa(); // 监视的线程跟着进程、拿着它的 Root：不用查泄漏的测试分配器
    const fs = blocking();
    const tmp = try temp_dir(a);
    defer mem.free(a, tmp);
    const dir = fmt.alloc_print(a, $"{tmp}/basalt-file-cache-test");
    defer mem.free(a, dir);
    blocking().make_path(dir) catch {};
    const f = fmt.alloc_print(a, $"{dir}/a.txt");
    defer mem.free(a, f);
    const g = fmt.alloc_print(a, $"{dir}/b.txt");
    defer mem.free(a, g);
    try write_file(fs, f, "one");
    blocking().delete(g) catch {};
    var c = FileCache.init(a);
    defer c.deinit();
    c.watch(fs, dir);
    const t1 = try c.read(fs, f);
    try #expect(t1 == "one");
    try #expect((try c.read(fs, f)).ptr == t1.ptr); // 没变：同一块
    try write_file(fs, f, "three");
    var got = try c.read(fs, f);
    var waited: u32 = 0;
    while (got != "three" and waited < 3000) : (waited += 10) { // 变化通知是异步来的
        thread.sleep(time.Duration.from_ms(10));
        got = try c.read(fs, f);
    }
    try #expect(got == "three");
    try #expect(!c.is_file(fs, g));
    try write_file(fs, g, "x");
    var seen = c.is_file(fs, g);
    waited = 0;
    while (!seen and waited < 3000) : (waited += 10) {
        thread.sleep(time.Duration.from_ms(10));
        seen = c.is_file(fs, g);
    }
    try #expect(seen);
    c.sweep();
}
