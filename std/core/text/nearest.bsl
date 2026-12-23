//*
最像的名字：名字拼错时报错里那句“是不是想写 …”（自己写，界限照 rustc 的 find_best_match_for_name、
TypeScript 的 getSpellingSuggestion）。

    var n = text.Nearest.to("widht");
    for f in fields { n.offer(f.name); }
    if (n.found()) |name| { … }          // "width"

怎么算像：只差大小写的最像；不然看编辑距离（加、删、改一个字，或者相邻两个字对调，各算 1），不超过名字长度的三分之一
（3～5 个字的名字差 1，6～8 个字的差 2……）。一两个字的名字只认大小写不同的：差一个字的到处都是。
一样近的：不比 name 短的优先（漏打一个字比多打一个字常见：printn 是 println 不是 print），再取字典序小的——
结果不跟着候选给的先后变（候选常是从哈希表里遍历出来的）。按字节算，名字都是 ASCII 时就是按字；超过 64 字节的名字不比。
*//

import .ascii;

/// 编辑距离：x 变成 y 最少几步（加、删、改一个字节，或者相邻两个对调）。有一边超过 64 字节时给 max(u32)
pub fn edit_distance(x: []const u8, y: []const u8) u32 {
    if (x.len > longest or y.len > longest) return 0xffffffff;
    // 三行滚着用：before 是上上行（对调要看它）
    var rows: [3][longest + 1]u32 = undefined;
    var before: usize = 0;
    var prev: usize = 1;
    var row: usize = 2;
    for j in [0 .. y.len + 1) { rows[prev][j] = j as u32; }
    for cx, i in x, [0..) {
        rows[row][0] = (i + 1) as u32;
        for cy, j in y, [0..) {
            var d = #min(rows[prev][j + 1] + 1, rows[row][j] + 1);
            d = #min(d, rows[prev][j] + (if (cx == cy) 0 else 1));
            if (i > 0 and j > 0 and cx == y[j - 1] and x[i - 1] == cy) d = #min(d, rows[before][j - 1] + 1);
            rows[row][j + 1] = d;
        }
        const spare = before;
        before = prev;
        prev = row;
        row = spare;
    }
    return rows[prev][y.len];
}

const longest = 64;

fn less(x: []const u8, y: []const u8) bool {
    for c, i in x, [0..) {
        if (i == y.len) return false;
        if (c != y[i]) return c < y[i];
    }
    return x.len < y.len;
}

/// 一个个给候选，留下和 name 最像的那个
pub const Nearest = struct {
    name: []const u8,
    best: []const u8 = "",
    distance: u32 = 0xffffffff, // best 离 name 多远；只差大小写的算 0

    pub fn to(name: []const u8) Nearest {
        return .{ .name };
    }

    /// 最多差几个字还算像
    pub fn limit(self: *const Nearest) u32 {
        return if (self.name.len < 3) 0 else (self.name.len / 3) as u32;
    }

    pub fn offer(self: *Nearest, candidate: []const u8) void {
        if (candidate.len == 0 or candidate == self.name) return;
        if (ascii.eql_ignore_case(candidate, self.name)) {
            if (self.distance != 0 or less(candidate, self.best)) self.best = candidate;
            self.distance = 0;
            return;
        }
        const most = self.limit();
        const apart = if (candidate.len > self.name.len) candidate.len - self.name.len
            else self.name.len - candidate.len;
        if (apart > most) return; // 长度就差得比界限多：不用算
        const d = edit_distance(self.name, candidate);
        if (d > most or d > self.distance) return;
        if (d == self.distance) {
            const short = candidate.len < self.name.len;
            const best_short = self.best.len < self.name.len;
            if (short != best_short) { if (short) return; } else if (!less(candidate, self.best)) return;
        }
        self.best = candidate;
        self.distance = d;
    }

    pub fn found(self: *const Nearest) ?[]const u8 {
        return if (self.best.len == 0) null else self.best;
    }
};

// ---------------------------------------------------------------- 测试

test "编辑距离：加、删、改、相邻对调各算 1" {
    try #expect(edit_distance("", "") == 0 and edit_distance("abc", "") == 3 and edit_distance("", "ab") == 2);
    try #expect(edit_distance("kitten", "sitting") == 3 and edit_distance("flaw", "lawn") == 2);
    try #expect(edit_distance("widht", "width") == 1 and edit_distance("coutn", "count") == 1);
    try #expect(edit_distance("ab", "ba") == 1 and edit_distance("abc", "cab") == 2);
    try #expect(edit_distance("push", "pussh") == 1 and edit_distance("printn", "println") == 1);
    var long: [65]u8 = undefined;
    for *c in &long { c.* = 'a'; }
    try #expect(edit_distance(&long, "a") == 0xffffffff and edit_distance(long[0..64], long[0..63]) == 1);
}

test "最像的名字：界限跟着名字的长度，只差大小写的最像，一样近的按固定的规矩挑" {
    var n = Nearest.to("widht");
    for c in ([_][]const u8{ "x", "y", "height", "width", "widths" }) { n.offer(c); }
    try #expect(n.found().! == "width" and n.distance == 1);

    var far = Nearest.to("count");
    for c in ([_][]const u8{ "total", "mount", "counter", "amount" }) { far.offer(c); }
    try #expect(far.found().! == "mount"); // counter 差 2，5 个字的名字只让差 1

    var none = Nearest.to("frobnicate");
    for c in ([_][]const u8{ "init", "deinit", "push", "frobnicate" }) { none.offer(c); } // 自己不算
    try #expect(none.found() == null);

    var short = Nearest.to("i"); // 一两个字的：差一个字的到处都是，只认大小写
    for c in ([_][]const u8{ "j", "k", "ix" }) { short.offer(c); }
    try #expect(short.found() == null);
    short.offer("I");
    try #expect(short.found().! == "I");

    var cased = Nearest.to("Println");
    for c in ([_][]const u8{ "printn", "println", "print" }) { cased.offer(c); }
    try #expect(cased.found().! == "println" and cased.distance == 0);

    var tie = Nearest.to("lenght");
    for c in ([_][]const u8{ "length", "lengths" }) { tie.offer(c); }
    try #expect(tie.found().! == "length");

    // 一样近的：不比它短的优先，再按字典序；先后不管
    for order in ([_][3][]const u8{ .{ "print", "println", "printf" }, .{ "println", "printf", "print" } }) {
        var t = Nearest.to("printn");
        for c in order { t.offer(c); }
        try #expect(t.found().! == "printf"); // printf、println 都是改 / 加一个字：取字典序小的；print 比它短，排后面
    }
    var only_short = Nearest.to("pussh");
    only_short.offer("push");
    try #expect(only_short.found().! == "push");
}
