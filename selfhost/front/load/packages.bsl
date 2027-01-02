//*
包：package.jsonc 的内容（依赖、C 的设置、警告、裸机的内存和中断）、依赖图、外部包的位置（build.md 第 2 节）。
*//

import std.core.mem;
import std.core.text.ascii;
import std.core.text.{Nearest, glob};
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.json;
import std.core.testing;
import basalt.platform.toolchain;
import basalt.platform.target as platform;
import std.core.collections.{List, RawList};

pub const Dep = struct {
    name: []const u8,
    index: u32,
};

// 包里起了名字的 C 头文件模块（"c": { "modules": { 名字: { "headers", "strip_prefix", "defines", "link" } } }）
pub const CModule = struct {
    name: []const u8,
    headers: [][]const u8 = &.{},
    strip_prefix: [][]const u8 = &.{},
    link: [][]const u8 = &.{},
    defines: [][]const u8 = &.{}, // NAME=value
};

// 包的 "c"：sources / include / lib_dirs 是规整过的绝对路径（相对包的目录）
pub const CConfig = struct {
    sources: [][]const u8 = &.{},
    include: [][]const u8 = &.{},
    libs: [][]const u8 = &.{},
    lib_dirs: [][]const u8 = &.{},
    defines: [][]const u8 = &.{},
    fast: bool = false, // "optimize": "O2"：开发档也按 O2 编（optimizes_c）
};

// 外部包的下载（链接 + 哈希）：上层给（basalt.pkg 的 packages.fetcher，经 std.http、std.compress）：装模块这一层不碰网络；
// 没给时缺的依赖报 B002。fetch 给仓库里的哈希（成功）或 null、原因写进 why
pub const Fetch = struct {
    ctx: *anyopaque,
    fetch: *fn (*anyopaque, mem.Allocator, []const u8, []const u8, []const u8, *[]const u8) ?[]const u8,
};

// 外部包的仓库（全机器一份，pkgs/<哈希>/）
pub const hash_prefix = "sha256-";

// 外部包的仓库：BASALT_PKGS_DIR，不然是用户的数据目录（io.path.app_dir）下的 pkgs
pub fn store_dir(a: mem.Allocator) []const u8 {
    if (process.env_var(a, "BASALT_PKGS_DIR") catch null) |v| {
        if (v.len > 0) return v;
    }
    const d = io.path.app_dir(a, .data, "basalt") ?? return "basalt-pkgs";
    return io.path.join(a, d, "pkgs");
}

// 哈希 → 仓库里的目录；哈希的样子不对是空串
pub fn hash_dir(a: mem.Allocator, store: []const u8, hash: []const u8) []const u8 {
    if (!hash.starts_with(hash_prefix) or hash.len != hash_prefix.len + 64) return "";
    for c in hash[hash_prefix.len..] {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return "";
    }
    return io.path.join(a, store, hash[hash_prefix.len..]);
}

// 裸机的内存（package.jsonc 的 "memory"，syntax.md 第 19.3 节）：一段的名字、起点、大小；链接脚本按它生成（driver/bare.bsl）
pub const MemRegion = struct { name: []const u8, origin: u64, length: u64 };

pub const Package = struct {
    name: []const u8,
    prefix: []const u8,
    dir: []const u8, // file_key 过的；隐式包是文件所在的目录
    implicit: bool = false,
    external: bool = false, // 下载的包
    source: []const u8 = "", // 来源：下载的是 url，本地的是目录
    deps: RawList(Dep) = .{},
    c_modules: RawList(CModule) = .{},
    c: CConfig = .{},
    hooks: bool = false, // "c": { "hooks": true }
    libc: bool = false, // "c": { "libc": true }：直接用系统的 C 库（调它的函数、f80 / f128 的数学函数）：不走 std.crt
    dlopen: bool = false, // "c": { "dlopen": true }：运行时载动态库（std.sys.Library）；Linux 的动态加载器是 C 库的一部分，那里不走 std.crt
    state: u8 = 0, // 读依赖图时用：1 在读、2 读完
    // "warnings"：每种警告的级别（下标同检查器的 warning_kinds）：0 照常、1 当错误、2 不报（build.md 第 4.5 节）
    warn: [warning_kind_names.len]u8 = #zero([warning_kind_names.len]u8),
};

// 警告的种类（同检查器的 sema.checker.warning_kinds；装模块这一层不依赖检查器）
pub const warning_kind_names = [_][]const u8{
    "unused_result", "unused_import", "unused", "unreachable", "deprecated", "deinit", "naming", "doc", "style",
    "loop_capture", "shared_arena", "big_local", "padding", "recursion", "dangling", "unset", "freed",
    "unfinished"
};

// 名字的一段：不是名字的字符换成 _，数字开头的前面加 _
pub fn name_part(a: mem.Allocator, s: []const u8) []const u8 {
    var out = List(u8).init(a);
    if (s.len == 0 or ascii.is_digit(s[0])) out.push('_');
    for c in s { out.push(if (ascii.is_alpha(c) or ascii.is_digit(c) or c == '_') c else '_'); }
    return out.to_owned_slice();
}

// 能当代码里的名字（字母、数字、_，不以数字开头）
pub fn good_name(s: []const u8) bool {
    if (s.len == 0 or ascii.is_digit(s[0])) return false;
    for c in s {
        if (!(ascii.is_alpha(c) or ascii.is_digit(c) or c == '_')) return false;
    }
    return true;
}

// 包名：一段或者几段名字用 . 连起来
pub fn good_package_name(s: []const u8) bool {
    var start: usize = 0;
    for i in [0 .. s.len + 1) {
        if (i < s.len and s[i] != '.') continue;
        if (!good_name(s[start..i])) return false;
        start = i + 1;
    }
    return true;
}

// 往上找第一个有 package.jsonc 的目录（start 是文件时从它所在的目录起）；没有是空串
pub fn package_dir_of(a: mem.Allocator, start: []const u8) []const u8 {
    var dir: []const u8 = io.path.absolute(a, start).!;
    if (!is_dir(dir)) dir = io.path.parent(dir);
    while (true) {
        if (is_file(io.path.join(a, dir, "package.jsonc"))) return dir;
        const up = io.path.parent(dir);
        if (up.len == 0 or up == dir) return "";
        dir = up;
    }
}

// entry 所在的包的 package.jsonc 里写的 "target"（syntax.md 第 19.2、19.3 节）：没写 --target= 时按它编、LSP 按它查。
// 没有包、没写、写的认不出（读包时报 B001）都是 null。目标在装模块以前就要定（C 头文件的读取器、运行时……），所以单独先读一遍
pub fn package_target(a: mem.Allocator, entry: []const u8) ?platform.Target {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = package_dir_of(al, entry);
    if (dir.len == 0) return null;
    const text = read_source(al, io.path.join(al, dir, "package.jsonc")) catch return null;
    const j = json.parse(json.Value, al, text, .{ .jsonc = true }) catch return null;
    const t = j.get("target") ?? return null;
    return if (t == .string) platform.parse(t.string) else null;
}

