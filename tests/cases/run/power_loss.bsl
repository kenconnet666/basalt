// 断电的模拟（io.SimIo.power_loss）：一个追加写日志的键值库，每条带校验；落过盘（File.sync）的断电后还在，没落的、写了半条的丢掉
// #test
// #output: 6 passed, 0 failed
// #not: wasm32（模拟的 Io 要切栈，wasm 没有）
import std.io;
import std.core.mem;
import std.core.testing;
import std.core.hash.{crc32};
import std.core.collections.{HashMap, List};

const Store = struct {
    a: mem.Allocator,
    fs: io.Io,
    file: io.File,
    map: HashMap([]const u8, []const u8) = .{},
    end: usize = 0, // 日志里好的部分到哪

    fn open(a: mem.Allocator, fs: io.Io, path: []const u8) !Store {
        const file = try io.File.open(fs, path, .{ .write = true, .create = true });
        errdefer file.close(fs);
        var s = Store{ .a, .fs, .file };
        const all = try file.read_all(fs, a);
        defer mem.free(a, all);
        while (s.record(all[s.end..])) |n| s.end += n;
        try file.set_len(fs, s.end); // 断电时写了半条的
        return s;
    }

    fn close(self: *Store) void {
        var it = self.map.iter();
        while (it.next()) |e| {
            mem.free(self.a, e.key);
            mem.free(self.a, e.value);
        }
        self.map.deinit(self.a);
        self.file.close(self.fs);
    }

    // 开头的一条（校验、键长、值长、键、值）放进表里，返回它多长；不完整、校验不对的是 null
    fn record(self: *Store, log: []const u8) ?usize {
        if (log.len < 12) return null;
        const k = mem.int_at(u32, log, 4, .little) as usize;
        const n = 12 + k + mem.int_at(u32, log, 8, .little);
        if (n > log.len or crc32(log[4..n]) != mem.int_at(u32, log, 0, .little)) return null;
        self.keep(log[12 .. 12 + k], log[12 + k .. n]);
        return n;
    }

    fn keep(self: *Store, k: []const u8, v: []const u8) void {
        const value = mem.dupe(self.a, u8, v);
        if (self.map.get_ptr(k)) |old| {
            mem.free(self.a, old.*);
            old.* = value;
        } else self.map.put(self.a, mem.dupe(self.a, u8, k), value);
    }

    fn put(self: *Store, k: []const u8, v: []const u8) !void {
        var rec = List(u8).init(self.a);
        defer rec.deinit();
        rec.append_int(u32, 0, .little);
        rec.append_int(u32, k.len as u32, .little);
        rec.append_int(u32, v.len as u32, .little);
        rec.append_slice(k);
        rec.append_slice(v);
        mem.write(u32, rec.items.ptr, crc32(rec.items[4..]), .little);
        try self.file.write_at(self.fs, rec.items, self.end);
        self.end += rec.items.len;
        self.keep(k, v);
    }
};

fn lose_unsynced(sim: *io.SimIo, a: mem.Allocator) !void {
    const fs = sim.io();
    var s = try Store.open(a, fs, "kv.log");
    try s.put("ada", "36");
    try s.put("bob", "41");
    try s.file.sync(fs);
    try s.put("ada", "37"); // 没落盘
    try #expect(s.map.get("ada").! == "37");
    s.close();
    sim.power_loss();

    var t = try Store.open(a, fs, "kv.log");
    defer t.close();
    try #expect(t.map.len() == 2 and t.map.get("ada").! == "36" and t.map.get("bob").! == "41");
}

test "落过盘的断电后还在，之后写的丢掉" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    try sim.run(lose_unsynced, .{ &sim, a });
}

fn half_record(fs: io.Io, a: mem.Allocator) !void {
    var s = try Store.open(a, fs, "kv.log");
    try s.put("ada", "36");
    const good = s.end;
    try s.put("bob", "41");
    try s.file.set_len(fs, s.end - 1); // 只写进去一部分
    s.close();
    var t = try Store.open(a, fs, "kv.log");
    defer t.close();
    try #expect(t.map.len() == 1 and t.end == good and try t.file.len(fs) == good);
    try t.put("eve", "9"); // 接着写，再打开都在
    var u = try Store.open(a, fs, "kv.log");
    defer u.close();
    try #expect(u.map.len() == 2 and u.map.get("eve").! == "9");
}

test "写了半条的截掉，接着能写" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    try sim.run(half_record, .{ sim.io(), a });
}

fn full_disk(sim: *io.SimIo, a: mem.Allocator) !void {
    const fs = sim.io();
    var s = try Store.open(a, fs, "kv.log");
    defer s.close();
    sim.inject(.{ .op = .sync, .path = "kv", .err = error.no_space });
    try #expect_error(error.no_space, s.file.sync(fs));
    try s.file.sync(fs); // 只失败一次
}

