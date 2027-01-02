// 读一份 CI 那样的 YAML，改一处写回去；写错的说在哪一行
// #output: make "1.10" 3
// #output: "on":
// #output:   push:
// #output:     branches:
// #output:       - master
// #output: version: "1.10"
// #output: steps:
// #output:   - run: make
// #output:     needs: []
// #output:   - run: |
// #output:       make test
// #output:       make pack
// #output:     needs:
// #output:       - make
// #output:   - run: echo ok
// #output:     needs: []
// #output: missing_field: line 4, column 3: 'steps[0].run' is missing
// #output: unknown_field: line 3, column 1: nothing reads 'step': the keys here are on, version, steps
import std.core.mem;
import std.core.yaml;
import std.heap;
import std.io;

const Step = struct { run: []const u8, needs: []const []const u8 = &.{} };
const Ci = struct { on: struct { push: struct { branches: []const []const u8 } }, version: []const u8, steps: []Step };

const text =
    \\on: { push: { branches: [ master ] } } # 只在主干上跑
    \\version: 1.10
    \\steps:
    \\  - run: make
    \\  - run: |
    \\      make test
    \\      make pack
    \\    needs: [make]
    \\  - run: >-
    \\      echo
    \\      ok
    \\
;

pub fn main() !void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const ci = try yaml.parse(Ci, a, text);
    io.println($"{ci.steps[0].run} {ci.version:?} {ci.steps.len}");
    io.print($"{try yaml.to_text(a, ci)}");
    for bad in [_][]const u8{
        "on: { push: { branches: [] } }\nversion: 1\nsteps:\n  - needs: [a]\n",
        "on: { push: { branches: [] } }\nversion: 1\nstep: []\n",
    } {
        var d = yaml.Diagnostic{};
        _ = yaml.parse_diag(Ci, a, bad, .{}, &d) catch |e| { io.println($"{e}: {&d}"); continue; };
    }
}
