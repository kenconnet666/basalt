// 别的语言的句子：每个函数里只写错一处
fn area() !i32 { return 1; }

fn two() void { size, err := area(); } // #error(P001): an error isn't a second value: 'const area = try f();'

fn take(ch: i32) void { const v = <-ch; } // #error(P001): a value is taken from a channel with 'ch.recv()'

fn closing() void { using var f = 3; } // #error(P001): what has to be closed is closed by a 'defer'
