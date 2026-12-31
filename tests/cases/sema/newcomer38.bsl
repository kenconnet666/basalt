// 写带缓存的 HTTP 代理时写错的几处（2026-12-28）：说得出该写什么
import std.core.mem.heap; // #error(S012): it's 'import std.heap'
import std.core.collections.{HashMap, RawList};
import std.core.json;
import std.core.mem;
import std.core.time;
import std.http;

const Entry = struct { size: u64 };

const Cache = struct {
    own: mem.Allocator,
    entries: HashMap([]const u8, Entry) = .{},

    // a 是这一次请求的：表自己的内存要从 self.own 来
    fn keep(self: *Cache, a: mem.Allocator, key: []const u8) void {
        self.entries.put(key, .{ .size = 1 }); // #error(S010): pass one first: 'self.own, …'
        var names: RawList([]const u8) = .{};
        names.push(key); // #error(S010): pass one first: 'a, …'
        _ = &names;
    }
};

fn fresh(at: i64, max_age: u32) bool {
    const now = time.now(); // #error(S012): 'time.DateTime.now_utc().to_unix()' the seconds since 1970
    return at + max_age > now; // #error(S008): convert one side with 'as' (i64 holds every u32)
}

fn mixed(a: i32, b: u64) bool { return a < b; } // #error(S008): convert one side with 'as'

fn length(r: *http.Response) ?[]const u8 { return r.head.header("content-length"); } // #error(S012): 'get'

fn text(a: mem.Allocator) ![]const u8 { return json.stringify(a, .{ .x = 1 }); } // #error(S012): 'try json.to_text(a, value)'

pub fn main() void {}
