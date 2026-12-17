// json.Value（动态的值）和 json.Raw（原样留下一段，先解析外层再按类型解析里面；第十三批，JSON-RPC 要的）
// #output: id 7 method hover params { "line": 3, "col": 10 }
// #output: line 3 col 10
// #output: kinds: nil boolean integer float string array object
// #output: back: [null,true,-12,2.5,"a\"b",[1],{"k":"v"}]
// #output: get k = v
import std.io;
import std.core.json;
import std.core.mem;

const Envelope = struct {
    id: json.Value,
    method: []const u8,
    params: json.Raw,
};

const Pos = struct {
    line: u32,
    col: u32,
};

pub fn main() void {
    run() catch |e| io.print($"error {#error_name(e)}\n");
}

fn run() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    const run_run: Fn() !void = || => {
        const a = arena.allocator();
        const env = try json.parse(Envelope, a, "{ \"id\": 7, \"method\": \"hover\", \"params\": { \"line\": 3, \"col\": 10 } }", .{});
        io.print($"id {env.id.integer} method {env.method} params {env.params.text}\n");
        const pos = try json.parse(Pos, a, env.params.text, .{});
        io.print($"line {pos.line} col {pos.col}\n");

        const all = try json.parse(json.Value, a, "[null, true, -12, 2.5, \"a\\\"b\", [1], {\"k\": \"v\"}]", .{});
        io.print("kinds:");
        for v in all.array { io.print($" {#tag_name(v)}"); }
        io.print("\n");
        var buf: [256]u8 = undefined;
        var w = io.FixedWriter.init(buf[0..]);
        try json.write(w.writer(), all);
        io.print($"back: {w.written()}\n");
        const k = all.array[6].get("k");
        if (k == null) return error.missing;
        io.print($"get k = {k.string}\n");
    };
    const result = run_run();
    arena.deinit();
    return result;
}
