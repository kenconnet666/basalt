//*
文档的文本模型（移植自 C++ 引擎的 src/text/buffer/buffer.{h,cpp}）：rope + 版本 + 补丁历史（锚点懒变换）+ 事务撤销 + 行尾
+ 外部修改按差异合成一次编辑。不碰界面：编辑器、LSP 同步、语法解析都建在它上面。
不是线程安全的：在一个线程上改；别的线程要读就拿 text().clone() 的快照（O(1)）。

    var b = try Buffer.init(a, "hello");
    // 用完后调用 b.deinit()，提前返回也要释放。
    _ = try b.edit_one(5, 5, " world", .{ .kind = .typing });   // 返回这次的补丁（活到下一次编辑）
    var at = b.anchor(3, .right);                               // 锚点：经补丁链懒变换到当前版本
    _ = b.resolve(at);
    if (try b.undo()) |sel| { var s = sel; s.deinit(a); }       // 撤销一步，给回要恢复的选区

和 C++ 不同的（自己定的）：缓冲区存着分配器（每次编辑都要分配）；C++ 的两个 resolve 分成 resolve（不改锚点）和 rebase（把锚点挪到当前版本）；
undo / redo 给回的选区归调用方 deinit；changes_since 给回的补丁归调用方 deinit。
*//

import std.core.mem;
import std.core.time;
import std.core.{List};
import engine.text.sum_tree.{Bias};
import engine.text.patch.{Patch, Edit, map_edits};
import engine.text.rope.{Rope};
import engine.text.selection.{Selection, SelectionSet};
import std.core.text.diff;

// 存盘时的行尾。读入时 "\r\n"（和单独的 '\r'）一律换成 '\n'，多数是哪种就记哪种
pub const LineEnding = enum(u8) { lf, crlf };

// 把当前文字里的 [start, end) 换成 text
pub const TextEdit = struct {
    start: usize = 0,
    end: usize = 0,
    text: []const u8 = "",
};

// 撤销时怎么合并：连续打字、连续删除在 300 ms 内、同一个词里的合成一步撤销
pub const EditKind = enum(u8) { other, typing, deleting };

pub const EditOptions = struct {
    kind: EditKind = .other,
    before: ?*const SelectionSet = null, // 编辑前的选区：撤销时恢复
    after: ?*const SelectionSet = null, // 编辑后的选区：重做时恢复（不给时用 before 经补丁变换）
    time_ms: u64 = 0, // 0 = 现在（测试里给定）
};

// 锚点：某个版本里的一个位置 + 偏向。按需经补丁链变换到当前版本（rebase 把结果记回锚点）
pub const Anchor = struct {
    version: u64 = 0,
    offset: usize = 0,
    bias: Bias = .left,
};

const merge_window_ms: u64 = 300; // 连续打字合成一步撤销的时间窗（同 Zed）

// 一次 edit 调用：各段的补丁、换掉的、换上的文字（文字是自己的一份）
const Step = struct {
    edits: List(Edit) = .{},
    removed: List([]u8) = .{},
    inserted: List([]u8) = .{},

    fn deinit(self: *Step, a: mem.Allocator) void {
        for s in self.removed.items { mem.free(a, s); }
        for s in self.inserted.items { mem.free(a, s); }
        self.edits.deinit(a);
        self.removed.deinit(a);
        self.inserted.deinit(a);
    }
};

const Transaction = struct {
    id: u64,
    steps: List(Step) = .{},
    before: ?SelectionSet = null,
    after: ?SelectionSet = null,
    time_ms: u64,
    kind: EditKind,
    closed: bool,

    fn deinit(self: *Transaction, a: mem.Allocator) void {
        for *s in self.steps.items { s.deinit(a); }
        self.steps.deinit(a);
        if (self.before) |*s| s.deinit(a);
        if (self.after) |*s| s.deinit(a);
    }

    // 编辑后的选区换成 s（s 交给事务）
    fn set_after(self: *Transaction, a: mem.Allocator, s: SelectionSet) void {
        if (self.after) |*old| old.deinit(a);
        self.after = s;
    }
};

