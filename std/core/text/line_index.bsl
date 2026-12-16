//*
行表 text.LineIndex（std.md 第 5 节；2026-12-13 从编译器里抽出来的：诊断、文档注释、LSP、MCP 各写过一份）：
一份文字每行开头的字节偏移，偏移和行、列互换。行、列都从 1 数（同编译器的诊断）；列按码点数（中文一个字一列）。
LSP 要的从 0 数、按 UTF-16 码元数的列在 std.lsp.Text 上，它用这里的 line_starts。

    const ix = try text.LineIndex.init(arena, src);   // 行表从 arena 分配（别的分配器：mem.free(a, ix.starts) 放）
    const line = ix.line_of(off);              // 偏移在第几行
    const col = ix.col_of(off);                // 第几列
    const s = ix.line_text(line);              // 这一行，不含换行（\r\n 的 \r 也不含）
    const n = ix.count();                      // 有几行：换行的个数加一（结尾的换行后面算一个空行）

偏移超过末尾的当末尾。只按 \n 分行（\r\n 也是；单独的 \r 不算换行，同编译器的词法）。
是个看的东西（同 std.lsp.Text）：不带 deinit，复制它不复制行表；文字不拷，要活得比行表长（自己定的：多半在 arena 里、
到处传着看，带 deinit 的话每个拿到它的地方都要管放）。
*//

import std.core.mem;
import std.core.collections.{List};

// 每行开头的字节偏移，第一个是 0
pub fn line_starts(a: mem.Allocator, s: []const u8) mem.Error![]u32 {
    var out: List(u32) = .{};
    const outcome: mem.Error![]u32 = finish: {
        out.push(a, 0) catch |err| break :finish err;
        for (s, 0..) |c, i| {
            if (c == '\n') (out.push(a, (i + 1) as u32) catch |err| break :finish err);
        }
        break :finish out.to_owned_slice(a);
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

pub const LineIndex = struct {
    text: []const u8,
    starts: []const u32, // line_starts 的结果

    // 行表从 a 分配
    pub fn init(a: mem.Allocator, s: []const u8) mem.Error!LineIndex {
        return .{ .text = s, .starts = line_starts(a, s) catch |err| return err };
    }

    pub fn count(self: LineIndex) u32 {
        return self.starts.len as u32;
    }

    // 偏移在第几行（从 1 数）
    pub fn line_of(self: LineIndex, offset: u32) u32 {
        var lo: usize = 0;
        var hi = self.starts.len;
        while (lo < hi) { // 第一个开头 > offset 的行
            const mid = lo + (hi - lo) / 2;
            if (self.starts[mid] <= offset) lo = mid + 1 else hi = mid;
        }
        return lo as u32;
    }

    // 偏移在第几列（从 1 数，按码点）
    pub fn col_of(self: LineIndex, offset: u32) u32 {
        const begin = self.starts[self.line_of(offset) - 1];
        var col: u32 = 1;
        for (self.text[begin..#min(offset as usize, self.text.len)]) |c| {
            if (c & 0xC0 != 0x80) col += 1;
        }
        return col;
    }

    // 第 line 行开头的偏移；超过最后一行的是文字的末尾
    pub fn line_start(self: LineIndex, line: u32) u32 {
        if (line == 0) return 0;
        return if (line <= self.starts.len) self.starts[line - 1] else self.text.len as u32;
    }

    // 第 line 行，不含换行；没有这一行是空的
    pub fn line_text(self: LineIndex, line: u32) []const u8 {
        if (line == 0 or line > self.starts.len) return "";
        const begin = self.starts[line - 1];
        var end: usize = if (line < self.starts.len) (self.starts[line] - 1) as usize else self.text.len;
        if (end > begin and self.text[end - 1] == '\r') end -= 1;
        return self.text[begin..end];
    }
};

import std.core.testing;

test "text.LineIndex：偏移和行列互换" {
    const a = testing.allocator();
    const src = "ab\r\n中文x\n\nend";
    const ix = LineIndex.init(a, src) catch |err| return err;
    #expect(ix.count() == 4 and ix.starts[1] == 4) catch |err| { mem.free(a, ix.starts); return err; };
    #expect(ix.line_of(0) == 1 and ix.line_of(3) == 1 and ix.line_of(4) == 2 and ix.line_of(1000) == 4) catch |err| { mem.free(a, ix.starts); return err; };
    #expect(ix.col_of(10) == 3) catch |err| { mem.free(a, ix.starts); return err; }; // “中文”两个码点之后
    #expect(ix.line_text(1) == "ab" and ix.line_text(2) == "中文x" and ix.line_text(3) == "" and ix.line_text(4) == "end") catch |err| { mem.free(a, ix.starts); return err; };
    #expect(ix.line_text(0) == "" and ix.line_text(5) == "") catch |err| { mem.free(a, ix.starts); return err; };
    #expect(ix.line_start(3) == 12 and ix.line_start(9) == src.len) catch |err| { mem.free(a, ix.starts); return err; };
    const one = LineIndex.init(a, "") catch |err| { mem.free(a, ix.starts); return err; };
    #expect(one.count() == 1 and one.line_of(0) == 1 and one.line_text(1) == "") catch |err| { mem.free(a, one.starts); mem.free(a, ix.starts); return err; };
    mem.free(a, one.starts);
    mem.free(a, ix.starts);
}
