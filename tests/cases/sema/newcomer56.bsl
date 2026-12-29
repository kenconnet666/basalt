// 写一个直接读 .git 的小工具撞到的（2026-12-29）：二进制、十六进制、压缩、日期的格式这些照别处的叫法写，说这里怎么写
import std.core.fmt.hex; // #error(S012): it's 'import std.core.hex'
import std.compress.zlib; // #error(S012): one function for all of them, the container says which
import std.compress;
import std.core.fmt;
import std.core.mem;
import std.core.time;
import std.io;

const Kind = enum { commit, tree };

fn name() [4]u8 { return "abcd".*; }

fn escapes() []const u8 {
    return name()[0..]; // #error(S031): this points at a temporary
}

pub fn main() void {
    const s: []const u8 = "hello world";
    var p: usize = 2;
    p += 1;
    _ = s[p..].*; // #error(S002): copy a piece of a known length into an array
    _ = mem.order(s, s); // #error(S012): 'a.compare(b)': -1, 0 or 1
    _ = s.parse(Kind); // #error(S012): 'fmt.parse_enum(Kind, s)'
    _ = s.rsplit_once(" "); // #error(S012): did you mean 'split_last'?
    const now = time.DateTime.now_utc();
    io.println($"{now:yyyy-MM-dd}"); // #error(S002): 'yyyy-MM-dd' is a date's pattern: 'd.to_text(a, "yyyy-MM-dd")'
    _ = io.map_file("x"); // #error(S012): 'var f = try io.MappedFile.open(fs, path)' maps a whole file
    _ = io.fixed_reader(s); // #error(S012): 'var r = io.BytesReader.init(bytes)'
    var r = io.BytesReader.init(s);
    _ = r.read_u32(); // #error(S012): did you mean 'int'?
    _ = r.read_varint(); // #error(S012): did you mean 'uleb'?
    _ = fmt.hex(s); // #error(S012): bytes are written in hex with ':x'
    _ = compress.gunzip(s); // #error(S012): 'compress.decompress(a, data, .gzip)'
}
