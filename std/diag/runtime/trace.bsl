// 错误返回追踪（syntax.md 第 10.2 节；release 档也记）。记录编译器提供的静态文件名和函数名；
// 每线程只保留最后 32 处，测试和模糊测试复用线程时由运行时重置。
import .output.{Buffer};
import .streams;

// at：是第几处（从 1 起，0 是没写过的格子）——打印时对不上的就是被后来的盖掉了
const Entry = struct { file: [*:0]const u8, func: [*:0]const u8, line: i32, at: u32 };
const capacity = 32;
const History = struct {
    entries: [capacity]Entry = undefined,
    base: u32 = 0, // 现在这条路从第几处起（bs_trace_hold）
    count: u32 = 0,
    printing: bool = false,
    // 出错时在碰什么（打不开的那个文件、起不来的那个程序）：标准库记的，和错误名一起打
    about: [200]u8 = undefined,
    about_len: u32 = 0,
    about_base: u32 = 0, // 是哪条路上记的
    // 写在 return error.x 前面的（diag.error_about(…); return error.refused;）：这时还不知道是说新的错误，还是给手里的
    // 那个补一句（catch |e| { …; return e; }），等交出去的那一下再定
    next: [200]u8 = undefined,
    next_len: u32 = 0,
    cleaning: u32 = 0, // 正在跑几层清理：errdefer 里说的就是正交出去的那个
};

threadlocal var history: History = .{};

export fn bs_trace_reset() void {
    history.base = 0;
    history.count = 0;
    history.about_len = 0;
    history.next_len = 0;
    history.cleaning = 0;
    history.printing = false;
}

@cold
@inline(.never)
export fn bs_err_trace(begin: bool, file: [*:0]const u8, line: i32, func: [*:0]const u8) void {
    // 输出重定向的回调也可能返回错误，不让回调改写正在输出的路径。
    if (history.printing) return;
    if (begin) {
        history.count = history.base;
        if (history.about_base >= history.base) history.about_len = 0; // 上一个错误说的是别的东西
    }
    if (history.cleaning == 0) settle();
    const at = history.count +% 1;
    history.entries[history.count % capacity] = .{ .file, .func, .line, .at };
    history.count = at;
}

/// 错误处理完了（catch 的那支走到底，selfhost/front/sema/optionals.bsl 的 handled）：来路和说的那句都不要了。
/// 以后交出去的错误要是存着的（事件循环的结果、另一个线程的），不会接在这个早就处理掉的后面
@cold
@inline(.never)
export fn bs_trace_handled() void {
    if (history.printing) return;
    history.count = history.base;
    if (history.about_base >= history.base) history.about_len = 0;
    if (history.cleaning == 0) history.next_len = 0;
}

// 返回前面说的那句归刚交出去的这个错误；里层已经说过了的不要
fn settle() void {
    if (history.next_len == 0) return;
    if (history.about_len == 0) {
        history.about = history.next;
        history.about_len = history.next_len;
        history.about_base = history.base;
    }
    history.next_len = 0;
}

/// 刚出的错说的是 text（路径、程序名、地址）：标准库在 errdefer 里叫，main 带着错误退出、.! 落空时打出来。太长的留末尾（文件名在那头）
@cold
@inline(.never)
export fn bs_error_about(text: [*]const u8, n: usize) void {
    if (history.printing) return;
    if (history.cleaning != 0 and history.about_len != 0) return; // 里层已经说过了
    var skip = if (n > history.next.len) n - history.next.len else 0;
    while (skip < n and skip != 0 and text[skip] & 0xc0 == 0x80) skip += 1; // 不从一个字的中间开始
    for i in [0 .. n - skip) { history.next[i] = text[skip + i]; }
    history.next_len = #trunc(u32, n - skip);
    if (history.cleaning != 0) settle();
}

