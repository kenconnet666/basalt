// #exit: 1
// #output: error.unavailable
// #output: error_chain.bsl:10  allocate
// #output: error_chain.bsl:14  load
// #output: error_chain.bsl:18  dispatch
// #output: error_chain.bsl:23  main
// 错误一层层往上交，换了错误的一层（catch return error.unavailable）接着记；
// main 返回错误时打出整条错误返回追踪，退出码 1
fn allocate() !u32 {
    return error.out_of_memory;
}

fn load() !u32 {
    return allocate();
}

fn dispatch() !void {
    _ = load() catch return error.unavailable;
    return;
}

pub fn main() !void {
    return dispatch();
}
