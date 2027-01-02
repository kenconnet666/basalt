//*
刚接住的错误写成给人看的一句：错误名，连同附着的话（哪个文件、第几行——标准库出错时记下的，自己的写 diag.fail）。

    const text = io.read_file(fs, a, path) catch |e| { io.eprintln($"can't load it: {diag.why(e)}"); return; };
    // can't load it: not_found: notes.txt

光写 {e} 只有错误名，不说是哪个文件。用的人写 diag.why；放在这里是因为比 std.diag 低的几层（std.io、std.http）也要用。
*//
import std.core.io.{Writer};

extern fn bs_error_said(out: [*]u8, room: usize) usize; // 运行时记着的（std/diag/runtime/trace.bsl；网页、单片机各有一份）

/// 刚接住的错误，连同附着的那句话，直接写进文字里：$"can't load it: {diag.why(e)}" 是 can't load it: not_found: notes.txt，
/// 没有附着的话就只有错误名。接住以后马上叫（再出别的错就换掉了）；拿到的是自己的一份：再出别的错也不变，能留着
@also_called("describe", "error_text", "error_message", "strerror", "message_of", "explain", "what", "reason")
pub fn why(e: anyerror) Why {
    var w = Why{ .err = e };
    w.len = bs_error_said(&w.text, w.text.len);
    return w;
}

pub const Why = struct {
    err: anyerror,
    text: [200]u8 = undefined,
    len: usize = 0,

    /// 附着的那句话；没有就是错误名
    pub fn words(self: *const Why) []const u8 {
        return if (self.len != 0) self.text[0..self.len] else #error_name(self.err);
    }

    pub fn format(self: *const Why, w: Writer) !void {
        try w.print($"{self.err}");
        if (self.len != 0) (try w.print($": {self.text[0..self.len]}"));
    }
};
