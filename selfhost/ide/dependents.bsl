//*
工作区里用到一个声明的别的包，一个个给出来：找引用、改名要跨包（MCP、语言服务、界面库的 IDE 共用）。

一份分析以一个包为根，用它的包里的用处记在以那个包为根的分析里：在 ui.dom 里问，ui.kit 里调它的地方得另查 ui.kit。照工作区
（往上找到的 basalt.workspace.jsonc）的成员找：依赖声明所在的包（照 package.jsonc 的 deps 一层层走；std.core 人人都用，不用写），
并且里面有文件提到这个名字的才查。一个包一份分析，查完马上还，不一直留着（一份几百 MB 到几个 GB）。

    const who = Target.of(a, an, decl);                        // 抄一份：往后不用再拿着 an（别的包要查几秒，那边还要打字）
    var deps = Dependents.of(fs, a, &who, 12);                 // 只看文字，很快
    defer deps.deinit();
    deps.each(open, close, |d| => {                            // open(文件) 给以它所在的包为根的一份，close 还回去
        for x in d.uses(a, &who) { … }                         // 在 d.an 里的位置，只有这个包自己的文件里的
    });

几个包一起查（各在各的线程上，open、close 要能几个线程同时叫），给出来照成员的先后、一次一个。
*//
import builtin;
import std.core.collections.{List, Set};
import std.core.hash.{rapidhash};
import std.core.json;
import std.core.mem;
import std.core.text.ascii;
import std.core.time;
import std.heap;
import std.thread;
import std.thread.sync;
import std.io;
import basalt.driver.workspace;
import basalt.front.load;
import basalt.front.checker.{Span};
import .analysis.{Analysis};
import .queries;
import .rename.{RenameEdit};

/// 找的是哪个声明：在哪个文件的哪一段（连那个文件的文字：别的分析里的那份一样，偏移才对得上）、叫什么
pub const Target = struct {
    path: []const u8,
    text: []const u8,
    begin: u32,
    end: u32,
    name: []const u8,
    std_root: []const u8,

    /// 从 a 要内存（给区）
    pub fn of(a: mem.Allocator, an: *const Analysis, decl: Span) Target {
        return .{
            .path = mem.dupe(a, u8, an.path_of(decl.unit)),
            .text = mem.dupe(a, u8, an.prog.units.items[decl.unit].text),
            .begin = decl.begin, .end = decl.end, .name = mem.dupe(a, u8, an.span_text(decl)),
            .std_root = mem.dupe(a, u8, an.prog.std_root)
        };
    }

    pub fn copy(self: *const Target, a: mem.Allocator) Target {
        return .{
            ..self.*, .path = mem.dupe(a, u8, self.path), .text = mem.dupe(a, u8, self.text),
            .name = mem.dupe(a, u8, self.name), .std_root = mem.dupe(a, u8, self.std_root)
        };
    }

    /// 在另一份分析里是哪一段；没有这个文件、文字不一样的是 null
    pub fn found_in(self: *const Target, a: mem.Allocator, other: *const Analysis) ?Span {
        const u = other.unit_of(a, self.path) ?? return null;
        if (other.prog.units.items[u].text != self.text) return null;
        return .{ .unit = u, .begin = self.begin, .end = self.end };
    }
};

/// 工作区里用到那个声明的一个包：成员的写法、绝对路径、以它为根的分析
pub const Dependent = struct {
    name: []const u8,
    dir: []const u8,
    an: *Analysis,

    /// 这个包自己的文件里用到它的各处
    pub fn uses(self: *const Dependent, a: mem.Allocator, who: *const Target) []Span {
        var out = List(Span).init(a);
        const decl = who.found_in(a, self.an) ?? return out.to_owned_slice();
        for x in queries.uses_of(self.an, a, decl, false) {
            if (self.owns(x.unit)) out.push(x); // 别的包的文件里的：那个包自己那一趟给
        }
        return out.to_owned_slice();
    }

    /// 改名：这个包自己的文件里要改哪些
    pub fn renames(self: *const Dependent, a: mem.Allocator, who: *const Target, name: []const u8) []RenameEdit {
        var out = List(RenameEdit).init(a);
        const decl = who.found_in(a, self.an) ?? return out.to_owned_slice();
        for e in queries.renames_of(self.an, a, decl, name) { if (self.owns(e.at.unit)) out.push(e); }
        return out.to_owned_slice();
    }

    fn owns(self: *const Dependent, unit: u32) bool {
        return under(self.an.path_of(unit), self.dir);
    }
};

const most_at_once: usize = 4; // 最多几个包一起查

