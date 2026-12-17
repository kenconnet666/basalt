// 错误标记只接收普通枚举。名字不能跨类型猜测，错误值也不会自动跳出函数。
const FileError = enum { denied, missing };
const NetworkError = enum { denied, timeout };
const Data = struct { value: u32 };

@flags
const Bits = enum(u8) { read, write };

// !T（T 不是枚举）是“可能出错的 T”（errors.md），不能用 _ = 丢掉
fn inferred_number(v: !u32) void {
    _ = v; // #error(S002): cannot discard
}

fn inferred_record(v: !Data) void {
    _ = v; // #error(S002): cannot discard
}

fn bad_flags(v: !Bits) void { // #error(S002): needs a non-flags enum
    _ = v;
}

const Legacy = error{denied};

fn wrong_declaration(v: u32 | Legacy) void { // #error(S002): a legacy error set is not a result alternative
    _ = v;
}

fn ambiguous() u32 | !FileError | !NetworkError {
    return error.denied; // #error(S002): ambiguous error.denied
}

fn typo() u32 | !NetworkError {
    return error.missing; // #error(S012): no error alternative
}

fn unmarked() u32 | FileError {
    return error.missing; // #error(S002): requires an error enum
}

fn missing(v: u32 | !FileError) void {
    switch (v) { // #error(S021): doesn't handle !FileError
        u32 => {},
    }
}

fn wrong_fallback(v: u32 | !FileError) void {
    _ = v catch false; // #error(S002): expected u32
}

fn unrelated_handler(v: u32 | !FileError | !NetworkError) u32 | !FileError {
    return v catch |err| return err; // #error(S002): expected
}

fn read_value() u32 | bool | !FileError {
    return error.missing;
}

fn ignored() void {
    read_value(); // #error(S002): the error result
    _ = read_value(); // #error(S002): handle the error branch
}

fn plain() FileError {
    return error.denied; // #error(S002): requires an error enum
}

fn unrelated() u32 | !FileError {
    return NetworkError.denied; // #error(S002): expected
}

fn ordinary_value(v: u32 | FileError) void {
    _ = v;
}
