// 名字在标准库的另一处：别的包里（std.thread）、外面一层（io.Watcher）、换了叫法的（hash.Hasher）；words 说按空白切是哪个
import std.io;
import std.sys;
import std.core.hash;

pub fn main() void {
    const n = sys.cpu_count(); // #error(S012): it's in 'std.thread': 'import std.thread.{cpu_count};'
    var h = hash.Hasher.init(0); // #error(S012): 'var h = hash.Xxh64.init(0); h.update(bytes); h.final()'
    const w = io.fs.Watcher; // #error(S012): module 'io.fs' has no 'Watcher': it's 'io.Watcher' (import std.io)
    for x in "a b c".words() { io.println($"{x} {n}"); } // #error(S012): the pieces between spaces are 's.split_whitespace()'
}
