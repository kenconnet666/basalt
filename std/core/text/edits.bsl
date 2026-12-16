//*
对一段文字的一批改动（std.md 第 5 节，第十五批；照 JS 的 magic-string）：按原文的字节位置记下插入、替换、删除，最后一次应用；
改动之间位置不受影响（都按原文算），还能把原文的位置换算成改完以后的（诊断、源码映射用）。格式化、basalt fix、代码生成都是这个样子。

    var e = text.Edits.init(src);
    // 用完后调用 e.deinit(a)，提前返回也要释放。
    try e.replace(a, 4, 7, "let");               // 原文 [4, 7) 换成 "let"
    try e.insert(a, 0, "// 生成的\n");            // 原文 0 处插入（同一处插几次按插的先后）
    try e.remove(a, 20, 25);
    const out = try e.apply(a);                  // 结果从 a 分配；改动有重叠的报 error.overlap
    const at = e.new_pos(30);                    // 原文第 30 个字节改完以后在哪

插入、替换的文字不拷（只记切片，不偷偷分配）：要活到 apply 以后。
*//

import std.core.mem;
import std.core.collections.{List};

// 改动重叠、位置越界，加上要不到内存（mem.Error 的那个）
pub const EditsError = error{ overlap, out_of_range, out_of_memory };

// 一处改动：原文 [start, end) 换成 text（插入是 start == end）
pub const Edit = struct {
    start: usize,
    end: usize,
    text: []const u8,
    seq: usize, // 记下的先后：同一处的插入按它排
};

pub const Edits = struct {
    src: []const u8,
    list: List(Edit) = .{},

    pub fn init(src: []const u8) Edits {
        return .{ .src };
    }

    pub fn deinit(self: *Edits, a: mem.Allocator) void {
        self.list.deinit(a);
    }

    // 原文 at 处插入 text（同一处插几次按插的先后）
    pub fn insert(self: *Edits, a: mem.Allocator, at: usize, text: []const u8) EditsError!void {
        return self.replace(a, at, at, text);
    }

    // 原文 [start, end) 换成 text
    pub fn replace(self: *Edits, a: mem.Allocator, start: usize, end: usize, text: []const u8) EditsError!void {
        if (start > end or end > self.src.len) return error.out_of_range;
        self.list.push(a, .{ .start, .end, .text, .seq = self.list.len() }) catch |err| return err;
    }

    // 删掉原文 [start, end)
    pub fn remove(self: *Edits, a: mem.Allocator, start: usize, end: usize) EditsError!void {
        return self.replace(a, start, end, "");
    }

    // 按位置排好（同一处的按记下的先后）
    fn sorted(self: *Edits) void {
        self.list.as_slice().sort_by(before);
    }

    // 应用全部改动，结果从 a 分配；两处改动的原文范围重叠（插入落在别的替换的中间也算）报 error.overlap
    pub fn apply(self: *Edits, a: mem.Allocator) EditsError![]u8 {
        self.sorted();
        const es = self.list.as_slice();
        var n = self.src.len;
        for (es, 0..) |e, i| {
            if (i > 0 and e.start < es[i - 1].end) return error.overlap;
            n = n - (e.end - e.start) + e.text.len;
        }
        const out = mem.alloc(a, u8, n) catch |err| return err;
        var from: usize = 0; // 原文拷到哪了
        var to: usize = 0;
        for (es) |e| {
            mem.copy(out[to .. to + (e.start - from)], self.src[from..e.start]);
            to += e.start - from;
            mem.copy(out[to .. to + e.text.len], e.text);
            to += e.text.len;
            from = e.end;
        }
        mem.copy(out[to..], self.src[from..]);
        return out;
    }

    // 原文的位置 old 改完以后在哪：前面的改动的长度差都加上；落在被替换、删掉的范围里的算到替换后的文字后面。
    // 同一处的插入算在 old 前面（old 是那里原来的字节）
    pub fn new_pos(self: *Edits, old: usize) usize {
        self.sorted();
        var pos = old;
        for (self.list.as_slice()) |e| {
            if (e.start > old) break;
            if (e.end <= old) {
                pos = pos + e.text.len - (e.end - e.start);
            } else { // old 在 [start, end) 里
                return pos - (old - e.start) + e.text.len;
            }
        }
        return pos;
    }
};

// 按原文的位置排；同一处的插入排在从那里开始的替换前面（插在被替换的文字前头），插入之间按记下的先后
fn before(x: *const Edit, y: *const Edit) bool {
    if (x.start != y.start) return x.start < y.start;
    const xi = x.start == x.end;
    const yi = y.start == y.end;
    if (xi != yi) return xi;
    return x.seq < y.seq;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "改动：替换、插入、删除一次应用，位置都按原文" {
    const a = testing.allocator();
    const src = "var x = 1;\nvar y = 2;\n";
    var e = Edits.init(src);
    e.replace(a, 0, 3, "const") catch |err| { e.deinit(a); return err; };
    e.replace(a, 11, 14, "const") catch |err| { e.deinit(a); return err; };
    e.insert(a, 0, "// 生成的\n") catch |err| { e.deinit(a); return err; };
    e.insert(a, 0, "// 第二行\n") catch |err| { e.deinit(a); return err; }; // 同一处：按插的先后
    e.remove(a, 9, 10) catch |err| { e.deinit(a); return err; }; // 第一行的分号
    const out = e.apply(a) catch |err| { e.deinit(a); return err; };
    const failed_with: ?anyerror = finish: {
        #expect(out == "// 生成的\n// 第二行\nconst x = 1\nconst y = 2;\n") catch |err| break :finish err;
        // 原文的 y（第 15 个字节）：前面插了两行、两个 var 变成 const（各 +2）、删了一个分号（-1）
        #expect(e.new_pos(15) == 15 + "// 生成的\n// 第二行\n".len + 2 + 2 - 1) catch |err| break :finish err;
        #expect(e.new_pos(1) == "// 生成的\n// 第二行\n".len + "const".len) catch |err| break :finish err; // 被替换的范围里：算到替换后的后面
        break :finish null;
    };
    mem.free(a, out);
    e.deinit(a);
    if (failed_with) |failure| return failure;
}

test "改动：重叠的报错，越界的报错" {
    const a = testing.allocator();
    var e = Edits.init("abcdef");
    const failed_with: ?anyerror = finish: {
        e.replace(a, 1, 4, "x") catch |err| break :finish err;
        e.insert(a, 2, "y") catch |err| break :finish err; // 落在 [1, 4) 中间
        #expect_error(error.overlap, e.apply(a)) catch |err| break :finish err;
        #expect_error(error.out_of_range, e.replace(a, 5, 9, "")) catch |err| break :finish err;
        break :finish null;
    };
    e.deinit(a);
    if (failed_with) |failure| return failure;
}