/// 前面说过的都不要了（diag.fail）：接住一个错误、添上第几行再交出去的，明写的那句说的就是现在要交出去的这个，不让着里层
@cold
@inline(.never)
export fn bs_error_forget() void {
    if (history.printing) return;
    history.about_len = 0;
    history.next_len = 0;
}

/// 刚出的错说的是什么（bs_error_about 记的）抄进 out，给写了几个字节；没有是 0
export fn bs_error_said(out: [*]u8, room: usize) usize {
    settle();
    const all = history.about_len as usize;
    var n = #min(all, room);
    while (n != 0 and n < all and history.about[n] & 0xc0 == 0x80) n -= 1; // 装不下的，不留半个字
    for i in [0..n) { out[i] = history.about[i]; }
    return n;
}

// 跨线程（std/thread/trail.bsl）：这个线程上的这条路打包成一块，等结果的线程接上
const Packed = struct { count: u32, about_len: u32, entries: [capacity]Entry, about: [200]u8 };

export fn bs_trail_size() usize { return #size_of(Packed); }

export fn bs_trail_pack(out: *anyopaque) void {
    const p = out as *Packed;
    p.count = #min(history.count - history.base, capacity);
    const from = history.count - p.count;
    for *e, i in p.entries[0..p.count], [0 as u32 ..) { e.* = history.entries[(from + i) % capacity]; }
    p.about_len = if (history.about_base >= history.base) history.about_len else 0;
    p.about = history.about;
}

export fn bs_trail_adopt(from: *const anyopaque) void {
    const p = from as *const Packed;
    if (history.printing) return;
    history.count = history.base;
    for e in p.entries[0..p.count] {
        const at = history.count + 1;
        history.entries[history.count % capacity] = .{ .file = e.file, .func = e.func, .line = e.line, .at };
        history.count = at;
    }
    history.about = p.about;
    history.about_len = p.about_len;
    history.about_base = history.base;
}

// 出错以后跑 defer / errdefer 的前后各叫一次（selfhost/llvm/statements.bsl 的 return_stmt）：清理里处理掉的错误另起一条路记，
// 跑完回到原来那条——不然打出来的来路里混着清理时的，或者整个被它换掉。都在出错的冷路上。
@cold
@inline(.never)
export fn bs_trace_hold() u64 {
    const was = (history.base as u64) << 32 | history.count;
    settle();
    history.cleaning += 1;
    history.base = history.count;
    return was;
}

@cold
@inline(.never)
export fn bs_trace_release(was: u64) void {
    if (history.about_base > history.base) history.about_len = 0; // 清理里处理掉的那个错误说的
    history.cleaning -|= 1;
    history.base = #trunc(u32, was >> 32);
    history.count = #trunc(u32, was);
}

// e 为空时只打印路径（.! 的错误名交给 panic），否则先输出名称或数字编号。
pub fn print(e: ?u16, names: ?[*]const [*:0]const u8) void {
    if (history.printing) return;
    settle();
    history.printing = true;
    var out: Buffer = .{};
    if (e != null) {
        if (names != null) {
            out.text("error.");
            out.string(names[e]);
        } else {
            out.text("error #");
            out.number(e);
        }
    }
    if (history.about_len != 0) {
        out.text(if (e != null) ": '" else "  about '");
        out.text(history.about[0 .. history.about_len as usize]);
        out.text("'");
    }
    if (e != null or history.about_len != 0) {
        out.text("\n");
        out.flush();
    }
    // 盖掉的总是最早的几处
    var i = history.base;
    while (i != history.count and history.entries[i % capacity].at != i +% 1) i +%= 1;
    if (i != history.base) {
        out.text("  … (");
        out.number(i -% history.base);
        out.text(" earlier)\n");
        out.flush();
    }
    while (i != history.count) : (i +%= 1) {
        const entry = history.entries[i % capacity];
        out.text("  ");
        out.string(entry.file);
        out.text(":");
        out.signed_number(entry.line);
        out.text("  ");
        out.string(entry.func);
        out.text("\n");
        out.flush();
    }
    streams.flush_stderr();
    history.printing = false;
}