pub const Buffer = struct {
    a: mem.Allocator,
    rope: Rope = .{},
    version: u64 = 0, // 每次编辑（含撤销、重做、重新读入）加一
    line_ending: LineEnding = .lf,
    last: Patch = .{},
    // 版本历史：第 v 版到 v+1 版的段是 history[starts[v - base], starts[v - base + 1])
    base: u64 = 0,
    history: List(Edit) = .{},
    starts: List(usize) = .{},
    undo_stack: List(Transaction) = .{},
    redo_stack: List(Transaction) = .{},
    next_transaction: u64 = 1,
    saved_transaction: u64 = 0, // 存盘时撤销栈顶的事务（0 = 空栈）

    // 读入：换行统一成 '\n'，记下行尾
    pub fn init(a: mem.Allocator, text_in: []const u8) mem.Error!Buffer {
        var b = Buffer{ .a };
        b.starts.push(a, 0) catch |err| { b.deinit(); return err; };
        if (text_in.index_of_byte('\r') == null) {
            b.rope = Rope.from_text(a, null, text_in);
            const exit_value: mem.Error!Buffer = b;
            if (exit_value) |_| {} else |_| { b.deinit(); }
            return exit_value;
        }
        var normalized: List(u8) = .{};
        b.line_ending = normalize_line_endings(a, text_in, &normalized) catch |err| { normalized.deinit(a); b.deinit(); return err; };
        b.rope = Rope.from_text(a, null, normalized.items);
        const outcome: mem.Error!Buffer = b;
        normalized.deinit(a);
        if (outcome) |_| {} else |_| { b.deinit(); }
        return outcome;
    }

    pub fn deinit(self: *Buffer) void {
        const a = self.a;
        self.rope.deinit(a);
        self.last.deinit(a);
        self.history.deinit(a);
        self.starts.deinit(a);
        for *t in self.undo_stack.items { t.deinit(a); }
        self.undo_stack.deinit(a);
        for *t in self.redo_stack.items { t.deinit(a); }
        self.redo_stack.deinit(a);
    }

    pub fn text(self: *const Buffer) *const Rope {
        return &self.rope;
    }

    pub fn size(self: *const Buffer) usize {
        return self.rope.size();
    }

    // 存盘用的文字（换回记下的行尾；调用方 mem.free）
    pub fn save_text(self: *const Buffer, a: mem.Allocator) mem.Error![]u8 {
        if (self.line_ending == .lf) return self.rope.to_string(a);
        var out: List(u8) = .{};
        var c = self.rope.chunks(0);
        const run_save_text: Fn() mem.Error![]u8 = || => {
            while (c.valid()) : (c.next()) {
                const v = c.text();
                var pos: usize = 0;
                while (pos < v.len) {
                    const nl = v[pos..].index_of_byte('\n') orelse {
                        out.append_slice(a, v[pos..]) catch |err| return err;
                        break;
                    };
                    out.append_slice(a, v[pos .. pos + nl]) catch |err| return err;
                    out.append_slice(a, "\r\n") catch |err| return err;
                    pos += nl + 1;
                }
            }
            return out.to_owned_slice(a);
        };
        const outcome = run_save_text();
        c.deinit(a);
        if (outcome) |_| {} else |_| { out.deinit(a); }
        return outcome;
    }

    // ------------------------------------------------------------ 编辑

    // 一组编辑（按位置排好、互不重叠，坐标都是编辑前的），返回这次的补丁（活到下一次编辑）
    pub fn edit(self: *Buffer, edits: []const TextEdit, options: EditOptions) mem.Error!*const Patch {
        const a = self.a;
        var any = false;
        for e in edits {
            if (e.start != e.end or e.text.len != 0) any = true;
        }
        if (!any) {
            self.last.deinit(a);
            self.last = .{};
            return &self.last;
        }
        var step = Step{};
        const run_edit: Fn() mem.Error!*const Patch = || => {
            _ = self.apply(edits, &step) catch |err| return err;
            const now = if (options.time_ms != 0) options.time_ms else time.Instant.now().ns / 1000000;
            for *t in self.redo_stack.items { t.deinit(a); }
            self.redo_stack.clear();
            if (!(self.try_merge(&step, options, now) catch |err| return err)) {
                var t = Transaction{ .id = self.next_transaction, .time_ms = now, .kind = options.kind, .closed = options.kind == .other };
                self.next_transaction += 1;
                if (options.before) |b| t.before = b.clone(a) catch |err| { t.deinit(a); return err; };
                t.steps.push(a, mem.replace(&step, .{})) catch |err| { t.deinit(a); return err; }; // 步交给事务
                self.undo_stack.push(a, t) catch |err| { t.deinit(a); return err; };
            }
            const t = &self.undo_stack.items[^1];
            if (options.after) |af| {
                t.set_after(a, af.clone(a) catch |err| return err);
            } else if (options.before) |b| {
                var s = b.clone(a) catch |err| return err;
                s.transform(a, &self.last, .right) catch |err| { s.deinit(a); return err; };
                t.set_after(a, s);
            } else if (t.after) |*af| {
                af.transform(a, &self.last, .right) catch |err| return err;
            }
            return &self.last;
        };
        const outcome = run_edit();
        if (outcome) |_| {} else |_| { step.deinit(a); }
        return outcome;
    }

    pub fn edit_one(self: *Buffer, start: usize, end: usize, s: []const u8, options: EditOptions) mem.Error!*const Patch {
        const one = [_]TextEdit{.{ .start, .end, .text = s }};
        return self.edit(one[0..], options);
    }

    // 外部改了文件：按行比出差异，作为一次编辑（可以撤销），锚点和选区照常跟着走
    pub fn reload(self: *Buffer, new_text_in: []const u8) mem.Error!*const Patch {
        const a = self.a;
        var normalized: List(u8) = .{};
        var new_text = new_text_in;
        var ending = LineEnding.lf;
        if (new_text.index_of_byte('\r') != null) {
            ending = normalize_line_endings(a, new_text, &normalized) catch |err| { normalized.deinit(a); return err; };
            new_text = normalized.items;
        }
        const old = self.rope.to_string(a);
        const hunks = diff.edits(a, old, new_text, .histogram) catch |err| { mem.free(a, old); normalized.deinit(a); return err; };
        var edits: List(TextEdit) = .{};
        const run_reload: Fn() mem.Error!*const Patch = || => {
            for e in hunks { (edits.push(a, .{ .start = e.old_start, .end = e.old_end, .text = new_text[e.new_start..e.new_end] }) catch |err| return err); }
            self.close_transaction();
            const p = self.edit(edits.items, .{}) catch |err| return err;
            self.close_transaction();
            self.line_ending = ending;
            return p;
        };
        const outcome = run_reload();
        edits.deinit(a);
        mem.free(a, hunks);
        mem.free(a, old);
        normalized.deinit(a);
        return outcome;
    }

    // 从 version 到现在的补丁（组合起来的，调用方 deinit）；version 太旧（历史被丢掉了）时给空
    pub fn changes_since(self: *const Buffer, a: mem.Allocator, version: u64) mem.Error!Patch {
        var acc = Patch{};
        if (version < self.base or version >= self.version) { const outcome: mem.Error!Patch = acc; if (outcome) |_| {} else |_| { acc.deinit(a); } return outcome; };
        var v = version;
        while (v < self.version) : (v += 1) {
            var step = Patch.init(a, self.edits_of(v)) catch |err| { acc.deinit(a); return err; };
            const next = acc.compose(a, &step) catch |err| { step.deinit(a); acc.deinit(a);
                return err; };
            acc.deinit(a);
            acc = next;
            step.deinit(a);
        }
        const outcome: mem.Error!Patch = acc;
        if (outcome) |_| {} else |_| { acc.deinit(a); }
        return outcome;
    }

    // 第 v 版到 v+1 版的段
    fn edits_of(self: *const Buffer, v: u64) []const Edit {
        const i = (v - self.base) as usize;
        return self.history.items[self.starts.items[i]..self.starts.items[i + 1]];
    }

    // ------------------------------------------------------------ 锚点

    pub fn anchor(self: *const Buffer, offset: usize, bias: Bias) Anchor {
        return .{ .version = self.version, .offset, .bias };
    }

    // 锚点在当前版本里的位置
    pub fn resolve(self: *const Buffer, at: Anchor) usize {
        var offset = at.offset;
        var v = #max(at.version, self.base);
        while (v < self.version) : (v += 1) offset = map_edits(self.edits_of(v), offset, at.bias);
        return #min(offset, self.rope.size());
    }

    // 同上，并把结果记回锚点（下次只用之后的补丁）
    pub fn rebase(self: *const Buffer, at: *Anchor) usize {
        const offset = self.resolve(at.*);
        at.version = self.version;
        at.offset = offset;
        return offset;
    }

    // ------------------------------------------------------------ 撤销

    // 之后的编辑不再并进当前这一步（光标移动、失去焦点时调）
    pub fn close_transaction(self: *Buffer) void {
        if (self.undo_stack.items.len > 0) self.undo_stack.items[^1].closed = true;
    }

    // 撤销一步，返回要恢复的选区（归调用方 deinit；没有可撤销的是 null）
    pub fn undo(self: *Buffer) mem.Error!?SelectionSet {
        const a = self.a;
        var t = self.undo_stack.pop() orelse return null;
        var inverse: List(TextEdit) = .{};
        var k = t.steps.items.len;
        while (k > 0) {
            k -= 1;
            const step = &t.steps.items[k];
            inverse.clear();
            for e, i in step.edits.items, [0..) { (inverse.push(a, .{ .start = e.new_start, .end = e.new_end, .text = step.removed.items[i] }) catch |err| { inverse.deinit(a); t.deinit(a); return err; }); }
            _ = self.apply(inverse.items, null) catch |err| { inverse.deinit(a); t.deinit(a); return err; };
        }
        self.close_transaction(); // 撤销后再打字不并进下面那一步
        var restore = if (t.before) |*b| (b.clone(a) catch |err| { inverse.deinit(a); t.deinit(a); return err; }) else cursor_at(a, &t.steps.items[0], false) catch |err| { inverse.deinit(a); t.deinit(a); return err; };
        t.closed = true;
        self.redo_stack.push(a, t) catch |err| { restore.deinit(a); inverse.deinit(a); t.deinit(a); return err; };
        const outcome: mem.Error!?SelectionSet = restore;
        if (outcome) |_| {} else |_| { restore.deinit(a); }
        inverse.deinit(a);
        if (outcome) |_| {} else |_| { t.deinit(a); }
        return outcome;
    }

    // 重做一步，返回要恢复的选区（归调用方 deinit；没有可重做的是 null）
    pub fn redo(self: *Buffer) mem.Error!?SelectionSet {
        const a = self.a;
        var t = self.redo_stack.pop() orelse return null;
        var forward: List(TextEdit) = .{};
        for *step in t.steps.items {
            forward.clear();
            for e, i in step.edits.items, [0..) { (forward.push(a, .{ .start = e.old_start, .end = e.old_end, .text = step.inserted.items[i] }) catch |err| { forward.deinit(a); t.deinit(a); return err; }); }
            _ = self.apply(forward.items, null) catch |err| { forward.deinit(a); t.deinit(a); return err; };
        }
        var restore = if (t.after) |*s| (s.clone(a) catch |err| { forward.deinit(a); t.deinit(a); return err; }) else cursor_at(a, &t.steps.items[^1], true) catch |err| { forward.deinit(a); t.deinit(a); return err; };
        self.undo_stack.push(a, t) catch |err| { restore.deinit(a); forward.deinit(a); t.deinit(a); return err; };
        const outcome: mem.Error!?SelectionSet = restore;
        if (outcome) |_| {} else |_| { restore.deinit(a); }
        forward.deinit(a);
        if (outcome) |_| {} else |_| { t.deinit(a); }
        return outcome;
    }

    pub fn can_undo(self: *const Buffer) bool {
        return self.undo_stack.items.len > 0;
    }

    pub fn can_redo(self: *const Buffer) bool {
        return self.redo_stack.items.len > 0;
    }

    // 存盘了：之后 modified() 按撤销栈判断是否回到了存盘时的样子
    pub fn mark_saved(self: *Buffer) void {
        self.saved_transaction = self.top_transaction();
        self.close_transaction();
    }

    pub fn modified(self: *const Buffer) bool {
        return self.top_transaction() != self.saved_transaction;
    }

    fn top_transaction(self: *const Buffer) u64 {
        return if (self.undo_stack.items.len == 0) 0 else self.undo_stack.items[^1].id;
    }

    // ------------------------------------------------------------ 里面的

    // 改 rope、记补丁和版本；record 不空时记下换掉、换上的文字；返回这次的补丁
    fn apply(self: *Buffer, edits: []const TextEdit, record: ?*Step) mem.Error!*const Patch {
        const a = self.a;
        var out: List(Edit) = .{};
        const run_apply: Fn() mem.Error!*const Patch = || => {
            var delta: i64 = 0;
            var prev_end: usize = 0;
            for e in edits {
                if (e.start > e.end or e.end > self.rope.size() or e.start < prev_end) #panic("buffer: edits out of order or out of the text");
                prev_end = e.end;
                if (e.start == e.end and e.text.len == 0) continue;
                const ns = ((e.start as i64) + delta) as usize;
                out.push(a, .{ .old_start = e.start, .old_end = e.end, .new_start = ns, .new_end = ns + e.text.len }) catch |err| return err;
                delta += (e.text.len as i64) - ((e.end - e.start) as i64);
                if (record) |r| {
                    r.removed.push(a, self.rope.text(a, e.start, e.end)) catch |err| return err;
                    r.inserted.push(a, mem.dupe(a, u8, e.text) catch |err| return err) catch |err| return err;
                }
            }
            var i = edits.len;
            while (i > 0) { // 从后往前改，前面的坐标不变
                i -= 1;
                self.rope.replace(a, edits[i].start, edits[i].end, edits[i].text);
            }
            if (record) |r| r.edits = out.clone(a) catch |err| return err;
            self.history.append_slice(a, out.items) catch |err| return err;
            self.starts.push(a, self.history.items.len) catch |err| return err;
            self.version += 1;
            self.last.deinit(a);
            self.last = .{ .edits = out };
            return &self.last;
        };
        const outcome = run_apply();
        if (outcome) |_| {} else |_| { out.deinit(a); }
        return outcome;
    }

    // 能并进撤销栈顶的事务就并进去（step 交给它：多光标的另存一步，单个的接到上一步上、step 放掉），返回并了没有
    fn try_merge(self: *Buffer, step: *Step, options: EditOptions, now: u64) mem.Error!bool {
        const a = self.a;
        if (self.undo_stack.items.len == 0 or options.kind == .other) return false;
        const t = &self.undo_stack.items[^1];
        if (t.closed or t.kind != options.kind or t.id == self.saved_transaction or now < t.time_ms or now - t.time_ms > merge_window_ms) return false;
        const last = &t.steps.items[^1];
        if (last.edits.items.len != step.edits.items.len) return false;
        if (options.kind == .typing) { // 新的词开头（非单词字符之后打单词字符）另起一步
            const prev = last.inserted.items[0];
            const next = step.inserted.items[0];
            if (prev.len == 0 or next.len == 0 or (is_word(next[0]) and !is_word(prev[^1]))) return false;
        }
        // 每个光标都要接着上一步的位置（新的段的旧坐标 = 上一步的新坐标）
        for n, i in step.edits.items, [0..) {
            const l = last.edits.items[i];
            const ok = if (options.kind == .typing) n.old_start == n.old_end and n.old_start == l.new_end else n.new_len() == 0 and l.new_len() == 0 and (n.old_end == l.new_start or n.old_start == l.new_start);
            if (!ok) return false;
        }
        t.time_ms = now;
        if (step.edits.items.len > 1) { // 多光标：并进同一个事务，各步分开存
            t.steps.push(a, mem.replace(step, .{})) catch |err| return err;
            return true;
        }
        const l = &last.edits.items[0];
        const n = step.edits.items[0];
        if (options.kind == .typing) {
            l.new_end = n.new_end;
            join_into(a, &last.inserted.items[0], last.inserted.items[0], step.inserted.items[0]) catch |err| return err;
        } else if (n.old_end == l.new_start) { // 退格：删的在上一步前面
            l.* = .{ .old_start = n.old_start, .old_end = l.old_end, .new_start = n.old_start, .new_end = n.old_start };
            join_into(a, &last.removed.items[0], step.removed.items[0], last.removed.items[0]) catch |err| return err;
        } else { // 向后删：删的在上一步后面
            l.old_end += n.old_len();
            join_into(a, &last.removed.items[0], last.removed.items[0], step.removed.items[0]) catch |err| return err;
        }
        step.deinit(a);
        step.* = .{};
        return true;
    }
};

