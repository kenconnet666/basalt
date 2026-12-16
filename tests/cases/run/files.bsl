// 文件（std.md 第 3.3 节，阻塞版的 Io）：建目录、写 / 读整个文件、按偏移读写、追加、stat、touch、原子替换、列目录、改名、删除、
// 连着建几层（make_path）、删整棵树（delete_tree）、递归列出文件（walk）、在不在（exists / is_dir / is_file）；
// 错误映射到 FsError（不存在、已经有了）；路径是 UTF-8（中文文件名）
// #output: read hello world 11
// #output: at world! 12
// #output: append hello world! more 17
// #output: stat 17 false true
// #output: touch true 17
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

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    const dir = "basalt-files-test";
    fs.delete("basalt-files-test/a.txt") catch {};
    fs.delete("basalt-files-test/b.txt") catch {};
    fs.delete("basalt-files-test/文件.txt") catch {};
    fs.delete(dir) catch {};
    fs.make_dir(dir) catch |err| return err;

    io.write_file(fs, "basalt-files-test/a.txt", "hello world") catch |err| return err;
    const text = io.read_file(fs, a, "basalt-files-test/a.txt") catch |err| return err;
    io.println($"read {text} {text.len}");

    const f = fs.open("basalt-files-test/a.txt", .{ .write = true }) catch |err| { mem.free(a, text); return err; };
    _ = fs.write_at(f, "!", 11) catch |err| { mem.free(a, text); return err; };
    var buf: [32]u8 = undefined;
    const n = fs.read_at(f, &buf, 6) catch |err| { mem.free(a, text); return err; };
    fs.close(f);
    io.println($"at {buf[0..n]} 12");

    const g = fs.open("basalt-files-test/a.txt", .{ .read = false, .append = true }) catch |err| { mem.free(a, text); return err; };
    g.write_all(fs, " more") catch |err| { mem.free(a, text); return err; };
    g.close(fs);
    const t2 = io.read_file(fs, a, "basalt-files-test/a.txt") catch |err| { mem.free(a, text); return err; };
    io.println($"append {t2} {t2.len}");

    const st = fs.stat("basalt-files-test/a.txt") catch |err| { mem.free(a, t2); mem.free(a, text); return err; };
    const ds = fs.stat(dir) catch |err| { mem.free(a, t2); mem.free(a, text); return err; };
    io.println($"stat {st.size} {st.is_dir} {ds.is_dir and st.modified_ns > 0}");
    fs.touch("basalt-files-test/a.txt") catch |err| { mem.free(a, t2); mem.free(a, text); return err; }; // 只改修改时间：不早于原来的，内容不动
    const st2 = fs.stat("basalt-files-test/a.txt") catch |err| { mem.free(a, t2); mem.free(a, text); return err; };
    io.println($"touch {st2.modified_ns >= st.modified_ns} {st2.size}");

    io.write_file(fs, "basalt-files-test/b.txt", "old") catch |err| { mem.free(a, t2); mem.free(a, text); return err; };
    io.write_atomic(fs, a, "basalt-files-test/b.txt", "new contents") catch |err| { mem.free(a, t2); mem.free(a, text); return err; };
    const t3 = io.read_file(fs, a, "basalt-files-test/b.txt") catch |err| { mem.free(a, t2); mem.free(a, text); return err; };
    io.println($"atomic {t3}");

    io.write_file(fs, "basalt-files-test/文件.txt", "中文") catch |err| { mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    const entries = fs.read_dir(a, dir) catch |err| { mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    sort.sort_by(a, entries, less) catch |err| { io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    io.println($"dir {entries.len} {entries[0].name} {entries[1].name} {entries[2].name}");

    const e1 = if (fs.open("basalt-files-test/none.txt", .{})) |_| "opened" else |e| #error_name(e);
    const e2 = if (fs.open("basalt-files-test/a.txt", .{ .write = true, .create = true, .exclusive = true })) |_| "opened" else |e| #error_name(e);
    const e3 = if (fs.stat("basalt-files-test/none.txt")) |_| "found" else |e| #error_name(e);
    io.println($"errors {e1} {e2} {e3}");

    fs.rename("basalt-files-test/文件.txt", "basalt-files-test/c.txt") catch |err| { io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    fs.delete("basalt-files-test/a.txt") catch |err| { io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    fs.delete("basalt-files-test/b.txt") catch |err| { io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    fs.delete("basalt-files-test/c.txt") catch |err| { io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    fs.delete(dir) catch |err| { io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    const gone = if (fs.stat(dir)) |_| "still there" else |e| #error_name(e);
    io.println($"cleaned {gone}");

    // 绝对路径里的 . 和 ..、混着的 / 和 \：同一个文件（Windows 上加了 \\?\ 以后系统不管，要 std 自己去掉）
    const cwd = process.cwd(a) catch |err| { io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    var cut: usize = 0;
    for ch, i in cwd, [0..) {
        if (ch == '/' or ch == '\\') cut = i;
    }
    io.write_file(fs, "basalt-files-dots.txt", "dots") catch |err| { mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    const odd = fmt.alloc_print(a, $"{cwd}/./../{cwd[cut + 1 ..]}//basalt-files-dots.txt") catch |err| { fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    const t4 = io.read_file(fs, a, odd) catch |err| { mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    io.println($"dots {t4 == "dots"}");

    // make_path 连着建几层（已经有了不算错）、delete_tree 删整棵树（不在了不算错）
    fs.make_path("basalt-files-tree/x/y/z") catch |err| { mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    fs.make_path("basalt-files-tree/x/y") catch |err| { mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    io.write_file(fs, "basalt-files-tree/x/y/z/deep.txt", "deep") catch |err| { mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    io.write_file(fs, "basalt-files-tree/x/top.txt", "top") catch |err| { mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    const made = (fs.stat("basalt-files-tree/x/y/z") catch |err| { mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; }).is_dir;
    fs.make_path("basalt-files-tree/x/.hidden") catch |err| { mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    io.write_file(fs, "basalt-files-tree/x/.hidden/skip.txt", "skip") catch |err| { mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    const all = io.walk(fs, a, "basalt-files-tree", null) catch |err| { mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; }; // 相对的路径、按字节排好
    const shown = io.walk(fs, a, "basalt-files-tree", |e| => e.is_dir and e.name.starts_with(".")) catch |err| { io.free_walk(a, all); mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; }; // . 开头的文件夹不进去
    const kinds = [_]bool{ io.exists(fs, "basalt-files-tree/x"), io.is_dir(fs, "basalt-files-tree/x"), io.is_file(fs, "basalt-files-tree/x"), io.exists(fs, "basalt-files-tree/none") };
    io.println($"walk {all.len} {all[0]} {all[^1]} {shown.len} {kinds[0]} {kinds[1]} {kinds[2]} {kinds[3]}");
    fs.delete_tree(a, "basalt-files-tree") catch |err| { io.free_walk(a, shown); io.free_walk(a, all); mem.free(a, t4); mem.free(a, odd); fs.delete("basalt-files-dots.txt") catch {}; mem.free(a, cwd); io.free_dir(a, entries); mem.free(a, t3); mem.free(a, t2); mem.free(a, text); return err; };
    const tree_gone = if (fs.stat("basalt-files-tree")) |_| "still there" else |e| #error_name(e);
    const again = if (fs.delete_tree(a, "basalt-files-tree")) |_| "ok" else |e| #error_name(e);
    io.println($"tree {made} {tree_gone} {again}");
    io.free_walk(a, shown);
    io.free_walk(a, all);
    mem.free(a, t4);
    mem.free(a, odd);
    fs.delete("basalt-files-dots.txt") catch {};
    mem.free(a, cwd);
    io.free_dir(a, entries);
    mem.free(a, t3);
    mem.free(a, t2);
    mem.free(a, text);
}