pub fn load_packages(self: *Program, entry: []const u8) void {
    const a = self.al();
    if (self.store.len == 0) self.store = store_dir(a);
    const sd = if (self.std_near_entry) std_dir_for(a, entry) else std_dir(a);
    if (sd.len > 0) self.std_root = io.path.parent(io.path.absolute(a, sd).!);
    const dir = package_dir_of(a, entry);
    if (dir.len > 0) {
        _ = load_package(self, dir, true, .{});
        const shared = workspace_dir_of(a, dir);
        self.home = self.key_of(if (shared.len != 0) shared else dir);
    } else { // 散文件：只有它自己的隐式包
        const n = name_part(a, io.path.stem(entry));
        self.packages.push(a, .{
            .name = n,
            .prefix = n,
            .dir = io.path.parent(io.path.absolute(a, entry).!),
            .implicit = true
        });
    }
    if (sd.len > 0) {
        const id = load_package(self, io.path.absolute(a, sd).!, false, .{});
        if (id != no_unit) {
            self.std_package = id as i32;
            const p = &self.packages.items[id];
            if (id != 0) p.external = true;
            if (!(p.name == "std.core"))
                self.err(
                    "B001", "", 0, 0,
                    "the standard library's package.jsonc must have \"name\": \"std.core\" (import std.core.… looks for that name)"
                );
        }
    }
}

// 是不是同一个文件夹：规整成绝对路径再比，Windows 上不分大小写（测 std 里的包时，根包是命令行给的路径、
// 按 std 的根拼出来的是 BASALT_HOME 那边的写法：同一个包不认出来就会读两份，std.crt 的 memcpy 这些重复定义）；
// 文字不一样的再按实际的位置比（工作区在一个联接、符号链接底下时，同一个包一条路经链接、一条路是原来的路径）
fn same_dir(self: *Program, x: []const u8, y: []const u8) bool {
    if (x == y) return true;
    const a = self.al();
    const ax = io.path.absolute(a, x) catch return false;
    const ay = io.path.absolute(a, y) catch return false;
    if (same_text(ax, ay)) return true;
    return same_text(real_dir(self, ax), real_dir(self, ay));
}

fn same_text(x: []const u8, y: []const u8) bool {
    return if (io.path.case_insensitive) ascii.eql_ignore_case(x, y) else x == y;
}

// 文件夹（规整过的绝对路径）实际在哪：联接、符号链接走到头。问不出来的（不在、没权限、没有这回事的系统）就是它自己。
// 一个文件夹问一次系统，记着
fn real_dir(self: *Program, dir: []const u8) []const u8 {
    if (self.real_dirs.get(dir)) |r| return r;
    const a = self.al();
    const key = mem.dupe(a, u8, dir);
    const r: []const u8 = io.blocking().real_path(a, dir) catch key;
    self.real_dirs.put(a, key, r);
    return r;
}

// 经链接走进工具链的 std 的文件夹：换成 std_root 那边的写法（in_std 按文字认；同一个包也只留一种写法）
fn spell_std(self: *Program, dir: []const u8) []const u8 {
    if (self.std_root.len == 0 or self.in_std(dir)) return dir;
    const r = real_dir(self, dir);
    const root = real_dir(self, self.std_root);
    if (r.len <= root.len + 1 or !same_text(r[0..root.len], root) or r[root.len] != '/') return dir;
    return io.path.join(self.al(), self.std_root, r[root.len + 1 ..]);
}

// dir 里的包；同一个目录只读一次。from：要它的那个依赖
pub fn load_package(self: *Program, dir0: []const u8, root: bool, from: Span) u32 {
    const a = self.al();
    const dir = spell_std(self, dir0);
    for p, i in self.packages.items, [0..) {
        if (p.implicit or !same_dir(self, p.dir, dir)) continue;
        if (p.state == 1) {
            self.err_at(
                "B003", from,
                fmt.alloc_print(a, $"packages depend on each other in a cycle (through {io.path.display(a, dir)})")
            );
            return no_unit;
        }
        return i as u32;
    }
    watch(dir);
    const config = io.path.join(a, dir, "package.jsonc");
    if (!is_file(config)) {
        self.err_at("B001", from, fmt.alloc_print(a, $"no package.jsonc in {io.path.display(a, dir)}"));
        return no_unit;
    }
    const n = name_part(a, io.path.file_name(dir)); // package.jsonc 读坏时用目录名
    self.packages.push(a, .{ .name = n, .prefix = n, .dir, .source = dir, .state = 1 });
    const id = (self.packages.items.len - 1) as u32;
    // 工具链的 std 不是根包时同下载的包；下载的包里按路径引的（一个仓库几个包）也是下载的
    if (id != 0 and (self.in_std(dir) or (self.store.len != 0 and io.path.inside(dir, self.store))))
        self.packages.items[id].external = true;
    read_config(self, id, config, root);
    self.packages.items[id].state = 2;
    return id;
}

// "warnings": { "unused": "error", "naming": "off" }：只管这个包自己的代码；种类只认名字（不认 S101）
fn warnings_config(self: *Program, id: u32, shown: []const u8, wv: json.Value) void {
    const a = self.al();
    if (!(wv == .object)) {
        self.err("B001", shown, 0, 0, "\"warnings\" must be an object");
        return;
    }
    for m in wv.object {
        var k: ?usize = null;
        for name, i in warning_kind_names, [0..) {
            if (name == m.key) k = i;
        }
        const level: ?u8 = if (!(m.value == .string)) null
            else if (m.value.string == "warn") 0
            else if (m.value.string == "error") 1
            else if (m.value.string == "off") 2
            else null;
        if (k == null) {
            var kinds = List(u8).init(a);
            for name, i in warning_kind_names, [0..) {
                if (i != 0) kinds.append_slice(", ");
                kinds.append_slice(name);
            }
            self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"unknown kind of warning '{m.key}' ({kinds.items})"));
            kinds.deinit();
        } else if (level == null) {
            self.err("B001", shown, 0, 0, "a warning's level is \"warn\", \"error\" or \"off\"");
        } else {
            self.packages.items[id].warn[k] = level;
        }
    }
}

