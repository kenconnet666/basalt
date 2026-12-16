// 联合中使用普通枚举，错误集的简写不能借用同名枚举成员。
const FileError = enum { denied, missing };
const NetworkError = enum { denied, timeout };
const Legacy = error{denied};

fn wrong_declaration(v: u32 | Legacy) void { // #error(S002): a legacy error set is not a result alternative
    _ = v;
}

fn ambiguous() u32 | FileError | NetworkError {
    return error.denied; // #error(S002): use an explicit enum member
}

fn single() u32 | FileError {
    return error.missing; // #error(S002): use an explicit enum member
}

fn plain() FileError {
    return error.denied; // #error(S002): use an explicit enum member
}

fn unrelated() u32 | FileError {
    return NetworkError.denied; // #error(S002): expected
}

fn missing(v: u32 | FileError) void {
    switch v { // #error(S021): doesn't handle FileError
        u32 => {},
    }
}

fn plain_result(v: u32 | FileError) void {
    _ = v catch |err| return err; // #error(S002): use 'switch' or 'if ... is ...'
}

fn wrong_name(e: FileError) []const u8 {
    return #error_name(e); // #error(S002): use '#tag_name'
}
