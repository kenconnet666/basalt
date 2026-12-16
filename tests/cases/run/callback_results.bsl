// 回调错误是普通返回值。清理层只管解锁，直接转交的层不拆结果，继续计算的一层才判断类型。
// #output: 8 missing bad_digit bad_digit
import std.io;
import std.thread.sync;

const ReadError = enum { missing, bad_digit };
const Result = u32 | ReadError;

fn with_lock(mutex: *sync.Mutex, body: Fn() Result) Result {
    mutex.lock_raw();
    const result = body();
    mutex.unlock();
    return result;
}

fn with_text(text: []const u8 | null, body: Fn([]const u8) Result) Result {
    if text == null {
        return ReadError.missing;
    }
    return body(text);
}

fn parse_digit(text: []const u8) Result {
    if text.len != 1 {
        return ReadError.bad_digit;
    }
    if text[0] not in ['0'..'9'] {
        return ReadError.bad_digit;
    }
    return (text[0] - '0') as u32;
}

fn read_digit(mutex: *sync.Mutex, text: []const u8 | null) Result {
    return with_lock(mutex, || => with_text(text, parse_digit));
}

fn next_digit(mutex: *sync.Mutex, text: []const u8 | null) Result {
    const result = read_digit(mutex, text);
    if result is ReadError {
        return result;
    }
    return result + 1;
}

fn show(mutex: *sync.Mutex, text: []const u8 | null) void {
    switch next_digit(mutex, text) {
        u32 n => io.print($"{n}"),
        ReadError err => io.print(#tag_name(err)),
    }
    if (!mutex.try_lock_raw()) #panic("callback left the mutex locked");
    mutex.unlock();
}

pub fn main() void {
    var mutex: sync.Mutex = .{};
    show(&mutex, "7");
    io.print(" ");
    show(&mutex, null);
    io.print(" ");
    show(&mutex, "");
    io.print(" ");
    show(&mutex, "x");
    io.println("");
}