// package.jsonc：name、prefix、warnings、deps、c；根包还有 overrides、target、memory
fn read_config(self: *Program, id: u32, config: []const u8, root: bool) void {
    const a = self.al();
    const shown = io.path.display(a, config);
    const text = read_source(a, config) catch |e| {
        self.err("B001", "", 0, 0, fmt.alloc_print(a, $"can't read {shown}: {#error_name(e)}"));
        return;
    };
    const j = json.parse(json.Value, a, text, .{ .jsonc = true }) catch |e| {
        self.err("B001", shown, 0, 1, fmt.alloc_print(a, $"package.jsonc: {#error_name(e)}"));
        return;
    };
    if (!(j == .object)) {
        self.err("B001", shown, 0, 0, "package.jsonc holds an object: { \"name\": \"…\" }");
        return;
    }
    const pk = &self.packages.items[id];
    const name = j.get("name");
    const prefix = j.get("prefix");
    const name_ok = if (name != null) (name == .string and good_package_name(name.string)) else false;
    if (!name_ok) {
        self.err(
            "B001", shown, 0, 0,
            "\"name\" must be names usable in code joined by '.' (letters, digits and _, not starting with a digit)"
        );
    } else {
        pk.name = name.!.string;
        pk.prefix = name.!.string;
    }
    if (prefix != null) {
        if (!(prefix == .string) or !good_name(prefix.string)) {
            self.err(
                "B001", shown, 0, 0,
                "\"prefix\" must be a name usable in code (letters, digits and _, not starting with a digit)"
            );
        } else {
            pk.prefix = prefix.string;
        }
    }
    for q, k in self.packages.items, [0..) { // 符号名靠前缀分开：两个包撞了就撞名
        if (k != id and q.prefix == pk.prefix) {
            self.err(
                "B005", shown, 0, 0,
                fmt.alloc_print(
                    a,
                    $"this package and the one in {io.path.display(a, q.dir)} both use the prefix '{pk.prefix}'; set a different \"prefix\" in one's package.jsonc"
                )
            );
        }
    }
    if (!pk.external) known_keys(self, shown, text, "package.jsonc", j, &package_keys);
    if (j.get("c")) |c| {
        if (!pk.external) known_keys(self, shown, text, "\"c\"", c, &c_keys);
        c_config(self, id, shown, text, c);
    }
    if (j.get("warnings")) |wv| warnings_config(self, id, shown, wv);
    if (j.get("basalt")) |need| { // 要的最低工具链版本：旧编译器编新包时一句话说清楚，别报一堆名字没定义
        if (!(need == .string) or need.string.len == 0) {
            self.err("B001", shown, 0, 0, "\"basalt\" is the lowest toolchain version the package needs, like \"0.1\"");
        } else if (toolchain.version_less(toolchain.version, need.string)) {
            self.err(
                "B007", shown, 0, 0,
                fmt.alloc_print(
                    a,
                    $"this package needs basalt {need.string} or newer; this is basalt {toolchain.version} (update the toolchain)"
                )
            );
        }
    }
    if (root) {
        if (j.get("target")) |t| { // 没写 --target= 时按它（package_target 先读了；这里报写错的）
            if (!(t == .string) or platform.parse(t.string) == null) {
                self.err(
                    "B001", shown, 0, 0,
                    fmt.alloc_print(
                        a,
                        $"\"target\" is a target basalt knows, like \"spirv-vulkan\" or \"thumbv7em-none-eabihf\" (known: {platform.known})"
                    )
                );
            }
        }
        if (j.get("memory")) |m| memory_config(self, shown, m);
        if (j.get("app")) |v| app_config(self, shown, pk.dir, v);
        if (j.get("interrupts")) |v| interrupts_config(self, shown, v);
        if (j.get("overrides")) |ov| {
            if (!(ov == .object)) {
                self.err("B001", shown, 0, 0, "\"overrides\" must be an object");
            } else {
                self.overrides = ov;
                self.overrides_dir = self.packages.items[id].dir;
                self.overrides_file = shown;
            }
        }
        workspace_overrides(self, self.packages.items[id].dir);
    }
    if (root and j.get("optimize") != null) self.optimize = .{ .v = j.get("optimize").!, .shown, .text }; // 包都读完了再认名字
    const deps = j.get("deps") ?? return;
    if (!(deps == .object)) {
        self.err("B001", shown, 0, 0, "\"deps\" must be an object");
        return;
    }
    for m in deps.object {
        if (!self.packages.items[id].external)
            known_keys(self, shown, text, fmt.alloc_print(a, $"dependency '{m.key}'"), m.value, &dep_keys);
        const ov: ?json.Value = if (self.overrides) |o| o.get(m.key) else null; // 根包选定的那个
        const wv: ?json.Value = if (self.ws_overrides) |o| o.get(m.key) else null; // 没有时工作区选定的那个
        const d = if (ov != null) dep(self, id, m.key, ov, self.overrides_dir, self.overrides_file)
            else if (wv != null) dep(self, id, m.key, wv, self.ws_overrides_dir, self.ws_overrides_file)
            else dep(self, id, m.key, m.value, self.packages.items[id].dir, shown);
        if (d != no_unit) self.packages.items[id].deps.push(a, .{ .name = m.key, .index = d });
    }
}

// package.jsonc 认的键（schemas/package.schema.json 是同一份，有测试比着）
const package_keys = [_][]const u8{
    "name", "version", "prefix", "basalt", "deps", "warnings", "optimize", "c", "target", "memory", "interrupts",
    "app", "overrides"
};
const c_keys = [_][]const u8{
    "sources", "optimize", "include", "defines", "libs", "lib_dirs", "hooks", "libc", "dlopen", "modules", "on"
};
const on_keys = [_][]const u8{ "sources", "include", "defines", "libs", "lib_dirs" }; // "on" 里一个平台的
const module_keys = [_][]const u8{ "headers", "strip_prefix", "defines", "link" };
const dep_keys = [_][]const u8{ "path", "url", "hash", "dir" };

// 给人看的、别的工具用的：不报
const about_keys = [_][]const u8{
    "$schema", "description", "license", "author", "authors", "homepage", "repository", "keywords", "readme", "private"
};

// 别处的叫法
const other_keys = [_][2][]const u8{
    .{ "packages", "members" }, .{ "projects", "members" }, .{ "workspaces", "members" }, .{ "crates", "members" },
    .{ "dependencies", "deps" },
    .{ "devDependencies", "deps" },
    .{ "dev-dependencies", "deps" },
    .{ "require", "deps" },
    .{ "resolutions", "overrides" }, .{ "patch", "overrides" }, .{ "lints", "warnings" }, .{ "engines", "basalt" },
    .{ "headers", "modules" },
    .{ "libraries", "libs" },
    .{ "link", "libs" },
    .{ "macros", "defines" },
    .{ "git", "url" }
};