// slot 换成 x ++ y（新分配；原来的放掉）
fn join_into(a: mem.Allocator, slot: *[]u8, x: []const u8, y: []const u8) mem.Error!void {
    const joined = mem.alloc(a, u8, x.len + y.len) catch |err| return err;
    mem.copy(joined[0..x.len], x);
    mem.copy(joined[x.len..], y);
    mem.free(a, slot.*);
    slot.* = joined;
}

// 撤销 / 重做没记选区时：每段编辑前（after = false）/ 后的位置各一个光标
fn cursor_at(a: mem.Allocator, step: *const Step, after: bool) mem.Error!SelectionSet {
    var list: List(Selection) = .{};
    for e in step.edits.items { (list.push(a, Selection.cursor(if (after) e.new_end else e.old_end)) catch |err| { list.deinit(a); return err; }); }
    const outcome: mem.Error!SelectionSet = SelectionSet.of(a, list.items);
    list.deinit(a);
    return outcome;
}

// 打字合并时算“同一个词”：字母、数字、下划线和非 ASCII 的字
fn is_word(c: u8) bool {
    return c >= 0x80 or (c >= '0' and c <= '9') or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

// 换行统一成 '\n' 写进 out，返回原来多数用的行尾（读文件、粘贴时用）
pub fn normalize_line_endings(a: mem.Allocator, in: []const u8, out: *List(u8)) mem.Error!LineEnding {
    out.clear();
    var crlf: usize = 0;
    var newlines: usize = 0;
    var i: usize = 0;
    while (i < in.len) : (i += 1) {
        const c = in[i];
        if (c == '\n') newlines += 1;
        if (c != '\r') {
            out.push(a, c) catch |err| return err;
            continue;
        }
        out.push(a, '\n') catch |err| return err;
        if (i + 1 < in.len and in[i + 1] == '\n') {
            crlf += 1;
            newlines += 1;
            i += 1;
        }
    }
    return if (crlf > newlines - crlf) .crlf else .lf;
}