fn replaced(sim: *io.SimIo, a: mem.Allocator) !void {
    const fs = sim.io();
    try io.write_atomic(fs, a, "safe.txt", "old", true);
    try io.write_atomic(fs, a, "safe.txt", "new", true);
    try io.write_atomic(fs, a, "fast.txt", "old", true);
    try io.write_atomic(fs, a, "fast.txt", "new"); // 换没换上去、内容到没到盘上，都说不准
    sim.power_loss();
    try #expect(sim.file_data("safe.txt").! == "new");
}

test "write_atomic 要先落盘才经得住断电" {
    const a = testing.allocator();
    var old: u32 = 0;
    var empty: u32 = 0;
    for seed in [0 as u64..40) {
        var sim = io.SimIo.init(a, .{ .seed });
        defer sim.deinit();
        try sim.run(replaced, .{ &sim, a });
        const now = sim.file_data("fast.txt").!;
        if (now == "old") old += 1 else if (now != "new") empty += 1;
    }
    try #expect(old != 0 and empty != 0);
}

// 新建、改名、删除：没落到文件夹上的，断电以后只有前面几步在
fn renamed(sim: *io.SimIo, out: *List(u8)) !void {
    const fs = sim.io();
    try fs.make_path("d");
    for name in [_][]const u8{ "d/a", "d/b" } {
        const f = try fs.create(name);
        defer f.close(fs);
        try f.write_all(fs, name);
        try f.sync(fs);
    }
    try fs.sync_dir("d");
    try fs.rename("d/a", "d/c"); // 一
    try fs.delete("d/b"); // 二
    try fs.rename("d/c", "d/b"); // 三
    sim.power_loss();
    for name in [_][]const u8{ "d/a", "d/b", "d/c" } {
        if (sim.file_data(name)) |x| out.print($"{name[2..]}={x[2..]} ");
    }
}

test "改名、删除没落到文件夹上：断电以后是走到其中某一步的样子，先后不乱；fs.sync_dir 以后都在" {
    const a = testing.allocator();
    var seen: [4]u32 = #splat([4]u32, 0);
    for seed in [0 as u64..60) {
        var sim = io.SimIo.init(a, .{ .seed });
        defer sim.deinit();
        var out = List(u8).init(a);
        defer out.deinit();
        try sim.run(renamed, .{ &sim, &out });
        const steps = [_][]const u8{ "a=a b=b ", "b=b c=a ", "c=a ", "b=a " };
        const at = steps.index_where(|s| => s == out.items) ?? return error.out_of_order;
        seen[at] += 1;
        if (seed == 0) try #expect(at == 0);
    }
    try #expect(seen.all(|n| => n != 0));
}

test "落盘会失败：故障能注入" {
    const a = testing.allocator();
    var sim = io.SimIo.init(a, .{});
    defer sim.deinit();
    try sim.run(full_disk, .{ &sim, a });
}

// 十六个扇区写成 'a' 落盘，再全改成 'b'（多写四个）、不落盘；断电以后每个扇区是哪个字
@allow(.deinit) fn torn(sim: *io.SimIo, out: *[20]u8) !void {
    const fs = sim.io();
    const f = try fs.open("raw", .{ .read = true, .write = true, .create = true });
    try f.write_at(fs, &#splat([512 * 16]u8, 'a'), 0);
    try f.sync(fs);
    try f.write_at(fs, &#splat([512 * 20]u8, 'b'), 0);
    sim.power_loss();
    const now = sim.file_data("raw").!;
    try #expect(now.len == 512 * 16 or now.len == 512 * 20);
    out.fill('-');
    for i in [0..now.len / 512) {
        const one = now[i * 512..(i + 1) * 512];
        try #expect(one.all(|c| => c == one[0])); // 一个扇区要么整个是新的，要么整个是旧的
        out[i] = if (one[0] == 0) '0' else one[0];
    }
}

test "种子不是 0 的照真的盘：没落盘的扇区有的写上了有的没有，长度也是；同一个种子每次一样；种子是 0 时全没了" {
    const a = testing.allocator();
    var mixed: u32 = 0;
    for seed in [0 as u64..40) {
        var seen: [2][20]u8 = undefined;
        for *s in &seen {
            var sim = io.SimIo.init(a, .{ .seed });
            defer sim.deinit();
            try sim.run(torn, .{ &sim, s });
        }
        try #expect(seen[0][0..].eql(seen[1][0..]));
        const first = seen[0][0..16];
        if (seed == 0) try #expect(first.all(|c| => c == 'a') and seen[0][16] == '-');
        if (first.contains("a") and first.contains("b")) mixed += 1;
    }
    try #expect(mixed >= 38);
}