// 写了没人读的键：错的，不能一声不吭（"dependencies" 写了等于没写，报的却是后面找不到包；2026-12-28）
fn known_keys(
    self: *Program, shown: []const u8, text: []const u8, place: []const u8, v: json.Value, keys: []const []const u8
) void {
    if (!(v == .object)) return; // 形状不对另外报
    const a = self.al();
    for m in v.object {
        if (keys.contains(m.key) or (place.ends_with(".jsonc") and about_keys.contains(m.key))) continue;
        var near = Nearest.to(m.key);
        for k in keys { near.offer(k); }
        var like = near.found() ?? "";
        for x in other_keys { if (x[0] == m.key and keys.contains(x[1])) like = x[1]; }
        const list = keys.join(a, ", ");
        const at = key_at(a, text, m.key);
        if (keys.contains("c") and like.len == 0 and c_keys.contains(m.key)) { // "dlopen": true 写在了最外面
            self.err(
                "B001", shown, at.begin, at.end,
                fmt.alloc_print(a, $"\"{m.key}\" goes inside \"c\": \"c\": {{ \"{m.key}\": … }}")
            );
            continue;
        }
        if (m.key in .{ "exclude", "excludes", "ignore" } and keys.contains("sources")) {
            self.err(
                "B001", shown, at.begin, at.end,
                fmt.alloc_print(
                    a,
                    $"what \"sources\" leaves out goes into it with a '!': \"sources\": [\"src/*.c\", \"!src/main.c\"]"
                )
            );
            continue;
        }
        self.err(
            "B001", shown, at.begin, at.end,
            fmt.alloc_print(
                a,
                $"{place} has no \"{m.key}\"{if (like.len != 0) fmt.alloc_print(a, $": did you mean \"{like}\"?") else ""} (it has {list})"
            )
        );
    }
}

// 键在文字里的位置（只为报错指得准：同名的有几个时是头一个）
fn key_at(a: mem.Allocator, text: []const u8, key: []const u8) Span {
    const quoted = fmt.alloc_print(a, $"\"{key}\"");
    const at = text.index_of(quoted) ?? return .{};
    return .{ .begin = at as u32, .end = (at + quoted.len) as u32 };
}

// 开发档里包 id 也按 O2 编吗（检查、调试信息照旧）。标准库默认是（JSON、哈希、压缩快 4～10 倍，编译时间差不多，可执行文件还小一半；
// 正在改的那个 std 的包不算），别的由根包的 "optimize" 点名
pub fn optimizes(self: *const Program, id: u32) bool { return named_o2(self, id) ?? (id != 0 and self.is_std(id)); }

// 包里的 C / C++：根包没点名时听包自己的 "c": { "optimize": "O2" }——包着一个大库的（Jolt、SQLite），没人单步进库里，O0 却慢十几倍
pub fn optimizes_c(self: *const Program, id: u32) bool {
    return named_o2(self, id) ?? (self.packages.items[id].c.fast or optimizes(self, id));
}

// 根包的 "optimize": { "phys": "O2", "*": "O2" }："std" 是标准库的全部，"*" 是根包以外的全部；几条都管得着时名字最具体的算
fn named_o2(self: *const Program, id: u32) ?bool {
    const x = self.optimize ?? return null;
    if (x.v.get(self.packages.items[id].name)) |v| return is_o2(v);
    if (self.is_std(id)) { if (x.v.get("std")) |v| return is_o2(v); }
    if (id != 0) { if (x.v.get("*")) |v| return is_o2(v); }
    return null;
}

fn is_o2(v: json.Value) bool { return v == .string and v.string == "O2"; }

// 模块都装完了才知道有哪些包：名字、档写错的在这里报
pub fn check_optimize(self: *Program) void {
    const x = self.optimize ?? return;
    const a = self.al();
    if (!(x.v == .object)) {
        self.err(
            "B001", x.shown, 0, 0,
            "\"optimize\" is { \"package\": \"O2\" }: the packages a debug build optimizes anyway (\"*\" is every dependency)"
        );
        return;
    }
    for m in x.v.object {
        const at = key_at(a, x.text, m.key);
        if (!is_o2(m.value) and !(m.value == .string and m.value.string == "O0"))
            self.err("B001", x.shown, at.begin, at.end, "a package's \"optimize\" is \"O2\" or \"O0\"");
        if (m.key == "*" or m.key == "std" or m.key.starts_with("std.")) continue; // std 的包用到才装
        var known = false;
        var near = Nearest.to(m.key);
        for p in self.packages.items {
            known = known or p.name == m.key;
            near.offer(p.name);
        }
        if (known) continue;
        const like = if (near.found()) |n| fmt.alloc_print(a, $": did you mean \"{n}\"?") else "";
        self.err(
            "B001", x.shown, at.begin, at.end, fmt.alloc_print(a, $"this build has no package named \"{m.key}\"{like}")
        );
    }
}

const workspace_keys = [_][]const u8{ "members", "overrides" };

// 从根包往上找工作区（basalt.workspace.jsonc）：根包是它的成员时读它的 "overrides"（build.md 第 2 节；自己定的，2026-12-17，
// 用户要求照推荐完善包管理：工作区几个成员各是根包，以前要各写一遍）
fn workspace_overrides(self: *Program, root_dir: []const u8) void {
    const a = self.al();
    const dir = workspace_dir_of(a, root_dir);
    if (dir.len == 0) return;
    const file = io.path.join(a, dir, "basalt.workspace.jsonc");
    const text = read_source(a, file) catch return;
    const j = json.parse(json.Value, a, text, .{ .jsonc = true }) catch return; // 写错了由 basalt test 这些在工作区上报
    const ms = (if (j == .object) j.get("members") else null) ?? { // 键写错了（"packages": […]）：不然里面的包悄悄谁也找不到谁
        return known_keys(self, io.path.display(a, file), text, "basalt.workspace.jsonc", j, &workspace_keys);
    };
    if (!(ms == .array)) return;
    var member = false;
    for m in ms.array {
        if (m == .string and same_dir(self, io.path.join(a, dir, m.string), root_dir)) member = true;
    }
    if (!member) return;
    known_keys(self, io.path.display(a, file), text, "basalt.workspace.jsonc", j, &workspace_keys);
    const ov = j.get("overrides") ?? return;
    if (!(ov == .object)) {
        self.err("B001", io.path.display(a, file), 0, 0, "\"overrides\" must be an object");
        return;
    }
    self.ws_overrides = ov;
    self.ws_overrides_dir = dir;
    self.ws_overrides_file = io.path.display(a, file);
}

