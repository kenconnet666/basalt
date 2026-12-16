// #exit: 1
// #output: error.unavailable
// #output: error_chain.bsl:10  allocate
// #output: error_chain.bsl:14  load
// #output: error_chain.bsl:18  dispatch
// #output: error_chain.bsl:23  main
const AllocError = enum { out_of_memory };
const ServiceError = enum(i16) { unavailable = -7 };
fn allocate() u32 | !AllocError {
    return error.out_of_memory;
}

fn load() u32 | !AllocError {
    return allocate();
}

fn dispatch() void | !ServiceError {
    _ = load() catch return error.unavailable;
    return;
}

pub fn main() void | !AllocError | !ServiceError {
    return dispatch();
}
