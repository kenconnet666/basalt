// basalt test --format=json（第十二批）：测试程序每个测试前后各打一行 JSON 事件（照 Rust 的 libtest --format json，
// 编辑器的测试视图读），测试自己的输出和 #expect 的说明照旧是文字、夹在中间；名字里的引号转义
// #test
// #args: --format=json
// #exit: 1
// #output: {"type":"test","event":"started","name":"passes \"quoted\"","file":
// #output: inside the test
// #output: {"type":"test","event":"ok","name":"passes \"quoted\"","ms":
// #output: #expect(1 + 1 == 3) failed: left 2, right 3 (==)
// #output: {"type":"test","event":"failed","name":"fails","file":
// #output: {"type":"suite","event":"finished","passed":1,"failed":1,"skipped":0}
import std.io;

test "passes \"quoted\"" {
    io.print("inside the test\n");
    #expect(1 + 1 == 2) catch |err| return err;
}

test "fails" {
    #expect(1 + 1 == 3) catch |err| return err;
}