/// 工作区里有没有 import 的这个包：叫什么、从 pkg_dir 过去是哪条路。没写依赖的报错用，平时不走
pub fn in_workspace(
    @arena a: mem.Allocator, pkg_dir: []const u8, want: []const []const u8
) ?struct { name: []const u8, path: []const u8 } {
    const top = workspace_dir_of(a, if (pkg_dir.len == 0) "." else pkg_dir);
    if (top.len == 0) return null;
    const text = read_source(a, io.path.join(a, top, "basalt.workspace.jsonc")) catch return null;
    const all = json.parse(
        struct { members: []const []const u8 = &.{} },
        a,
        text,
        .{ .jsonc = true }
    ) catch return null;
    var name: []const u8 = "";
    var path: []const u8 = "";
    for m in all.members {
        const dir = io.path.join(a, top, m);
        const own = read_source(a, io.path.join(a, dir, "package.jsonc")) catch continue;
        const p = json.parse(struct { name: []const u8 = "" }, a, own, .{ .jsonc = true }) catch continue;
        if (p.name.len <= name.len or Program.name_prefix(want, p.name) == 0) continue;
        name = p.name;
        path = io.path.relative(a, io.path.absolute(a, if (pkg_dir.len == 0) "." else pkg_dir) catch return null, dir);
    }
    return if (name.len == 0) null else .{ .name, .path = path.replace(a, "\\", "/") };
}

// 从文件夹 start 往上找第一个有 basalt.workspace.jsonc 的文件夹（工作区的根）；没有是空串
pub fn workspace_dir_of(a: mem.Allocator, start: []const u8) []const u8 {
    var dir: []const u8 = io.path.absolute(a, start) catch return "";
    while (true) {
        if (is_file(io.path.join(a, dir, "basalt.workspace.jsonc"))) return dir;
        const up = io.path.parent(dir);
        if (up.len == 0 or up == dir) return "";
        dir = up;
    }
}

// "interrupts": ["WWDG", "PVD", …]：芯片的外设中断（IRQ0、IRQ1……）按编号排的名字（照芯片手册 / SVD，同 cortex-m-rt 的 device.x）；
// 名字要能当符号用、不和内核的异常重名；空着的编号写 ""（向量表里那格指到 DefaultHandler）
fn interrupts_config(self: *Program, shown: []const u8, v: json.Value) void {
    const a = self.al();
    if (!(v == .array)) {
        self.err(
            "B001", shown, 0, 0, "\"interrupts\" lists the chip's interrupt names by number: [\"WWDG\", \"PVD\", …]"
        );
        return;
    }
    if (v.array.len > 480)
        self.err(
            "B001", shown, 0, 0,
            fmt.alloc_print(a, $"\"interrupts\" has {v.array.len} entries; the NVIC has at most 480 (ARMv6-M 32)")
        ); // 按架构的上限构建时查
    for x in v.array {
        const name = if (x == .string) x.string else "?";
        if (name.len != 0
                and (!good_name(name)
                    or platform.cortex_m_exceptions[0..].contains(name)
                    or name == "DefaultHandler"
                    or name == "Reset")) {
            self.err(
                "B001", shown, 0, 0,
                fmt.alloc_print(
                    a,
                    $"interrupt name '{name}' must be a name usable in code and not a core exception's (\"\" leaves a number unused)"
                )
            );
            continue;
        }
        self.interrupts.push(a, name);
    }
}

/// 根包的 "app"：编出来的是一个给人双击打开的程序（只管 Windows 的 --release；build.md 第 4.8 节）
pub const App = struct {
    window: bool = false, // 窗口程序：打开时不带控制台的黑窗口
    icon: []const u8 = "" // .ico 文件的路径
};

// "app": { "window": true, "icon": "app.ico" }
fn app_config(self: *Program, shown: []const u8, dir: []const u8, v: json.Value) void {
    const a = self.al();
    const usage = "\"app\" is { \"window\": true, \"icon\": \"app.ico\" }: a program people open with a double click";
    if (!(v == .object)) return self.err("B001", shown, 0, 0, usage);
    for m in v.object {
        switch (m.key) {
            "window" => {
                if (!(m.value == .boolean)) return self.err("B001", shown, 0, 0, usage);
                self.app.window = m.value.boolean;
            },
            "icon" => {
                if (!(m.value == .string)) return self.err("B001", shown, 0, 0, usage);
                const path = io.path.join(a, dir, m.value.string);
                if (!io.exists(io.blocking(), path) or !path.ends_with(".ico"))
                    return self.err(
                        "B001", shown, 0, 0,
                        fmt.alloc_print(
                            a, $"the \"icon\" of \"app\" is a .ico file next to this one: can't find {m.value.string}"
                        )
                    );
                self.app.icon = path;
            },
            else => return self.err("B001", shown, 0, 0, usage)
        }
    }
}

// "memory": { "FLASH": { "origin": "0x0800_0000", "length": "256K" }, "RAM": { … } }（syntax.md 第 19.3 节）：起点、大小是数或者字符串
// （0x 开头的十六进制、可以带 _、大小可以带 K / M）；要有 FLASH（代码、常量、.data 的初值）和 RAM（.data、.bss、栈）
fn memory_config(self: *Program, shown: []const u8, m: json.Value) void {
    const a = self.al();
    const usage = "\"memory\" is { \"FLASH\": { \"origin\": \"0x0\", \"length\": \"256K\" }, \"RAM\": { \"origin\": \"0x2000_0000\", \"length\": \"64K\" } }";
    if (!(m == .object)) {
        self.err("B001", shown, 0, 0, usage);
        return;
    }
    for r in m.object {
        const origin = if (r.value == .object) (if (r.value.get("origin")) |v| mem_number(v) else null) else null;
        const length = if (r.value == .object) (if (r.value.get("length")) |v| mem_number(v) else null) else null;
        if (!good_name(r.key) or origin == null or length == null) {
            self.err("B001", shown, 0, 0, usage);
            return;
        }
        self.memory.push(a, .{ .name = r.key, .origin = origin, .length = length });
    }
    var flash = false;
    var ram = false;
    for r in self.memory.items {
        flash = flash or r.name == "FLASH";
        ram = ram or r.name == "RAM";
    }
    if (!flash or !ram)
        self.err(
            "B001", shown, 0, 0,
            "\"memory\" needs a \"FLASH\" region (code, constants) and a \"RAM\" region (variables, the stack)"
        );
}