pub const Dependents = struct {
    fs: io.Io,
    a: mem.Allocator, // 路径、名字都从它要（给区）
    limit: usize, // 最多查几个包；过了的记在 skipped 里
    found: List(Found), // 要查的
    skipped: List([]const u8),
    name: []const u8, // 声明的名字
    home: []const u8, // 声明所在的包的文件夹
    root: []const u8 = "", // 工作区的根；空的是不在工作区里

    const Found = struct { name: []const u8, dir: []const u8, entry: []const u8 }; // entry：从哪个文件装起

    /// book：几个请求接连问时共用一份“哪个包里有哪些词”，不给就自己去读文件
    pub fn of(fs: io.Io, a: mem.Allocator, who: *const Target, limit: usize, book: ?*Book = null) Dependents {
        var out = Dependents{
            .fs, .a, .limit, .found = List(Found).init(a), .skipped = List([]const u8).init(a), .name = who.name,
            .home = load.package_dir_of(a, who.path)
        };
        if (out.name.len == 0 or out.home.len == 0) return out;
        out.root = load.workspace_dir_of(a, out.home);
        if (out.root.len == 0) return out;
        const members = workspace.members(a, out.root) ?? return out;
        defer workspace.free(a, members);
        const everyone = who.std_root.len != 0 and same_path(out.home, io.path.join(a, who.std_root, "core")); // std.core 人人都用
        if (book) |b| {
            b.look(&out, members, everyone, |p| => {
                const at = Found{
                    .name = mem.dupe(a, u8, p.name),
                    .dir = mem.dupe(a, u8, p.dir),
                    .entry = mem.dupe(a, u8, p.entry)
                };
                if (out.found.items.len < limit) out.found.push(at) else out.skipped.push(at.name);
            });
            return out;
        }
        for m in members {
            const dir = io.path.join(a, out.root, m);
            if (same_path(dir, out.home) or !(everyone or out.depends(dir))) continue;
            const entry = out.mentioned_in(dir) ?? continue;
            const name = mem.dupe(a, u8, m);
            if (out.found.items.len < limit) out.found.push(.{ .name, .dir, .entry }) else out.skipped.push(name);
        }
        return out;
    }

    pub fn deinit(self: *Dependents) void {
        self.found.deinit();
        self.skipped.deinit();
    }

    /// 一个个给出来。open 给 null 是不查了（取消了）
    pub fn each(
        self: *const Dependents, open: Fn([]const u8) ?*Analysis, close: Fn(*Analysis) void,
        f: Fn(*const Dependent) void
    ) void {
        const all = self.found.items;
        in_turn(
            all.len,
            |i| => open(all[i].entry),
            close,
            |i, an| => f(&.{ .name = all[i].name, .dir = all[i].dir, .an }),
            true
        );
    }

    // 文件夹 dir 里的包（直接，或者经别的包）依赖声明所在的那个：照各自 package.jsonc 的 "deps" 里写的 path 走
    fn depends(self: *const Dependents, dir: []const u8) bool {
        const a = self.a;
        var todo = List([]const u8).init(a);
        defer todo.deinit();
        todo.push(dir);
        var i: usize = 0;
        while (i < todo.items.len and i < 256) : (i += 1) {
            const at = todo.items[i];
            const text = io.read_file(self.fs, a, io.path.join(a, at, "package.jsonc")) catch continue;
            const j = json.parse(json.Value, a, text, .{ .jsonc = true }) catch continue;
            const deps = (if (j == .object) j.get("deps") else null) ?? continue;
            if (deps != .object) continue;
            for d in deps.object {
                const p = (if (d.value == .object) d.value.get("path") else null) ?? continue;
                if (p != .string) continue;
                const next = io.path.normalize(a, io.path.join(a, at, p.string)) catch continue;
                if (same_path(next, self.home)) return true;
                if (!todo.items.any(|t| => same_path(t, next))) todo.push(next);
            }
        }
        return false;
    }

    // dir 的包里有没有文件提到这个名字（只按文字）：有的话给一个能当入口的文件（index.bsl、main.bsl 优先）
    fn mentioned_in(self: *const Dependents, dir: []const u8) ?[]const u8 {
        const a = self.a;
        const rels = io.walk_unignored(self.fs, a, dir, |e| => skip_folder(dir, e)) catch return null;
        var entry: []const u8 = "";
        var hit = false;
        for rel in rels {
            if (!rel.ends_with(".bsl")) continue;
            if (entry.len == 0 or rel == "index.bsl" or (rel == "main.bsl" and entry != "index.bsl")) entry = rel;
            if (hit) continue;
            const text = io.read_file(self.fs, a, io.path.join(a, dir, rel)) catch continue;
            hit = text.contains(self.name);
        }
        return if (hit and entry.len != 0) io.path.join(a, dir, entry) else null;
    }
};

