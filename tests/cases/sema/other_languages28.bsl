// 照 Go、Python、JS 的标准库写的调用（2026-12-27）：做同一件事这里怎么写；会失败的带着 try
import std.io;
import std.heap;
import std.core.math;
import std.core.time;

fn parse(line: []const u8) !f64 {
    return try strconv.ParseFloat( // #error(S001): unknown function 'strconv.ParseFloat': write 'fmt.parse_float(f64, strings.TrimSpace(line))' (import std.core.fmt)
        strings.TrimSpace(line), 64); // #error(S001): unknown function 'strings.TrimSpace': write 'line.trim()'
}

pub fn main() !void {
    const a = heap.gpa();
    const n = strconv.Atoi("12"); // #error(S001): write 'try fmt.parse_int(i32, "12")' (import std.core.fmt)
    if (strings.HasPrefix("abc", "a")) return; // #error(S001): write '"abc".starts_with("a")'
    const home = os.Getenv("HOME"); // #error(S001): write 'try process.env_var(a, "HOME")' (import std.io.process)
    const p = os.path.join("a", "b"); // #error(S001): write 'io.path.join(a, "a", "b")' (import std.io)
    const text = JSON.stringify(n); // #error(S001): write 'try json.to_text(a, n)' (import std.core.json)
    const most = math.MaxInt64; // #error(S012): module 'math' has no 'MaxInt64': it's 'num.max_of(i64)' (import std.core.num)
    const big = -math.MaxFloat32; // #error(S012): it's 'num.max_of(f32)' (import std.core.num)
    time.Sleep(5); // #error(S001): write 'thread.sleep(.from_ms(100))' (import std.thread)
    const xs = make(4); // #error(S001): a list that grows is 'List(T).init(a)'
    const m = map; // #error(S001): a map is a 'HashMap(K, V)' of std.core.collections
    defer func() { io.println("bye"); }(); // #error(P001): what runs on the way out goes right into the braces: 'defer { … }'
}