// "c": { "sources": […], "include": […], "defines": { … }, "libs": […], "lib_dirs": […], "hooks": true, "libc": true, "dlopen": true, "modules": { … } }
fn c_config(self: *Program, id: u32, shown: []const u8, text: []const u8, c: json.Value) void {
    const a = self.al();
    if (!(c == .object)) {
        self.err("B001", shown, 0, 0, "\"c\" must be an object");
        return;
    }
    var cc = &self.packages.items[id].c;
    c_lists(self, id, shown, c);
    if (c.get("on")) |on| { // 只给某个平台的：名字同文件名里的标签
        if (!(on == .object)) return self.err("B001", shown, 0, 0, on_usage);
        for one in on.object {
            if (!is_tag(one.key) or !(one.value == .object)) {
                self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"\"on\" has '{one.key}': {on_usage}"));
                continue;
            }
            if (!self.packages.items[id].external)
                known_keys(self, shown, text, fmt.alloc_print(a, $"\"on\", \"{one.key}\""), one.value, &on_keys);
            if (tag_score(one.key, self.target) != null) c_lists(self, id, shown, one.value);
        }
    }
    if (c.get("optimize")) |o| {
        cc.fast = is_o2(o);
        if (!cc.fast and !(o == .string and o.string == "O0"))
            self.err(
                "B001", shown, 0, 0,
                "\"c\" has \"optimize\" as \"O2\" or \"O0\" (what a debug build does with this package's C and C++)"
            );
    }
    if (c.get("hooks")) |h| {
        if (!(h == .boolean)) self.err("B001", shown, 0, 0, "\"hooks\" must be true or false")
        else self.packages.items[id].hooks = h.boolean;
    }
    if (c.get("libc")) |h| {
        if (!(h == .boolean)) self.err("B001", shown, 0, 0, "\"libc\" must be true or false")
        else self.packages.items[id].libc = h.boolean;
    }
    if (c.get("dlopen")) |h| {
        if (!(h == .boolean)) self.err("B001", shown, 0, 0, "\"dlopen\" must be true or false")
        else self.packages.items[id].dlopen = h.boolean;
    }
    const ms = c.get("modules") ?? return;
    if (!(ms == .object)) {
        self.err("B001", shown, 0, 0, "\"modules\" must be an object: { \"name\": { \"headers\": […] } }");
        return;
    }
    for m in ms.object {
        if (!(m.value == .object) or !good_name(m.key)) {
            self.err("B001", shown, 0, 0, "a C module is \"name\": { \"headers\": […] } with a name usable in code");
            continue;
        }
        if (!self.packages.items[id].external)
            known_keys(self, shown, text, fmt.alloc_print(a, $"C module '{m.key}'"), m.value, &module_keys);
        self.packages.items[id].c_modules.push(a, .{
            .name = m.key,
            .headers = c_strings(self, shown, m.value, "headers", ""),
            .strip_prefix = c_strings(self, shown, m.value, "strip_prefix", ""),
            .link = c_strings(self, shown, m.value, "link", ""),
            .defines = c_defines(self, shown, m.value),
        });
    }
}

const on_usage = "each platform's own part of \"c\" is written \"on\": { \"windows\": { \"libs\": [\"gdi32\"] }, \"linux\": { … } }, named like the tag in a file name ('name.windows.bsl')";

// "c" 里的几样列表、"on" 里一个平台的：接在已经有的后面
fn c_lists(self: *Program, id: u32, shown: []const u8, c: json.Value) void {
    const a = self.al();
    const dir = self.packages.items[id].dir;
    var cc = &self.packages.items[id].c;
    cc.sources = [_][]const []const u8{ cc.sources, c_sources(self, shown, c, dir) }.concat(a);
    cc.include = [_][]const []const u8{ cc.include, c_strings(self, shown, c, "include", dir) }.concat(a);
    cc.libs = [_][]const []const u8{ cc.libs, c_strings(self, shown, c, "libs", "") }.concat(a);
    cc.lib_dirs = [_][]const []const u8{ cc.lib_dirs, c_strings(self, shown, c, "lib_dirs", dir) }.concat(a);
    cc.defines = [_][]const []const u8{ cc.defines, c_defines(self, shown, c) }.concat(a);
}

// "sources"：一个个写，或者用通配（"vendor/Jolt/**/*.cpp"，std.core.text.glob 的写法；"!…" 去掉前面配上的）——大的库一百多个源文件不用逐个列
// （2026-12-26 自己定的）。文件夹经 read_dir 列：里面多一个文件，构建的记录就对不上、会重编。配不上任何文件的报 B001
fn c_sources(self: *Program, shown: []const u8, obj: json.Value, dir: []const u8) [][]const u8 {
    const a = self.al();
    var rel = List([]const u8).init(a); // 相对包的目录
    for one in c_strings(self, shown, obj, "sources", "") {
        if (one.starts_with("!")) {
            var kept = List([]const u8).init(a);
            for s in rel.items { if (!glob(one[1..], s)) kept.push(s); }
            rel = kept;
        } else if (one.index_of_byte('*')) |star| {
            const before = rel.items.len;
            // 从头一个通配前面的那层文件夹开始找
            const cut = one[0..star].last_index_of("/") ?? 0;
            c_matching(a, &rel, dir, one[0..cut], one);
            if (rel.items.len == before)
                self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"\"sources\": nothing matches '{one}'"));
        } else {
            rel.push(one);
        }
    }
    var out = List([]const u8).init(a);
    for one in rel.items { out.push(io.path.absolute(a, io.path.join(a, dir, one)).!); }
    return out.to_owned_slice();
}

fn c_matching(a: mem.Allocator, out: *List([]const u8), root: []const u8, under: []const u8, pattern: []const u8) void {
    var names = List([]const u8).init(a);
    defer names.deinit();
    var dirs = List([]const u8).init(a);
    defer dirs.deinit();
    for e in read_dir(a, if (under.len == 0) root else io.path.join(a, root, under)) {
        if (e.name.starts_with(".") or e.name == "basalt-out") continue;
        const path = if (under.len == 0) e.name else fmt.alloc_print(a, $"{under}/{e.name}");
        if (e.is_dir) dirs.push(path) else if (glob(pattern, path)) names.push(path);
    }
    names.items.sort(); // 次序跟着名字：换一台机器链出来的一样
    dirs.items.sort();
    for n in names.items { out.push(n); }
    for n in dirs.items { c_matching(a, out, root, n, pattern); }
}

// "c" 里的一串字符串；dir 不空时是相对它的路径（规整成键）
fn c_strings(self: *Program, shown: []const u8, obj: json.Value, k: []const u8, dir: []const u8) [][]const u8 {
    const a = self.al();
    const v = obj.get(k) ?? return &.{};
    var out = List([]const u8).init(a);
    if (!(v == .array)) {
        self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"\"{k}\" must be a list of strings"));
        return &.{};
    }
    for x in v.array {
        if (!(x == .string)) {
            self.err("B001", shown, 0, 0, fmt.alloc_print(a, $"\"{k}\" must be a list of strings"));
            continue;
        }
        out.push(if (dir.len != 0) io.path.absolute(a, io.path.join(a, dir, x.string)).! else x.string);
    }
    return out.to_owned_slice();
}

