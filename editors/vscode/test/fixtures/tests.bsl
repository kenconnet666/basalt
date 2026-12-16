test "addition works" {
    #expect(1 + 1 == 2) catch |err| return err;
}

test "this one fails" {
    #expect(1 + 1 == 3) catch |err| return err;
}