// n 个包几个线程一起开，照先后一次一个交给 f，交完就关。开不出来的（null）：stop 是后面的都不查了，不然只跳过它
fn in_turn(
    n: usize, open: Fn(usize) ?*Analysis, close: Fn(*Analysis) void, f: Fn(usize, *Analysis) void, stop: bool
) void {
    var next: usize = 0; // 领到第几个了
    var turn: usize = 0; // 轮到第几个给
    var stopped = false;
    var lock = sync.Mutex{};
    var moved = sync.Condition{};
    const work: Fn() void = || => {
        while (true) {
            const i = #atomic_rmw(&next, .add, 1, .relaxed);
            if (i >= n) return;
            const an = if (#atomic_load(&stopped, .relaxed)) null else open(i);
            var g = lock.lock();
            while (turn != i) moved.wait(&g);
            if (an) |x| f(i, x) else if (stop) #atomic_store(&stopped, true, .relaxed);
            turn += 1;
            g.deinit();
            moved.broadcast();
            if (an) |x| close(x);
        }
    };
    var others: [most_at_once]thread.Thread(void) = undefined;
    var many: usize = 0;
    while (many + 1 < #min(n, most_at_once)) : (many += 1)
        others[many] = thread.spawn(heap.gpa(), .{ .name = "dependents" }, work, .{}) catch break;
    work();
    for *t in others[0..many] { t.join(); }
}

//*
几个请求同时问时合成一趟（语言服务用）：前一趟没完时来的排在一起，下一趟里一个包只分析一次、把等着的都答了再放掉。
原来各查各的：编辑器一口气问一个文件里几十个声明的引用，就同时开着几十份分析，一份一两个 GB（2026-12-30 量到过 82 GB）。
*//
pub const Around = struct {
    a: mem.Allocator,
    lock: io.Mutex = .{},
    moved: io.Condition = .{},
    waiting: List(*Ask),
    running: bool = false,
    book: Book,

    const Ask = struct {
        deps: *const Dependents,
        canceled: Fn() bool,
        f: Fn(*const Dependent) void,
        finished: bool = false
    };

    pub fn init(a: mem.Allocator) Around { return .{ .a, .waiting = .init(a), .book = .init(a) }; }

    pub fn deinit(self: *Around) void {
        self.waiting.deinit();
        self.book.deinit();
    }

    /// 同 Dependents.each；canceled：对面不要了（它一个人要的包就不查）。f 在别的线程上叫，一次一个，回来以后就没有了
    pub fn each(
        self: *Around, deps: *const Dependents, canceled: Fn() bool, open: Fn([]const u8) *Analysis,
        close: Fn(*Analysis) void, f: Fn(*const Dependent) void
    ) void {
        var ask = Ask{ .deps, .canceled, .f };
        var g = self.lock.lock(deps.fs);
        defer g.deinit();
        self.waiting.push(&ask);
        while (!ask.finished) {
            if (self.running) { // 别人那一趟完了再看：要么答好了，要么轮到自己领着跑
                self.moved.wait_uncancelable(&g); // ask 在栈上，领着跑的那个还指着它
                continue;
            }
            self.running = true;
            const batch = self.waiting.to_owned_slice();
            defer mem.free(self.a, batch);
            g.deinit();
            run(self.a, batch, open, close);
            g = self.lock.lock(deps.fs);
            for x in batch { x.finished = true; }
            self.running = false;
            self.moved.broadcast(deps.fs);
        }
    }

    fn run(a: mem.Allocator, batch: []*Ask, open: Fn([]const u8) *Analysis, close: Fn(*Analysis) void) void {
        var all = List(Dependents.Found).init(a); // 这一批要的包，去掉重的
        defer all.deinit();
        for x in batch {
            for w in x.deps.found.items { if (!all.items.any(|y| => y.dir == w.dir)) all.push(w); }
        }
        const wants: Fn(*Ask, usize) bool = |x, i| => !x.canceled()
            and x.deps.found.items.any(|y| => y.dir == all.items[i].dir);
        in_turn(all.len(), |i| => {
            for x in batch { if (wants(x, i)) return open(all.items[i].entry); }
            return null;
        }, close, |i, an| => {
            for x in batch { if (wants(x, i)) x.f(&.{ .name = all.items[i].name, .dir = all.items[i].dir, .an }); }
        }, false);
    }
};

// 一个包：从哪个文件装起，里面写着哪些词（散列）
const Shelf = struct { name: []const u8, dir: []const u8, entry: []const u8, words: Set(u64) = .{} };

//*
依赖某个包的那些包里各写着哪些词。编辑器一口气问几十上百个声明时，每个都把工作区的文件读一遍太费；
这里读一遍记住，三秒里接着问同一个包的声明都用它（文件改了，最多晚三秒看见）。
*//
pub const Book = struct {
    a: mem.Allocator,
    lock: io.Mutex = .{},
    arena: ?mem.Arena = null,
    home: []const u8 = "",
    read: time.Instant = .{ .ns = 0 },
    shelves: List(Shelf),

    const fresh = time.Duration{ .ns = 3_000_000_000 };

    pub fn init(a: mem.Allocator) Book { return .{ .a, .shelves = .init(a) }; }

    pub fn deinit(self: *Book) void {
        self.shelves.deinit();
        if (self.arena) |*x| x.deinit();
    }

    // 提到 who.name 的包一个个交给 give；everyone：每个成员都算依赖它的
    fn look(
        self: *Book, who: *const Dependents, members: []const []const u8, everyone: bool, give: Fn(*const Shelf) void
    ) void {
        var g = self.lock.lock(who.fs);
        defer g.deinit();
        if (self.home != who.home or self.read.elapsed() > fresh) self.fill(who, members, everyone);
        const plain = who.name.all(|c| => ascii.is_alnum(c) or c == '_' or c >= 0x80);
        for *s in self.shelves.items { if (!plain or s.words.contains(rapidhash(who.name, 0))) give(s); }
    }

    fn fill(self: *Book, who: *const Dependents, members: []const []const u8, everyone: bool) void {
        self.shelves.clear();
        if (self.arena) |*x| x.deinit();
        self.arena = mem.Arena.init(self.a);
        const a = self.arena.allocator();
        self.home = mem.dupe(a, u8, who.home);
        for m in members {
            var tmp = mem.Arena.init(self.a);
            defer tmp.deinit();
            const dir = io.path.join(a, who.root, m);
            if (same_path(dir, who.home) or !(everyone or who.depends(dir))) continue;
            var s = Shelf{ .name = mem.dupe(a, u8, m), .dir, .entry = "" };
            const rels = io.walk_unignored(who.fs, tmp.allocator(), dir, |e| => skip_folder(dir, e)) catch continue;
            for rel in rels {
                if (!rel.ends_with(".bsl")) continue;
                if (s.entry.len == 0 or rel == "index.bsl" or (rel == "main.bsl" and !s.entry.ends_with("index.bsl")))
                    s.entry = io.path.join(a, dir, rel);
                const text = io.read_file(
                    who.fs, tmp.allocator(), io.path.join(tmp.allocator(), dir, rel)
                ) catch continue;
                note_words(a, &s.words, text);
            }
            if (s.entry.len != 0) self.shelves.push(s);
        }
        self.read = time.Instant.now();
    }
};

fn note_words(a: mem.Allocator, words: *Set(u64), text: []const u8) void {
    var from: ?usize = null;
    for i in [0 .. text.len + 1) {
        const c = if (i < text.len) text[i] else ' ';
        if (ascii.is_alnum(c) or c == '_' or c >= 0x80) {
            if (from == null) from = i;
        } else if (from) |b| {
            _ = words.put(a, rapidhash(text[b..i], 0));
            from = null;
        }
    }
}

// 两个路径是不是同一个（只按文字：分隔符不分 / 和 \，Windows 上不分大小写）
pub fn same_path(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    for c, i in x, [0..) {
        if (path_byte(c) != path_byte(y[i])) return false;
    }
    return true;
}

fn path_byte(c: u8) u8 {
    if (c == '\\') return '/';
    return if (builtin.os == .windows) ascii.to_lower(c) else c;
}

// path 在文件夹 dir 下面
pub fn under(path: []const u8, dir: []const u8) bool {
    return path.len > dir.len and same_path(path[0..dir.len], dir) and path_byte(path[dir.len]) == '/';
}

// root：正在走的那个根（e.path 是相对它的）
pub fn skip_folder(root: []const u8, e: io.WalkEntry) bool {
    if (!e.is_dir) return false;
    if (e.name.starts_with(".") or e.name == "basalt-out" or e.name == "node_modules") return true;
    return e.name == "build" and !holds_sources(root, e.path);
}

// 叫 build 的文件夹是不是源码：里面直接放着 .bsl（编出来的 build 里是一层层的输出目录）
fn holds_sources(root: []const u8, rel: []const u8) bool {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const al = arena.allocator();
    const entries = io.blocking().read_dir(al, io.path.join(al, root, rel)) catch return false;
    for x in entries {
        if (!x.is_dir and x.name.ends_with(".bsl")) return true;
    }
    return false;
}