// "defines": { "NAME": "value" | 数 | true / false } → NAME=value
fn c_defines(self: *Program, shown: []const u8, obj: json.Value) [][]const u8 {
    const a = self.al();
    const d = obj.get("defines") ?? return &.{};
    if (!(d == .object)) {
        self.err("B001", shown, 0, 0, "\"defines\" must be an object: { \"NAME\": \"value\" }");
        return &.{};
    }
    var out = List([]const u8).init(a);
    for e in d.object {
        const val = switch (e.value) {
            .string => |x| x,
            .boolean => |x| if (x) "1" else "0",
            .integer => |x| fmt.alloc_print(a, $"{x}"),
            .float => |x| fmt.alloc_print(a, $"{x}"),
            else => "",
        };
        out.push(fmt.alloc_print(a, $"{e.key}={val}"));
    }
    return out.to_owned_slice();
}

// 一个依赖：本地的 {"path"}，或者外部包的 {"url", "hash"}（可以再带 "dir"）。都写了的（同 Cargo）：旁边有那个文件夹就用它，
// 没有——这个包是从 GitHub 加过去的——用钉死的那一版
fn dep(self: *Program, owner: u32, dname: []const u8, spec: json.Value, base: []const u8, file: []const u8) u32 {
    const a = self.al();
    const p = spec.get("path");
    var url = spec.get("url");
    const hash = spec.get("hash");
    const sub = spec.get("dir");
    const shape_ok = spec == .object
        and (p != null or url != null)
        and (if (p != null) p == .string else true)
        and (if (url != null) url == .string else true);
    if (!shape_ok) {
        // "deps": { "std": "*" }：标准库跟着编译器，不用写
        if (dname == "std" or dname.starts_with("std.")) {
            self.err(
                "B001", file, 0, 0,
                fmt.alloc_print(a, $"'{dname}' comes with the compiler: every package has it, take it out of \"deps\"")
            );
            return no_unit;
        }
        self.err(
            "B001", file, 0, 0,
            fmt.alloc_print(
                a,
                $"dependency '{dname}' needs \"path\", or \"url\" and \"hash\" (or all of them: the folder when it's there)"
            )
        );
        return no_unit;
    }
    if (url != null and (hash == null or !(hash == .string))) {
        self.err(
            "B001", file, 0, 0,
            fmt.alloc_print(a, $"dependency '{dname}' has a \"url\" but no \"hash\" (basalt add writes both)")
        );
        return no_unit;
    }
    if (sub != null) {
        if (url == null or !(sub == .string) or !io.path.stays_inside(sub.string)) {
            self.err(
                "B001", file, 0, 0,
                fmt.alloc_print(
                    a,
                    $"dependency '{dname}': \"dir\" goes with \"url\" and names a folder inside the downloaded package (relative, no ..)"
                )
            );
            return no_unit;
        }
    }
    var ddir: []const u8 = if (p != null) io.path.absolute(a, io.path.join(a, base, p.string)).! else "";
    if (p != null and url != null and is_file(io.path.join(a, ddir, "package.jsonc"))) url = null;
    if (url != null) {
        ddir = hash_dir(a, self.store, hash.!.string);
        if (sub != null) ddir = io.path.join(a, ddir, sub.string);
    }
    const source: []const u8 = if (url != null) (if (sub != null) fmt.alloc_print(a, $"{url.string}#{sub.string}")
        else url.string)
        else "";
    for q in self.packages.items {
        for qd in q.deps.items {
            const d = &self.packages.items[qd.index];
            if (!(qd.name == dname)) continue;
            if ((url != null and d.external and d.source == source) or same_dir(self, d.dir, ddir)) continue;
            const want = if (url != null) source else io.path.display(a, ddir);
            self.err(
                "B004", file, 0, 0,
                fmt.alloc_print(
                    a,
                    $"package '{dname}' is required in two versions: '{q.name}' wants {io.path.display(a, d.source)}, '{self.packages.items[owner].name}' wants {want}; pick one in the root package's \"overrides\""
                )
            );
            return qd.index;
        }
    }
    if (url != null) {
        ddir = hash_dir(a, self.store, hash.!.string);
        if (ddir.len == 0 or !is_dir(ddir)) { // 仓库里还没有：下载（上层给的 fetcher）
            const fetcher = self.fetcher ?? {
                self.err(
                    "B002", file, 0, 0,
                    fmt.alloc_print(
                        a, $"dependency '{dname}' isn't in the package store yet (run 'basalt build' to download it)"
                    )
                );
                return no_unit;
            };
            io.eprintln($"basalt: fetching '{dname}' from {url.string}");
            io.blocking().make_path(self.store) catch {};
            var why: []const u8 = "";
            const got = fetcher.fetch(fetcher.ctx, a, self.store, url.string, hash.!.string, &why);
            if (got == null) {
                self.err("B002", file, 0, 0, fmt.alloc_print(a, $"dependency '{dname}': {why}"));
                return no_unit;
            }
            ddir = hash_dir(a, self.store, got);
        }
        if (sub != null) ddir = io.path.join(a, ddir, sub.string);
    }
    const d = load_package(self, ddir, false, .{ .file });
    if (d != no_unit and url != null) {
        self.packages.items[d].external = true;
        self.packages.items[d].source = source;
    }
    return d;
}

// ---------------------------------------------------------------- 测试

// "memory" 里的数：JSON 的数，或者字符串 "0x2000_0000"、"64K"、"1M"、"4096"
fn mem_number(v: json.Value) ?u64 {
    if (v == .integer) return if (v.integer >= 0) v.integer as u64 else null;
    if (!(v == .string)) return null;
    var t = v.string;
    var unit: u64 = 1;
    if (t.ends_with("K") or t.ends_with("k")) {
        unit = 1024;
        t = t[0..^1];
    } else if (t.ends_with("M") or t.ends_with("m")) {
        unit = 1024 * 1024;
        t = t[0..^1];
    }
    const hex = t.starts_with("0x") or t.starts_with("0X");
    const n = fmt.parse_int(u64, if (hex) t[2..] else t, if (hex) 16 else 10) catch return null;
    return n * unit;
}

test "裸机的内存：数和带单位的字符串" {
    try #expect(mem_number(.{ .string = "0x2000_0000" }).! == 0x2000_0000);
    try #expect(mem_number(.{ .string = "64K" }).! == 65536 and mem_number(.{ .string = "1M" }).! == 1048576);
    try #expect(mem_number(.{ .integer = 4096 }).! == 4096 and mem_number(.{ .string = "x" }) == null);
}

