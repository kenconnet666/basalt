// 接口方法的参数默认值：经接口值调用也在调用处补；标准输入、内存里读的都能一口气读完（Reader.read_all）
// #output: 3 loud
// #output: 12 loud
// #output: 12 soft
// #output: hello basalt 12 true
import std.core.mem;
import std.io;

const Voice = interface {
    fn say(self: *Self, times: i32, how: []const u8 = "loud") void;
    fn twice(self: *Self, times: i32 = 6) void { self.say(times * 2, "loud"); }
};

const Dog = struct {
    id: i32 = 0,

    pub fn say(self: *Dog, times: i32, how: []const u8) void {
        _ = self;
        io.println($"{times} {how}");
    }
};

pub fn main() !void {
    var d = Dog{};
    const v = &d as Voice;
    v.say(3);
    v.twice();
    v.say(12, "soft");
    const a = mem.c_allocator();
    var from = io.BytesReader.init("hello basalt");
    const text = try from.reader().read_all(a);
    defer mem.free(a, text);
    from = io.BytesReader.init("hello basalt");
    io.println($"{text} {text.len} {from.reader().read_all(a, 4) is error.too_large}");
}
