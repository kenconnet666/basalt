// 读坏了的各种格式：错误自己带着第几行、为什么，接住的用 diag.why 说给人看（XML 和运行时编的正则 2027-01-02 补上，以前光一个错误名）
// #output: json  syntax: line 2, column 7, $.a: expected a number
// #output: toml  bad_toml: line 1, column 5: expected a value
// #output: yaml  syntax: line 2, column 1: this is inside '[' or '{': indent it more than the key it belongs to
// #output: xml   bad_xml: line 2, column 4: </a> closes nothing: <b> (line 2) is open
// #output: each  bad_xml: line 3, column 3: </x> closes nothing: <i> (line 2) is open
// #output: csv   invalid_number: line 3, column 'a': 'y'
// #output: rows  text_after_quote: line 2
// #output: open  unclosed_quote: line 2
// #output: regex syntax: column 3: this '(' is never closed
import std.core.csv;
import std.core.json;
import std.core.mem;
import std.core.regex;
import std.core.toml;
import std.core.xml;
import std.core.yaml;
import std.diag;
import std.heap;
import std.io;

const P = struct { a: i32 };
const Row = struct { a: i32, b: []const u8 };

fn first(a: mem.Allocator, source: []const u8) !void {
    var it = xml.Each.init(a, source, "i");
    defer it.deinit();
    while (try it.next()) |_| {}
}

pub fn main() void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    if (json.parse(P, a, "{\n \"a\": x}")) |_| {} else |e| io.println($"json  {diag.why(e)}");
    if (toml.parse(P, a, "a = \nb")) |_| {} else |e| io.println($"toml  {diag.why(e)}");
    if (yaml.parse(P, a, "a: [1\nb: 2")) |_| {} else |e| io.println($"yaml  {diag.why(e)}");
    if (xml.parse(a, "<a>\n<b></a>")) |_| {} else |e| io.println($"xml   {diag.why(e)}");
    if (first(a, "<x><i/>\n<i>\n  </x>")) |_| {} else |e| io.println($"each  {diag.why(e)}");
    if (csv.parse(Row, a, "a,b\n1,x\ny,z\n")) |_| {} else |e| io.println($"csv   {diag.why(e)}");
    if (csv.read_all(a, "a,b\n\"x\"y,2\n")) |_| {} else |e| io.println($"rows  {diag.why(e)}");
    if (csv.read_all(a, "a,b\n1,\"x\n2,y\n3,z\n")) |_| {} else |e| io.println($"open  {diag.why(e)}"); // 说引号从哪行开始
    const typed = mem.dupe(a, u8, "字a(b"); // 人打进来的；写死在程序里的编译时就报
    if (regex.compile(a, typed)) |_| {} else |e| io.println($"regex {diag.why(e)}");
}
