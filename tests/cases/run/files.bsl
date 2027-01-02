// 文件（std.md 第 3.3 节，阻塞版的 Io）：建目录、写 / 读整个文件、按偏移读写、追加、stat、touch、原子替换、列目录、改名、删除、
// 连着建几层（make_path）、删整棵树（delete_tree）、递归列出文件（walk）、在不在（exists / is_dir / is_file）；
// 错误映射到 anyerror（不存在、已经有了）；路径是 UTF-8（中文文件名）
// #output: read hello world 11
// #output: at world! 12
// #output: append hello world! more 17
// #output: stat 17 false true
// #output: touch true 17
// #output: back true true
// #output: atomic new contents
// #output: dir 3 a.txt b.txt 文件.txt
// #output: errors not_found already_exists not_found
// #output: cleaned not_found
// #output: dots true
// #output: walk 3 x/.hidden/skip.txt x/y/z/deep.txt 2 true true false false
// #output: tree true not_found ok
import std.io;
import std.io.process;
import std.core.fmt;
import std.core.mem;
import std.core.sort;

fn less(x: *const io.DirEntry, y: *const io.DirEntry) bool {
    return mem.less(x.name, y.name);
}

@allow(.deinit) pub fn main() !void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    const dir = "basalt-files-test";
    fs.delete("basalt-files-test/a.txt") catch {};
    fs.delete("basalt-files-test/b.txt") catch {};
    fs.delete("basalt-files-test/文件.txt") catch {};
    fs.delete(dir) catch {};
    try fs.make_dir(dir);

    try io.write_file(fs, "basalt-files-test/a.txt", "hello world");
    const text = try io.read_file(fs, a, "basalt-files-test/a.txt");
    defer mem.free(a, text);
    io.println($"read {text} {text.len}");

    const f = try fs.open("basalt-files-test/a.txt", .{ .write = true });
    _ = try fs.write_at(f, "!", 11);
    var buf: [32]u8 = undefined;
    const n = try fs.read_at(f, &buf, 6);
    fs.close(f);
    io.println($"at {buf[0..n]} 12");

    const g = try fs.open("basalt-files-test/a.txt", .{ .read = false, .append = true });
    try g.write_all(fs, " more");
    g.close(fs);
    const t2 = try io.read_file(fs, a, "basalt-files-test/a.txt");
    defer mem.free(a, t2);
    io.println($"append {t2} {t2.len}");

    const st = try fs.stat("basalt-files-test/a.txt");
    const ds = try fs.stat(dir);
    io.println($"stat {st.size} {st.is_dir} {ds.is_dir and st.modified_ns > 0}");
    try fs.touch("basalt-files-test/a.txt"); // 只改修改时间：不早于原来的，内容不动
    const st2 = try fs.stat("basalt-files-test/a.txt");
    io.println($"touch {st2.modified_ns >= st.modified_ns} {st2.size}");
    try fs.touch("basalt-files-test/a.txt", 1234567890123456700); // 改成哪一刻
    const back = (try fs.stat("basalt-files-test/a.txt")).modified_ns;
    var early: i64 = -1_000_000_100; // 1970 年以前的、文件夹也行（WASI 的时间没有负的）
    if (fs.touch(dir, early)) |_| early = (try fs.stat(dir)).modified_ns else |_| {}
    // 有的文件系统只记到秒、不认 1970 年以前（WSL 的 /mnt/c）：记得多细比多细
    io.println($"back {1234567890123456700 - back in [0..1_000_000_000)} {early in .{ 0, -1_000_000_100, -2_000_000_000 }}");

    try io.write_file(fs, "basalt-files-test/b.txt", "old");
    try io.write_atomic(fs, a, "basalt-files-test/b.txt", "new contents");
    const t3 = try io.read_file(fs, a, "basalt-files-test/b.txt");
    defer mem.free(a, t3);
    io.println($"atomic {t3}");

    try io.write_file(fs, "basalt-files-test/文件.txt", "中文");
    const entries = try fs.read_dir(a, dir);
    defer io.free_dir(a, entries);
    sort.sort_by(a, entries, less);
    io.println($"dir {entries.len} {entries[0].name} {entries[1].name} {entries[2].name}");

    const e1 = if (fs.open("basalt-files-test/none.txt", .{})) |_| "opened" else |e| #error_name(e);
    const e2 = if (fs.open("basalt-files-test/a.txt", .{ .write = true, .create = true, .exclusive = true })) |_| "opened" else |e| #error_name(e);
    const e3 = if (fs.stat("basalt-files-test/none.txt")) |_| "found" else |e| #error_name(e);
    io.println($"errors {e1} {e2} {e3}");

    try fs.rename("basalt-files-test/文件.txt", "basalt-files-test/c.txt");
    try fs.delete("basalt-files-test/a.txt");
    try fs.delete("basalt-files-test/b.txt");
    try fs.delete("basalt-files-test/c.txt");
    try fs.delete(dir);
    const gone = if (fs.stat(dir)) |_| "still there" else |e| #error_name(e);
    io.println($"cleaned {gone}");

    // 绝对路径里的 . 和 ..、混着的 / 和 \：同一个文件（Windows 上加了 \\?\ 以后系统不管，要 std 自己去掉）
    const cwd = try process.cwd(a);
    defer mem.free(a, cwd);
    var cut: usize = 0;
    for ch, i in cwd, [0..) {
        if (ch == '/' or ch == '\\') cut = i;
    }
    try io.write_file(fs, "basalt-files-dots.txt", "dots");
    defer fs.delete("basalt-files-dots.txt") catch {};
    const odd = fmt.alloc_print(a, $"{cwd}/./../{cwd[cut + 1 ..]}//basalt-files-dots.txt");
    defer mem.free(a, odd);
    const t4 = try io.read_file(fs, a, odd);
    defer mem.free(a, t4);
    io.println($"dots {t4 == "dots"}");

    // make_path 连着建几层（已经有了不算错）、delete_tree 删整棵树（不在了不算错）
    try fs.make_path("basalt-files-tree/x/y/z");
    try fs.make_path("basalt-files-tree/x/y");
    try io.write_file(fs, "basalt-files-tree/x/y/z/deep.txt", "deep");
    try io.write_file(fs, "basalt-files-tree/x/top.txt", "top");
    const made = (try fs.stat("basalt-files-tree/x/y/z")).is_dir;
    try fs.make_path("basalt-files-tree/x/.hidden");
    try io.write_file(fs, "basalt-files-tree/x/.hidden/skip.txt", "skip");
    const all = try io.walk(fs, a, "basalt-files-tree", null); // 相对的路径、按字节排好
    defer io.free_walk(a, all);
    const shown = try io.walk(fs, a, "basalt-files-tree", |e| => e.is_dir and e.name.starts_with(".")); // . 开头的文件夹不进去
    defer io.free_walk(a, shown);
    const kinds = [_]bool{ io.exists(fs, "basalt-files-tree/x"), io.is_dir(fs, "basalt-files-tree/x"), io.is_file(fs, "basalt-files-tree/x"), io.exists(fs, "basalt-files-tree/none") };
    io.println($"walk {all.len} {all[0]} {all[^1]} {shown.len} {kinds[0]} {kinds[1]} {kinds[2]} {kinds[3]}");
    try fs.delete_tree(a, "basalt-files-tree");
    const tree_gone = if (fs.stat("basalt-files-tree")) |_| "still there" else |e| #error_name(e);
    const again = if (fs.delete_tree(a, "basalt-files-tree")) |_| "ok" else |e| #error_name(e);
    io.println($"tree {made} {tree_gone} {again}");
}
// #not: wasm32（WASI 的沙箱只看得到 --dir 给的目录：宿主的绝对路径、往上的 .. 出不去；放在最后：上面的行号不变）