test "package.jsonc 的 schema（两个插件各带一份）和编译器认的键是同一套" {
    const fs = io.blocking();
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const repo = io.path.parent(io.path.parent(std_dir(a)));
    const mine = io.path.join(a, repo, "schemas/package.schema.json");
    if (!io.is_file(fs, mine)) return; // 装好的工具链里没有
    const text = try io.read_file(fs, a, mine);
    try #expect(text == try io.read_file(fs, a, io.path.join(a, repo, "editors/vscode/schemas/package.schema.json")));
    const j = try json.parse(json.Value, a, text, .{});
    const root = j.get("properties").!;
    for k in package_keys { try #expect(root.get(k) != null); }
    for k in about_keys { try #expect(root.get(k) != null); }
    try #expect(root.object.len == package_keys.len + about_keys.len);
    const c = root.get("c").!.get("properties").!;
    for k in c_keys { try #expect(c.get(k) != null); }
    try #expect(c.object.len == c_keys.len);
    const on = c.get("on").!.get("additionalProperties").!.get("properties").!;
    for k in on_keys { try #expect(on.get(k) != null); }
    try #expect(on.object.len == on_keys.len);
    const dep_shape = root.get("deps").!.get("additionalProperties").!.get("properties").!;
    for k in dep_keys { try #expect(dep_shape.get(k) != null); }
    const kinds = root.get("warnings").!.get("properties").!;
    for k in warning_kind_names { try #expect(kinds.get(k) != null); }
    try #expect(kinds.object.len == warning_kind_names.len);
}

test "package.jsonc：没人读的键是错、给相近的和别处的叫法；optimize 点名，标准库默认 O2" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try io.TempDir.create(testing.allocator(), "basalt-package-keys");
    defer dir.deinit();
    const fs = io.blocking();
    for name in ([_][]const u8{ "app", "phys" }) { try fs.make_path(dir.file(a, name)); }
    try io.write_file(fs, dir.file(a, "phys/package.jsonc"), "{ \"name\": \"phys\", \"c\": { \"optimize\": \"O2\" } }");
    try io.write_file(fs, dir.file(a, "phys/index.bsl"), "pub const n: u32 = 1;\n");
    const main = dir.file(a, "app/main.bsl");
    try io.write_file(fs, main, "import phys;\n\npub fn main() void {\n    _ = phys.n;\n}\n");
    const Told = struct { config: []const u8, says: []const []const u8 = &.{}, fast: [2]bool = .{ false, true } };
    for t in ([_]Told{ // fast：app、phys 的 C
        .{ .config = "\"license\": \"MIT\"" },
        .{
            .config = "\"dependencies\": {}",
            .says = &.{"package.jsonc has no \"dependencies\": did you mean \"deps\"?"}
        },
        .{ .config = "\"dlopen\": true", .says = &.{"\"dlopen\" goes inside \"c\": \"c\": { \"dlopen\": … }"} },
        .{ .config = "\"c\": { \"exclude\": [\"a.c\"] }", .says = &.{"goes into it with a '!'"} },
        .{ .config = "\"c\": { \"sourcs\": [] }", .says = &.{"\"c\" has no \"sourcs\": did you mean \"sources\"?"} },
        .{ .config = "\"optimize\": { \"phys\": \"O0\" }", .fast = .{ false, false } },
        .{ .config = "\"optimize\": { \"app\": \"O2\", \"*\": \"O0\", \"phys\": \"O2\" }", .fast = .{ true, true } },
        .{
            .config = "\"optimize\": { \"physx\": \"O2\", \"phys\": \"O3\" }",
            .says = &.{
                "this build has no package named \"physx\": did you mean \"phys\"?", "\"optimize\" is \"O2\" or \"O0\""
            }
        },
    }) {
        const text = fmt.alloc_print(
            a, $"{{ \"name\": \"app\", \"deps\": {{ \"phys\": {{ \"path\": \"../phys\" }} }}, {t.config} }}"
        );
        try io.write_file(fs, dir.file(a, "app/package.jsonc"), text);
        var p = Program.init(testing.allocator());
        defer p.deinit();
        _ = p.load(main);
        try #expect(p.diags.items.len == t.says.len);
        for d, i in p.diags.items, [0..) {
            try #expect(d.code == "B001" and d.message.contains(t.says[i]) and text[d.begin] == '"');
        }
        if (t.says.len != 0) continue;
        try #expect(optimizes(&p, 0) == t.fast[0] and optimizes_c(&p, 1) == t.fast[1]);
        const whole = t.config.contains("*");
        try #expect(optimizes(&p, p.std_package as u32) == !whole); // "*" 也管标准库
    }
}

test "依赖的 path 和 url 都写：旁边有就用它，没有的用下载的那份；下载的包按路径引的也算下载的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try io.TempDir.create(testing.allocator(), "basalt-path-and-url");
    defer dir.deinit();
    const fs = io.blocking();
    const digits = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const put: Fn([]const u8, []const u8) !void = |file, text| => {
        const at = dir.file(a, file);
        try fs.make_path(io.path.parent(at));
        try io.write_file(fs, at, text);
    };
    const pinned = fmt.alloc_print(
        a, $"\"url\": \"https://example.com/mono.tar.gz\", \"hash\": \"{hash_prefix}{digits}\""
    );
    const geo = "{ \"name\": \"geo\", \"deps\": { \"num\": { \"path\": \"../num\" } } }";
    for root in [_][]const u8{ "near", "store/" ++ digits } {
        try put(fmt.alloc_print(a, $"{root}/geo/package.jsonc"), geo);
        try put(fmt.alloc_print(a, $"{root}/geo/index.bsl"), "import num;\n\npub const two: u32 = num.one * 2;\n");
        try put(fmt.alloc_print(a, $"{root}/num/package.jsonc"), "{ \"name\": \"num\" }");
        try put(fmt.alloc_print(a, $"{root}/num/index.bsl"), "pub const one: u32 = 1;\n");
    }
    try put("app/main.bsl", "import geo;\nimport num;\n\npub fn main() void {\n    _ = geo.two + num.one;\n}\n");
    for near in [_]bool{ true, false } {
        try put(
            "app/package.jsonc",
            fmt.alloc_print(
                a,
                $"{{ \"name\": \"app\", \"deps\": {{ \"geo\": {{ \"path\": \"../{if (near) "near" else "gone"}/geo\", {pinned}, \"dir\": \"geo\" }}, \"num\": {{ \"path\": \"../{if (near) "near" else "gone"}/num\", {pinned}, \"dir\": \"num\" }} }} }}"
            )
        );
        var p = Program.init(testing.allocator());
        defer p.deinit();
        p.store = dir.file(a, "store");
        _ = p.load(dir.file(a, "app/main.bsl"));
        for d in p.diags.items { io.eprintln($"{d.message}"); }
        try #expect(p.diags.items.len == 0);
        var seen: u32 = 0;
        for x in p.packages.items {
            if (x.name != "geo" and x.name != "num") continue;
            seen += 1;
            try #expect(x.external != near and x.dir.contains(if (near) "/near/" else "/store/"));
        }
        try #expect(seen == 2);
    }
}
