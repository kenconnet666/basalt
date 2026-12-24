//*
LLVM 的 C 接口（llvm-c）的绑定，tools/gen/llvm_c.py 照工具链里 LLVM SDK 的头文件生成的，别手改。
运行时按名字从 libLLVM 取函数（Api.load），同 emit.bsl 载 basalt.dll 的 Ext。
LLVM 的头文件和它的许可：Apache License v2.0 with LLVM Exceptions（https://llvm.org/LICENSE.txt）。
*//

import std.sys;

// 按名字取函数时第一个缺的（载 LLVM 失败时报它：库的版本不对、没露出这个符号）
pub var missing_symbol: []const u8 = "";

pub fn need(lib: *const sys.Library, T: type, name: [:0]const u8) !T {
    const p = lib.symbol(T, name);
    if (p == null) {
        if (missing_symbol.len == 0) missing_symbol = name;
        return error.missing_symbol;
    }
    return p;
}

// 生成时 SDK 的 LLVM 大版本（Windows 的库名 libLLVM-<它>.dll）
pub const version_major = 23;

// ---------------------------------------------------------------- 句柄（只当指针用）

pub const Attribute = struct {};
pub const BasicBlock = struct {};
pub const Binary = struct {};
pub const Builder = struct {};
pub const Comdat = struct {};
pub const Context = struct {};
pub const DbgRecord = struct {};
pub const DiBuilder = struct {};
pub const DiagnosticInfo = struct {};
pub const Error = struct {};
pub const JitEventListener = struct {};
pub const MemoryBuffer = struct {};
pub const Metadata = struct {};
pub const Module = struct {};
pub const ModuleProvider = struct {};
pub const NamedMdNode = struct {};
pub const OperandBundle = struct {};
pub const OrcDefinitionGenerator = struct {};
pub const OrcDumpObjects = struct {};
pub const OrcExecutionSession = struct {};
pub const OrcIndirectStubsManager = struct {};
pub const OrcIrTransformLayer = struct {};
pub const OrcJitDylib = struct {};
pub const OrcJitTargetMachineBuilder = struct {};
pub const OrcLazyCallThroughManager = struct {};
pub const OrcLljit = struct {};
pub const OrcLljitBuilder = struct {};
pub const OrcLookupState = struct {};
pub const OrcMaterializationResponsibility = struct {};
pub const OrcMaterializationUnit = struct {};
pub const OrcObjectLayer = struct {};
pub const OrcObjectLinkingLayer = struct {};
pub const OrcObjectTransformLayer = struct {};
pub const OrcResourceTracker = struct {};
pub const OrcSymbolStringPool = struct {};
pub const OrcSymbolStringPoolEntry = struct {};
pub const OrcThreadSafeContext = struct {};
pub const OrcThreadSafeModule = struct {};
pub const PassBuilderOptions = struct {};
pub const PassManager = struct {};
pub const Target = struct {};
pub const TargetData = struct {};
pub const TargetLibraryInfo = struct {};
pub const TargetMachine = struct {};
pub const TargetMachineOptions = struct {};
pub const Type = struct {};
pub const Use = struct {};
pub const Value = struct {};

// ---------------------------------------------------------------- 结构体（布局同 C）

pub const JitSymbolFlags = struct {
    generic_flags: u8,
    target_flags: u8,
};

pub const JitEvaluatedSymbol = struct {
    address: u64,
    flags: JitSymbolFlags,
};

pub const OrcCSymbolFlagsMapPair = struct {
    name: ?*OrcSymbolStringPoolEntry,
    flags: JitSymbolFlags,
};

pub const OrcCSymbolMapPair = struct {
    name: ?*OrcSymbolStringPoolEntry,
    sym: JitEvaluatedSymbol,
};

pub const OrcCSymbolAliasMapEntry = struct {
    name: ?*OrcSymbolStringPoolEntry,
    flags: JitSymbolFlags,
};

pub const OrcCSymbolAliasMapPair = struct {
    name: ?*OrcSymbolStringPoolEntry,
    entry: OrcCSymbolAliasMapEntry,
};

pub const OrcCSymbolsList = struct {
    symbols: ?*?*OrcSymbolStringPoolEntry,
    length: usize,
};

pub const OrcCDependenceMapPair = struct {
    jd: ?*OrcJitDylib,
    names: OrcCSymbolsList,
};

pub const OrcCjitDylibSearchOrderElement = struct {
    jd: ?*OrcJitDylib,
    jd_lookup_flags: OrcJitDylibLookupFlags,
};

pub const OrcCLookupSetElement = struct {
    name: ?*OrcSymbolStringPoolEntry,
    lookup_flags: OrcSymbolLookupFlags,
};

// ---------------------------------------------------------------- 枚举和常量

pub const Opcode = enum(i32) {
    ret = 1,
    uncond_br = 70,
    cond_br = 71,
    switch_ = 3,
    indirect_br = 4,
    invoke = 5,
    unreachable_ = 7,
    call_br = 67,
    f_neg = 66,
    add = 8,
    f_add = 9,
    sub = 10,
    f_sub = 11,
    mul = 12,
    f_mul = 13,
    u_div = 14,
    s_div = 15,
    f_div = 16,
    u_rem = 17,
    s_rem = 18,
    f_rem = 19,
    shl = 20,
    l_shr = 21,
    a_shr = 22,
    and_ = 23,
    or_ = 24,
    xor = 25,
    alloca = 26,
    load = 27,
    store = 28,
    get_element_ptr = 29,
    trunc = 30,
    z_ext = 31,
    s_ext = 32,
    fp_to_ui = 33,
    fp_to_si = 34,
    ui_to_fp = 35,
    si_to_fp = 36,
    fp_trunc = 37,
    fp_ext = 38,
    ptr_to_int = 39,
    ptr_to_addr = 69,
    int_to_ptr = 40,
    bit_cast = 41,
    addr_space_cast = 60,
    i_cmp = 42,
    f_cmp = 43,
    phi = 44,
    call = 45,
    select = 46,
    user_op1 = 47,
    user_op2 = 48,
    va_arg = 49,
    extract_element = 50,
    insert_element = 51,
    shuffle_vector = 52,
    extract_value = 53,
    insert_value = 54,
    freeze = 68,
    fence = 55,
    atomic_cmp_xchg = 56,
    atomic_rmw = 57,
    resume = 58,
    landing_pad = 59,
    cleanup_ret = 61,
    catch_ret = 62,
    catch_pad = 63,
    cleanup_pad = 64,
    catch_switch = 65,
};

pub const TypeKind = enum(i32) {
    void = 0,
    half = 1,
    float = 2,
    double = 3,
    x86_fp80 = 4,
    fp128 = 5,
    ppc_fp128 = 6,
    label = 7,
    integer = 8,
    function = 9,
    struct_ = 10,
    array = 11,
    pointer = 12,
    vector = 13,
    metadata = 14,
    token = 16,
    scalable_vector = 17,
    b_float = 18,
    x86_amx = 19,
    target_ext = 20,
    byte = 21,
};

pub const Linkage = enum(i32) {
    external = 0,
    available_externally = 1,
    link_once_any = 2,
    link_once_odr = 3,
    link_once_odr_auto_hide = 4,
    weak_any = 5,
    weak_odr = 6,
    appending = 7,
    internal = 8,
    private = 9,
    dll_import = 10,
    dll_export = 11,
    external_weak = 12,
    ghost = 13,
    common = 14,
    linker_private = 15,
    linker_private_weak = 16,
};

pub const Visibility = enum(i32) {
    default = 0,
    hidden = 1,
    protected = 2,
};

pub const UnnamedAddr = enum(i32) {
    no = 0,
    local = 1,
    global = 2,
};

pub const DllStorageClass = enum(i32) {
    default = 0,
    dll_import = 1,
    dll_export = 2,
};

pub const CallConv = enum(i32) {
    c = 0,
    fast = 8,
    cold = 9,
    ghc = 10,
    hi_pe = 11,
    any_reg = 13,
    preserve_most = 14,
    preserve_all = 15,
    swift = 16,
    cxxfasttls = 17,
    x86_stdcall = 64,
    x86_fastcall = 65,
    armapcs = 66,
    armaapcs = 67,
    armaapcsvfp = 68,
    msp430_intr = 69,
    x86_this_call = 70,
    ptx_kernel = 71,
    ptx_device = 72,
    spirfunc = 75,
    spirkernel = 76,
    intel_oclbi = 77,
    x8664_sys_v = 78,
    win64 = 79,
    x86_vector_call = 80,
    hhvm = 81,
    hhvmc = 82,
    x86_intr = 83,
    avrintr = 84,
    avrsignal = 85,
    avrbuiltin = 86,
    amdgpuvs = 87,
    amdgpugs = 88,
    amdgpups = 89,
    amdgpucs = 90,
    amdgpukernel = 91,
    x86_reg_call = 92,
    amdgpuhs = 93,
    msp430_builtin = 94,
    amdgpuls = 95,
    amdgpues = 96,
};

pub const ValueKind = enum(i32) {
    argument = 0,
    basic_block = 1,
    memory_use = 2,
    memory_def = 3,
    memory_phi = 4,
    function = 5,
    global_alias = 6,
    global_i_func = 7,
    global_variable = 8,
    block_address = 9,
    constant_expr = 10,
    constant_array = 11,
    constant_struct = 12,
    constant_vector = 13,
    undef_value = 14,
    constant_aggregate_zero = 15,
    constant_data_array = 16,
    constant_data_vector = 17,
    constant_int = 18,
    constant_byte = 19,
    constant_fp = 20,
    constant_pointer_null = 21,
    constant_token_none = 22,
    metadata_as_value = 23,
    inline_asm = 24,
    instruction = 25,
    poison_value = 26,
    constant_target_none = 27,
    constant_ptr_auth = 28,
};

pub const IntPredicate = enum(i32) {
    eq = 32,
    ne = 33,
    ugt = 34,
    uge = 35,
    ult = 36,
    ule = 37,
    sgt = 38,
    sge = 39,
    slt = 40,
    sle = 41,
};

pub const RealPredicate = enum(i32) {
    predicate_false = 0,
    oeq = 1,
    ogt = 2,
    oge = 3,
    olt = 4,
    ole = 5,
    one = 6,
    ord = 7,
    uno = 8,
    ueq = 9,
    ugt = 10,
    uge = 11,
    ult = 12,
    ule = 13,
    une = 14,
    predicate_true = 15,
};

pub const ThreadLocalMode = enum(i32) {
    not_thread_local = 0,
    general_dynamic_tls_model = 1,
    local_dynamic_tls_model = 2,
    initial_exec_tls_model = 3,
    local_exec_tls_model = 4,
};

pub const AtomicOrdering = enum(i32) {
    not_atomic = 0,
    unordered = 1,
    monotonic = 2,
    acquire = 4,
    release = 5,
    acquire_release = 6,
    sequentially_consistent = 7,
};

pub const AtomicRmwBinOp = enum(i32) {
    xchg = 0,
    add = 1,
    sub = 2,
    and_ = 3,
    nand = 4,
    or_ = 5,
    xor = 6,
    max = 7,
    min = 8,
    u_max = 9,
    u_min = 10,
    f_add = 11,
    f_sub = 12,
    f_max = 13,
    f_min = 14,
    u_inc_wrap = 15,
    u_dec_wrap = 16,
    u_sub_cond = 17,
    u_sub_sat = 18,
    f_maximum = 19,
    f_minimum = 20,
    f_maximum_num = 21,
    f_minimum_num = 22,
};

pub const DiagnosticSeverity = enum(i32) {
    error_ = 0,
    warning = 1,
    remark = 2,
    note = 3,
};

pub const InlineAsmDialect = enum(i32) {
    att = 0,
    intel = 1,
};

pub const ModuleFlagBehavior = enum(i32) {
    error_ = 0,
    warning = 1,
    require = 2,
    override = 3,
    append = 4,
    append_unique = 5,
};

pub const TailCallKind = enum(i32) {
    none = 0,
    tail = 1,
    must_tail = 2,
    no_tail = 3,
};

pub const DbgRecordKind = enum(i32) {
    label = 0,
    declare = 1,
    value = 2,
    assign = 3,
};

pub const DenormalModeKind = enum(i32) {
    ieee = 0,
    preserve_sign = 1,
    positive_zero = 2,
    dynamic = 3,
};

pub const ComdatSelectionKind = enum(i32) {
    any = 0,
    exact_match = 1,
    largest = 2,
    no_deduplicate = 3,
    same_size = 4,
};

pub const di_flag_zero: i32 = 0;
pub const di_flag_private: i32 = 1;
pub const di_flag_protected: i32 = 2;
pub const di_flag_public: i32 = 3;
pub const di_flag_fwd_decl: i32 = 4;
pub const di_flag_apple_block: i32 = 8;
pub const di_flag_reserved_bit4: i32 = 16;
pub const di_flag_virtual: i32 = 32;
pub const di_flag_artificial: i32 = 64;
pub const di_flag_explicit: i32 = 128;
pub const di_flag_prototyped: i32 = 256;
pub const di_flag_objc_class_complete: i32 = 512;
pub const di_flag_object_pointer: i32 = 1024;
pub const di_flag_vector: i32 = 2048;
pub const di_flag_static_member: i32 = 4096;
pub const di_flag_l_value_reference: i32 = 8192;
pub const di_flag_r_value_reference: i32 = 16384;
pub const di_flag_reserved: i32 = 32768;
pub const di_flag_single_inheritance: i32 = 65536;
pub const di_flag_multiple_inheritance: i32 = 131072;
pub const di_flag_virtual_inheritance: i32 = 196608;
pub const di_flag_introduced_virtual: i32 = 262144;
pub const di_flag_bit_field: i32 = 524288;
pub const di_flag_no_return: i32 = 1048576;
pub const di_flag_type_pass_by_value: i32 = 4194304;
pub const di_flag_type_pass_by_reference: i32 = 8388608;
pub const di_flag_enum_class: i32 = 16777216;
pub const di_flag_fixed_enum: i32 = 16777216;
pub const di_flag_thunk: i32 = 33554432;
pub const di_flag_non_trivial: i32 = 67108864;
pub const di_flag_big_endian: i32 = 134217728;
pub const di_flag_little_endian: i32 = 268435456;
pub const di_flag_indirect_virtual_base: i32 = 36;
pub const DwarfSourceLanguage = enum(i32) {
    c89 = 0,
    c = 1,
    ada83 = 2,
    c_plus_plus = 3,
    cobol74 = 4,
    cobol85 = 5,
    fortran77 = 6,
    fortran90 = 7,
    pascal83 = 8,
    modula2 = 9,
    java = 10,
    c99 = 11,
    ada95 = 12,
    fortran95 = 13,
    pli = 14,
    obj_c = 15,
    obj_c_plus_plus = 16,
    upc = 17,
    d = 18,
    python = 19,
    open_cl = 20,
    go = 21,
    modula3 = 22,
    haskell = 23,
    c_plus_plus_03 = 24,
    c_plus_plus_11 = 25,
    o_caml = 26,
    rust = 27,
    c11 = 28,
    swift = 29,
    julia = 30,
    dylan = 31,
    c_plus_plus_14 = 32,
    fortran03 = 33,
    fortran08 = 34,
    render_script = 35,
    bliss = 36,
    kotlin = 37,
    zig = 38,
    crystal = 39,
    c_plus_plus_17 = 40,
    c_plus_plus_20 = 41,
    c17 = 42,
    fortran18 = 43,
    ada2005 = 44,
    ada2012 = 45,
    hip = 46,
    assembly = 47,
    c_sharp = 48,
    mojo = 49,
    glsl = 50,
    glsl_es = 51,
    hlsl = 52,
    open_cl_cpp = 53,
    cpp_for_open_cl = 54,
    sycl = 55,
    ruby = 56,
    move = 57,
    hylo = 58,
    metal = 59,
    mips_assembler = 60,
    google_render_script = 61,
    borland_delphi = 62,
};

pub const DwarfEmissionKind = enum(i32) {
    none = 0,
    full = 1,
    line_tables_only = 2,
};

pub const ChecksumKind = enum(i32) {
    md5 = 0,
    sha1 = 1,
    sha256 = 2,
};

pub const DwarfMacinfoRecordType = enum(i32) {
    define = 1,
    macro = 2,
    start_file = 3,
    end_file = 4,
    vendor_ext = 255,
};

pub const CodeGenOptLevel = enum(i32) {
    none = 0,
    less = 1,
    default = 2,
    aggressive = 3,
};

pub const RelocMode = enum(i32) {
    default = 0,
    static = 1,
    pic = 2,
    dynamic_no_pic = 3,
    ropi = 4,
    rwpi = 5,
    ropi_rwpi = 6,
};

pub const CodeModel = enum(i32) {
    default = 0,
    jit_default = 1,
    tiny = 2,
    small = 3,
    kernel = 4,
    medium = 5,
    large = 6,
};

pub const CodeGenFileType = enum(i32) {
    assembly = 0,
    object = 1,
};

pub const GlobalISelAbortMode = enum(i32) {
    enable = 0,
    disable = 1,
    disable_with_diag = 2,
};

pub const VerifierFailureAction = enum(i32) {
    abort_process = 0,
    print_message = 1,
    return_status = 2,
};

pub const LinkerMode = enum(i32) {
    destroy_source = 0,
    preserve_source_removed = 1,
};

pub const jit_symbol_generic_flags_none: i32 = 0;
pub const jit_symbol_generic_flags_exported: i32 = 1;
pub const jit_symbol_generic_flags_weak: i32 = 2;
pub const jit_symbol_generic_flags_callable: i32 = 4;
pub const jit_symbol_generic_flags_materialization_side_effects_only: i32 = 8;
pub const OrcLookupKind = enum(i32) {
    static = 0,
    dl_sym = 1,
};

pub const OrcJitDylibLookupFlags = enum(i32) {
    exported_symbols_only = 0,
    all_symbols = 1,
};

pub const OrcSymbolLookupFlags = enum(i32) {
    required = 0,
    weakly_referenced = 1,
};

pub const ByteOrdering = enum(i32) {
    big = 0,
    little = 1,
};

// ---------------------------------------------------------------- 函数（999 个）

pub const Api = struct {
    shutdown: *fn () void,
    get_version: *fn (?*u32, ?*u32, ?*u32) void,
    create_message: *fn (?[*:0]const u8) ?[*:0]u8,
    dispose_message: *fn (?[*]u8) void,
    context_create: *fn () *Context,
    context_set_diagnostic_handler: *fn (?*Context, ?*anyopaque, ?*anyopaque) void,
    context_get_diagnostic_handler: *fn (?*Context) ?*anyopaque,
    context_get_diagnostic_context: *fn (?*Context) ?*anyopaque,
    context_set_yield_callback: *fn (?*Context, ?*anyopaque, ?*anyopaque) void,
    context_should_discard_value_names: *fn (?*Context) i32,
    context_set_discard_value_names: *fn (?*Context, i32) void,
    context_dispose: *fn (?*Context) void,
    get_diag_info_description: *fn (?*DiagnosticInfo) ?[*:0]u8,
    get_diag_info_severity: *fn (?*DiagnosticInfo) DiagnosticSeverity,
    get_md_kind_id_in_context: *fn (?*Context, ?[*]const u8, u32) u32,
    get_sync_scope_id: *fn (?*Context, ?[*]const u8, usize) u32,
    get_enum_attribute_kind_for_name: *fn (?[*]const u8, usize) u32,
    get_last_enum_attribute_kind: *fn () u32,
    create_enum_attribute: *fn (?*Context, u32, u64) *Attribute,
    get_enum_attribute_kind: *fn (?*Attribute) u32,
    get_enum_attribute_value: *fn (?*Attribute) u64,
    create_type_attribute: *fn (?*Context, u32, ?*Type) *Attribute,
    get_type_attribute_value: *fn (?*Attribute) *Type,
    create_constant_range_attribute: *fn (?*Context, u32, u32, ?[*]const u64, ?[*]const u64) *Attribute,
    create_denormal_fp_env_attribute: *fn (
        ?*Context, DenormalModeKind, DenormalModeKind, DenormalModeKind, DenormalModeKind
    ) *Attribute,
    create_string_attribute: *fn (?*Context, ?[*]const u8, u32, ?[*]const u8, u32) *Attribute,
    get_string_attribute_kind: *fn (?*Attribute, ?*u32) ?[*:0]const u8,
    get_string_attribute_value: *fn (?*Attribute, ?*u32) ?[*:0]const u8,
    is_enum_attribute: *fn (?*Attribute) i32,
    is_string_attribute: *fn (?*Attribute) i32,
    is_type_attribute: *fn (?*Attribute) i32,
    get_type_by_name2: *fn (?*Context, ?[*:0]const u8) *Type,
    module_create_with_name_in_context: *fn (?[*:0]const u8, ?*Context) *Module,
    clone_module: *fn (?*Module) *Module,
    dispose_module: *fn (?*Module) void,
    is_new_dbg_info_format: *fn (?*Module) i32,
    set_is_new_dbg_info_format: *fn (?*Module, i32) void,
    get_module_identifier: *fn (?*Module, ?*usize) ?[*:0]const u8,
    set_module_identifier: *fn (?*Module, ?[*]const u8, usize) void,
    get_source_file_name: *fn (?*Module, ?*usize) ?[*:0]const u8,
    set_source_file_name: *fn (?*Module, ?[*]const u8, usize) void,
    get_data_layout_str: *fn (?*Module) ?[*:0]const u8,
    get_data_layout: *fn (?*Module) ?[*:0]const u8,
    set_data_layout: *fn (?*Module, ?[*:0]const u8) void,
    get_target: *fn (?*Module) ?[*:0]const u8,
    set_target: *fn (?*Module, ?[*:0]const u8) void,
    get_module_flag: *fn (?*Module, ?[*]const u8, usize) *Metadata,
    add_module_flag: *fn (?*Module, ModuleFlagBehavior, ?[*]const u8, usize, ?*Metadata) void,
    dump_module: *fn (?*Module) void,
    print_module_to_file: *fn (?*Module, ?[*:0]const u8, ?*?[*:0]u8) i32,
    print_module_to_string: *fn (?*Module) ?[*:0]u8,
    get_module_inline_asm: *fn (?*Module, ?*usize) ?[*:0]const u8,
    set_module_inline_asm2: *fn (?*Module, ?[*]const u8, usize) void,
    append_module_inline_asm: *fn (?*Module, ?[*]const u8, usize) void,
    get_inline_asm: *fn (?*Type, ?[*]const u8, usize, ?[*]const u8, usize, i32, i32, InlineAsmDialect, i32) *Value,
    get_inline_asm_asm_string: *fn (?*Value, ?*usize) ?[*:0]const u8,
    get_inline_asm_constraint_string: *fn (?*Value, ?*usize) ?[*:0]const u8,
    get_inline_asm_dialect: *fn (?*Value) InlineAsmDialect,
    get_inline_asm_function_type: *fn (?*Value) *Type,
    get_inline_asm_has_side_effects: *fn (?*Value) i32,
    get_inline_asm_needs_aligned_stack: *fn (?*Value) i32,
    get_inline_asm_can_unwind: *fn (?*Value) i32,
    get_module_context: *fn (?*Module) *Context,
    get_type_by_name: *fn (?*Module, ?[*:0]const u8) *Type,
    get_first_named_metadata: *fn (?*Module) ?*NamedMdNode,
    get_last_named_metadata: *fn (?*Module) ?*NamedMdNode,
    get_next_named_metadata: *fn (?*NamedMdNode) ?*NamedMdNode,
    get_previous_named_metadata: *fn (?*NamedMdNode) ?*NamedMdNode,
    get_named_metadata: *fn (?*Module, ?[*]const u8, usize) ?*NamedMdNode,
    get_or_insert_named_metadata: *fn (?*Module, ?[*]const u8, usize) *NamedMdNode,
    get_named_metadata_name: *fn (?*NamedMdNode, ?*usize) ?[*:0]const u8,
    get_named_metadata_num_operands: *fn (?*Module, ?[*:0]const u8) u32,
    get_named_metadata_operands: *fn (?*Module, ?[*:0]const u8, ?*?*Value) void,
    add_named_metadata_operand: *fn (?*Module, ?[*:0]const u8, ?*Value) void,
    get_debug_loc_directory: *fn (?*Value, ?*u32) ?[*:0]const u8,
    get_debug_loc_filename: *fn (?*Value, ?*u32) ?[*:0]const u8,
    get_debug_loc_line: *fn (?*Value) u32,
    get_debug_loc_column: *fn (?*Value) u32,
    add_function: *fn (?*Module, ?[*:0]const u8, ?*Type) *Value,
    get_or_insert_function: *fn (?*Module, ?[*]const u8, usize, ?*Type) *Value,
    get_named_function: *fn (?*Module, ?[*:0]const u8) ?*Value,
    get_named_function_with_length: *fn (?*Module, ?[*]const u8, usize) ?*Value,
    get_first_function: *fn (?*Module) ?*Value,
    get_last_function: *fn (?*Module) ?*Value,
    get_next_function: *fn (?*Value) ?*Value,
    get_previous_function: *fn (?*Value) ?*Value,
    set_module_inline_asm: *fn (?*Module, ?[*:0]const u8) void,
    get_type_kind: *fn (?*Type) TypeKind,
    type_is_sized: *fn (?*Type) i32,
    get_type_context: *fn (?*Type) *Context,
    dump_type: *fn (?*Type) void,
    print_type_to_string: *fn (?*Type) ?[*:0]u8,
    byte_type_in_context: *fn (?*Context, u32) *Type,
    get_byte_type_width: *fn (?*Type) u32,
    int1_type_in_context: *fn (?*Context) *Type,
    int8_type_in_context: *fn (?*Context) *Type,
    int16_type_in_context: *fn (?*Context) *Type,
    int32_type_in_context: *fn (?*Context) *Type,
    int64_type_in_context: *fn (?*Context) *Type,
    int128_type_in_context: *fn (?*Context) *Type,
    int_type_in_context: *fn (?*Context, u32) *Type,
    get_int_type_width: *fn (?*Type) u32,
    half_type_in_context: *fn (?*Context) *Type,
    b_float_type_in_context: *fn (?*Context) *Type,
    float_type_in_context: *fn (?*Context) *Type,
    double_type_in_context: *fn (?*Context) *Type,
    x86_fp80_type_in_context: *fn (?*Context) *Type,
    fp128_type_in_context: *fn (?*Context) *Type,
    ppcfp128_type_in_context: *fn (?*Context) *Type,
    function_type: *fn (?*Type, ?[*]?*Type, u32, i32) *Type,
    is_function_var_arg: *fn (?*Type) i32,
    get_return_type: *fn (?*Type) *Type,
    count_param_types: *fn (?*Type) u32,
    get_param_types: *fn (?*Type, ?*?*Type) void,
    struct_type_in_context: *fn (?*Context, ?[*]?*Type, u32, i32) *Type,
    struct_create_named: *fn (?*Context, ?[*:0]const u8) *Type,
    get_struct_name: *fn (?*Type) ?[*:0]const u8,
    struct_set_body: *fn (?*Type, ?[*]?*Type, u32, i32) void,
    count_struct_element_types: *fn (?*Type) u32,
    get_struct_element_types: *fn (?*Type, ?*?*Type) void,
    struct_get_type_at_index: *fn (?*Type, u32) *Type,
    is_packed_struct: *fn (?*Type) i32,
    is_opaque_struct: *fn (?*Type) i32,
    is_literal_struct: *fn (?*Type) i32,
    get_element_type: *fn (?*Type) ?*Type,
    get_subtypes: *fn (?*Type, ?*?*Type) void,
    get_num_contained_types: *fn (?*Type) u32,
    array_type: *fn (?*Type, u32) *Type,
    array_type2: *fn (?*Type, u64) *Type,
    get_array_length: *fn (?*Type) u32,
    get_array_length2: *fn (?*Type) u64,
    pointer_type: *fn (?*Type, u32) *Type,
    pointer_type_is_opaque: *fn (?*Type) i32,
    pointer_type_in_context: *fn (?*Context, u32) *Type,
    get_pointer_address_space: *fn (?*Type) u32,
    vector_type: *fn (?*Type, u32) *Type,
    scalable_vector_type: *fn (?*Type, u32) *Type,
    get_vector_size: *fn (?*Type) u32,
    get_constant_ptr_auth_pointer: *fn (?*Value) *Value,
    get_constant_ptr_auth_key: *fn (?*Value) *Value,
    get_constant_ptr_auth_discriminator: *fn (?*Value) *Value,
    get_constant_ptr_auth_addr_discriminator: *fn (?*Value) *Value,
    void_type_in_context: *fn (?*Context) *Type,
    label_type_in_context: *fn (?*Context) *Type,
    x86_amx_type_in_context: *fn (?*Context) *Type,
    token_type_in_context: *fn (?*Context) *Type,
    metadata_type_in_context: *fn (?*Context) *Type,
    target_ext_type_in_context: *fn (?*Context, ?[*]const u8, ?[*]?*Type, u32, ?[*]u32, u32) *Type,
    get_target_ext_type_name: *fn (?*Type) ?[*:0]const u8,
    get_target_ext_type_num_type_params: *fn (?*Type) u32,
    get_target_ext_type_type_param: *fn (?*Type, u32) *Type,
    get_target_ext_type_num_int_params: *fn (?*Type) u32,
    get_target_ext_type_int_param: *fn (?*Type, u32) u32,
    type_of: *fn (?*Value) *Type,
    get_value_kind: *fn (?*Value) ValueKind,
    get_value_name2: *fn (?*Value, ?*usize) ?[*:0]const u8,
    set_value_name2: *fn (?*Value, ?[*]const u8, usize) void,
    dump_value: *fn (?*Value) void,
    print_value_to_string: *fn (?*Value) ?[*:0]u8,
    get_value_context: *fn (?*Value) *Context,
    print_dbg_record_to_string: *fn (?*DbgRecord) ?[*:0]u8,
    replace_all_uses_with: *fn (?*Value, ?*Value) void,
    is_constant: *fn (?*Value) i32,
    is_undef: *fn (?*Value) i32,
    is_poison: *fn (?*Value) i32,
    is_amd_node: *fn (?*Value) ?*Value,
    is_a_value_as_metadata: *fn (?*Value) ?*Value,
    is_amd_string: *fn (?*Value) ?*Value,
    get_value_name: *fn (?*Value) ?[*:0]const u8,
    set_value_name: *fn (?*Value, ?[*:0]const u8) void,
    get_first_use: *fn (?*Value) ?*Use,
    get_next_use: *fn (?*Use) ?*Use,
    get_user: *fn (?*Use) *Value,
    get_used_value: *fn (?*Use) *Value,
    get_operand: *fn (?*Value, u32) *Value,
    get_operand_use: *fn (?*Value, u32) *Use,
    set_operand: *fn (?*Value, u32, ?*Value) void,
    get_num_operands: *fn (?*Value) i32,
    const_null: *fn (?*Type) *Value,
    const_all_ones: *fn (?*Type) *Value,
    get_undef: *fn (?*Type) *Value,
    get_poison: *fn (?*Type) *Value,
    is_null: *fn (?*Value) i32,
    const_pointer_null: *fn (?*Type) *Value,
    const_int: *fn (?*Type, u64, i32) *Value,
    const_int_of_arbitrary_precision: *fn (?*Type, u32, ?[*]const u64) *Value,
    const_int_of_string: *fn (?*Type, ?[*:0]const u8, u8) *Value,
    const_int_of_string_and_size: *fn (?*Type, ?[*]const u8, u32, u8) *Value,
    const_byte: *fn (?*Type, u64) *Value,
    const_byte_of_arbitrary_precision: *fn (?*Type, u32, ?[*]const u64) *Value,
    const_byte_of_string_and_size: *fn (?*Type, ?[*]const u8, usize, u8) *Value,
    const_real: *fn (?*Type, f64) *Value,
    const_real_of_string: *fn (?*Type, ?[*:0]const u8) *Value,
    const_real_of_string_and_size: *fn (?*Type, ?[*]const u8, u32) *Value,
    const_fp_from_bits: *fn (?*Type, ?[*]const u64) *Value,
    const_int_get_z_ext_value: *fn (?*Value) u64,
    const_int_get_s_ext_value: *fn (?*Value) i64,
    const_byte_get_z_ext_value: *fn (?*Value) u64,
    const_byte_get_s_ext_value: *fn (?*Value) i64,
    const_real_get_double: *fn (?*Value, ?*i32) f64,
    const_string_in_context: *fn (?*Context, ?[*]const u8, u32, i32) *Value,
    const_string_in_context2: *fn (?*Context, ?[*]const u8, usize, i32) *Value,
    is_constant_string: *fn (?*Value) i32,
    get_as_string: *fn (?*Value, ?*usize) ?[*:0]const u8,
    get_raw_data_values: *fn (?*Value, ?*usize) ?[*:0]const u8,
    const_struct_in_context: *fn (?*Context, ?[*]?*Value, u32, i32) *Value,
    const_array: *fn (?*Type, ?[*]?*Value, u32) *Value,
    const_array2: *fn (?*Type, ?[*]?*Value, u64) *Value,
    const_data_array: *fn (?*Type, ?[*]const u8, usize) *Value,
    const_named_struct: *fn (?*Type, ?[*]?*Value, u32) *Value,
    get_aggregate_element: *fn (?*Value, u32) *Value,
    const_vector: *fn (?[*]?*Value, u32) *Value,
    constant_ptr_auth: *fn (?*Value, ?*Value, ?*Value, ?*Value) *Value,
    get_const_opcode: *fn (?*Value) Opcode,
    align_of: *fn (?*Type) *Value,
    size_of: *fn (?*Type) *Value,
    const_neg: *fn (?*Value) *Value,
    const_nsw_neg: *fn (?*Value) *Value,
    const_not: *fn (?*Value) *Value,
    const_add: *fn (?*Value, ?*Value) *Value,
    const_nsw_add: *fn (?*Value, ?*Value) *Value,
    const_nuw_add: *fn (?*Value, ?*Value) *Value,
    const_sub: *fn (?*Value, ?*Value) *Value,
    const_nsw_sub: *fn (?*Value, ?*Value) *Value,
    const_nuw_sub: *fn (?*Value, ?*Value) *Value,
    const_xor: *fn (?*Value, ?*Value) *Value,
    const_gep2: *fn (?*Type, ?*Value, ?[*]?*Value, u32) *Value,
    const_in_bounds_gep2: *fn (?*Type, ?*Value, ?[*]?*Value, u32) *Value,
    const_gep_with_no_wrap_flags: *fn (?*Type, ?*Value, ?[*]?*Value, u32, u32) *Value,
    const_trunc: *fn (?*Value, ?*Type) *Value,
    const_ptr_to_int: *fn (?*Value, ?*Type) *Value,
    const_int_to_ptr: *fn (?*Value, ?*Type) *Value,
    const_bit_cast: *fn (?*Value, ?*Type) *Value,
    const_addr_space_cast: *fn (?*Value, ?*Type) *Value,
    const_trunc_or_bit_cast: *fn (?*Value, ?*Type) *Value,
    const_pointer_cast: *fn (?*Value, ?*Type) *Value,
    const_extract_element: *fn (?*Value, ?*Value) *Value,
    const_insert_element: *fn (?*Value, ?*Value, ?*Value) *Value,
    const_shuffle_vector: *fn (?*Value, ?*Value, ?*Value) *Value,
    block_address: *fn (?*Value, ?*BasicBlock) *Value,
    get_block_address_function: *fn (?*Value) *Value,
    get_block_address_basic_block: *fn (?*Value) *BasicBlock,
    const_inline_asm: *fn (?*Type, ?[*:0]const u8, ?[*:0]const u8, i32, i32) *Value,
    get_global_parent: *fn (?*Value) *Module,
    is_declaration: *fn (?*Value) i32,
    is_a_instruction: *fn (?*Value) ?*Value,
    get_linkage: *fn (?*Value) Linkage,
    set_linkage: *fn (?*Value, Linkage) void,
    get_section: *fn (?*Value) ?[*:0]const u8,
    set_section: *fn (?*Value, ?[*:0]const u8) void,
    get_visibility: *fn (?*Value) Visibility,
    set_visibility: *fn (?*Value, Visibility) void,
    get_dll_storage_class: *fn (?*Value) DllStorageClass,
    set_dll_storage_class: *fn (?*Value, DllStorageClass) void,
    get_unnamed_address: *fn (?*Value) UnnamedAddr,
    set_unnamed_address: *fn (?*Value, UnnamedAddr) void,
    global_get_value_type: *fn (?*Value) *Type,
    has_unnamed_addr: *fn (?*Value) i32,
    set_unnamed_addr: *fn (?*Value, i32) void,
    get_alignment: *fn (?*Value) u32,
    set_alignment: *fn (?*Value, u32) void,
    global_set_metadata: *fn (?*Value, u32, ?*Metadata) void,
    global_add_metadata: *fn (?*Value, u32, ?*Metadata) void,
    global_erase_metadata: *fn (?*Value, u32) void,
    global_clear_metadata: *fn (?*Value) void,
    global_add_debug_info: *fn (?*Value, ?*Metadata) void,
    add_global: *fn (?*Module, ?*Type, ?[*:0]const u8) *Value,
    add_global_in_address_space: *fn (?*Module, ?*Type, ?[*]const u8, u32) *Value,
    get_named_global: *fn (?*Module, ?[*:0]const u8) ?*Value,
    get_named_global_with_length: *fn (?*Module, ?[*]const u8, usize) ?*Value,
    get_first_global: *fn (?*Module) ?*Value,
    get_last_global: *fn (?*Module) ?*Value,
    get_next_global: *fn (?*Value) ?*Value,
    get_previous_global: *fn (?*Value) ?*Value,
    delete_global: *fn (?*Value) void,
    get_initializer: *fn (?*Value) ?*Value,
    set_initializer: *fn (?*Value, ?*Value) void,
    is_thread_local: *fn (?*Value) i32,
    set_thread_local: *fn (?*Value, i32) void,
    is_global_constant: *fn (?*Value) i32,
    set_global_constant: *fn (?*Value, i32) void,
    get_thread_local_mode: *fn (?*Value) ThreadLocalMode,
    set_thread_local_mode: *fn (?*Value, ThreadLocalMode) void,
    is_externally_initialized: *fn (?*Value) i32,
    set_externally_initialized: *fn (?*Value, i32) void,
    add_alias2: *fn (?*Module, ?*Type, u32, ?*Value, ?[*:0]const u8) *Value,
    get_named_global_alias: *fn (?*Module, ?[*]const u8, usize) ?*Value,
    get_first_global_alias: *fn (?*Module) ?*Value,
    get_last_global_alias: *fn (?*Module) ?*Value,
    get_next_global_alias: *fn (?*Value) ?*Value,
    get_previous_global_alias: *fn (?*Value) ?*Value,
    alias_get_aliasee: *fn (?*Value) *Value,
    alias_set_aliasee: *fn (?*Value, ?*Value) void,
    delete_function: *fn (?*Value) void,
    has_personality_fn: *fn (?*Value) i32,
    get_personality_fn: *fn (?*Value) ?*Value,
    set_personality_fn: *fn (?*Value, ?*Value) void,
    lookup_intrinsic_id: *fn (?[*]const u8, usize) u32,
    get_intrinsic_id: *fn (?*Value) u32,
    get_intrinsic_declaration: *fn (?*Module, u32, ?[*]?*Type, usize) *Value,
    intrinsic_get_type: *fn (?*Context, u32, ?[*]?*Type, usize) *Type,
    intrinsic_get_name: *fn (u32, ?*usize) ?[*:0]const u8,
    intrinsic_copy_overloaded_name: *fn (u32, ?[*]?*Type, usize, ?*usize) ?[*:0]u8,
    intrinsic_copy_overloaded_name2: *fn (?*Module, u32, ?[*]?*Type, usize, ?*usize) ?[*:0]u8,
    intrinsic_is_overloaded: *fn (u32) i32,
    get_function_call_conv: *fn (?*Value) u32,
    set_function_call_conv: *fn (?*Value, u32) void,
    get_gc: *fn (?*Value) ?[*:0]const u8,
    set_gc: *fn (?*Value, ?[*:0]const u8) void,
    get_prefix_data: *fn (?*Value) *Value,
    has_prefix_data: *fn (?*Value) i32,
    set_prefix_data: *fn (?*Value, ?*Value) void,
    get_prologue_data: *fn (?*Value) *Value,
    has_prologue_data: *fn (?*Value) i32,
    set_prologue_data: *fn (?*Value, ?*Value) void,
    add_attribute_at_index: *fn (?*Value, u32, ?*Attribute) void,
    get_attribute_count_at_index: *fn (?*Value, u32) u32,
    get_attributes_at_index: *fn (?*Value, u32, ?*?*Attribute) void,
    get_enum_attribute_at_index: *fn (?*Value, u32, u32) ?*Attribute,
    get_string_attribute_at_index: *fn (?*Value, u32, ?[*]const u8, u32) ?*Attribute,
    remove_enum_attribute_at_index: *fn (?*Value, u32, u32) void,
    remove_string_attribute_at_index: *fn (?*Value, u32, ?[*]const u8, u32) void,
    add_target_dependent_function_attr: *fn (?*Value, ?[*:0]const u8, ?[*:0]const u8) void,
    count_params: *fn (?*Value) u32,
    get_params: *fn (?*Value, ?*?*Value) void,
    get_param: *fn (?*Value, u32) *Value,
    get_param_parent: *fn (?*Value) *Value,
    get_first_param: *fn (?*Value) ?*Value,
    get_last_param: *fn (?*Value) ?*Value,
    get_next_param: *fn (?*Value) ?*Value,
    get_previous_param: *fn (?*Value) ?*Value,
    set_param_alignment: *fn (?*Value, u32) void,
    add_global_i_func: *fn (?*Module, ?[*]const u8, usize, ?*Type, u32, ?*Value) *Value,
    get_named_global_i_func: *fn (?*Module, ?[*]const u8, usize) ?*Value,
    get_first_global_i_func: *fn (?*Module) ?*Value,
    get_last_global_i_func: *fn (?*Module) ?*Value,
    get_next_global_i_func: *fn (?*Value) ?*Value,
    get_previous_global_i_func: *fn (?*Value) ?*Value,
    get_global_i_func_resolver: *fn (?*Value) *Value,
    set_global_i_func_resolver: *fn (?*Value, ?*Value) void,
    erase_global_i_func: *fn (?*Value) void,
    remove_global_i_func: *fn (?*Value) void,
    md_string_in_context2: *fn (?*Context, ?[*]const u8, usize) *Metadata,
    md_node_in_context2: *fn (?*Context, ?[*]?*Metadata, usize) *Metadata,
    metadata_as_value: *fn (?*Context, ?*Metadata) *Value,
    value_as_metadata: *fn (?*Value) *Metadata,
    get_md_string: *fn (?*Value, ?*u32) ?[*:0]const u8,
    get_md_node_num_operands: *fn (?*Value) u32,
    get_md_node_operands: *fn (?*Value, ?*?*Value) void,
    replace_md_node_operand_with: *fn (?*Value, u32, ?*Metadata) void,
    md_string_in_context: *fn (?*Context, ?[*]const u8, u32) *Value,
    md_node_in_context: *fn (?*Context, ?[*]?*Value, u32) *Value,
    create_operand_bundle: *fn (?[*]const u8, usize, ?[*]?*Value, u32) *OperandBundle,
    dispose_operand_bundle: *fn (?*OperandBundle) void,
    get_operand_bundle_tag: *fn (?*OperandBundle, ?*usize) ?[*:0]const u8,
    get_num_operand_bundle_args: *fn (?*OperandBundle) u32,
    get_operand_bundle_arg_at_index: *fn (?*OperandBundle, u32) *Value,
    basic_block_as_value: *fn (?*BasicBlock) *Value,
    value_is_basic_block: *fn (?*Value) i32,
    value_as_basic_block: *fn (?*Value) *BasicBlock,
    get_basic_block_name: *fn (?*BasicBlock) ?[*:0]const u8,
    get_basic_block_parent: *fn (?*BasicBlock) ?*Value,
    get_basic_block_terminator: *fn (?*BasicBlock) ?*Value,
    count_basic_blocks: *fn (?*Value) u32,
    get_basic_blocks: *fn (?*Value, ?*?*BasicBlock) void,
    get_first_basic_block: *fn (?*Value) ?*BasicBlock,
    get_last_basic_block: *fn (?*Value) ?*BasicBlock,
    get_next_basic_block: *fn (?*BasicBlock) ?*BasicBlock,
    get_previous_basic_block: *fn (?*BasicBlock) ?*BasicBlock,
    get_entry_basic_block: *fn (?*Value) ?*BasicBlock,
    insert_existing_basic_block_after_insert_block: *fn (?*Builder, ?*BasicBlock) void,
    append_existing_basic_block: *fn (?*Value, ?*BasicBlock) void,
    create_basic_block_in_context: *fn (?*Context, ?[*:0]const u8) *BasicBlock,
    append_basic_block_in_context: *fn (?*Context, ?*Value, ?[*:0]const u8) *BasicBlock,
    insert_basic_block_in_context: *fn (?*Context, ?*BasicBlock, ?[*:0]const u8) *BasicBlock,
    delete_basic_block: *fn (?*BasicBlock) void,
    remove_basic_block_from_parent: *fn (?*BasicBlock) void,
    move_basic_block_before: *fn (?*BasicBlock, ?*BasicBlock) void,
    move_basic_block_after: *fn (?*BasicBlock, ?*BasicBlock) void,
    get_first_instruction: *fn (?*BasicBlock) ?*Value,
    get_last_instruction: *fn (?*BasicBlock) ?*Value,
    has_metadata: *fn (?*Value) i32,
    get_metadata: *fn (?*Value, u32) ?*Value,
    set_metadata: *fn (?*Value, u32, ?*Value) void,
    get_instruction_parent: *fn (?*Value) ?*BasicBlock,
    get_next_instruction: *fn (?*Value) ?*Value,
    get_previous_instruction: *fn (?*Value) ?*Value,
    instruction_remove_from_parent: *fn (?*Value) void,
    instruction_erase_from_parent: *fn (?*Value) void,
    delete_instruction: *fn (?*Value) void,
    get_instruction_opcode: *fn (?*Value) Opcode,
    get_i_cmp_predicate: *fn (?*Value) IntPredicate,
    get_i_cmp_same_sign: *fn (?*Value) i32,
    set_i_cmp_same_sign: *fn (?*Value, i32) void,
    get_f_cmp_predicate: *fn (?*Value) RealPredicate,
    instruction_clone: *fn (?*Value) *Value,
    is_a_terminator_inst: *fn (?*Value) ?*Value,
    get_first_dbg_record: *fn (?*Value) ?*DbgRecord,
    get_last_dbg_record: *fn (?*Value) ?*DbgRecord,
    get_next_dbg_record: *fn (?*DbgRecord) ?*DbgRecord,
    get_previous_dbg_record: *fn (?*DbgRecord) ?*DbgRecord,
    dbg_record_get_debug_loc: *fn (?*DbgRecord) *Metadata,
    dbg_record_get_kind: *fn (?*DbgRecord) DbgRecordKind,
    dbg_variable_record_get_value: *fn (?*DbgRecord, u32) *Value,
    dbg_variable_record_get_variable: *fn (?*DbgRecord) *Metadata,
    dbg_variable_record_get_expression: *fn (?*DbgRecord) *Metadata,
    get_num_arg_operands: *fn (?*Value) u32,
    set_instruction_call_conv: *fn (?*Value, u32) void,
    get_instruction_call_conv: *fn (?*Value) u32,
    set_instr_param_alignment: *fn (?*Value, u32, u32) void,
    add_call_site_attribute: *fn (?*Value, u32, ?*Attribute) void,
    get_call_site_attribute_count: *fn (?*Value, u32) u32,
    get_call_site_attributes: *fn (?*Value, u32, ?*?*Attribute) void,
    get_call_site_enum_attribute: *fn (?*Value, u32, u32) ?*Attribute,
    get_call_site_string_attribute: *fn (?*Value, u32, ?[*]const u8, u32) ?*Attribute,
    remove_call_site_enum_attribute: *fn (?*Value, u32, u32) void,
    remove_call_site_string_attribute: *fn (?*Value, u32, ?[*]const u8, u32) void,
    get_called_function_type: *fn (?*Value) *Type,
    get_called_value: *fn (?*Value) *Value,
    get_num_operand_bundles: *fn (?*Value) u32,
    get_operand_bundle_at_index: *fn (?*Value, u32) *OperandBundle,
    is_tail_call: *fn (?*Value) i32,
    set_tail_call: *fn (?*Value, i32) void,
    get_tail_call_kind: *fn (?*Value) TailCallKind,
    set_tail_call_kind: *fn (?*Value, TailCallKind) void,
    get_normal_dest: *fn (?*Value) ?*BasicBlock,
    get_unwind_dest: *fn (?*Value) ?*BasicBlock,
    set_normal_dest: *fn (?*Value, ?*BasicBlock) void,
    set_unwind_dest: *fn (?*Value, ?*BasicBlock) void,
    get_call_br_default_dest: *fn (?*Value) *BasicBlock,
    get_call_br_num_indirect_dests: *fn (?*Value) u32,
    get_call_br_indirect_dest: *fn (?*Value, u32) *BasicBlock,
    get_num_successors: *fn (?*Value) u32,
    get_successor: *fn (?*Value, u32) *BasicBlock,
    set_successor: *fn (?*Value, u32, ?*BasicBlock) void,
    is_conditional: *fn (?*Value) i32,
    get_condition: *fn (?*Value) *Value,
    set_condition: *fn (?*Value, ?*Value) void,
    get_switch_default_dest: *fn (?*Value) *BasicBlock,
    get_switch_case_value: *fn (?*Value, u32) *Value,
    set_switch_case_value: *fn (?*Value, u32, ?*Value) void,
    get_allocated_type: *fn (?*Value) *Type,
    is_in_bounds: *fn (?*Value) i32,
    set_is_in_bounds: *fn (?*Value, i32) void,
    get_gep_source_element_type: *fn (?*Value) *Type,
    gep_get_no_wrap_flags: *fn (?*Value) u32,
    gep_set_no_wrap_flags: *fn (?*Value, u32) void,
    add_incoming: *fn (?*Value, ?[*]?*Value, ?[*]?*BasicBlock, u32) void,
    count_incoming: *fn (?*Value) u32,
    get_incoming_value: *fn (?*Value, u32) *Value,
    get_incoming_block: *fn (?*Value, u32) *BasicBlock,
    get_num_indices: *fn (?*Value) u32,
    get_indices: *fn (?*Value) ?[*]const u32,
    create_builder_in_context: *fn (?*Context) *Builder,
    position_builder: *fn (?*Builder, ?*BasicBlock, ?*Value) void,
    position_builder_before_dbg_records: *fn (?*Builder, ?*BasicBlock, ?*Value) void,
    position_builder_before: *fn (?*Builder, ?*Value) void,
    position_builder_before_instr_and_dbg_records: *fn (?*Builder, ?*Value) void,
    position_builder_at_end: *fn (?*Builder, ?*BasicBlock) void,
    get_insert_block: *fn (?*Builder) ?*BasicBlock,
    clear_insertion_position: *fn (?*Builder) void,
    insert_into_builder: *fn (?*Builder, ?*Value) void,
    insert_into_builder_with_name: *fn (?*Builder, ?*Value, ?[*:0]const u8) void,
    dispose_builder: *fn (?*Builder) void,
    get_current_debug_location2: *fn (?*Builder) ?*Metadata,
    set_current_debug_location2: *fn (?*Builder, ?*Metadata) void,
    set_inst_debug_location: *fn (?*Builder, ?*Value) void,
    add_metadata_to_inst: *fn (?*Builder, ?*Value) void,
    builder_get_default_fp_math_tag: *fn (?*Builder) *Metadata,
    builder_set_default_fp_math_tag: *fn (?*Builder, ?*Metadata) void,
    get_builder_context: *fn (?*Builder) *Context,
    set_current_debug_location: *fn (?*Builder, ?*Value) void,
    get_current_debug_location: *fn (?*Builder) ?*Value,
    build_ret_void: *fn (?*Builder) *Value,
    build_ret: *fn (?*Builder, ?*Value) *Value,
    build_aggregate_ret: *fn (?*Builder, ?[*]?*Value, u32) *Value,
    build_br: *fn (?*Builder, ?*BasicBlock) *Value,
    build_cond_br: *fn (?*Builder, ?*Value, ?*BasicBlock, ?*BasicBlock) *Value,
    build_switch: *fn (?*Builder, ?*Value, ?*BasicBlock, u32) *Value,
    build_indirect_br: *fn (?*Builder, ?*Value, u32) *Value,
    build_call_br: *fn (
        ?*Builder, ?*Type, ?*Value, ?*BasicBlock, ?[*]?*BasicBlock, u32, ?[*]?*Value, u32, ?[*]?*OperandBundle, u32,
        ?[*:0]const u8
    ) *Value,
    build_invoke2: *fn (
        ?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?*BasicBlock, ?*BasicBlock, ?[*:0]const u8
    ) *Value,
    build_invoke_with_operand_bundles: *fn (
        ?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?*BasicBlock, ?*BasicBlock, ?[*]?*OperandBundle, u32,
        ?[*:0]const u8
    ) *Value,
    build_unreachable: *fn (?*Builder) *Value,
    build_resume: *fn (?*Builder, ?*Value) *Value,
    build_landing_pad: *fn (?*Builder, ?*Type, ?*Value, u32, ?[*:0]const u8) *Value,
    build_cleanup_ret: *fn (?*Builder, ?*Value, ?*BasicBlock) *Value,
    build_catch_ret: *fn (?*Builder, ?*Value, ?*BasicBlock) *Value,
    build_catch_pad: *fn (?*Builder, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value,
    build_cleanup_pad: *fn (?*Builder, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value,
    build_catch_switch: *fn (?*Builder, ?*Value, ?*BasicBlock, u32, ?[*:0]const u8) *Value,
    add_case: *fn (?*Value, ?*Value, ?*BasicBlock) void,
    add_destination: *fn (?*Value, ?*BasicBlock) void,
    get_num_clauses: *fn (?*Value) u32,
    get_clause: *fn (?*Value, u32) *Value,
    add_clause: *fn (?*Value, ?*Value) void,
    is_cleanup: *fn (?*Value) i32,
    set_cleanup: *fn (?*Value, i32) void,
    add_handler: *fn (?*Value, ?*BasicBlock) void,
    get_num_handlers: *fn (?*Value) u32,
    get_handlers: *fn (?*Value, ?*?*BasicBlock) void,
    get_arg_operand: *fn (?*Value, u32) *Value,
    set_arg_operand: *fn (?*Value, u32, ?*Value) void,
    get_parent_catch_switch: *fn (?*Value) ?*Value,
    set_parent_catch_switch: *fn (?*Value, ?*Value) void,
    build_add: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_nsw_add: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_nuw_add: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_f_add: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_sub: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_nsw_sub: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_nuw_sub: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_f_sub: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_mul: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_nsw_mul: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_nuw_mul: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_f_mul: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_u_div: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_exact_u_div: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_s_div: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_exact_s_div: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_f_div: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_u_rem: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_s_rem: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_f_rem: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_shl: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_l_shr: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_a_shr: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_and: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_or: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_xor: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_bin_op: *fn (?*Builder, Opcode, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_neg: *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value,
    build_nsw_neg: *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value,
    build_f_neg: *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value,
    build_not: *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value,
    get_nuw: *fn (?*Value) i32,
    set_nuw: *fn (?*Value, i32) void,
    get_nsw: *fn (?*Value) i32,
    set_nsw: *fn (?*Value, i32) void,
    get_exact: *fn (?*Value) i32,
    set_exact: *fn (?*Value, i32) void,
    get_n_neg: *fn (?*Value) i32,
    set_n_neg: *fn (?*Value, i32) void,
    get_fast_math_flags: *fn (?*Value) u32,
    set_fast_math_flags: *fn (?*Value, u32) void,
    can_value_use_fast_math_flags: *fn (?*Value) i32,
    get_is_disjoint: *fn (?*Value) i32,
    set_is_disjoint: *fn (?*Value, i32) void,
    build_malloc: *fn (?*Builder, ?*Type, ?[*:0]const u8) *Value,
    build_array_malloc: *fn (?*Builder, ?*Type, ?*Value, ?[*:0]const u8) *Value,
    build_mem_set: *fn (?*Builder, ?*Value, ?*Value, ?*Value, u32) *Value,
    build_mem_cpy: *fn (?*Builder, ?*Value, u32, ?*Value, u32, ?*Value) *Value,
    build_mem_move: *fn (?*Builder, ?*Value, u32, ?*Value, u32, ?*Value) *Value,
    build_alloca: *fn (?*Builder, ?*Type, ?[*:0]const u8) *Value,
    build_array_alloca: *fn (?*Builder, ?*Type, ?*Value, ?[*:0]const u8) *Value,
    build_free: *fn (?*Builder, ?*Value) *Value,
    build_load2: *fn (?*Builder, ?*Type, ?*Value, ?[*:0]const u8) *Value,
    build_store: *fn (?*Builder, ?*Value, ?*Value) *Value,
    build_gep2: *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value,
    build_in_bounds_gep2: *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value,
    build_gep_with_no_wrap_flags: *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8, u32) *Value,
    build_struct_gep2: *fn (?*Builder, ?*Type, ?*Value, u32, ?[*:0]const u8) *Value,
    build_global_string: *fn (?*Builder, ?[*:0]const u8, ?[*:0]const u8) *Value,
    build_global_string_ptr: *fn (?*Builder, ?[*:0]const u8, ?[*:0]const u8) *Value,
    get_volatile: *fn (?*Value) i32,
    set_volatile: *fn (?*Value, i32) void,
    get_weak: *fn (?*Value) i32,
    set_weak: *fn (?*Value, i32) void,
    get_ordering: *fn (?*Value) AtomicOrdering,
    set_ordering: *fn (?*Value, AtomicOrdering) void,
    get_atomic_rmw_bin_op: *fn (?*Value) AtomicRmwBinOp,
    set_atomic_rmw_bin_op: *fn (?*Value, AtomicRmwBinOp) void,
    build_trunc: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_z_ext: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_s_ext: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_fp_to_ui: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_fp_to_si: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_ui_to_fp: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_si_to_fp: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_fp_trunc: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_fp_ext: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_ptr_to_int: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_int_to_ptr: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_bit_cast: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_addr_space_cast: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_z_ext_or_bit_cast: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_s_ext_or_bit_cast: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_trunc_or_bit_cast: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_cast: *fn (?*Builder, Opcode, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_pointer_cast: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_int_cast2: *fn (?*Builder, ?*Value, ?*Type, i32, ?[*:0]const u8) *Value,
    build_fp_cast: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_int_cast: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    get_cast_opcode: *fn (?*Value, i32, ?*Type, i32) Opcode,
    build_i_cmp: *fn (?*Builder, IntPredicate, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_f_cmp: *fn (?*Builder, RealPredicate, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_phi: *fn (?*Builder, ?*Type, ?[*:0]const u8) *Value,
    build_call2: *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value,
    build_call_with_operand_bundles: *fn (
        ?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*]?*OperandBundle, u32, ?[*:0]const u8
    ) *Value,
    build_select: *fn (?*Builder, ?*Value, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_va_arg: *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value,
    build_extract_element: *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_insert_element: *fn (?*Builder, ?*Value, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_shuffle_vector: *fn (?*Builder, ?*Value, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_extract_value: *fn (?*Builder, ?*Value, u32, ?[*:0]const u8) *Value,
    build_insert_value: *fn (?*Builder, ?*Value, ?*Value, u32, ?[*:0]const u8) *Value,
    build_freeze: *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value,
    build_is_null: *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value,
    build_is_not_null: *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value,
    build_ptr_diff2: *fn (?*Builder, ?*Type, ?*Value, ?*Value, ?[*:0]const u8) *Value,
    build_fence: *fn (?*Builder, AtomicOrdering, i32, ?[*:0]const u8) *Value,
    build_fence_sync_scope: *fn (?*Builder, AtomicOrdering, u32, ?[*:0]const u8) *Value,
    build_atomic_rmw: *fn (?*Builder, AtomicRmwBinOp, ?*Value, ?*Value, AtomicOrdering, i32) *Value,
    build_atomic_rmw_sync_scope: *fn (?*Builder, AtomicRmwBinOp, ?*Value, ?*Value, AtomicOrdering, u32) *Value,
    build_atomic_cmp_xchg: *fn (?*Builder, ?*Value, ?*Value, ?*Value, AtomicOrdering, AtomicOrdering, i32) *Value,
    build_atomic_cmp_xchg_sync_scope: *fn (
        ?*Builder, ?*Value, ?*Value, ?*Value, AtomicOrdering, AtomicOrdering, u32
    ) *Value,
    get_num_mask_elements: *fn (?*Value) u32,
    get_undef_mask_elem: *fn () i32,
    get_mask_value: *fn (?*Value, u32) i32,
    is_atomic_single_thread: *fn (?*Value) i32,
    set_atomic_single_thread: *fn (?*Value, i32) void,
    is_atomic: *fn (?*Value) i32,
    get_atomic_sync_scope_id: *fn (?*Value) u32,
    set_atomic_sync_scope_id: *fn (?*Value, u32) void,
    get_cmp_xchg_success_ordering: *fn (?*Value) AtomicOrdering,
    set_cmp_xchg_success_ordering: *fn (?*Value, AtomicOrdering) void,
    get_cmp_xchg_failure_ordering: *fn (?*Value) AtomicOrdering,
    set_cmp_xchg_failure_ordering: *fn (?*Value, AtomicOrdering) void,
    create_module_provider_for_existing_module: *fn (?*Module) *ModuleProvider,
    dispose_module_provider: *fn (?*ModuleProvider) void,
    create_memory_buffer_with_contents_of_file: *fn (?[*:0]const u8, ?*?*MemoryBuffer, ?*?[*:0]u8) i32,
    create_memory_buffer_with_stdin: *fn (?*?*MemoryBuffer, ?*?[*:0]u8) i32,
    create_memory_buffer_with_memory_range: *fn (?[*]const u8, usize, ?[*:0]const u8, i32) *MemoryBuffer,
    create_memory_buffer_with_memory_range_copy: *fn (?[*]const u8, usize, ?[*:0]const u8) *MemoryBuffer,
    get_buffer_start: *fn (?*MemoryBuffer) ?[*:0]const u8,
    get_buffer_size: *fn (?*MemoryBuffer) usize,
    dispose_memory_buffer: *fn (?*MemoryBuffer) void,
    create_pass_manager: *fn () *PassManager,
    create_function_pass_manager_for_module: *fn (?*Module) *PassManager,
    create_function_pass_manager: *fn (?*ModuleProvider) *PassManager,
    run_pass_manager: *fn (?*PassManager, ?*Module) i32,
    initialize_function_pass_manager: *fn (?*PassManager) i32,
    run_function_pass_manager: *fn (?*PassManager, ?*Value) i32,
    finalize_function_pass_manager: *fn (?*PassManager) i32,
    dispose_pass_manager: *fn (?*PassManager) void,
    start_multithreaded: *fn () i32,
    stop_multithreaded: *fn () void,
    is_multithreaded: *fn () i32,
    get_or_insert_comdat: *fn (?*Module, ?[*:0]const u8) *Comdat,
    get_comdat: *fn (?*Value) ?*Comdat,
    set_comdat: *fn (?*Value, ?*Comdat) void,
    get_comdat_selection_kind: *fn (?*Comdat) ComdatSelectionKind,
    set_comdat_selection_kind: *fn (?*Comdat, ComdatSelectionKind) void,
    debug_metadata_version: *fn () u32,
    get_module_debug_metadata_version: *fn (?*Module) u32,
    strip_module_debug_info: *fn (?*Module) i32,
    create_di_builder_disallow_unresolved: *fn (?*Module) *DiBuilder,
    create_di_builder: *fn (?*Module) *DiBuilder,
    dispose_di_builder: *fn (?*DiBuilder) void,
    di_builder_finalize: *fn (?*DiBuilder) void,
    di_builder_finalize_subprogram: *fn (?*DiBuilder, ?*Metadata) void,
    di_builder_create_compile_unit: *fn (
        ?*DiBuilder, DwarfSourceLanguage, ?*Metadata, ?[*]const u8, usize, i32, ?[*]const u8, usize, u32, ?[*]const u8,
        usize, DwarfEmissionKind, u32, i32, i32, ?[*]const u8, usize, ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_file: *fn (?*DiBuilder, ?[*]const u8, usize, ?[*]const u8, usize) *Metadata,
    di_builder_create_file_with_checksum: *fn (
        ?*DiBuilder, ?[*]const u8, usize, ?[*]const u8, usize, ChecksumKind, ?[*]const u8, usize, ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_module: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?[*]const u8, usize, ?[*]const u8, usize, ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_name_space: *fn (?*DiBuilder, ?*Metadata, ?[*]const u8, usize, i32) *Metadata,
    di_builder_create_function: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32, i32, u32,
        i32, i32
    ) *Metadata,
    di_builder_create_lexical_block: *fn (?*DiBuilder, ?*Metadata, ?*Metadata, u32, u32) *Metadata,
    di_builder_create_lexical_block_file: *fn (?*DiBuilder, ?*Metadata, ?*Metadata, u32) *Metadata,
    di_builder_create_imported_module_from_namespace: *fn (
        ?*DiBuilder, ?*Metadata, ?*Metadata, ?*Metadata, u32
    ) *Metadata,
    di_builder_create_imported_module_from_alias: *fn (
        ?*DiBuilder, ?*Metadata, ?*Metadata, ?*Metadata, u32, ?[*]?*Metadata, u32
    ) *Metadata,
    di_builder_create_imported_module_from_module: *fn (
        ?*DiBuilder, ?*Metadata, ?*Metadata, ?*Metadata, u32, ?[*]?*Metadata, u32
    ) *Metadata,
    di_builder_create_imported_declaration: *fn (
        ?*DiBuilder, ?*Metadata, ?*Metadata, ?*Metadata, u32, ?[*]const u8, usize, ?[*]?*Metadata, u32
    ) *Metadata,
    di_builder_create_debug_location: *fn (?*Context, u32, u32, ?*Metadata, ?*Metadata) *Metadata,
    di_location_get_line: *fn (?*Metadata) u32,
    di_location_get_column: *fn (?*Metadata) u32,
    di_location_get_scope: *fn (?*Metadata) *Metadata,
    di_location_get_inlined_at: *fn (?*Metadata) *Metadata,
    di_scope_get_file: *fn (?*Metadata) *Metadata,
    di_file_get_directory: *fn (?*Metadata, ?*u32) ?[*:0]const u8,
    di_file_get_filename: *fn (?*Metadata, ?*u32) ?[*:0]const u8,
    di_file_get_source: *fn (?*Metadata, ?*u32) ?[*:0]const u8,
    di_builder_get_or_create_type_array: *fn (?*DiBuilder, ?[*]?*Metadata, usize) *Metadata,
    di_builder_create_subroutine_type: *fn (?*DiBuilder, ?*Metadata, ?[*]?*Metadata, u32, i32) *Metadata,
    di_builder_create_macro: *fn (
        ?*DiBuilder, ?*Metadata, u32, DwarfMacinfoRecordType, ?[*]const u8, usize, ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_temp_macro_file: *fn (?*DiBuilder, ?*Metadata, u32, ?*Metadata) *Metadata,
    di_builder_create_enumerator: *fn (?*DiBuilder, ?[*]const u8, usize, i64, i32) *Metadata,
    di_builder_create_enumerator_of_arbitrary_precision: *fn (
        ?*DiBuilder, ?[*]const u8, usize, u64, ?[*]const u64, i32
    ) *Metadata,
    di_builder_create_enumeration_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, ?[*]?*Metadata, u32, ?*Metadata
    ) *Metadata,
    di_builder_create_union_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, i32, ?[*]?*Metadata, u32, u32,
        ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_array_type: *fn (?*DiBuilder, u64, u32, ?*Metadata, ?[*]?*Metadata, u32) *Metadata,
    di_builder_create_set_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, ?*Metadata
    ) *Metadata,
    di_builder_create_subrange_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, u32, ?*Metadata, u64, u32, i32, ?*Metadata, ?*Metadata,
        ?*Metadata, ?*Metadata, ?*Metadata
    ) *Metadata,
    di_builder_create_dynamic_array_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, u32, ?*Metadata, u64, u32, ?*Metadata, ?[*]?*Metadata, u32,
        ?*Metadata, ?*Metadata, ?*Metadata, ?*Metadata, ?*Metadata
    ) *Metadata,
    replace_arrays: *fn (?*DiBuilder, ?[*]?*Metadata, ?[*]?*Metadata, u32) void,
    di_builder_create_vector_type: *fn (?*DiBuilder, u64, u32, ?*Metadata, ?[*]?*Metadata, u32) *Metadata,
    di_builder_create_unspecified_type: *fn (?*DiBuilder, ?[*]const u8, usize) *Metadata,
    di_builder_create_basic_type: *fn (?*DiBuilder, ?[*]const u8, usize, u64, u32, i32) *Metadata,
    di_builder_create_pointer_type: *fn (?*DiBuilder, ?*Metadata, u64, u32, u32, ?[*]const u8, usize) *Metadata,
    di_builder_create_struct_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, i32, ?*Metadata, ?[*]?*Metadata, u32,
        u32, ?*Metadata, ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_member_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, u64, i32, ?*Metadata
    ) *Metadata,
    di_builder_create_static_member_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32, ?*Value, u32
    ) *Metadata,
    di_builder_create_member_pointer_type: *fn (?*DiBuilder, ?*Metadata, ?*Metadata, u64, u32, i32) *Metadata,
    di_builder_create_obj_ci_var: *fn (
        ?*DiBuilder, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, u64, i32, ?*Metadata, ?*Metadata
    ) *Metadata,
    di_builder_create_obj_c_property: *fn (
        ?*DiBuilder, ?[*]const u8, usize, ?*Metadata, u32, ?[*]const u8, usize, ?[*]const u8, usize, u32, ?*Metadata
    ) *Metadata,
    di_builder_create_object_pointer_type: *fn (?*DiBuilder, ?*Metadata, i32) *Metadata,
    di_builder_create_qualified_type: *fn (?*DiBuilder, u32, ?*Metadata) *Metadata,
    di_builder_create_reference_type: *fn (?*DiBuilder, u32, ?*Metadata) *Metadata,
    di_builder_create_null_ptr_type: *fn (?*DiBuilder) *Metadata,
    di_builder_create_typedef: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, u32
    ) *Metadata,
    di_builder_create_inheritance: *fn (?*DiBuilder, ?*Metadata, ?*Metadata, u64, u32, i32) *Metadata,
    di_builder_create_forward_decl: *fn (
        ?*DiBuilder, u32, ?[*]const u8, usize, ?*Metadata, ?*Metadata, u32, u32, u64, u32, ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_replaceable_composite_type: *fn (
        ?*DiBuilder, u32, ?[*]const u8, usize, ?*Metadata, ?*Metadata, u32, u32, u64, u32, i32, ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_bit_field_member_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u64, u64, i32, ?*Metadata
    ) *Metadata,
    di_builder_create_class_type: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, u64, i32, ?*Metadata, ?[*]?*Metadata,
        u32, ?*Metadata, ?*Metadata, ?[*]const u8, usize
    ) *Metadata,
    di_builder_create_artificial_type: *fn (?*DiBuilder, ?*Metadata) *Metadata,
    di_type_get_name: *fn (?*Metadata, ?*usize) ?[*:0]const u8,
    di_type_get_size_in_bits: *fn (?*Metadata) u64,
    di_type_get_offset_in_bits: *fn (?*Metadata) u64,
    di_type_get_align_in_bits: *fn (?*Metadata) u32,
    di_type_get_line: *fn (?*Metadata) u32,
    di_type_get_flags: *fn (?*Metadata) i32,
    di_builder_get_or_create_subrange: *fn (?*DiBuilder, i64, i64) *Metadata,
    di_builder_get_or_create_array: *fn (?*DiBuilder, ?[*]?*Metadata, usize) *Metadata,
    di_builder_create_expression: *fn (?*DiBuilder, ?[*]u64, usize) *Metadata,
    di_builder_create_constant_value_expression: *fn (?*DiBuilder, u64) *Metadata,
    di_builder_create_global_variable_expression: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32, ?*Metadata,
        ?*Metadata, u32
    ) *Metadata,
    get_di_node_tag: *fn (?*Metadata) u16,
    di_global_variable_expression_get_variable: *fn (?*Metadata) *Metadata,
    di_global_variable_expression_get_expression: *fn (?*Metadata) *Metadata,
    di_variable_get_file: *fn (?*Metadata) *Metadata,
    di_variable_get_scope: *fn (?*Metadata) *Metadata,
    di_variable_get_line: *fn (?*Metadata) u32,
    temporary_md_node: *fn (?*Context, ?[*]?*Metadata, usize) *Metadata,
    dispose_temporary_md_node: *fn (?*Metadata) void,
    metadata_replace_all_uses_with: *fn (?*Metadata, ?*Metadata) void,
    di_builder_create_temp_global_variable_fwd_decl: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32, ?*Metadata,
        u32
    ) *Metadata,
    di_builder_insert_declare_record_before: *fn (
        ?*DiBuilder, ?*Value, ?*Metadata, ?*Metadata, ?*Metadata, ?*Value
    ) *DbgRecord,
    di_builder_insert_declare_record_at_end: *fn (
        ?*DiBuilder, ?*Value, ?*Metadata, ?*Metadata, ?*Metadata, ?*BasicBlock
    ) *DbgRecord,
    di_builder_insert_dbg_value_record_before: *fn (
        ?*DiBuilder, ?*Value, ?*Metadata, ?*Metadata, ?*Metadata, ?*Value
    ) *DbgRecord,
    di_builder_insert_dbg_value_record_at_end: *fn (
        ?*DiBuilder, ?*Value, ?*Metadata, ?*Metadata, ?*Metadata, ?*BasicBlock
    ) *DbgRecord,
    di_builder_create_auto_variable: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32, i32, u32
    ) *Metadata,
    di_builder_create_parameter_variable: *fn (
        ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, u32, ?*Metadata, u32, ?*Metadata, i32, i32
    ) *Metadata,
    get_subprogram: *fn (?*Value) ?*Metadata,
    set_subprogram: *fn (?*Value, ?*Metadata) void,
    di_subprogram_get_line: *fn (?*Metadata) u32,
    di_subprogram_replace_type: *fn (?*Metadata, ?*Metadata) void,
    instruction_get_debug_loc: *fn (?*Value) *Metadata,
    instruction_set_debug_loc: *fn (?*Value, ?*Metadata) void,
    di_builder_create_label: *fn (?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, i32) *Metadata,
    di_builder_insert_label_before: *fn (?*DiBuilder, ?*Metadata, ?*Metadata, ?*Value) *DbgRecord,
    di_builder_insert_label_at_end: *fn (?*DiBuilder, ?*Metadata, ?*Metadata, ?*BasicBlock) *DbgRecord,
    get_metadata_kind: *fn (?*Metadata) u32,
    get_module_data_layout: *fn (?*Module) *TargetData,
    set_module_data_layout: *fn (?*Module, ?*TargetData) void,
    create_target_data: *fn (?[*:0]const u8) *TargetData,
    dispose_target_data: *fn (?*TargetData) void,
    add_target_library_info: *fn (?*TargetLibraryInfo, ?*PassManager) void,
    copy_string_rep_of_target_data: *fn (?*TargetData) ?[*:0]u8,
    pointer_size: *fn (?*TargetData) u32,
    pointer_size_for_as: *fn (?*TargetData, u32) u32,
    int_ptr_type_in_context: *fn (?*Context, ?*TargetData) *Type,
    int_ptr_type_for_as_in_context: *fn (?*Context, ?*TargetData, u32) *Type,
    size_of_type_in_bits: *fn (?*TargetData, ?*Type) u64,
    store_size_of_type: *fn (?*TargetData, ?*Type) u64,
    abi_size_of_type: *fn (?*TargetData, ?*Type) u64,
    abi_alignment_of_type: *fn (?*TargetData, ?*Type) u32,
    call_frame_alignment_of_type: *fn (?*TargetData, ?*Type) u32,
    preferred_alignment_of_type: *fn (?*TargetData, ?*Type) u32,
    preferred_alignment_of_global: *fn (?*TargetData, ?*Value) u32,
    element_at_offset: *fn (?*TargetData, ?*Type, u64) u32,
    offset_of_element: *fn (?*TargetData, ?*Type, u32) u64,
    get_first_target: *fn () ?*Target,
    get_next_target: *fn (?*Target) ?*Target,
    get_target_from_name: *fn (?[*:0]const u8) ?*Target,
    get_target_from_triple: *fn (?[*:0]const u8, ?*?*Target, ?*?[*:0]u8) i32,
    get_target_name: *fn (?*Target) ?[*:0]const u8,
    get_target_description: *fn (?*Target) ?[*:0]const u8,
    target_has_jit: *fn (?*Target) i32,
    target_has_target_machine: *fn (?*Target) i32,
    target_has_asm_backend: *fn (?*Target) i32,
    create_target_machine_options: *fn () *TargetMachineOptions,
    dispose_target_machine_options: *fn (?*TargetMachineOptions) void,
    target_machine_options_set_cpu: *fn (?*TargetMachineOptions, ?[*:0]const u8) void,
    target_machine_options_set_features: *fn (?*TargetMachineOptions, ?[*:0]const u8) void,
    target_machine_options_set_abi: *fn (?*TargetMachineOptions, ?[*:0]const u8) void,
    target_machine_options_set_code_gen_opt_level: *fn (?*TargetMachineOptions, CodeGenOptLevel) void,
    target_machine_options_set_reloc_mode: *fn (?*TargetMachineOptions, RelocMode) void,
    target_machine_options_set_code_model: *fn (?*TargetMachineOptions, CodeModel) void,
    create_target_machine_with_options: *fn (?*Target, ?[*:0]const u8, ?*TargetMachineOptions) *TargetMachine,
    create_target_machine: *fn (
        ?*Target, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, CodeGenOptLevel, RelocMode, CodeModel
    ) *TargetMachine,
    dispose_target_machine: *fn (?*TargetMachine) void,
    get_target_machine_target: *fn (?*TargetMachine) *Target,
    get_target_machine_triple: *fn (?*TargetMachine) ?[*:0]u8,
    get_target_machine_cpu: *fn (?*TargetMachine) ?[*:0]u8,
    get_target_machine_feature_string: *fn (?*TargetMachine) ?[*:0]u8,
    create_target_data_layout: *fn (?*TargetMachine) *TargetData,
    set_target_machine_asm_verbosity: *fn (?*TargetMachine, i32) void,
    set_target_machine_fast_i_sel: *fn (?*TargetMachine, i32) void,
    set_target_machine_global_i_sel: *fn (?*TargetMachine, i32) void,
    set_target_machine_global_i_sel_abort: *fn (?*TargetMachine, GlobalISelAbortMode) void,
    set_target_machine_machine_outliner: *fn (?*TargetMachine, i32) void,
    target_machine_emit_to_file: *fn (?*TargetMachine, ?*Module, ?[*:0]const u8, CodeGenFileType, ?*?[*:0]u8) i32,
    target_machine_emit_to_memory_buffer: *fn (
        ?*TargetMachine, ?*Module, CodeGenFileType, ?*?[*:0]u8, ?*?*MemoryBuffer
    ) i32,
    get_default_target_triple: *fn () ?[*:0]u8,
    normalize_target_triple: *fn (?[*:0]const u8) ?[*:0]u8,
    get_host_cpu_name: *fn () ?[*:0]u8,
    get_host_cpu_features: *fn () ?[*:0]u8,
    add_analysis_passes: *fn (?*TargetMachine, ?*PassManager) void,
    verify_module: *fn (?*Module, VerifierFailureAction, ?*?[*:0]u8) i32,
    verify_function: *fn (?*Value, VerifierFailureAction) i32,
    view_function_cfg: *fn (?*Value) void,
    view_function_cfg_only: *fn (?*Value) void,
    write_bitcode_to_file: *fn (?*Module, ?[*:0]const u8) i32,
    write_bitcode_to_fd: *fn (?*Module, i32, i32, i32) i32,
    write_bitcode_to_file_handle: *fn (?*Module, i32) i32,
    write_bitcode_to_memory_buffer: *fn (?*Module) *MemoryBuffer,
    parse_bitcode_in_context: *fn (?*Context, ?*MemoryBuffer, ?*?*Module, ?*?[*:0]u8) i32,
    parse_bitcode_in_context2: *fn (?*Context, ?*MemoryBuffer, ?*?*Module) i32,
    get_bitcode_module_in_context: *fn (?*Context, ?*MemoryBuffer, ?*?*Module, ?*?[*:0]u8) i32,
    get_bitcode_module_in_context2: *fn (?*Context, ?*MemoryBuffer, ?*?*Module) i32,
    link_modules2: *fn (?*Module, ?*Module) i32,
    consume_error: *fn (?*Error) void,
    cant_fail: *fn (?*Error) void,
    get_error_message: *fn (?*Error) ?[*:0]u8,
    dispose_error_message: *fn (?[*]u8) void,
    create_string_error: *fn (?[*:0]const u8) ?*Error,
    load_library_permanently: *fn (?[*:0]const u8) i32,
    parse_command_line_options: *fn (i32, ?*const ?[*:0]const u8, ?[*:0]const u8) void,
    search_for_address_of_symbol: *fn (?[*:0]const u8) ?*anyopaque,
    add_symbol: *fn (?[*:0]const u8, ?*anyopaque) void,
    run_passes: *fn (?*Module, ?[*:0]const u8, ?*TargetMachine, ?*PassBuilderOptions) ?*Error,
    run_passes_on_function: *fn (?*Value, ?[*:0]const u8, ?*TargetMachine, ?*PassBuilderOptions) ?*Error,
    create_pass_builder_options: *fn () *PassBuilderOptions,
    pass_builder_options_set_verify_each: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_debug_logging: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_aa_pipeline: *fn (?*PassBuilderOptions, ?[*:0]const u8) void,
    pass_builder_options_set_loop_interleaving: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_loop_vectorization: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_slp_vectorization: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_loop_unrolling: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_forget_all_scev_in_loop_unroll: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_licm_mssa_opt_cap: *fn (?*PassBuilderOptions, u32) void,
    pass_builder_options_set_licm_mssa_no_acc_for_promotion_cap: *fn (?*PassBuilderOptions, u32) void,
    pass_builder_options_set_call_graph_profile: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_merge_functions: *fn (?*PassBuilderOptions, i32) void,
    pass_builder_options_set_inliner_threshold: *fn (?*PassBuilderOptions, i32) void,
    dispose_pass_builder_options: *fn (?*PassBuilderOptions) void,
    orc_execution_session_set_error_reporter: *fn (?*OrcExecutionSession, ?*anyopaque, ?*anyopaque) void,
    orc_execution_session_get_symbol_string_pool: *fn (?*OrcExecutionSession) *OrcSymbolStringPool,
    orc_symbol_string_pool_clear_dead_entries: *fn (?*OrcSymbolStringPool) void,
    orc_execution_session_intern: *fn (?*OrcExecutionSession, ?[*:0]const u8) *OrcSymbolStringPoolEntry,
    orc_execution_session_lookup: *fn (
        ?*OrcExecutionSession, OrcLookupKind, ?[*]OrcCjitDylibSearchOrderElement, usize, ?[*]OrcCLookupSetElement,
        usize, ?*anyopaque, ?*anyopaque
    ) void,
    orc_retain_symbol_string_pool_entry: *fn (?*OrcSymbolStringPoolEntry) void,
    orc_release_symbol_string_pool_entry: *fn (?*OrcSymbolStringPoolEntry) void,
    orc_symbol_string_pool_entry_str: *fn (?*OrcSymbolStringPoolEntry) ?[*:0]const u8,
    orc_release_resource_tracker: *fn (?*OrcResourceTracker) void,
    orc_resource_tracker_transfer_to: *fn (?*OrcResourceTracker, ?*OrcResourceTracker) void,
    orc_resource_tracker_remove: *fn (?*OrcResourceTracker) ?*Error,
    orc_dispose_definition_generator: *fn (?*OrcDefinitionGenerator) void,
    orc_dispose_materialization_unit: *fn (?*OrcMaterializationUnit) void,
    orc_create_custom_materialization_unit: *fn (
        ?[*:0]const u8, ?*anyopaque, ?[*]OrcCSymbolFlagsMapPair, usize, ?*OrcSymbolStringPoolEntry, ?*anyopaque,
        ?*anyopaque, ?*anyopaque
    ) *OrcMaterializationUnit,
    orc_absolute_symbols: *fn (?[*]OrcCSymbolMapPair, usize) *OrcMaterializationUnit,
    orc_lazy_reexports: *fn (
        ?*OrcLazyCallThroughManager, ?*OrcIndirectStubsManager, ?*OrcJitDylib, ?[*]OrcCSymbolAliasMapPair, usize
    ) *OrcMaterializationUnit,
    orc_dispose_materialization_responsibility: *fn (?*OrcMaterializationResponsibility) void,
    orc_materialization_responsibility_get_target_dylib: *fn (?*OrcMaterializationResponsibility) *OrcJitDylib,
    orc_materialization_responsibility_get_execution_session: *fn (?*OrcMaterializationResponsibility) *OrcExecutionSession,
    orc_materialization_responsibility_get_symbols: *fn (
        ?*OrcMaterializationResponsibility, ?*usize
    ) ?[*]OrcCSymbolFlagsMapPair,
    orc_dispose_c_symbol_flags_map: *fn (?*OrcCSymbolFlagsMapPair) void,
    orc_materialization_responsibility_get_initializer_symbol: *fn (?*OrcMaterializationResponsibility) ?*OrcSymbolStringPoolEntry,
    orc_materialization_responsibility_get_requested_symbols: *fn (
        ?*OrcMaterializationResponsibility, ?*usize
    ) ?[*]?*OrcSymbolStringPoolEntry,
    orc_dispose_symbols: *fn (?*?*OrcSymbolStringPoolEntry) void,
    orc_materialization_responsibility_notify_resolved: *fn (
        ?*OrcMaterializationResponsibility, ?[*]OrcCSymbolMapPair, usize
    ) ?*Error,
    orc_materialization_responsibility_define_materializing: *fn (
        ?*OrcMaterializationResponsibility, ?[*]OrcCSymbolFlagsMapPair, usize
    ) ?*Error,
    orc_materialization_responsibility_fail_materialization: *fn (?*OrcMaterializationResponsibility) void,
    orc_materialization_responsibility_replace: *fn (
        ?*OrcMaterializationResponsibility, ?*OrcMaterializationUnit
    ) ?*Error,
    orc_materialization_responsibility_delegate: *fn (
        ?*OrcMaterializationResponsibility, ?[*]?*OrcSymbolStringPoolEntry, usize, ?*?*OrcMaterializationResponsibility
    ) ?*Error,
    orc_execution_session_create_bare_jit_dylib: *fn (?*OrcExecutionSession, ?[*:0]const u8) *OrcJitDylib,
    orc_execution_session_create_jit_dylib: *fn (?*OrcExecutionSession, ?*?*OrcJitDylib, ?[*:0]const u8) ?*Error,
    orc_execution_session_get_jit_dylib_by_name: *fn (?*OrcExecutionSession, ?[*:0]const u8) *OrcJitDylib,
    orc_jit_dylib_create_resource_tracker: *fn (?*OrcJitDylib) *OrcResourceTracker,
    orc_jit_dylib_get_default_resource_tracker: *fn (?*OrcJitDylib) *OrcResourceTracker,
    orc_jit_dylib_define: *fn (?*OrcJitDylib, ?*OrcMaterializationUnit) ?*Error,
    orc_jit_dylib_clear: *fn (?*OrcJitDylib) ?*Error,
    orc_jit_dylib_add_generator: *fn (?*OrcJitDylib, ?*OrcDefinitionGenerator) void,
    orc_create_custom_capi_definition_generator: *fn (?*anyopaque, ?*anyopaque, ?*anyopaque) *OrcDefinitionGenerator,
    orc_lookup_state_continue_lookup: *fn (?*OrcLookupState, ?*Error) void,
    orc_create_dynamic_library_search_generator_for_process: *fn (
        ?*?*OrcDefinitionGenerator, u8, ?*anyopaque, ?*anyopaque
    ) ?*Error,
    orc_create_dynamic_library_search_generator_for_path: *fn (
        ?*?*OrcDefinitionGenerator, ?[*:0]const u8, u8, ?*anyopaque, ?*anyopaque
    ) ?*Error,
    orc_create_static_library_search_generator_for_path: *fn (
        ?*?*OrcDefinitionGenerator, ?*OrcObjectLayer, ?[*:0]const u8
    ) ?*Error,
    orc_create_new_thread_safe_context: *fn () *OrcThreadSafeContext,
    orc_create_new_thread_safe_context_from_llvm_context: *fn (?*Context) *OrcThreadSafeContext,
    orc_dispose_thread_safe_context: *fn (?*OrcThreadSafeContext) void,
    orc_create_new_thread_safe_module: *fn (?*Module, ?*OrcThreadSafeContext) *OrcThreadSafeModule,
    orc_dispose_thread_safe_module: *fn (?*OrcThreadSafeModule) void,
    orc_thread_safe_module_with_module_do: *fn (?*OrcThreadSafeModule, ?*anyopaque, ?*anyopaque) ?*Error,
    orc_jit_target_machine_builder_detect_host: *fn (?*?*OrcJitTargetMachineBuilder) ?*Error,
    orc_jit_target_machine_builder_create_from_target_machine: *fn (?*TargetMachine) *OrcJitTargetMachineBuilder,
    orc_dispose_jit_target_machine_builder: *fn (?*OrcJitTargetMachineBuilder) void,
    orc_jit_target_machine_builder_get_target_triple: *fn (?*OrcJitTargetMachineBuilder) ?[*:0]u8,
    orc_jit_target_machine_builder_set_target_triple: *fn (?*OrcJitTargetMachineBuilder, ?[*:0]const u8) void,
    orc_object_layer_add_object_file: *fn (?*OrcObjectLayer, ?*OrcJitDylib, ?*MemoryBuffer) ?*Error,
    orc_object_layer_add_object_file_with_rt: *fn (?*OrcObjectLayer, ?*OrcResourceTracker, ?*MemoryBuffer) ?*Error,
    orc_object_layer_emit: *fn (?*OrcObjectLayer, ?*OrcMaterializationResponsibility, ?*MemoryBuffer) void,
    orc_dispose_object_layer: *fn (?*OrcObjectLayer) void,
    orc_ir_transform_layer_emit: *fn (
        ?*OrcIrTransformLayer, ?*OrcMaterializationResponsibility, ?*OrcThreadSafeModule
    ) void,
    orc_ir_transform_layer_set_transform: *fn (?*OrcIrTransformLayer, ?*anyopaque, ?*anyopaque) void,
    orc_object_transform_layer_set_transform: *fn (?*OrcObjectTransformLayer, ?*anyopaque, ?*anyopaque) void,
    orc_create_local_indirect_stubs_manager: *fn (?[*:0]const u8) *OrcIndirectStubsManager,
    orc_dispose_indirect_stubs_manager: *fn (?*OrcIndirectStubsManager) void,
    orc_create_local_lazy_call_through_manager: *fn (
        ?[*:0]const u8, ?*OrcExecutionSession, u64, ?*?*OrcLazyCallThroughManager
    ) ?*Error,
    orc_dispose_lazy_call_through_manager: *fn (?*OrcLazyCallThroughManager) void,
    orc_create_dump_objects: *fn (?[*:0]const u8, ?[*:0]const u8) *OrcDumpObjects,
    orc_dispose_dump_objects: *fn (?*OrcDumpObjects) void,
    orc_dump_objects_call_operator: *fn (?*OrcDumpObjects, ?*?*MemoryBuffer) ?*Error,
    orc_create_lljit_builder: *fn () *OrcLljitBuilder,
    orc_dispose_lljit_builder: *fn (?*OrcLljitBuilder) void,
    orc_lljit_builder_set_jit_target_machine_builder: *fn (?*OrcLljitBuilder, ?*OrcJitTargetMachineBuilder) void,
    orc_lljit_builder_set_object_linking_layer_creator: *fn (?*OrcLljitBuilder, ?*anyopaque, ?*anyopaque) void,
    orc_create_lljit: *fn (?*?*OrcLljit, ?*OrcLljitBuilder) ?*Error,
    orc_dispose_lljit: *fn (?*OrcLljit) ?*Error,
    orc_lljit_get_execution_session: *fn (?*OrcLljit) *OrcExecutionSession,
    orc_lljit_get_main_jit_dylib: *fn (?*OrcLljit) *OrcJitDylib,
    orc_lljit_get_triple_string: *fn (?*OrcLljit) ?[*:0]const u8,
    orc_lljit_get_global_prefix: *fn (?*OrcLljit) u8,
    orc_lljit_mangle_and_intern: *fn (?*OrcLljit, ?[*:0]const u8) *OrcSymbolStringPoolEntry,
    orc_lljit_add_object_file: *fn (?*OrcLljit, ?*OrcJitDylib, ?*MemoryBuffer) ?*Error,
    orc_lljit_add_object_file_with_rt: *fn (?*OrcLljit, ?*OrcResourceTracker, ?*MemoryBuffer) ?*Error,
    orc_lljit_add_llvmir_module: *fn (?*OrcLljit, ?*OrcJitDylib, ?*OrcThreadSafeModule) ?*Error,
    orc_lljit_add_llvmir_module_with_rt: *fn (?*OrcLljit, ?*OrcResourceTracker, ?*OrcThreadSafeModule) ?*Error,
    orc_lljit_lookup: *fn (?*OrcLljit, ?*u64, ?[*:0]const u8) ?*Error,
    orc_lljit_get_obj_linking_layer: *fn (?*OrcLljit) *OrcObjectLayer,
    orc_lljit_get_obj_transform_layer: *fn (?*OrcLljit) *OrcObjectTransformLayer,
    orc_lljit_get_ir_transform_layer: *fn (?*OrcLljit) *OrcIrTransformLayer,
    orc_lljit_get_data_layout_str: *fn (?*OrcLljit) ?[*:0]const u8,
    initialize_x86_target_info: *fn () void,
    initialize_x86_target: *fn () void,
    initialize_x86_target_mc: *fn () void,
    initialize_x86_asm_printer: *fn () void,
    initialize_x86_asm_parser: *fn () void,
    initialize_x86_disassembler: *fn () void,
    initialize_aarch64_target_info: *fn () void,
    initialize_aarch64_target: *fn () void,
    initialize_aarch64_target_mc: *fn () void,
    initialize_aarch64_asm_printer: *fn () void,
    initialize_aarch64_asm_parser: *fn () void,
    initialize_aarch64_disassembler: *fn () void,
    initialize_riscv_target_info: ?*fn () void,
    initialize_riscv_target: ?*fn () void,
    initialize_riscv_target_mc: ?*fn () void,
    initialize_riscv_asm_printer: ?*fn () void,
    initialize_riscv_asm_parser: ?*fn () void,
    initialize_riscv_disassembler: ?*fn () void,
    initialize_loong_arch_target_info: ?*fn () void,
    initialize_loong_arch_target: ?*fn () void,
    initialize_loong_arch_target_mc: ?*fn () void,
    initialize_loong_arch_asm_printer: ?*fn () void,
    initialize_loong_arch_asm_parser: ?*fn () void,
    initialize_loong_arch_disassembler: ?*fn () void,
    initialize_power_pc_target_info: ?*fn () void,
    initialize_power_pc_target: ?*fn () void,
    initialize_power_pc_target_mc: ?*fn () void,
    initialize_power_pc_asm_printer: ?*fn () void,
    initialize_power_pc_asm_parser: ?*fn () void,
    initialize_power_pc_disassembler: ?*fn () void,
    initialize_system_z_target_info: ?*fn () void,
    initialize_system_z_target: ?*fn () void,
    initialize_system_z_target_mc: ?*fn () void,
    initialize_system_z_asm_printer: ?*fn () void,
    initialize_system_z_asm_parser: ?*fn () void,
    initialize_system_z_disassembler: ?*fn () void,
    initialize_mips_target_info: ?*fn () void,
    initialize_mips_target: ?*fn () void,
    initialize_mips_target_mc: ?*fn () void,
    initialize_mips_asm_printer: ?*fn () void,
    initialize_mips_asm_parser: ?*fn () void,
    initialize_mips_disassembler: ?*fn () void,
    initialize_arm_target_info: ?*fn () void,
    initialize_arm_target: ?*fn () void,
    initialize_arm_target_mc: ?*fn () void,
    initialize_arm_asm_printer: ?*fn () void,
    initialize_arm_asm_parser: ?*fn () void,
    initialize_arm_disassembler: ?*fn () void,
    initialize_spirv_target_info: ?*fn () void,
    initialize_spirv_target: ?*fn () void,
    initialize_spirv_target_mc: ?*fn () void,
    initialize_spirv_asm_printer: ?*fn () void,
    initialize_web_assembly_target_info: ?*fn () void,
    initialize_web_assembly_target: ?*fn () void,
    initialize_web_assembly_target_mc: ?*fn () void,
    initialize_web_assembly_asm_printer: ?*fn () void,
    initialize_web_assembly_asm_parser: ?*fn () void,
    initialize_web_assembly_disassembler: ?*fn () void,
    initialize_amdgpu_target_info: ?*fn () void,
    initialize_amdgpu_target: ?*fn () void,
    initialize_amdgpu_target_mc: ?*fn () void,
    initialize_amdgpu_asm_printer: ?*fn () void,
    initialize_amdgpu_asm_parser: ?*fn () void,
    initialize_amdgpu_disassembler: ?*fn () void,

    // 从载进来的 libLLVM 里按名字取；缺哪个报 missing_symbol（名字记在 missing_symbol）；可选的目标取不到是 null
    pub fn load(lib: *const sys.Library) !Api {
        return .{
            .shutdown = try need(lib, *fn () void, "LLVMShutdown"),
            .get_version = try need(lib, *fn (?*u32, ?*u32, ?*u32) void, "LLVMGetVersion"),
            .create_message = try need(lib, *fn (?[*:0]const u8) ?[*:0]u8, "LLVMCreateMessage"),
            .dispose_message = try need(lib, *fn (?[*]u8) void, "LLVMDisposeMessage"),
            .context_create = try need(lib, *fn () *Context, "LLVMContextCreate"),
            .context_set_diagnostic_handler = try need(
                lib, *fn (?*Context, ?*anyopaque, ?*anyopaque) void, "LLVMContextSetDiagnosticHandler"
            ),
            .context_get_diagnostic_handler = try need(
                lib, *fn (?*Context) ?*anyopaque, "LLVMContextGetDiagnosticHandler"
            ),
            .context_get_diagnostic_context = try need(
                lib, *fn (?*Context) ?*anyopaque, "LLVMContextGetDiagnosticContext"
            ),
            .context_set_yield_callback = try need(
                lib, *fn (?*Context, ?*anyopaque, ?*anyopaque) void, "LLVMContextSetYieldCallback"
            ),
            .context_should_discard_value_names = try need(
                lib, *fn (?*Context) i32, "LLVMContextShouldDiscardValueNames"
            ),
            .context_set_discard_value_names = try need(
                lib, *fn (?*Context, i32) void, "LLVMContextSetDiscardValueNames"
            ),
            .context_dispose = try need(lib, *fn (?*Context) void, "LLVMContextDispose"),
            .get_diag_info_description = try need(lib, *fn (?*DiagnosticInfo) ?[*:0]u8, "LLVMGetDiagInfoDescription"),
            .get_diag_info_severity = try need(
                lib, *fn (?*DiagnosticInfo) DiagnosticSeverity, "LLVMGetDiagInfoSeverity"
            ),
            .get_md_kind_id_in_context = try need(
                lib, *fn (?*Context, ?[*]const u8, u32) u32, "LLVMGetMDKindIDInContext"
            ),
            .get_sync_scope_id = try need(lib, *fn (?*Context, ?[*]const u8, usize) u32, "LLVMGetSyncScopeID"),
            .get_enum_attribute_kind_for_name = try need(
                lib, *fn (?[*]const u8, usize) u32, "LLVMGetEnumAttributeKindForName"
            ),
            .get_last_enum_attribute_kind = try need(lib, *fn () u32, "LLVMGetLastEnumAttributeKind"),
            .create_enum_attribute = try need(lib, *fn (?*Context, u32, u64) *Attribute, "LLVMCreateEnumAttribute"),
            .get_enum_attribute_kind = try need(lib, *fn (?*Attribute) u32, "LLVMGetEnumAttributeKind"),
            .get_enum_attribute_value = try need(lib, *fn (?*Attribute) u64, "LLVMGetEnumAttributeValue"),
            .create_type_attribute = try need(lib, *fn (?*Context, u32, ?*Type) *Attribute, "LLVMCreateTypeAttribute"),
            .get_type_attribute_value = try need(lib, *fn (?*Attribute) *Type, "LLVMGetTypeAttributeValue"),
            .create_constant_range_attribute = try need(
                lib, *fn (?*Context, u32, u32, ?[*]const u64, ?[*]const u64) *Attribute,
                "LLVMCreateConstantRangeAttribute"
            ),
            .create_denormal_fp_env_attribute = try need(
                lib, *fn (?*Context, DenormalModeKind, DenormalModeKind, DenormalModeKind, DenormalModeKind) *Attribute,
                "LLVMCreateDenormalFPEnvAttribute"
            ),
            .create_string_attribute = try need(
                lib, *fn (?*Context, ?[*]const u8, u32, ?[*]const u8, u32) *Attribute, "LLVMCreateStringAttribute"
            ),
            .get_string_attribute_kind = try need(
                lib, *fn (?*Attribute, ?*u32) ?[*:0]const u8, "LLVMGetStringAttributeKind"
            ),
            .get_string_attribute_value = try need(
                lib, *fn (?*Attribute, ?*u32) ?[*:0]const u8, "LLVMGetStringAttributeValue"
            ),
            .is_enum_attribute = try need(lib, *fn (?*Attribute) i32, "LLVMIsEnumAttribute"),
            .is_string_attribute = try need(lib, *fn (?*Attribute) i32, "LLVMIsStringAttribute"),
            .is_type_attribute = try need(lib, *fn (?*Attribute) i32, "LLVMIsTypeAttribute"),
            .get_type_by_name2 = try need(lib, *fn (?*Context, ?[*:0]const u8) *Type, "LLVMGetTypeByName2"),
            .module_create_with_name_in_context = try need(
                lib, *fn (?[*:0]const u8, ?*Context) *Module, "LLVMModuleCreateWithNameInContext"
            ),
            .clone_module = try need(lib, *fn (?*Module) *Module, "LLVMCloneModule"),
            .dispose_module = try need(lib, *fn (?*Module) void, "LLVMDisposeModule"),
            .is_new_dbg_info_format = try need(lib, *fn (?*Module) i32, "LLVMIsNewDbgInfoFormat"),
            .set_is_new_dbg_info_format = try need(lib, *fn (?*Module, i32) void, "LLVMSetIsNewDbgInfoFormat"),
            .get_module_identifier = try need(lib, *fn (?*Module, ?*usize) ?[*:0]const u8, "LLVMGetModuleIdentifier"),
            .set_module_identifier = try need(lib, *fn (?*Module, ?[*]const u8, usize) void, "LLVMSetModuleIdentifier"),
            .get_source_file_name = try need(lib, *fn (?*Module, ?*usize) ?[*:0]const u8, "LLVMGetSourceFileName"),
            .set_source_file_name = try need(lib, *fn (?*Module, ?[*]const u8, usize) void, "LLVMSetSourceFileName"),
            .get_data_layout_str = try need(lib, *fn (?*Module) ?[*:0]const u8, "LLVMGetDataLayoutStr"),
            .get_data_layout = try need(lib, *fn (?*Module) ?[*:0]const u8, "LLVMGetDataLayout"),
            .set_data_layout = try need(lib, *fn (?*Module, ?[*:0]const u8) void, "LLVMSetDataLayout"),
            .get_target = try need(lib, *fn (?*Module) ?[*:0]const u8, "LLVMGetTarget"),
            .set_target = try need(lib, *fn (?*Module, ?[*:0]const u8) void, "LLVMSetTarget"),
            .get_module_flag = try need(lib, *fn (?*Module, ?[*]const u8, usize) *Metadata, "LLVMGetModuleFlag"),
            .add_module_flag = try need(
                lib, *fn (?*Module, ModuleFlagBehavior, ?[*]const u8, usize, ?*Metadata) void, "LLVMAddModuleFlag"
            ),
            .dump_module = try need(lib, *fn (?*Module) void, "LLVMDumpModule"),
            .print_module_to_file = try need(
                lib, *fn (?*Module, ?[*:0]const u8, ?*?[*:0]u8) i32, "LLVMPrintModuleToFile"
            ),
            .print_module_to_string = try need(lib, *fn (?*Module) ?[*:0]u8, "LLVMPrintModuleToString"),
            .get_module_inline_asm = try need(lib, *fn (?*Module, ?*usize) ?[*:0]const u8, "LLVMGetModuleInlineAsm"),
            .set_module_inline_asm2 = try need(
                lib, *fn (?*Module, ?[*]const u8, usize) void, "LLVMSetModuleInlineAsm2"
            ),
            .append_module_inline_asm = try need(
                lib, *fn (?*Module, ?[*]const u8, usize) void, "LLVMAppendModuleInlineAsm"
            ),
            .get_inline_asm = try need(
                lib, *fn (?*Type, ?[*]const u8, usize, ?[*]const u8, usize, i32, i32, InlineAsmDialect, i32) *Value,
                "LLVMGetInlineAsm"
            ),
            .get_inline_asm_asm_string = try need(
                lib, *fn (?*Value, ?*usize) ?[*:0]const u8, "LLVMGetInlineAsmAsmString"
            ),
            .get_inline_asm_constraint_string = try need(
                lib, *fn (?*Value, ?*usize) ?[*:0]const u8, "LLVMGetInlineAsmConstraintString"
            ),
            .get_inline_asm_dialect = try need(lib, *fn (?*Value) InlineAsmDialect, "LLVMGetInlineAsmDialect"),
            .get_inline_asm_function_type = try need(lib, *fn (?*Value) *Type, "LLVMGetInlineAsmFunctionType"),
            .get_inline_asm_has_side_effects = try need(lib, *fn (?*Value) i32, "LLVMGetInlineAsmHasSideEffects"),
            .get_inline_asm_needs_aligned_stack = try need(lib, *fn (?*Value) i32, "LLVMGetInlineAsmNeedsAlignedStack"),
            .get_inline_asm_can_unwind = try need(lib, *fn (?*Value) i32, "LLVMGetInlineAsmCanUnwind"),
            .get_module_context = try need(lib, *fn (?*Module) *Context, "LLVMGetModuleContext"),
            .get_type_by_name = try need(lib, *fn (?*Module, ?[*:0]const u8) *Type, "LLVMGetTypeByName"),
            .get_first_named_metadata = try need(lib, *fn (?*Module) ?*NamedMdNode, "LLVMGetFirstNamedMetadata"),
            .get_last_named_metadata = try need(lib, *fn (?*Module) ?*NamedMdNode, "LLVMGetLastNamedMetadata"),
            .get_next_named_metadata = try need(lib, *fn (?*NamedMdNode) ?*NamedMdNode, "LLVMGetNextNamedMetadata"),
            .get_previous_named_metadata = try need(
                lib, *fn (?*NamedMdNode) ?*NamedMdNode, "LLVMGetPreviousNamedMetadata"
            ),
            .get_named_metadata = try need(
                lib, *fn (?*Module, ?[*]const u8, usize) ?*NamedMdNode, "LLVMGetNamedMetadata"
            ),
            .get_or_insert_named_metadata = try need(
                lib, *fn (?*Module, ?[*]const u8, usize) *NamedMdNode, "LLVMGetOrInsertNamedMetadata"
            ),
            .get_named_metadata_name = try need(
                lib, *fn (?*NamedMdNode, ?*usize) ?[*:0]const u8, "LLVMGetNamedMetadataName"
            ),
            .get_named_metadata_num_operands = try need(
                lib, *fn (?*Module, ?[*:0]const u8) u32, "LLVMGetNamedMetadataNumOperands"
            ),
            .get_named_metadata_operands = try need(
                lib, *fn (?*Module, ?[*:0]const u8, ?*?*Value) void, "LLVMGetNamedMetadataOperands"
            ),
            .add_named_metadata_operand = try need(
                lib, *fn (?*Module, ?[*:0]const u8, ?*Value) void, "LLVMAddNamedMetadataOperand"
            ),
            .get_debug_loc_directory = try need(lib, *fn (?*Value, ?*u32) ?[*:0]const u8, "LLVMGetDebugLocDirectory"),
            .get_debug_loc_filename = try need(lib, *fn (?*Value, ?*u32) ?[*:0]const u8, "LLVMGetDebugLocFilename"),
            .get_debug_loc_line = try need(lib, *fn (?*Value) u32, "LLVMGetDebugLocLine"),
            .get_debug_loc_column = try need(lib, *fn (?*Value) u32, "LLVMGetDebugLocColumn"),
            .add_function = try need(lib, *fn (?*Module, ?[*:0]const u8, ?*Type) *Value, "LLVMAddFunction"),
            .get_or_insert_function = try need(
                lib, *fn (?*Module, ?[*]const u8, usize, ?*Type) *Value, "LLVMGetOrInsertFunction"
            ),
            .get_named_function = try need(lib, *fn (?*Module, ?[*:0]const u8) ?*Value, "LLVMGetNamedFunction"),
            .get_named_function_with_length = try need(
                lib, *fn (?*Module, ?[*]const u8, usize) ?*Value, "LLVMGetNamedFunctionWithLength"
            ),
            .get_first_function = try need(lib, *fn (?*Module) ?*Value, "LLVMGetFirstFunction"),
            .get_last_function = try need(lib, *fn (?*Module) ?*Value, "LLVMGetLastFunction"),
            .get_next_function = try need(lib, *fn (?*Value) ?*Value, "LLVMGetNextFunction"),
            .get_previous_function = try need(lib, *fn (?*Value) ?*Value, "LLVMGetPreviousFunction"),
            .set_module_inline_asm = try need(lib, *fn (?*Module, ?[*:0]const u8) void, "LLVMSetModuleInlineAsm"),
            .get_type_kind = try need(lib, *fn (?*Type) TypeKind, "LLVMGetTypeKind"),
            .type_is_sized = try need(lib, *fn (?*Type) i32, "LLVMTypeIsSized"),
            .get_type_context = try need(lib, *fn (?*Type) *Context, "LLVMGetTypeContext"),
            .dump_type = try need(lib, *fn (?*Type) void, "LLVMDumpType"),
            .print_type_to_string = try need(lib, *fn (?*Type) ?[*:0]u8, "LLVMPrintTypeToString"),
            .byte_type_in_context = try need(lib, *fn (?*Context, u32) *Type, "LLVMByteTypeInContext"),
            .get_byte_type_width = try need(lib, *fn (?*Type) u32, "LLVMGetByteTypeWidth"),
            .int1_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMInt1TypeInContext"),
            .int8_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMInt8TypeInContext"),
            .int16_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMInt16TypeInContext"),
            .int32_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMInt32TypeInContext"),
            .int64_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMInt64TypeInContext"),
            .int128_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMInt128TypeInContext"),
            .int_type_in_context = try need(lib, *fn (?*Context, u32) *Type, "LLVMIntTypeInContext"),
            .get_int_type_width = try need(lib, *fn (?*Type) u32, "LLVMGetIntTypeWidth"),
            .half_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMHalfTypeInContext"),
            .b_float_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMBFloatTypeInContext"),
            .float_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMFloatTypeInContext"),
            .double_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMDoubleTypeInContext"),
            .x86_fp80_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMX86FP80TypeInContext"),
            .fp128_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMFP128TypeInContext"),
            .ppcfp128_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMPPCFP128TypeInContext"),
            .function_type = try need(lib, *fn (?*Type, ?[*]?*Type, u32, i32) *Type, "LLVMFunctionType"),
            .is_function_var_arg = try need(lib, *fn (?*Type) i32, "LLVMIsFunctionVarArg"),
            .get_return_type = try need(lib, *fn (?*Type) *Type, "LLVMGetReturnType"),
            .count_param_types = try need(lib, *fn (?*Type) u32, "LLVMCountParamTypes"),
            .get_param_types = try need(lib, *fn (?*Type, ?*?*Type) void, "LLVMGetParamTypes"),
            .struct_type_in_context = try need(
                lib, *fn (?*Context, ?[*]?*Type, u32, i32) *Type, "LLVMStructTypeInContext"
            ),
            .struct_create_named = try need(lib, *fn (?*Context, ?[*:0]const u8) *Type, "LLVMStructCreateNamed"),
            .get_struct_name = try need(lib, *fn (?*Type) ?[*:0]const u8, "LLVMGetStructName"),
            .struct_set_body = try need(lib, *fn (?*Type, ?[*]?*Type, u32, i32) void, "LLVMStructSetBody"),
            .count_struct_element_types = try need(lib, *fn (?*Type) u32, "LLVMCountStructElementTypes"),
            .get_struct_element_types = try need(lib, *fn (?*Type, ?*?*Type) void, "LLVMGetStructElementTypes"),
            .struct_get_type_at_index = try need(lib, *fn (?*Type, u32) *Type, "LLVMStructGetTypeAtIndex"),
            .is_packed_struct = try need(lib, *fn (?*Type) i32, "LLVMIsPackedStruct"),
            .is_opaque_struct = try need(lib, *fn (?*Type) i32, "LLVMIsOpaqueStruct"),
            .is_literal_struct = try need(lib, *fn (?*Type) i32, "LLVMIsLiteralStruct"),
            .get_element_type = try need(lib, *fn (?*Type) ?*Type, "LLVMGetElementType"),
            .get_subtypes = try need(lib, *fn (?*Type, ?*?*Type) void, "LLVMGetSubtypes"),
            .get_num_contained_types = try need(lib, *fn (?*Type) u32, "LLVMGetNumContainedTypes"),
            .array_type = try need(lib, *fn (?*Type, u32) *Type, "LLVMArrayType"),
            .array_type2 = try need(lib, *fn (?*Type, u64) *Type, "LLVMArrayType2"),
            .get_array_length = try need(lib, *fn (?*Type) u32, "LLVMGetArrayLength"),
            .get_array_length2 = try need(lib, *fn (?*Type) u64, "LLVMGetArrayLength2"),
            .pointer_type = try need(lib, *fn (?*Type, u32) *Type, "LLVMPointerType"),
            .pointer_type_is_opaque = try need(lib, *fn (?*Type) i32, "LLVMPointerTypeIsOpaque"),
            .pointer_type_in_context = try need(lib, *fn (?*Context, u32) *Type, "LLVMPointerTypeInContext"),
            .get_pointer_address_space = try need(lib, *fn (?*Type) u32, "LLVMGetPointerAddressSpace"),
            .vector_type = try need(lib, *fn (?*Type, u32) *Type, "LLVMVectorType"),
            .scalable_vector_type = try need(lib, *fn (?*Type, u32) *Type, "LLVMScalableVectorType"),
            .get_vector_size = try need(lib, *fn (?*Type) u32, "LLVMGetVectorSize"),
            .get_constant_ptr_auth_pointer = try need(lib, *fn (?*Value) *Value, "LLVMGetConstantPtrAuthPointer"),
            .get_constant_ptr_auth_key = try need(lib, *fn (?*Value) *Value, "LLVMGetConstantPtrAuthKey"),
            .get_constant_ptr_auth_discriminator = try need(
                lib, *fn (?*Value) *Value, "LLVMGetConstantPtrAuthDiscriminator"
            ),
            .get_constant_ptr_auth_addr_discriminator = try need(
                lib, *fn (?*Value) *Value, "LLVMGetConstantPtrAuthAddrDiscriminator"
            ),
            .void_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMVoidTypeInContext"),
            .label_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMLabelTypeInContext"),
            .x86_amx_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMX86AMXTypeInContext"),
            .token_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMTokenTypeInContext"),
            .metadata_type_in_context = try need(lib, *fn (?*Context) *Type, "LLVMMetadataTypeInContext"),
            .target_ext_type_in_context = try need(
                lib, *fn (?*Context, ?[*]const u8, ?[*]?*Type, u32, ?[*]u32, u32) *Type, "LLVMTargetExtTypeInContext"
            ),
            .get_target_ext_type_name = try need(lib, *fn (?*Type) ?[*:0]const u8, "LLVMGetTargetExtTypeName"),
            .get_target_ext_type_num_type_params = try need(lib, *fn (?*Type) u32, "LLVMGetTargetExtTypeNumTypeParams"),
            .get_target_ext_type_type_param = try need(lib, *fn (?*Type, u32) *Type, "LLVMGetTargetExtTypeTypeParam"),
            .get_target_ext_type_num_int_params = try need(lib, *fn (?*Type) u32, "LLVMGetTargetExtTypeNumIntParams"),
            .get_target_ext_type_int_param = try need(lib, *fn (?*Type, u32) u32, "LLVMGetTargetExtTypeIntParam"),
            .type_of = try need(lib, *fn (?*Value) *Type, "LLVMTypeOf"),
            .get_value_kind = try need(lib, *fn (?*Value) ValueKind, "LLVMGetValueKind"),
            .get_value_name2 = try need(lib, *fn (?*Value, ?*usize) ?[*:0]const u8, "LLVMGetValueName2"),
            .set_value_name2 = try need(lib, *fn (?*Value, ?[*]const u8, usize) void, "LLVMSetValueName2"),
            .dump_value = try need(lib, *fn (?*Value) void, "LLVMDumpValue"),
            .print_value_to_string = try need(lib, *fn (?*Value) ?[*:0]u8, "LLVMPrintValueToString"),
            .get_value_context = try need(lib, *fn (?*Value) *Context, "LLVMGetValueContext"),
            .print_dbg_record_to_string = try need(lib, *fn (?*DbgRecord) ?[*:0]u8, "LLVMPrintDbgRecordToString"),
            .replace_all_uses_with = try need(lib, *fn (?*Value, ?*Value) void, "LLVMReplaceAllUsesWith"),
            .is_constant = try need(lib, *fn (?*Value) i32, "LLVMIsConstant"),
            .is_undef = try need(lib, *fn (?*Value) i32, "LLVMIsUndef"),
            .is_poison = try need(lib, *fn (?*Value) i32, "LLVMIsPoison"),
            .is_amd_node = try need(lib, *fn (?*Value) ?*Value, "LLVMIsAMDNode"),
            .is_a_value_as_metadata = try need(lib, *fn (?*Value) ?*Value, "LLVMIsAValueAsMetadata"),
            .is_amd_string = try need(lib, *fn (?*Value) ?*Value, "LLVMIsAMDString"),
            .get_value_name = try need(lib, *fn (?*Value) ?[*:0]const u8, "LLVMGetValueName"),
            .set_value_name = try need(lib, *fn (?*Value, ?[*:0]const u8) void, "LLVMSetValueName"),
            .get_first_use = try need(lib, *fn (?*Value) ?*Use, "LLVMGetFirstUse"),
            .get_next_use = try need(lib, *fn (?*Use) ?*Use, "LLVMGetNextUse"),
            .get_user = try need(lib, *fn (?*Use) *Value, "LLVMGetUser"),
            .get_used_value = try need(lib, *fn (?*Use) *Value, "LLVMGetUsedValue"),
            .get_operand = try need(lib, *fn (?*Value, u32) *Value, "LLVMGetOperand"),
            .get_operand_use = try need(lib, *fn (?*Value, u32) *Use, "LLVMGetOperandUse"),
            .set_operand = try need(lib, *fn (?*Value, u32, ?*Value) void, "LLVMSetOperand"),
            .get_num_operands = try need(lib, *fn (?*Value) i32, "LLVMGetNumOperands"),
            .const_null = try need(lib, *fn (?*Type) *Value, "LLVMConstNull"),
            .const_all_ones = try need(lib, *fn (?*Type) *Value, "LLVMConstAllOnes"),
            .get_undef = try need(lib, *fn (?*Type) *Value, "LLVMGetUndef"),
            .get_poison = try need(lib, *fn (?*Type) *Value, "LLVMGetPoison"),
            .is_null = try need(lib, *fn (?*Value) i32, "LLVMIsNull"),
            .const_pointer_null = try need(lib, *fn (?*Type) *Value, "LLVMConstPointerNull"),
            .const_int = try need(lib, *fn (?*Type, u64, i32) *Value, "LLVMConstInt"),
            .const_int_of_arbitrary_precision = try need(
                lib, *fn (?*Type, u32, ?[*]const u64) *Value, "LLVMConstIntOfArbitraryPrecision"
            ),
            .const_int_of_string = try need(lib, *fn (?*Type, ?[*:0]const u8, u8) *Value, "LLVMConstIntOfString"),
            .const_int_of_string_and_size = try need(
                lib, *fn (?*Type, ?[*]const u8, u32, u8) *Value, "LLVMConstIntOfStringAndSize"
            ),
            .const_byte = try need(lib, *fn (?*Type, u64) *Value, "LLVMConstByte"),
            .const_byte_of_arbitrary_precision = try need(
                lib, *fn (?*Type, u32, ?[*]const u64) *Value, "LLVMConstByteOfArbitraryPrecision"
            ),
            .const_byte_of_string_and_size = try need(
                lib, *fn (?*Type, ?[*]const u8, usize, u8) *Value, "LLVMConstByteOfStringAndSize"
            ),
            .const_real = try need(lib, *fn (?*Type, f64) *Value, "LLVMConstReal"),
            .const_real_of_string = try need(lib, *fn (?*Type, ?[*:0]const u8) *Value, "LLVMConstRealOfString"),
            .const_real_of_string_and_size = try need(
                lib, *fn (?*Type, ?[*]const u8, u32) *Value, "LLVMConstRealOfStringAndSize"
            ),
            .const_fp_from_bits = try need(lib, *fn (?*Type, ?[*]const u64) *Value, "LLVMConstFPFromBits"),
            .const_int_get_z_ext_value = try need(lib, *fn (?*Value) u64, "LLVMConstIntGetZExtValue"),
            .const_int_get_s_ext_value = try need(lib, *fn (?*Value) i64, "LLVMConstIntGetSExtValue"),
            .const_byte_get_z_ext_value = try need(lib, *fn (?*Value) u64, "LLVMConstByteGetZExtValue"),
            .const_byte_get_s_ext_value = try need(lib, *fn (?*Value) i64, "LLVMConstByteGetSExtValue"),
            .const_real_get_double = try need(lib, *fn (?*Value, ?*i32) f64, "LLVMConstRealGetDouble"),
            .const_string_in_context = try need(
                lib, *fn (?*Context, ?[*]const u8, u32, i32) *Value, "LLVMConstStringInContext"
            ),
            .const_string_in_context2 = try need(
                lib, *fn (?*Context, ?[*]const u8, usize, i32) *Value, "LLVMConstStringInContext2"
            ),
            .is_constant_string = try need(lib, *fn (?*Value) i32, "LLVMIsConstantString"),
            .get_as_string = try need(lib, *fn (?*Value, ?*usize) ?[*:0]const u8, "LLVMGetAsString"),
            .get_raw_data_values = try need(lib, *fn (?*Value, ?*usize) ?[*:0]const u8, "LLVMGetRawDataValues"),
            .const_struct_in_context = try need(
                lib, *fn (?*Context, ?[*]?*Value, u32, i32) *Value, "LLVMConstStructInContext"
            ),
            .const_array = try need(lib, *fn (?*Type, ?[*]?*Value, u32) *Value, "LLVMConstArray"),
            .const_array2 = try need(lib, *fn (?*Type, ?[*]?*Value, u64) *Value, "LLVMConstArray2"),
            .const_data_array = try need(lib, *fn (?*Type, ?[*]const u8, usize) *Value, "LLVMConstDataArray"),
            .const_named_struct = try need(lib, *fn (?*Type, ?[*]?*Value, u32) *Value, "LLVMConstNamedStruct"),
            .get_aggregate_element = try need(lib, *fn (?*Value, u32) *Value, "LLVMGetAggregateElement"),
            .const_vector = try need(lib, *fn (?[*]?*Value, u32) *Value, "LLVMConstVector"),
            .constant_ptr_auth = try need(lib, *fn (?*Value, ?*Value, ?*Value, ?*Value) *Value, "LLVMConstantPtrAuth"),
            .get_const_opcode = try need(lib, *fn (?*Value) Opcode, "LLVMGetConstOpcode"),
            .align_of = try need(lib, *fn (?*Type) *Value, "LLVMAlignOf"),
            .size_of = try need(lib, *fn (?*Type) *Value, "LLVMSizeOf"),
            .const_neg = try need(lib, *fn (?*Value) *Value, "LLVMConstNeg"),
            .const_nsw_neg = try need(lib, *fn (?*Value) *Value, "LLVMConstNSWNeg"),
            .const_not = try need(lib, *fn (?*Value) *Value, "LLVMConstNot"),
            .const_add = try need(lib, *fn (?*Value, ?*Value) *Value, "LLVMConstAdd"),
            .const_nsw_add = try need(lib, *fn (?*Value, ?*Value) *Value, "LLVMConstNSWAdd"),
            .const_nuw_add = try need(lib, *fn (?*Value, ?*Value) *Value, "LLVMConstNUWAdd"),
            .const_sub = try need(lib, *fn (?*Value, ?*Value) *Value, "LLVMConstSub"),
            .const_nsw_sub = try need(lib, *fn (?*Value, ?*Value) *Value, "LLVMConstNSWSub"),
            .const_nuw_sub = try need(lib, *fn (?*Value, ?*Value) *Value, "LLVMConstNUWSub"),
            .const_xor = try need(lib, *fn (?*Value, ?*Value) *Value, "LLVMConstXor"),
            .const_gep2 = try need(lib, *fn (?*Type, ?*Value, ?[*]?*Value, u32) *Value, "LLVMConstGEP2"),
            .const_in_bounds_gep2 = try need(
                lib, *fn (?*Type, ?*Value, ?[*]?*Value, u32) *Value, "LLVMConstInBoundsGEP2"
            ),
            .const_gep_with_no_wrap_flags = try need(
                lib, *fn (?*Type, ?*Value, ?[*]?*Value, u32, u32) *Value, "LLVMConstGEPWithNoWrapFlags"
            ),
            .const_trunc = try need(lib, *fn (?*Value, ?*Type) *Value, "LLVMConstTrunc"),
            .const_ptr_to_int = try need(lib, *fn (?*Value, ?*Type) *Value, "LLVMConstPtrToInt"),
            .const_int_to_ptr = try need(lib, *fn (?*Value, ?*Type) *Value, "LLVMConstIntToPtr"),
            .const_bit_cast = try need(lib, *fn (?*Value, ?*Type) *Value, "LLVMConstBitCast"),
            .const_addr_space_cast = try need(lib, *fn (?*Value, ?*Type) *Value, "LLVMConstAddrSpaceCast"),
            .const_trunc_or_bit_cast = try need(lib, *fn (?*Value, ?*Type) *Value, "LLVMConstTruncOrBitCast"),
            .const_pointer_cast = try need(lib, *fn (?*Value, ?*Type) *Value, "LLVMConstPointerCast"),
            .const_extract_element = try need(lib, *fn (?*Value, ?*Value) *Value, "LLVMConstExtractElement"),
            .const_insert_element = try need(lib, *fn (?*Value, ?*Value, ?*Value) *Value, "LLVMConstInsertElement"),
            .const_shuffle_vector = try need(lib, *fn (?*Value, ?*Value, ?*Value) *Value, "LLVMConstShuffleVector"),
            .block_address = try need(lib, *fn (?*Value, ?*BasicBlock) *Value, "LLVMBlockAddress"),
            .get_block_address_function = try need(lib, *fn (?*Value) *Value, "LLVMGetBlockAddressFunction"),
            .get_block_address_basic_block = try need(lib, *fn (?*Value) *BasicBlock, "LLVMGetBlockAddressBasicBlock"),
            .const_inline_asm = try need(
                lib, *fn (?*Type, ?[*:0]const u8, ?[*:0]const u8, i32, i32) *Value, "LLVMConstInlineAsm"
            ),
            .get_global_parent = try need(lib, *fn (?*Value) *Module, "LLVMGetGlobalParent"),
            .is_declaration = try need(lib, *fn (?*Value) i32, "LLVMIsDeclaration"),
            .is_a_instruction = try need(lib, *fn (?*Value) ?*Value, "LLVMIsAInstruction"),
            .get_linkage = try need(lib, *fn (?*Value) Linkage, "LLVMGetLinkage"),
            .set_linkage = try need(lib, *fn (?*Value, Linkage) void, "LLVMSetLinkage"),
            .get_section = try need(lib, *fn (?*Value) ?[*:0]const u8, "LLVMGetSection"),
            .set_section = try need(lib, *fn (?*Value, ?[*:0]const u8) void, "LLVMSetSection"),
            .get_visibility = try need(lib, *fn (?*Value) Visibility, "LLVMGetVisibility"),
            .set_visibility = try need(lib, *fn (?*Value, Visibility) void, "LLVMSetVisibility"),
            .get_dll_storage_class = try need(lib, *fn (?*Value) DllStorageClass, "LLVMGetDLLStorageClass"),
            .set_dll_storage_class = try need(lib, *fn (?*Value, DllStorageClass) void, "LLVMSetDLLStorageClass"),
            .get_unnamed_address = try need(lib, *fn (?*Value) UnnamedAddr, "LLVMGetUnnamedAddress"),
            .set_unnamed_address = try need(lib, *fn (?*Value, UnnamedAddr) void, "LLVMSetUnnamedAddress"),
            .global_get_value_type = try need(lib, *fn (?*Value) *Type, "LLVMGlobalGetValueType"),
            .has_unnamed_addr = try need(lib, *fn (?*Value) i32, "LLVMHasUnnamedAddr"),
            .set_unnamed_addr = try need(lib, *fn (?*Value, i32) void, "LLVMSetUnnamedAddr"),
            .get_alignment = try need(lib, *fn (?*Value) u32, "LLVMGetAlignment"),
            .set_alignment = try need(lib, *fn (?*Value, u32) void, "LLVMSetAlignment"),
            .global_set_metadata = try need(lib, *fn (?*Value, u32, ?*Metadata) void, "LLVMGlobalSetMetadata"),
            .global_add_metadata = try need(lib, *fn (?*Value, u32, ?*Metadata) void, "LLVMGlobalAddMetadata"),
            .global_erase_metadata = try need(lib, *fn (?*Value, u32) void, "LLVMGlobalEraseMetadata"),
            .global_clear_metadata = try need(lib, *fn (?*Value) void, "LLVMGlobalClearMetadata"),
            .global_add_debug_info = try need(lib, *fn (?*Value, ?*Metadata) void, "LLVMGlobalAddDebugInfo"),
            .add_global = try need(lib, *fn (?*Module, ?*Type, ?[*:0]const u8) *Value, "LLVMAddGlobal"),
            .add_global_in_address_space = try need(
                lib, *fn (?*Module, ?*Type, ?[*]const u8, u32) *Value, "LLVMAddGlobalInAddressSpace"
            ),
            .get_named_global = try need(lib, *fn (?*Module, ?[*:0]const u8) ?*Value, "LLVMGetNamedGlobal"),
            .get_named_global_with_length = try need(
                lib, *fn (?*Module, ?[*]const u8, usize) ?*Value, "LLVMGetNamedGlobalWithLength"
            ),
            .get_first_global = try need(lib, *fn (?*Module) ?*Value, "LLVMGetFirstGlobal"),
            .get_last_global = try need(lib, *fn (?*Module) ?*Value, "LLVMGetLastGlobal"),
            .get_next_global = try need(lib, *fn (?*Value) ?*Value, "LLVMGetNextGlobal"),
            .get_previous_global = try need(lib, *fn (?*Value) ?*Value, "LLVMGetPreviousGlobal"),
            .delete_global = try need(lib, *fn (?*Value) void, "LLVMDeleteGlobal"),
            .get_initializer = try need(lib, *fn (?*Value) ?*Value, "LLVMGetInitializer"),
            .set_initializer = try need(lib, *fn (?*Value, ?*Value) void, "LLVMSetInitializer"),
            .is_thread_local = try need(lib, *fn (?*Value) i32, "LLVMIsThreadLocal"),
            .set_thread_local = try need(lib, *fn (?*Value, i32) void, "LLVMSetThreadLocal"),
            .is_global_constant = try need(lib, *fn (?*Value) i32, "LLVMIsGlobalConstant"),
            .set_global_constant = try need(lib, *fn (?*Value, i32) void, "LLVMSetGlobalConstant"),
            .get_thread_local_mode = try need(lib, *fn (?*Value) ThreadLocalMode, "LLVMGetThreadLocalMode"),
            .set_thread_local_mode = try need(lib, *fn (?*Value, ThreadLocalMode) void, "LLVMSetThreadLocalMode"),
            .is_externally_initialized = try need(lib, *fn (?*Value) i32, "LLVMIsExternallyInitialized"),
            .set_externally_initialized = try need(lib, *fn (?*Value, i32) void, "LLVMSetExternallyInitialized"),
            .add_alias2 = try need(lib, *fn (?*Module, ?*Type, u32, ?*Value, ?[*:0]const u8) *Value, "LLVMAddAlias2"),
            .get_named_global_alias = try need(
                lib, *fn (?*Module, ?[*]const u8, usize) ?*Value, "LLVMGetNamedGlobalAlias"
            ),
            .get_first_global_alias = try need(lib, *fn (?*Module) ?*Value, "LLVMGetFirstGlobalAlias"),
            .get_last_global_alias = try need(lib, *fn (?*Module) ?*Value, "LLVMGetLastGlobalAlias"),
            .get_next_global_alias = try need(lib, *fn (?*Value) ?*Value, "LLVMGetNextGlobalAlias"),
            .get_previous_global_alias = try need(lib, *fn (?*Value) ?*Value, "LLVMGetPreviousGlobalAlias"),
            .alias_get_aliasee = try need(lib, *fn (?*Value) *Value, "LLVMAliasGetAliasee"),
            .alias_set_aliasee = try need(lib, *fn (?*Value, ?*Value) void, "LLVMAliasSetAliasee"),
            .delete_function = try need(lib, *fn (?*Value) void, "LLVMDeleteFunction"),
            .has_personality_fn = try need(lib, *fn (?*Value) i32, "LLVMHasPersonalityFn"),
            .get_personality_fn = try need(lib, *fn (?*Value) ?*Value, "LLVMGetPersonalityFn"),
            .set_personality_fn = try need(lib, *fn (?*Value, ?*Value) void, "LLVMSetPersonalityFn"),
            .lookup_intrinsic_id = try need(lib, *fn (?[*]const u8, usize) u32, "LLVMLookupIntrinsicID"),
            .get_intrinsic_id = try need(lib, *fn (?*Value) u32, "LLVMGetIntrinsicID"),
            .get_intrinsic_declaration = try need(
                lib, *fn (?*Module, u32, ?[*]?*Type, usize) *Value, "LLVMGetIntrinsicDeclaration"
            ),
            .intrinsic_get_type = try need(lib, *fn (?*Context, u32, ?[*]?*Type, usize) *Type, "LLVMIntrinsicGetType"),
            .intrinsic_get_name = try need(lib, *fn (u32, ?*usize) ?[*:0]const u8, "LLVMIntrinsicGetName"),
            .intrinsic_copy_overloaded_name = try need(
                lib, *fn (u32, ?[*]?*Type, usize, ?*usize) ?[*:0]u8, "LLVMIntrinsicCopyOverloadedName"
            ),
            .intrinsic_copy_overloaded_name2 = try need(
                lib, *fn (?*Module, u32, ?[*]?*Type, usize, ?*usize) ?[*:0]u8, "LLVMIntrinsicCopyOverloadedName2"
            ),
            .intrinsic_is_overloaded = try need(lib, *fn (u32) i32, "LLVMIntrinsicIsOverloaded"),
            .get_function_call_conv = try need(lib, *fn (?*Value) u32, "LLVMGetFunctionCallConv"),
            .set_function_call_conv = try need(lib, *fn (?*Value, u32) void, "LLVMSetFunctionCallConv"),
            .get_gc = try need(lib, *fn (?*Value) ?[*:0]const u8, "LLVMGetGC"),
            .set_gc = try need(lib, *fn (?*Value, ?[*:0]const u8) void, "LLVMSetGC"),
            .get_prefix_data = try need(lib, *fn (?*Value) *Value, "LLVMGetPrefixData"),
            .has_prefix_data = try need(lib, *fn (?*Value) i32, "LLVMHasPrefixData"),
            .set_prefix_data = try need(lib, *fn (?*Value, ?*Value) void, "LLVMSetPrefixData"),
            .get_prologue_data = try need(lib, *fn (?*Value) *Value, "LLVMGetPrologueData"),
            .has_prologue_data = try need(lib, *fn (?*Value) i32, "LLVMHasPrologueData"),
            .set_prologue_data = try need(lib, *fn (?*Value, ?*Value) void, "LLVMSetPrologueData"),
            .add_attribute_at_index = try need(lib, *fn (?*Value, u32, ?*Attribute) void, "LLVMAddAttributeAtIndex"),
            .get_attribute_count_at_index = try need(lib, *fn (?*Value, u32) u32, "LLVMGetAttributeCountAtIndex"),
            .get_attributes_at_index = try need(
                lib, *fn (?*Value, u32, ?*?*Attribute) void, "LLVMGetAttributesAtIndex"
            ),
            .get_enum_attribute_at_index = try need(
                lib, *fn (?*Value, u32, u32) ?*Attribute, "LLVMGetEnumAttributeAtIndex"
            ),
            .get_string_attribute_at_index = try need(
                lib, *fn (?*Value, u32, ?[*]const u8, u32) ?*Attribute, "LLVMGetStringAttributeAtIndex"
            ),
            .remove_enum_attribute_at_index = try need(
                lib, *fn (?*Value, u32, u32) void, "LLVMRemoveEnumAttributeAtIndex"
            ),
            .remove_string_attribute_at_index = try need(
                lib, *fn (?*Value, u32, ?[*]const u8, u32) void, "LLVMRemoveStringAttributeAtIndex"
            ),
            .add_target_dependent_function_attr = try need(
                lib, *fn (?*Value, ?[*:0]const u8, ?[*:0]const u8) void, "LLVMAddTargetDependentFunctionAttr"
            ),
            .count_params = try need(lib, *fn (?*Value) u32, "LLVMCountParams"),
            .get_params = try need(lib, *fn (?*Value, ?*?*Value) void, "LLVMGetParams"),
            .get_param = try need(lib, *fn (?*Value, u32) *Value, "LLVMGetParam"),
            .get_param_parent = try need(lib, *fn (?*Value) *Value, "LLVMGetParamParent"),
            .get_first_param = try need(lib, *fn (?*Value) ?*Value, "LLVMGetFirstParam"),
            .get_last_param = try need(lib, *fn (?*Value) ?*Value, "LLVMGetLastParam"),
            .get_next_param = try need(lib, *fn (?*Value) ?*Value, "LLVMGetNextParam"),
            .get_previous_param = try need(lib, *fn (?*Value) ?*Value, "LLVMGetPreviousParam"),
            .set_param_alignment = try need(lib, *fn (?*Value, u32) void, "LLVMSetParamAlignment"),
            .add_global_i_func = try need(
                lib, *fn (?*Module, ?[*]const u8, usize, ?*Type, u32, ?*Value) *Value, "LLVMAddGlobalIFunc"
            ),
            .get_named_global_i_func = try need(
                lib, *fn (?*Module, ?[*]const u8, usize) ?*Value, "LLVMGetNamedGlobalIFunc"
            ),
            .get_first_global_i_func = try need(lib, *fn (?*Module) ?*Value, "LLVMGetFirstGlobalIFunc"),
            .get_last_global_i_func = try need(lib, *fn (?*Module) ?*Value, "LLVMGetLastGlobalIFunc"),
            .get_next_global_i_func = try need(lib, *fn (?*Value) ?*Value, "LLVMGetNextGlobalIFunc"),
            .get_previous_global_i_func = try need(lib, *fn (?*Value) ?*Value, "LLVMGetPreviousGlobalIFunc"),
            .get_global_i_func_resolver = try need(lib, *fn (?*Value) *Value, "LLVMGetGlobalIFuncResolver"),
            .set_global_i_func_resolver = try need(lib, *fn (?*Value, ?*Value) void, "LLVMSetGlobalIFuncResolver"),
            .erase_global_i_func = try need(lib, *fn (?*Value) void, "LLVMEraseGlobalIFunc"),
            .remove_global_i_func = try need(lib, *fn (?*Value) void, "LLVMRemoveGlobalIFunc"),
            .md_string_in_context2 = try need(
                lib, *fn (?*Context, ?[*]const u8, usize) *Metadata, "LLVMMDStringInContext2"
            ),
            .md_node_in_context2 = try need(
                lib, *fn (?*Context, ?[*]?*Metadata, usize) *Metadata, "LLVMMDNodeInContext2"
            ),
            .metadata_as_value = try need(lib, *fn (?*Context, ?*Metadata) *Value, "LLVMMetadataAsValue"),
            .value_as_metadata = try need(lib, *fn (?*Value) *Metadata, "LLVMValueAsMetadata"),
            .get_md_string = try need(lib, *fn (?*Value, ?*u32) ?[*:0]const u8, "LLVMGetMDString"),
            .get_md_node_num_operands = try need(lib, *fn (?*Value) u32, "LLVMGetMDNodeNumOperands"),
            .get_md_node_operands = try need(lib, *fn (?*Value, ?*?*Value) void, "LLVMGetMDNodeOperands"),
            .replace_md_node_operand_with = try need(
                lib, *fn (?*Value, u32, ?*Metadata) void, "LLVMReplaceMDNodeOperandWith"
            ),
            .md_string_in_context = try need(lib, *fn (?*Context, ?[*]const u8, u32) *Value, "LLVMMDStringInContext"),
            .md_node_in_context = try need(lib, *fn (?*Context, ?[*]?*Value, u32) *Value, "LLVMMDNodeInContext"),
            .create_operand_bundle = try need(
                lib, *fn (?[*]const u8, usize, ?[*]?*Value, u32) *OperandBundle, "LLVMCreateOperandBundle"
            ),
            .dispose_operand_bundle = try need(lib, *fn (?*OperandBundle) void, "LLVMDisposeOperandBundle"),
            .get_operand_bundle_tag = try need(
                lib, *fn (?*OperandBundle, ?*usize) ?[*:0]const u8, "LLVMGetOperandBundleTag"
            ),
            .get_num_operand_bundle_args = try need(lib, *fn (?*OperandBundle) u32, "LLVMGetNumOperandBundleArgs"),
            .get_operand_bundle_arg_at_index = try need(
                lib, *fn (?*OperandBundle, u32) *Value, "LLVMGetOperandBundleArgAtIndex"
            ),
            .basic_block_as_value = try need(lib, *fn (?*BasicBlock) *Value, "LLVMBasicBlockAsValue"),
            .value_is_basic_block = try need(lib, *fn (?*Value) i32, "LLVMValueIsBasicBlock"),
            .value_as_basic_block = try need(lib, *fn (?*Value) *BasicBlock, "LLVMValueAsBasicBlock"),
            .get_basic_block_name = try need(lib, *fn (?*BasicBlock) ?[*:0]const u8, "LLVMGetBasicBlockName"),
            .get_basic_block_parent = try need(lib, *fn (?*BasicBlock) ?*Value, "LLVMGetBasicBlockParent"),
            .get_basic_block_terminator = try need(lib, *fn (?*BasicBlock) ?*Value, "LLVMGetBasicBlockTerminator"),
            .count_basic_blocks = try need(lib, *fn (?*Value) u32, "LLVMCountBasicBlocks"),
            .get_basic_blocks = try need(lib, *fn (?*Value, ?*?*BasicBlock) void, "LLVMGetBasicBlocks"),
            .get_first_basic_block = try need(lib, *fn (?*Value) ?*BasicBlock, "LLVMGetFirstBasicBlock"),
            .get_last_basic_block = try need(lib, *fn (?*Value) ?*BasicBlock, "LLVMGetLastBasicBlock"),
            .get_next_basic_block = try need(lib, *fn (?*BasicBlock) ?*BasicBlock, "LLVMGetNextBasicBlock"),
            .get_previous_basic_block = try need(lib, *fn (?*BasicBlock) ?*BasicBlock, "LLVMGetPreviousBasicBlock"),
            .get_entry_basic_block = try need(lib, *fn (?*Value) ?*BasicBlock, "LLVMGetEntryBasicBlock"),
            .insert_existing_basic_block_after_insert_block = try need(
                lib, *fn (?*Builder, ?*BasicBlock) void, "LLVMInsertExistingBasicBlockAfterInsertBlock"
            ),
            .append_existing_basic_block = try need(
                lib, *fn (?*Value, ?*BasicBlock) void, "LLVMAppendExistingBasicBlock"
            ),
            .create_basic_block_in_context = try need(
                lib, *fn (?*Context, ?[*:0]const u8) *BasicBlock, "LLVMCreateBasicBlockInContext"
            ),
            .append_basic_block_in_context = try need(
                lib, *fn (?*Context, ?*Value, ?[*:0]const u8) *BasicBlock, "LLVMAppendBasicBlockInContext"
            ),
            .insert_basic_block_in_context = try need(
                lib, *fn (?*Context, ?*BasicBlock, ?[*:0]const u8) *BasicBlock, "LLVMInsertBasicBlockInContext"
            ),
            .delete_basic_block = try need(lib, *fn (?*BasicBlock) void, "LLVMDeleteBasicBlock"),
            .remove_basic_block_from_parent = try need(lib, *fn (?*BasicBlock) void, "LLVMRemoveBasicBlockFromParent"),
            .move_basic_block_before = try need(lib, *fn (?*BasicBlock, ?*BasicBlock) void, "LLVMMoveBasicBlockBefore"),
            .move_basic_block_after = try need(lib, *fn (?*BasicBlock, ?*BasicBlock) void, "LLVMMoveBasicBlockAfter"),
            .get_first_instruction = try need(lib, *fn (?*BasicBlock) ?*Value, "LLVMGetFirstInstruction"),
            .get_last_instruction = try need(lib, *fn (?*BasicBlock) ?*Value, "LLVMGetLastInstruction"),
            .has_metadata = try need(lib, *fn (?*Value) i32, "LLVMHasMetadata"),
            .get_metadata = try need(lib, *fn (?*Value, u32) ?*Value, "LLVMGetMetadata"),
            .set_metadata = try need(lib, *fn (?*Value, u32, ?*Value) void, "LLVMSetMetadata"),
            .get_instruction_parent = try need(lib, *fn (?*Value) ?*BasicBlock, "LLVMGetInstructionParent"),
            .get_next_instruction = try need(lib, *fn (?*Value) ?*Value, "LLVMGetNextInstruction"),
            .get_previous_instruction = try need(lib, *fn (?*Value) ?*Value, "LLVMGetPreviousInstruction"),
            .instruction_remove_from_parent = try need(lib, *fn (?*Value) void, "LLVMInstructionRemoveFromParent"),
            .instruction_erase_from_parent = try need(lib, *fn (?*Value) void, "LLVMInstructionEraseFromParent"),
            .delete_instruction = try need(lib, *fn (?*Value) void, "LLVMDeleteInstruction"),
            .get_instruction_opcode = try need(lib, *fn (?*Value) Opcode, "LLVMGetInstructionOpcode"),
            .get_i_cmp_predicate = try need(lib, *fn (?*Value) IntPredicate, "LLVMGetICmpPredicate"),
            .get_i_cmp_same_sign = try need(lib, *fn (?*Value) i32, "LLVMGetICmpSameSign"),
            .set_i_cmp_same_sign = try need(lib, *fn (?*Value, i32) void, "LLVMSetICmpSameSign"),
            .get_f_cmp_predicate = try need(lib, *fn (?*Value) RealPredicate, "LLVMGetFCmpPredicate"),
            .instruction_clone = try need(lib, *fn (?*Value) *Value, "LLVMInstructionClone"),
            .is_a_terminator_inst = try need(lib, *fn (?*Value) ?*Value, "LLVMIsATerminatorInst"),
            .get_first_dbg_record = try need(lib, *fn (?*Value) ?*DbgRecord, "LLVMGetFirstDbgRecord"),
            .get_last_dbg_record = try need(lib, *fn (?*Value) ?*DbgRecord, "LLVMGetLastDbgRecord"),
            .get_next_dbg_record = try need(lib, *fn (?*DbgRecord) ?*DbgRecord, "LLVMGetNextDbgRecord"),
            .get_previous_dbg_record = try need(lib, *fn (?*DbgRecord) ?*DbgRecord, "LLVMGetPreviousDbgRecord"),
            .dbg_record_get_debug_loc = try need(lib, *fn (?*DbgRecord) *Metadata, "LLVMDbgRecordGetDebugLoc"),
            .dbg_record_get_kind = try need(lib, *fn (?*DbgRecord) DbgRecordKind, "LLVMDbgRecordGetKind"),
            .dbg_variable_record_get_value = try need(
                lib, *fn (?*DbgRecord, u32) *Value, "LLVMDbgVariableRecordGetValue"
            ),
            .dbg_variable_record_get_variable = try need(
                lib, *fn (?*DbgRecord) *Metadata, "LLVMDbgVariableRecordGetVariable"
            ),
            .dbg_variable_record_get_expression = try need(
                lib, *fn (?*DbgRecord) *Metadata, "LLVMDbgVariableRecordGetExpression"
            ),
            .get_num_arg_operands = try need(lib, *fn (?*Value) u32, "LLVMGetNumArgOperands"),
            .set_instruction_call_conv = try need(lib, *fn (?*Value, u32) void, "LLVMSetInstructionCallConv"),
            .get_instruction_call_conv = try need(lib, *fn (?*Value) u32, "LLVMGetInstructionCallConv"),
            .set_instr_param_alignment = try need(lib, *fn (?*Value, u32, u32) void, "LLVMSetInstrParamAlignment"),
            .add_call_site_attribute = try need(lib, *fn (?*Value, u32, ?*Attribute) void, "LLVMAddCallSiteAttribute"),
            .get_call_site_attribute_count = try need(lib, *fn (?*Value, u32) u32, "LLVMGetCallSiteAttributeCount"),
            .get_call_site_attributes = try need(
                lib, *fn (?*Value, u32, ?*?*Attribute) void, "LLVMGetCallSiteAttributes"
            ),
            .get_call_site_enum_attribute = try need(
                lib, *fn (?*Value, u32, u32) ?*Attribute, "LLVMGetCallSiteEnumAttribute"
            ),
            .get_call_site_string_attribute = try need(
                lib, *fn (?*Value, u32, ?[*]const u8, u32) ?*Attribute, "LLVMGetCallSiteStringAttribute"
            ),
            .remove_call_site_enum_attribute = try need(
                lib, *fn (?*Value, u32, u32) void, "LLVMRemoveCallSiteEnumAttribute"
            ),
            .remove_call_site_string_attribute = try need(
                lib, *fn (?*Value, u32, ?[*]const u8, u32) void, "LLVMRemoveCallSiteStringAttribute"
            ),
            .get_called_function_type = try need(lib, *fn (?*Value) *Type, "LLVMGetCalledFunctionType"),
            .get_called_value = try need(lib, *fn (?*Value) *Value, "LLVMGetCalledValue"),
            .get_num_operand_bundles = try need(lib, *fn (?*Value) u32, "LLVMGetNumOperandBundles"),
            .get_operand_bundle_at_index = try need(
                lib, *fn (?*Value, u32) *OperandBundle, "LLVMGetOperandBundleAtIndex"
            ),
            .is_tail_call = try need(lib, *fn (?*Value) i32, "LLVMIsTailCall"),
            .set_tail_call = try need(lib, *fn (?*Value, i32) void, "LLVMSetTailCall"),
            .get_tail_call_kind = try need(lib, *fn (?*Value) TailCallKind, "LLVMGetTailCallKind"),
            .set_tail_call_kind = try need(lib, *fn (?*Value, TailCallKind) void, "LLVMSetTailCallKind"),
            .get_normal_dest = try need(lib, *fn (?*Value) ?*BasicBlock, "LLVMGetNormalDest"),
            .get_unwind_dest = try need(lib, *fn (?*Value) ?*BasicBlock, "LLVMGetUnwindDest"),
            .set_normal_dest = try need(lib, *fn (?*Value, ?*BasicBlock) void, "LLVMSetNormalDest"),
            .set_unwind_dest = try need(lib, *fn (?*Value, ?*BasicBlock) void, "LLVMSetUnwindDest"),
            .get_call_br_default_dest = try need(lib, *fn (?*Value) *BasicBlock, "LLVMGetCallBrDefaultDest"),
            .get_call_br_num_indirect_dests = try need(lib, *fn (?*Value) u32, "LLVMGetCallBrNumIndirectDests"),
            .get_call_br_indirect_dest = try need(lib, *fn (?*Value, u32) *BasicBlock, "LLVMGetCallBrIndirectDest"),
            .get_num_successors = try need(lib, *fn (?*Value) u32, "LLVMGetNumSuccessors"),
            .get_successor = try need(lib, *fn (?*Value, u32) *BasicBlock, "LLVMGetSuccessor"),
            .set_successor = try need(lib, *fn (?*Value, u32, ?*BasicBlock) void, "LLVMSetSuccessor"),
            .is_conditional = try need(lib, *fn (?*Value) i32, "LLVMIsConditional"),
            .get_condition = try need(lib, *fn (?*Value) *Value, "LLVMGetCondition"),
            .set_condition = try need(lib, *fn (?*Value, ?*Value) void, "LLVMSetCondition"),
            .get_switch_default_dest = try need(lib, *fn (?*Value) *BasicBlock, "LLVMGetSwitchDefaultDest"),
            .get_switch_case_value = try need(lib, *fn (?*Value, u32) *Value, "LLVMGetSwitchCaseValue"),
            .set_switch_case_value = try need(lib, *fn (?*Value, u32, ?*Value) void, "LLVMSetSwitchCaseValue"),
            .get_allocated_type = try need(lib, *fn (?*Value) *Type, "LLVMGetAllocatedType"),
            .is_in_bounds = try need(lib, *fn (?*Value) i32, "LLVMIsInBounds"),
            .set_is_in_bounds = try need(lib, *fn (?*Value, i32) void, "LLVMSetIsInBounds"),
            .get_gep_source_element_type = try need(lib, *fn (?*Value) *Type, "LLVMGetGEPSourceElementType"),
            .gep_get_no_wrap_flags = try need(lib, *fn (?*Value) u32, "LLVMGEPGetNoWrapFlags"),
            .gep_set_no_wrap_flags = try need(lib, *fn (?*Value, u32) void, "LLVMGEPSetNoWrapFlags"),
            .add_incoming = try need(lib, *fn (?*Value, ?[*]?*Value, ?[*]?*BasicBlock, u32) void, "LLVMAddIncoming"),
            .count_incoming = try need(lib, *fn (?*Value) u32, "LLVMCountIncoming"),
            .get_incoming_value = try need(lib, *fn (?*Value, u32) *Value, "LLVMGetIncomingValue"),
            .get_incoming_block = try need(lib, *fn (?*Value, u32) *BasicBlock, "LLVMGetIncomingBlock"),
            .get_num_indices = try need(lib, *fn (?*Value) u32, "LLVMGetNumIndices"),
            .get_indices = try need(lib, *fn (?*Value) ?[*]const u32, "LLVMGetIndices"),
            .create_builder_in_context = try need(lib, *fn (?*Context) *Builder, "LLVMCreateBuilderInContext"),
            .position_builder = try need(lib, *fn (?*Builder, ?*BasicBlock, ?*Value) void, "LLVMPositionBuilder"),
            .position_builder_before_dbg_records = try need(
                lib, *fn (?*Builder, ?*BasicBlock, ?*Value) void, "LLVMPositionBuilderBeforeDbgRecords"
            ),
            .position_builder_before = try need(lib, *fn (?*Builder, ?*Value) void, "LLVMPositionBuilderBefore"),
            .position_builder_before_instr_and_dbg_records = try need(
                lib, *fn (?*Builder, ?*Value) void, "LLVMPositionBuilderBeforeInstrAndDbgRecords"
            ),
            .position_builder_at_end = try need(lib, *fn (?*Builder, ?*BasicBlock) void, "LLVMPositionBuilderAtEnd"),
            .get_insert_block = try need(lib, *fn (?*Builder) ?*BasicBlock, "LLVMGetInsertBlock"),
            .clear_insertion_position = try need(lib, *fn (?*Builder) void, "LLVMClearInsertionPosition"),
            .insert_into_builder = try need(lib, *fn (?*Builder, ?*Value) void, "LLVMInsertIntoBuilder"),
            .insert_into_builder_with_name = try need(
                lib, *fn (?*Builder, ?*Value, ?[*:0]const u8) void, "LLVMInsertIntoBuilderWithName"
            ),
            .dispose_builder = try need(lib, *fn (?*Builder) void, "LLVMDisposeBuilder"),
            .get_current_debug_location2 = try need(lib, *fn (?*Builder) ?*Metadata, "LLVMGetCurrentDebugLocation2"),
            .set_current_debug_location2 = try need(
                lib, *fn (?*Builder, ?*Metadata) void, "LLVMSetCurrentDebugLocation2"
            ),
            .set_inst_debug_location = try need(lib, *fn (?*Builder, ?*Value) void, "LLVMSetInstDebugLocation"),
            .add_metadata_to_inst = try need(lib, *fn (?*Builder, ?*Value) void, "LLVMAddMetadataToInst"),
            .builder_get_default_fp_math_tag = try need(
                lib, *fn (?*Builder) *Metadata, "LLVMBuilderGetDefaultFPMathTag"
            ),
            .builder_set_default_fp_math_tag = try need(
                lib, *fn (?*Builder, ?*Metadata) void, "LLVMBuilderSetDefaultFPMathTag"
            ),
            .get_builder_context = try need(lib, *fn (?*Builder) *Context, "LLVMGetBuilderContext"),
            .set_current_debug_location = try need(lib, *fn (?*Builder, ?*Value) void, "LLVMSetCurrentDebugLocation"),
            .get_current_debug_location = try need(lib, *fn (?*Builder) ?*Value, "LLVMGetCurrentDebugLocation"),
            .build_ret_void = try need(lib, *fn (?*Builder) *Value, "LLVMBuildRetVoid"),
            .build_ret = try need(lib, *fn (?*Builder, ?*Value) *Value, "LLVMBuildRet"),
            .build_aggregate_ret = try need(lib, *fn (?*Builder, ?[*]?*Value, u32) *Value, "LLVMBuildAggregateRet"),
            .build_br = try need(lib, *fn (?*Builder, ?*BasicBlock) *Value, "LLVMBuildBr"),
            .build_cond_br = try need(
                lib, *fn (?*Builder, ?*Value, ?*BasicBlock, ?*BasicBlock) *Value, "LLVMBuildCondBr"
            ),
            .build_switch = try need(lib, *fn (?*Builder, ?*Value, ?*BasicBlock, u32) *Value, "LLVMBuildSwitch"),
            .build_indirect_br = try need(lib, *fn (?*Builder, ?*Value, u32) *Value, "LLVMBuildIndirectBr"),
            .build_call_br = try need(
                lib,
                *fn (
                    ?*Builder, ?*Type, ?*Value, ?*BasicBlock, ?[*]?*BasicBlock, u32, ?[*]?*Value, u32,
                    ?[*]?*OperandBundle, u32, ?[*:0]const u8
                ) *Value,
                "LLVMBuildCallBr"
            ),
            .build_invoke2 = try need(
                lib,
                *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?*BasicBlock, ?*BasicBlock, ?[*:0]const u8) *Value,
                "LLVMBuildInvoke2"
            ),
            .build_invoke_with_operand_bundles = try need(
                lib,
                *fn (
                    ?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?*BasicBlock, ?*BasicBlock, ?[*]?*OperandBundle, u32,
                    ?[*:0]const u8
                ) *Value,
                "LLVMBuildInvokeWithOperandBundles"
            ),
            .build_unreachable = try need(lib, *fn (?*Builder) *Value, "LLVMBuildUnreachable"),
            .build_resume = try need(lib, *fn (?*Builder, ?*Value) *Value, "LLVMBuildResume"),
            .build_landing_pad = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildLandingPad"
            ),
            .build_cleanup_ret = try need(lib, *fn (?*Builder, ?*Value, ?*BasicBlock) *Value, "LLVMBuildCleanupRet"),
            .build_catch_ret = try need(lib, *fn (?*Builder, ?*Value, ?*BasicBlock) *Value, "LLVMBuildCatchRet"),
            .build_catch_pad = try need(
                lib, *fn (?*Builder, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildCatchPad"
            ),
            .build_cleanup_pad = try need(
                lib, *fn (?*Builder, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildCleanupPad"
            ),
            .build_catch_switch = try need(
                lib, *fn (?*Builder, ?*Value, ?*BasicBlock, u32, ?[*:0]const u8) *Value, "LLVMBuildCatchSwitch"
            ),
            .add_case = try need(lib, *fn (?*Value, ?*Value, ?*BasicBlock) void, "LLVMAddCase"),
            .add_destination = try need(lib, *fn (?*Value, ?*BasicBlock) void, "LLVMAddDestination"),
            .get_num_clauses = try need(lib, *fn (?*Value) u32, "LLVMGetNumClauses"),
            .get_clause = try need(lib, *fn (?*Value, u32) *Value, "LLVMGetClause"),
            .add_clause = try need(lib, *fn (?*Value, ?*Value) void, "LLVMAddClause"),
            .is_cleanup = try need(lib, *fn (?*Value) i32, "LLVMIsCleanup"),
            .set_cleanup = try need(lib, *fn (?*Value, i32) void, "LLVMSetCleanup"),
            .add_handler = try need(lib, *fn (?*Value, ?*BasicBlock) void, "LLVMAddHandler"),
            .get_num_handlers = try need(lib, *fn (?*Value) u32, "LLVMGetNumHandlers"),
            .get_handlers = try need(lib, *fn (?*Value, ?*?*BasicBlock) void, "LLVMGetHandlers"),
            .get_arg_operand = try need(lib, *fn (?*Value, u32) *Value, "LLVMGetArgOperand"),
            .set_arg_operand = try need(lib, *fn (?*Value, u32, ?*Value) void, "LLVMSetArgOperand"),
            .get_parent_catch_switch = try need(lib, *fn (?*Value) ?*Value, "LLVMGetParentCatchSwitch"),
            .set_parent_catch_switch = try need(lib, *fn (?*Value, ?*Value) void, "LLVMSetParentCatchSwitch"),
            .build_add = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildAdd"),
            .build_nsw_add = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNSWAdd"),
            .build_nuw_add = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNUWAdd"),
            .build_f_add = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildFAdd"),
            .build_sub = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildSub"),
            .build_nsw_sub = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNSWSub"),
            .build_nuw_sub = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNUWSub"),
            .build_f_sub = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildFSub"),
            .build_mul = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildMul"),
            .build_nsw_mul = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNSWMul"),
            .build_nuw_mul = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNUWMul"),
            .build_f_mul = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildFMul"),
            .build_u_div = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildUDiv"),
            .build_exact_u_div = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildExactUDiv"
            ),
            .build_s_div = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildSDiv"),
            .build_exact_s_div = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildExactSDiv"
            ),
            .build_f_div = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildFDiv"),
            .build_u_rem = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildURem"),
            .build_s_rem = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildSRem"),
            .build_f_rem = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildFRem"),
            .build_shl = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildShl"),
            .build_l_shr = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildLShr"),
            .build_a_shr = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildAShr"),
            .build_and = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildAnd"),
            .build_or = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildOr"),
            .build_xor = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildXor"),
            .build_bin_op = try need(
                lib, *fn (?*Builder, Opcode, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildBinOp"
            ),
            .build_neg = try need(lib, *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNeg"),
            .build_nsw_neg = try need(lib, *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNSWNeg"),
            .build_f_neg = try need(lib, *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildFNeg"),
            .build_not = try need(lib, *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildNot"),
            .get_nuw = try need(lib, *fn (?*Value) i32, "LLVMGetNUW"),
            .set_nuw = try need(lib, *fn (?*Value, i32) void, "LLVMSetNUW"),
            .get_nsw = try need(lib, *fn (?*Value) i32, "LLVMGetNSW"),
            .set_nsw = try need(lib, *fn (?*Value, i32) void, "LLVMSetNSW"),
            .get_exact = try need(lib, *fn (?*Value) i32, "LLVMGetExact"),
            .set_exact = try need(lib, *fn (?*Value, i32) void, "LLVMSetExact"),
            .get_n_neg = try need(lib, *fn (?*Value) i32, "LLVMGetNNeg"),
            .set_n_neg = try need(lib, *fn (?*Value, i32) void, "LLVMSetNNeg"),
            .get_fast_math_flags = try need(lib, *fn (?*Value) u32, "LLVMGetFastMathFlags"),
            .set_fast_math_flags = try need(lib, *fn (?*Value, u32) void, "LLVMSetFastMathFlags"),
            .can_value_use_fast_math_flags = try need(lib, *fn (?*Value) i32, "LLVMCanValueUseFastMathFlags"),
            .get_is_disjoint = try need(lib, *fn (?*Value) i32, "LLVMGetIsDisjoint"),
            .set_is_disjoint = try need(lib, *fn (?*Value, i32) void, "LLVMSetIsDisjoint"),
            .build_malloc = try need(lib, *fn (?*Builder, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildMalloc"),
            .build_array_malloc = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildArrayMalloc"
            ),
            .build_mem_set = try need(lib, *fn (?*Builder, ?*Value, ?*Value, ?*Value, u32) *Value, "LLVMBuildMemSet"),
            .build_mem_cpy = try need(
                lib, *fn (?*Builder, ?*Value, u32, ?*Value, u32, ?*Value) *Value, "LLVMBuildMemCpy"
            ),
            .build_mem_move = try need(
                lib, *fn (?*Builder, ?*Value, u32, ?*Value, u32, ?*Value) *Value, "LLVMBuildMemMove"
            ),
            .build_alloca = try need(lib, *fn (?*Builder, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildAlloca"),
            .build_array_alloca = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildArrayAlloca"
            ),
            .build_free = try need(lib, *fn (?*Builder, ?*Value) *Value, "LLVMBuildFree"),
            .build_load2 = try need(lib, *fn (?*Builder, ?*Type, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildLoad2"),
            .build_store = try need(lib, *fn (?*Builder, ?*Value, ?*Value) *Value, "LLVMBuildStore"),
            .build_gep2 = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildGEP2"
            ),
            .build_in_bounds_gep2 = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildInBoundsGEP2"
            ),
            .build_gep_with_no_wrap_flags = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8, u32) *Value,
                "LLVMBuildGEPWithNoWrapFlags"
            ),
            .build_struct_gep2 = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildStructGEP2"
            ),
            .build_global_string = try need(
                lib, *fn (?*Builder, ?[*:0]const u8, ?[*:0]const u8) *Value, "LLVMBuildGlobalString"
            ),
            .build_global_string_ptr = try need(
                lib, *fn (?*Builder, ?[*:0]const u8, ?[*:0]const u8) *Value, "LLVMBuildGlobalStringPtr"
            ),
            .get_volatile = try need(lib, *fn (?*Value) i32, "LLVMGetVolatile"),
            .set_volatile = try need(lib, *fn (?*Value, i32) void, "LLVMSetVolatile"),
            .get_weak = try need(lib, *fn (?*Value) i32, "LLVMGetWeak"),
            .set_weak = try need(lib, *fn (?*Value, i32) void, "LLVMSetWeak"),
            .get_ordering = try need(lib, *fn (?*Value) AtomicOrdering, "LLVMGetOrdering"),
            .set_ordering = try need(lib, *fn (?*Value, AtomicOrdering) void, "LLVMSetOrdering"),
            .get_atomic_rmw_bin_op = try need(lib, *fn (?*Value) AtomicRmwBinOp, "LLVMGetAtomicRMWBinOp"),
            .set_atomic_rmw_bin_op = try need(lib, *fn (?*Value, AtomicRmwBinOp) void, "LLVMSetAtomicRMWBinOp"),
            .build_trunc = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildTrunc"),
            .build_z_ext = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildZExt"),
            .build_s_ext = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildSExt"),
            .build_fp_to_ui = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildFPToUI"),
            .build_fp_to_si = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildFPToSI"),
            .build_ui_to_fp = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildUIToFP"),
            .build_si_to_fp = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildSIToFP"),
            .build_fp_trunc = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildFPTrunc"
            ),
            .build_fp_ext = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildFPExt"),
            .build_ptr_to_int = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildPtrToInt"
            ),
            .build_int_to_ptr = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildIntToPtr"
            ),
            .build_bit_cast = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildBitCast"
            ),
            .build_addr_space_cast = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildAddrSpaceCast"
            ),
            .build_z_ext_or_bit_cast = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildZExtOrBitCast"
            ),
            .build_s_ext_or_bit_cast = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildSExtOrBitCast"
            ),
            .build_trunc_or_bit_cast = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildTruncOrBitCast"
            ),
            .build_cast = try need(
                lib, *fn (?*Builder, Opcode, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildCast"
            ),
            .build_pointer_cast = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildPointerCast"
            ),
            .build_int_cast2 = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, i32, ?[*:0]const u8) *Value, "LLVMBuildIntCast2"
            ),
            .build_fp_cast = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildFPCast"),
            .build_int_cast = try need(
                lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildIntCast"
            ),
            .get_cast_opcode = try need(lib, *fn (?*Value, i32, ?*Type, i32) Opcode, "LLVMGetCastOpcode"),
            .build_i_cmp = try need(
                lib, *fn (?*Builder, IntPredicate, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildICmp"
            ),
            .build_f_cmp = try need(
                lib, *fn (?*Builder, RealPredicate, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildFCmp"
            ),
            .build_phi = try need(lib, *fn (?*Builder, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildPhi"),
            .build_call2 = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildCall2"
            ),
            .build_call_with_operand_bundles = try need(
                lib,
                *fn (?*Builder, ?*Type, ?*Value, ?[*]?*Value, u32, ?[*]?*OperandBundle, u32, ?[*:0]const u8) *Value,
                "LLVMBuildCallWithOperandBundles"
            ),
            .build_select = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildSelect"
            ),
            .build_va_arg = try need(lib, *fn (?*Builder, ?*Value, ?*Type, ?[*:0]const u8) *Value, "LLVMBuildVAArg"),
            .build_extract_element = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildExtractElement"
            ),
            .build_insert_element = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildInsertElement"
            ),
            .build_shuffle_vector = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildShuffleVector"
            ),
            .build_extract_value = try need(
                lib, *fn (?*Builder, ?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildExtractValue"
            ),
            .build_insert_value = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, u32, ?[*:0]const u8) *Value, "LLVMBuildInsertValue"
            ),
            .build_freeze = try need(lib, *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildFreeze"),
            .build_is_null = try need(lib, *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildIsNull"),
            .build_is_not_null = try need(lib, *fn (?*Builder, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildIsNotNull"),
            .build_ptr_diff2 = try need(
                lib, *fn (?*Builder, ?*Type, ?*Value, ?*Value, ?[*:0]const u8) *Value, "LLVMBuildPtrDiff2"
            ),
            .build_fence = try need(lib, *fn (?*Builder, AtomicOrdering, i32, ?[*:0]const u8) *Value, "LLVMBuildFence"),
            .build_fence_sync_scope = try need(
                lib, *fn (?*Builder, AtomicOrdering, u32, ?[*:0]const u8) *Value, "LLVMBuildFenceSyncScope"
            ),
            .build_atomic_rmw = try need(
                lib, *fn (?*Builder, AtomicRmwBinOp, ?*Value, ?*Value, AtomicOrdering, i32) *Value, "LLVMBuildAtomicRMW"
            ),
            .build_atomic_rmw_sync_scope = try need(
                lib, *fn (?*Builder, AtomicRmwBinOp, ?*Value, ?*Value, AtomicOrdering, u32) *Value,
                "LLVMBuildAtomicRMWSyncScope"
            ),
            .build_atomic_cmp_xchg = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, ?*Value, AtomicOrdering, AtomicOrdering, i32) *Value,
                "LLVMBuildAtomicCmpXchg"
            ),
            .build_atomic_cmp_xchg_sync_scope = try need(
                lib, *fn (?*Builder, ?*Value, ?*Value, ?*Value, AtomicOrdering, AtomicOrdering, u32) *Value,
                "LLVMBuildAtomicCmpXchgSyncScope"
            ),
            .get_num_mask_elements = try need(lib, *fn (?*Value) u32, "LLVMGetNumMaskElements"),
            .get_undef_mask_elem = try need(lib, *fn () i32, "LLVMGetUndefMaskElem"),
            .get_mask_value = try need(lib, *fn (?*Value, u32) i32, "LLVMGetMaskValue"),
            .is_atomic_single_thread = try need(lib, *fn (?*Value) i32, "LLVMIsAtomicSingleThread"),
            .set_atomic_single_thread = try need(lib, *fn (?*Value, i32) void, "LLVMSetAtomicSingleThread"),
            .is_atomic = try need(lib, *fn (?*Value) i32, "LLVMIsAtomic"),
            .get_atomic_sync_scope_id = try need(lib, *fn (?*Value) u32, "LLVMGetAtomicSyncScopeID"),
            .set_atomic_sync_scope_id = try need(lib, *fn (?*Value, u32) void, "LLVMSetAtomicSyncScopeID"),
            .get_cmp_xchg_success_ordering = try need(
                lib, *fn (?*Value) AtomicOrdering, "LLVMGetCmpXchgSuccessOrdering"
            ),
            .set_cmp_xchg_success_ordering = try need(
                lib, *fn (?*Value, AtomicOrdering) void, "LLVMSetCmpXchgSuccessOrdering"
            ),
            .get_cmp_xchg_failure_ordering = try need(
                lib, *fn (?*Value) AtomicOrdering, "LLVMGetCmpXchgFailureOrdering"
            ),
            .set_cmp_xchg_failure_ordering = try need(
                lib, *fn (?*Value, AtomicOrdering) void, "LLVMSetCmpXchgFailureOrdering"
            ),
            .create_module_provider_for_existing_module = try need(
                lib, *fn (?*Module) *ModuleProvider, "LLVMCreateModuleProviderForExistingModule"
            ),
            .dispose_module_provider = try need(lib, *fn (?*ModuleProvider) void, "LLVMDisposeModuleProvider"),
            .create_memory_buffer_with_contents_of_file = try need(
                lib, *fn (?[*:0]const u8, ?*?*MemoryBuffer, ?*?[*:0]u8) i32, "LLVMCreateMemoryBufferWithContentsOfFile"
            ),
            .create_memory_buffer_with_stdin = try need(
                lib, *fn (?*?*MemoryBuffer, ?*?[*:0]u8) i32, "LLVMCreateMemoryBufferWithSTDIN"
            ),
            .create_memory_buffer_with_memory_range = try need(
                lib, *fn (?[*]const u8, usize, ?[*:0]const u8, i32) *MemoryBuffer,
                "LLVMCreateMemoryBufferWithMemoryRange"
            ),
            .create_memory_buffer_with_memory_range_copy = try need(
                lib, *fn (?[*]const u8, usize, ?[*:0]const u8) *MemoryBuffer,
                "LLVMCreateMemoryBufferWithMemoryRangeCopy"
            ),
            .get_buffer_start = try need(lib, *fn (?*MemoryBuffer) ?[*:0]const u8, "LLVMGetBufferStart"),
            .get_buffer_size = try need(lib, *fn (?*MemoryBuffer) usize, "LLVMGetBufferSize"),
            .dispose_memory_buffer = try need(lib, *fn (?*MemoryBuffer) void, "LLVMDisposeMemoryBuffer"),
            .create_pass_manager = try need(lib, *fn () *PassManager, "LLVMCreatePassManager"),
            .create_function_pass_manager_for_module = try need(
                lib, *fn (?*Module) *PassManager, "LLVMCreateFunctionPassManagerForModule"
            ),
            .create_function_pass_manager = try need(
                lib, *fn (?*ModuleProvider) *PassManager, "LLVMCreateFunctionPassManager"
            ),
            .run_pass_manager = try need(lib, *fn (?*PassManager, ?*Module) i32, "LLVMRunPassManager"),
            .initialize_function_pass_manager = try need(
                lib, *fn (?*PassManager) i32, "LLVMInitializeFunctionPassManager"
            ),
            .run_function_pass_manager = try need(lib, *fn (?*PassManager, ?*Value) i32, "LLVMRunFunctionPassManager"),
            .finalize_function_pass_manager = try need(lib, *fn (?*PassManager) i32, "LLVMFinalizeFunctionPassManager"),
            .dispose_pass_manager = try need(lib, *fn (?*PassManager) void, "LLVMDisposePassManager"),
            .start_multithreaded = try need(lib, *fn () i32, "LLVMStartMultithreaded"),
            .stop_multithreaded = try need(lib, *fn () void, "LLVMStopMultithreaded"),
            .is_multithreaded = try need(lib, *fn () i32, "LLVMIsMultithreaded"),
            .get_or_insert_comdat = try need(lib, *fn (?*Module, ?[*:0]const u8) *Comdat, "LLVMGetOrInsertComdat"),
            .get_comdat = try need(lib, *fn (?*Value) ?*Comdat, "LLVMGetComdat"),
            .set_comdat = try need(lib, *fn (?*Value, ?*Comdat) void, "LLVMSetComdat"),
            .get_comdat_selection_kind = try need(
                lib, *fn (?*Comdat) ComdatSelectionKind, "LLVMGetComdatSelectionKind"
            ),
            .set_comdat_selection_kind = try need(
                lib, *fn (?*Comdat, ComdatSelectionKind) void, "LLVMSetComdatSelectionKind"
            ),
            .debug_metadata_version = try need(lib, *fn () u32, "LLVMDebugMetadataVersion"),
            .get_module_debug_metadata_version = try need(lib, *fn (?*Module) u32, "LLVMGetModuleDebugMetadataVersion"),
            .strip_module_debug_info = try need(lib, *fn (?*Module) i32, "LLVMStripModuleDebugInfo"),
            .create_di_builder_disallow_unresolved = try need(
                lib, *fn (?*Module) *DiBuilder, "LLVMCreateDIBuilderDisallowUnresolved"
            ),
            .create_di_builder = try need(lib, *fn (?*Module) *DiBuilder, "LLVMCreateDIBuilder"),
            .dispose_di_builder = try need(lib, *fn (?*DiBuilder) void, "LLVMDisposeDIBuilder"),
            .di_builder_finalize = try need(lib, *fn (?*DiBuilder) void, "LLVMDIBuilderFinalize"),
            .di_builder_finalize_subprogram = try need(
                lib, *fn (?*DiBuilder, ?*Metadata) void, "LLVMDIBuilderFinalizeSubprogram"
            ),
            .di_builder_create_compile_unit = try need(
                lib,
                *fn (
                    ?*DiBuilder, DwarfSourceLanguage, ?*Metadata, ?[*]const u8, usize, i32, ?[*]const u8, usize, u32,
                    ?[*]const u8, usize, DwarfEmissionKind, u32, i32, i32, ?[*]const u8, usize, ?[*]const u8, usize
                ) *Metadata,
                "LLVMDIBuilderCreateCompileUnit"
            ),
            .di_builder_create_file = try need(
                lib, *fn (?*DiBuilder, ?[*]const u8, usize, ?[*]const u8, usize) *Metadata, "LLVMDIBuilderCreateFile"
            ),
            .di_builder_create_file_with_checksum = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?[*]const u8, usize, ?[*]const u8, usize, ChecksumKind, ?[*]const u8, usize,
                    ?[*]const u8, usize
                ) *Metadata,
                "LLVMDIBuilderCreateFileWithChecksum"
            ),
            .di_builder_create_module = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?[*]const u8, usize, ?[*]const u8, usize,
                    ?[*]const u8, usize
                ) *Metadata,
                "LLVMDIBuilderCreateModule"
            ),
            .di_builder_create_name_space = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?[*]const u8, usize, i32) *Metadata, "LLVMDIBuilderCreateNameSpace"
            ),
            .di_builder_create_function = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32,
                    i32, u32, i32, i32
                ) *Metadata,
                "LLVMDIBuilderCreateFunction"
            ),
            .di_builder_create_lexical_block = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, u32, u32) *Metadata, "LLVMDIBuilderCreateLexicalBlock"
            ),
            .di_builder_create_lexical_block_file = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, u32) *Metadata, "LLVMDIBuilderCreateLexicalBlockFile"
            ),
            .di_builder_create_imported_module_from_namespace = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, ?*Metadata, u32) *Metadata,
                "LLVMDIBuilderCreateImportedModuleFromNamespace"
            ),
            .di_builder_create_imported_module_from_alias = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, ?*Metadata, u32, ?[*]?*Metadata, u32) *Metadata,
                "LLVMDIBuilderCreateImportedModuleFromAlias"
            ),
            .di_builder_create_imported_module_from_module = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, ?*Metadata, u32, ?[*]?*Metadata, u32) *Metadata,
                "LLVMDIBuilderCreateImportedModuleFromModule"
            ),
            .di_builder_create_imported_declaration = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?*Metadata, ?*Metadata, u32, ?[*]const u8, usize, ?[*]?*Metadata, u32
                ) *Metadata,
                "LLVMDIBuilderCreateImportedDeclaration"
            ),
            .di_builder_create_debug_location = try need(
                lib, *fn (?*Context, u32, u32, ?*Metadata, ?*Metadata) *Metadata, "LLVMDIBuilderCreateDebugLocation"
            ),
            .di_location_get_line = try need(lib, *fn (?*Metadata) u32, "LLVMDILocationGetLine"),
            .di_location_get_column = try need(lib, *fn (?*Metadata) u32, "LLVMDILocationGetColumn"),
            .di_location_get_scope = try need(lib, *fn (?*Metadata) *Metadata, "LLVMDILocationGetScope"),
            .di_location_get_inlined_at = try need(lib, *fn (?*Metadata) *Metadata, "LLVMDILocationGetInlinedAt"),
            .di_scope_get_file = try need(lib, *fn (?*Metadata) *Metadata, "LLVMDIScopeGetFile"),
            .di_file_get_directory = try need(lib, *fn (?*Metadata, ?*u32) ?[*:0]const u8, "LLVMDIFileGetDirectory"),
            .di_file_get_filename = try need(lib, *fn (?*Metadata, ?*u32) ?[*:0]const u8, "LLVMDIFileGetFilename"),
            .di_file_get_source = try need(lib, *fn (?*Metadata, ?*u32) ?[*:0]const u8, "LLVMDIFileGetSource"),
            .di_builder_get_or_create_type_array = try need(
                lib, *fn (?*DiBuilder, ?[*]?*Metadata, usize) *Metadata, "LLVMDIBuilderGetOrCreateTypeArray"
            ),
            .di_builder_create_subroutine_type = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?[*]?*Metadata, u32, i32) *Metadata,
                "LLVMDIBuilderCreateSubroutineType"
            ),
            .di_builder_create_macro = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, u32, DwarfMacinfoRecordType, ?[*]const u8, usize, ?[*]const u8, usize
                ) *Metadata,
                "LLVMDIBuilderCreateMacro"
            ),
            .di_builder_create_temp_macro_file = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, u32, ?*Metadata) *Metadata, "LLVMDIBuilderCreateTempMacroFile"
            ),
            .di_builder_create_enumerator = try need(
                lib, *fn (?*DiBuilder, ?[*]const u8, usize, i64, i32) *Metadata, "LLVMDIBuilderCreateEnumerator"
            ),
            .di_builder_create_enumerator_of_arbitrary_precision = try need(
                lib, *fn (?*DiBuilder, ?[*]const u8, usize, u64, ?[*]const u64, i32) *Metadata,
                "LLVMDIBuilderCreateEnumeratorOfArbitraryPrecision"
            ),
            .di_builder_create_enumeration_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, ?[*]?*Metadata, u32,
                    ?*Metadata
                ) *Metadata,
                "LLVMDIBuilderCreateEnumerationType"
            ),
            .di_builder_create_union_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, i32, ?[*]?*Metadata, u32,
                    u32, ?[*]const u8, usize
                ) *Metadata,
                "LLVMDIBuilderCreateUnionType"
            ),
            .di_builder_create_array_type = try need(
                lib, *fn (?*DiBuilder, u64, u32, ?*Metadata, ?[*]?*Metadata, u32) *Metadata,
                "LLVMDIBuilderCreateArrayType"
            ),
            .di_builder_create_set_type = try need(
                lib,
                *fn (?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, ?*Metadata) *Metadata,
                "LLVMDIBuilderCreateSetType"
            ),
            .di_builder_create_subrange_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, u32, ?*Metadata, u64, u32, i32, ?*Metadata,
                    ?*Metadata, ?*Metadata, ?*Metadata, ?*Metadata
                ) *Metadata,
                "LLVMDIBuilderCreateSubrangeType"
            ),
            .di_builder_create_dynamic_array_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, u32, ?*Metadata, u64, u32, ?*Metadata, ?[*]?*Metadata,
                    u32, ?*Metadata, ?*Metadata, ?*Metadata, ?*Metadata, ?*Metadata
                ) *Metadata,
                "LLVMDIBuilderCreateDynamicArrayType"
            ),
            .replace_arrays = try need(
                lib, *fn (?*DiBuilder, ?[*]?*Metadata, ?[*]?*Metadata, u32) void, "LLVMReplaceArrays"
            ),
            .di_builder_create_vector_type = try need(
                lib, *fn (?*DiBuilder, u64, u32, ?*Metadata, ?[*]?*Metadata, u32) *Metadata,
                "LLVMDIBuilderCreateVectorType"
            ),
            .di_builder_create_unspecified_type = try need(
                lib, *fn (?*DiBuilder, ?[*]const u8, usize) *Metadata, "LLVMDIBuilderCreateUnspecifiedType"
            ),
            .di_builder_create_basic_type = try need(
                lib, *fn (?*DiBuilder, ?[*]const u8, usize, u64, u32, i32) *Metadata, "LLVMDIBuilderCreateBasicType"
            ),
            .di_builder_create_pointer_type = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, u64, u32, u32, ?[*]const u8, usize) *Metadata,
                "LLVMDIBuilderCreatePointerType"
            ),
            .di_builder_create_struct_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, i32, ?*Metadata,
                    ?[*]?*Metadata, u32, u32, ?*Metadata, ?[*]const u8, usize
                ) *Metadata,
                "LLVMDIBuilderCreateStructType"
            ),
            .di_builder_create_member_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, u64, i32, ?*Metadata
                ) *Metadata,
                "LLVMDIBuilderCreateMemberType"
            ),
            .di_builder_create_static_member_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32, ?*Value, u32
                ) *Metadata,
                "LLVMDIBuilderCreateStaticMemberType"
            ),
            .di_builder_create_member_pointer_type = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, u64, u32, i32) *Metadata,
                "LLVMDIBuilderCreateMemberPointerType"
            ),
            .di_builder_create_obj_ci_var = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, u64, i32, ?*Metadata, ?*Metadata
                ) *Metadata,
                "LLVMDIBuilderCreateObjCIVar"
            ),
            .di_builder_create_obj_c_property = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?[*]const u8, usize, ?*Metadata, u32, ?[*]const u8, usize, ?[*]const u8, usize, u32,
                    ?*Metadata
                ) *Metadata,
                "LLVMDIBuilderCreateObjCProperty"
            ),
            .di_builder_create_object_pointer_type = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, i32) *Metadata, "LLVMDIBuilderCreateObjectPointerType"
            ),
            .di_builder_create_qualified_type = try need(
                lib, *fn (?*DiBuilder, u32, ?*Metadata) *Metadata, "LLVMDIBuilderCreateQualifiedType"
            ),
            .di_builder_create_reference_type = try need(
                lib, *fn (?*DiBuilder, u32, ?*Metadata) *Metadata, "LLVMDIBuilderCreateReferenceType"
            ),
            .di_builder_create_null_ptr_type = try need(
                lib, *fn (?*DiBuilder) *Metadata, "LLVMDIBuilderCreateNullPtrType"
            ),
            .di_builder_create_typedef = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, u32) *Metadata,
                "LLVMDIBuilderCreateTypedef"
            ),
            .di_builder_create_inheritance = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, u64, u32, i32) *Metadata,
                "LLVMDIBuilderCreateInheritance"
            ),
            .di_builder_create_forward_decl = try need(
                lib,
                *fn (
                    ?*DiBuilder, u32, ?[*]const u8, usize, ?*Metadata, ?*Metadata, u32, u32, u64, u32, ?[*]const u8,
                    usize
                ) *Metadata,
                "LLVMDIBuilderCreateForwardDecl"
            ),
            .di_builder_create_replaceable_composite_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, u32, ?[*]const u8, usize, ?*Metadata, ?*Metadata, u32, u32, u64, u32, i32,
                    ?[*]const u8, usize
                ) *Metadata,
                "LLVMDIBuilderCreateReplaceableCompositeType"
            ),
            .di_builder_create_bit_field_member_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u64, u64, i32, ?*Metadata
                ) *Metadata,
                "LLVMDIBuilderCreateBitFieldMemberType"
            ),
            .di_builder_create_class_type = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, u64, u32, u64, i32, ?*Metadata,
                    ?[*]?*Metadata, u32, ?*Metadata, ?*Metadata, ?[*]const u8, usize
                ) *Metadata,
                "LLVMDIBuilderCreateClassType"
            ),
            .di_builder_create_artificial_type = try need(
                lib, *fn (?*DiBuilder, ?*Metadata) *Metadata, "LLVMDIBuilderCreateArtificialType"
            ),
            .di_type_get_name = try need(lib, *fn (?*Metadata, ?*usize) ?[*:0]const u8, "LLVMDITypeGetName"),
            .di_type_get_size_in_bits = try need(lib, *fn (?*Metadata) u64, "LLVMDITypeGetSizeInBits"),
            .di_type_get_offset_in_bits = try need(lib, *fn (?*Metadata) u64, "LLVMDITypeGetOffsetInBits"),
            .di_type_get_align_in_bits = try need(lib, *fn (?*Metadata) u32, "LLVMDITypeGetAlignInBits"),
            .di_type_get_line = try need(lib, *fn (?*Metadata) u32, "LLVMDITypeGetLine"),
            .di_type_get_flags = try need(lib, *fn (?*Metadata) i32, "LLVMDITypeGetFlags"),
            .di_builder_get_or_create_subrange = try need(
                lib, *fn (?*DiBuilder, i64, i64) *Metadata, "LLVMDIBuilderGetOrCreateSubrange"
            ),
            .di_builder_get_or_create_array = try need(
                lib, *fn (?*DiBuilder, ?[*]?*Metadata, usize) *Metadata, "LLVMDIBuilderGetOrCreateArray"
            ),
            .di_builder_create_expression = try need(
                lib, *fn (?*DiBuilder, ?[*]u64, usize) *Metadata, "LLVMDIBuilderCreateExpression"
            ),
            .di_builder_create_constant_value_expression = try need(
                lib, *fn (?*DiBuilder, u64) *Metadata, "LLVMDIBuilderCreateConstantValueExpression"
            ),
            .di_builder_create_global_variable_expression = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32,
                    ?*Metadata, ?*Metadata, u32
                ) *Metadata,
                "LLVMDIBuilderCreateGlobalVariableExpression"
            ),
            .get_di_node_tag = try need(lib, *fn (?*Metadata) u16, "LLVMGetDINodeTag"),
            .di_global_variable_expression_get_variable = try need(
                lib, *fn (?*Metadata) *Metadata, "LLVMDIGlobalVariableExpressionGetVariable"
            ),
            .di_global_variable_expression_get_expression = try need(
                lib, *fn (?*Metadata) *Metadata, "LLVMDIGlobalVariableExpressionGetExpression"
            ),
            .di_variable_get_file = try need(lib, *fn (?*Metadata) *Metadata, "LLVMDIVariableGetFile"),
            .di_variable_get_scope = try need(lib, *fn (?*Metadata) *Metadata, "LLVMDIVariableGetScope"),
            .di_variable_get_line = try need(lib, *fn (?*Metadata) u32, "LLVMDIVariableGetLine"),
            .temporary_md_node = try need(lib, *fn (?*Context, ?[*]?*Metadata, usize) *Metadata, "LLVMTemporaryMDNode"),
            .dispose_temporary_md_node = try need(lib, *fn (?*Metadata) void, "LLVMDisposeTemporaryMDNode"),
            .metadata_replace_all_uses_with = try need(
                lib, *fn (?*Metadata, ?*Metadata) void, "LLVMMetadataReplaceAllUsesWith"
            ),
            .di_builder_create_temp_global_variable_fwd_decl = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32,
                    ?*Metadata, u32
                ) *Metadata,
                "LLVMDIBuilderCreateTempGlobalVariableFwdDecl"
            ),
            .di_builder_insert_declare_record_before = try need(
                lib, *fn (?*DiBuilder, ?*Value, ?*Metadata, ?*Metadata, ?*Metadata, ?*Value) *DbgRecord,
                "LLVMDIBuilderInsertDeclareRecordBefore"
            ),
            .di_builder_insert_declare_record_at_end = try need(
                lib, *fn (?*DiBuilder, ?*Value, ?*Metadata, ?*Metadata, ?*Metadata, ?*BasicBlock) *DbgRecord,
                "LLVMDIBuilderInsertDeclareRecordAtEnd"
            ),
            .di_builder_insert_dbg_value_record_before = try need(
                lib, *fn (?*DiBuilder, ?*Value, ?*Metadata, ?*Metadata, ?*Metadata, ?*Value) *DbgRecord,
                "LLVMDIBuilderInsertDbgValueRecordBefore"
            ),
            .di_builder_insert_dbg_value_record_at_end = try need(
                lib, *fn (?*DiBuilder, ?*Value, ?*Metadata, ?*Metadata, ?*Metadata, ?*BasicBlock) *DbgRecord,
                "LLVMDIBuilderInsertDbgValueRecordAtEnd"
            ),
            .di_builder_create_auto_variable = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, ?*Metadata, i32, i32, u32
                ) *Metadata,
                "LLVMDIBuilderCreateAutoVariable"
            ),
            .di_builder_create_parameter_variable = try need(
                lib,
                *fn (
                    ?*DiBuilder, ?*Metadata, ?[*]const u8, usize, u32, ?*Metadata, u32, ?*Metadata, i32, i32
                ) *Metadata,
                "LLVMDIBuilderCreateParameterVariable"
            ),
            .get_subprogram = try need(lib, *fn (?*Value) ?*Metadata, "LLVMGetSubprogram"),
            .set_subprogram = try need(lib, *fn (?*Value, ?*Metadata) void, "LLVMSetSubprogram"),
            .di_subprogram_get_line = try need(lib, *fn (?*Metadata) u32, "LLVMDISubprogramGetLine"),
            .di_subprogram_replace_type = try need(
                lib, *fn (?*Metadata, ?*Metadata) void, "LLVMDISubprogramReplaceType"
            ),
            .instruction_get_debug_loc = try need(lib, *fn (?*Value) *Metadata, "LLVMInstructionGetDebugLoc"),
            .instruction_set_debug_loc = try need(lib, *fn (?*Value, ?*Metadata) void, "LLVMInstructionSetDebugLoc"),
            .di_builder_create_label = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?[*]const u8, usize, ?*Metadata, u32, i32) *Metadata,
                "LLVMDIBuilderCreateLabel"
            ),
            .di_builder_insert_label_before = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, ?*Value) *DbgRecord, "LLVMDIBuilderInsertLabelBefore"
            ),
            .di_builder_insert_label_at_end = try need(
                lib, *fn (?*DiBuilder, ?*Metadata, ?*Metadata, ?*BasicBlock) *DbgRecord, "LLVMDIBuilderInsertLabelAtEnd"
            ),
            .get_metadata_kind = try need(lib, *fn (?*Metadata) u32, "LLVMGetMetadataKind"),
            .get_module_data_layout = try need(lib, *fn (?*Module) *TargetData, "LLVMGetModuleDataLayout"),
            .set_module_data_layout = try need(lib, *fn (?*Module, ?*TargetData) void, "LLVMSetModuleDataLayout"),
            .create_target_data = try need(lib, *fn (?[*:0]const u8) *TargetData, "LLVMCreateTargetData"),
            .dispose_target_data = try need(lib, *fn (?*TargetData) void, "LLVMDisposeTargetData"),
            .add_target_library_info = try need(
                lib, *fn (?*TargetLibraryInfo, ?*PassManager) void, "LLVMAddTargetLibraryInfo"
            ),
            .copy_string_rep_of_target_data = try need(
                lib, *fn (?*TargetData) ?[*:0]u8, "LLVMCopyStringRepOfTargetData"
            ),
            .pointer_size = try need(lib, *fn (?*TargetData) u32, "LLVMPointerSize"),
            .pointer_size_for_as = try need(lib, *fn (?*TargetData, u32) u32, "LLVMPointerSizeForAS"),
            .int_ptr_type_in_context = try need(lib, *fn (?*Context, ?*TargetData) *Type, "LLVMIntPtrTypeInContext"),
            .int_ptr_type_for_as_in_context = try need(
                lib, *fn (?*Context, ?*TargetData, u32) *Type, "LLVMIntPtrTypeForASInContext"
            ),
            .size_of_type_in_bits = try need(lib, *fn (?*TargetData, ?*Type) u64, "LLVMSizeOfTypeInBits"),
            .store_size_of_type = try need(lib, *fn (?*TargetData, ?*Type) u64, "LLVMStoreSizeOfType"),
            .abi_size_of_type = try need(lib, *fn (?*TargetData, ?*Type) u64, "LLVMABISizeOfType"),
            .abi_alignment_of_type = try need(lib, *fn (?*TargetData, ?*Type) u32, "LLVMABIAlignmentOfType"),
            .call_frame_alignment_of_type = try need(
                lib, *fn (?*TargetData, ?*Type) u32, "LLVMCallFrameAlignmentOfType"
            ),
            .preferred_alignment_of_type = try need(
                lib, *fn (?*TargetData, ?*Type) u32, "LLVMPreferredAlignmentOfType"
            ),
            .preferred_alignment_of_global = try need(
                lib, *fn (?*TargetData, ?*Value) u32, "LLVMPreferredAlignmentOfGlobal"
            ),
            .element_at_offset = try need(lib, *fn (?*TargetData, ?*Type, u64) u32, "LLVMElementAtOffset"),
            .offset_of_element = try need(lib, *fn (?*TargetData, ?*Type, u32) u64, "LLVMOffsetOfElement"),
            .get_first_target = try need(lib, *fn () ?*Target, "LLVMGetFirstTarget"),
            .get_next_target = try need(lib, *fn (?*Target) ?*Target, "LLVMGetNextTarget"),
            .get_target_from_name = try need(lib, *fn (?[*:0]const u8) ?*Target, "LLVMGetTargetFromName"),
            .get_target_from_triple = try need(
                lib, *fn (?[*:0]const u8, ?*?*Target, ?*?[*:0]u8) i32, "LLVMGetTargetFromTriple"
            ),
            .get_target_name = try need(lib, *fn (?*Target) ?[*:0]const u8, "LLVMGetTargetName"),
            .get_target_description = try need(lib, *fn (?*Target) ?[*:0]const u8, "LLVMGetTargetDescription"),
            .target_has_jit = try need(lib, *fn (?*Target) i32, "LLVMTargetHasJIT"),
            .target_has_target_machine = try need(lib, *fn (?*Target) i32, "LLVMTargetHasTargetMachine"),
            .target_has_asm_backend = try need(lib, *fn (?*Target) i32, "LLVMTargetHasAsmBackend"),
            .create_target_machine_options = try need(
                lib, *fn () *TargetMachineOptions, "LLVMCreateTargetMachineOptions"
            ),
            .dispose_target_machine_options = try need(
                lib, *fn (?*TargetMachineOptions) void, "LLVMDisposeTargetMachineOptions"
            ),
            .target_machine_options_set_cpu = try need(
                lib, *fn (?*TargetMachineOptions, ?[*:0]const u8) void, "LLVMTargetMachineOptionsSetCPU"
            ),
            .target_machine_options_set_features = try need(
                lib, *fn (?*TargetMachineOptions, ?[*:0]const u8) void, "LLVMTargetMachineOptionsSetFeatures"
            ),
            .target_machine_options_set_abi = try need(
                lib, *fn (?*TargetMachineOptions, ?[*:0]const u8) void, "LLVMTargetMachineOptionsSetABI"
            ),
            .target_machine_options_set_code_gen_opt_level = try need(
                lib, *fn (?*TargetMachineOptions, CodeGenOptLevel) void, "LLVMTargetMachineOptionsSetCodeGenOptLevel"
            ),
            .target_machine_options_set_reloc_mode = try need(
                lib, *fn (?*TargetMachineOptions, RelocMode) void, "LLVMTargetMachineOptionsSetRelocMode"
            ),
            .target_machine_options_set_code_model = try need(
                lib, *fn (?*TargetMachineOptions, CodeModel) void, "LLVMTargetMachineOptionsSetCodeModel"
            ),
            .create_target_machine_with_options = try need(
                lib, *fn (?*Target, ?[*:0]const u8, ?*TargetMachineOptions) *TargetMachine,
                "LLVMCreateTargetMachineWithOptions"
            ),
            .create_target_machine = try need(
                lib,
                *fn (
                    ?*Target, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, CodeGenOptLevel, RelocMode, CodeModel
                ) *TargetMachine,
                "LLVMCreateTargetMachine"
            ),
            .dispose_target_machine = try need(lib, *fn (?*TargetMachine) void, "LLVMDisposeTargetMachine"),
            .get_target_machine_target = try need(lib, *fn (?*TargetMachine) *Target, "LLVMGetTargetMachineTarget"),
            .get_target_machine_triple = try need(lib, *fn (?*TargetMachine) ?[*:0]u8, "LLVMGetTargetMachineTriple"),
            .get_target_machine_cpu = try need(lib, *fn (?*TargetMachine) ?[*:0]u8, "LLVMGetTargetMachineCPU"),
            .get_target_machine_feature_string = try need(
                lib, *fn (?*TargetMachine) ?[*:0]u8, "LLVMGetTargetMachineFeatureString"
            ),
            .create_target_data_layout = try need(lib, *fn (?*TargetMachine) *TargetData, "LLVMCreateTargetDataLayout"),
            .set_target_machine_asm_verbosity = try need(
                lib, *fn (?*TargetMachine, i32) void, "LLVMSetTargetMachineAsmVerbosity"
            ),
            .set_target_machine_fast_i_sel = try need(
                lib, *fn (?*TargetMachine, i32) void, "LLVMSetTargetMachineFastISel"
            ),
            .set_target_machine_global_i_sel = try need(
                lib, *fn (?*TargetMachine, i32) void, "LLVMSetTargetMachineGlobalISel"
            ),
            .set_target_machine_global_i_sel_abort = try need(
                lib, *fn (?*TargetMachine, GlobalISelAbortMode) void, "LLVMSetTargetMachineGlobalISelAbort"
            ),
            .set_target_machine_machine_outliner = try need(
                lib, *fn (?*TargetMachine, i32) void, "LLVMSetTargetMachineMachineOutliner"
            ),
            .target_machine_emit_to_file = try need(
                lib, *fn (?*TargetMachine, ?*Module, ?[*:0]const u8, CodeGenFileType, ?*?[*:0]u8) i32,
                "LLVMTargetMachineEmitToFile"
            ),
            .target_machine_emit_to_memory_buffer = try need(
                lib, *fn (?*TargetMachine, ?*Module, CodeGenFileType, ?*?[*:0]u8, ?*?*MemoryBuffer) i32,
                "LLVMTargetMachineEmitToMemoryBuffer"
            ),
            .get_default_target_triple = try need(lib, *fn () ?[*:0]u8, "LLVMGetDefaultTargetTriple"),
            .normalize_target_triple = try need(lib, *fn (?[*:0]const u8) ?[*:0]u8, "LLVMNormalizeTargetTriple"),
            .get_host_cpu_name = try need(lib, *fn () ?[*:0]u8, "LLVMGetHostCPUName"),
            .get_host_cpu_features = try need(lib, *fn () ?[*:0]u8, "LLVMGetHostCPUFeatures"),
            .add_analysis_passes = try need(lib, *fn (?*TargetMachine, ?*PassManager) void, "LLVMAddAnalysisPasses"),
            .verify_module = try need(lib, *fn (?*Module, VerifierFailureAction, ?*?[*:0]u8) i32, "LLVMVerifyModule"),
            .verify_function = try need(lib, *fn (?*Value, VerifierFailureAction) i32, "LLVMVerifyFunction"),
            .view_function_cfg = try need(lib, *fn (?*Value) void, "LLVMViewFunctionCFG"),
            .view_function_cfg_only = try need(lib, *fn (?*Value) void, "LLVMViewFunctionCFGOnly"),
            .write_bitcode_to_file = try need(lib, *fn (?*Module, ?[*:0]const u8) i32, "LLVMWriteBitcodeToFile"),
            .write_bitcode_to_fd = try need(lib, *fn (?*Module, i32, i32, i32) i32, "LLVMWriteBitcodeToFD"),
            .write_bitcode_to_file_handle = try need(lib, *fn (?*Module, i32) i32, "LLVMWriteBitcodeToFileHandle"),
            .write_bitcode_to_memory_buffer = try need(
                lib, *fn (?*Module) *MemoryBuffer, "LLVMWriteBitcodeToMemoryBuffer"
            ),
            .parse_bitcode_in_context = try need(
                lib, *fn (?*Context, ?*MemoryBuffer, ?*?*Module, ?*?[*:0]u8) i32, "LLVMParseBitcodeInContext"
            ),
            .parse_bitcode_in_context2 = try need(
                lib, *fn (?*Context, ?*MemoryBuffer, ?*?*Module) i32, "LLVMParseBitcodeInContext2"
            ),
            .get_bitcode_module_in_context = try need(
                lib, *fn (?*Context, ?*MemoryBuffer, ?*?*Module, ?*?[*:0]u8) i32, "LLVMGetBitcodeModuleInContext"
            ),
            .get_bitcode_module_in_context2 = try need(
                lib, *fn (?*Context, ?*MemoryBuffer, ?*?*Module) i32, "LLVMGetBitcodeModuleInContext2"
            ),
            .link_modules2 = try need(lib, *fn (?*Module, ?*Module) i32, "LLVMLinkModules2"),
            .consume_error = try need(lib, *fn (?*Error) void, "LLVMConsumeError"),
            .cant_fail = try need(lib, *fn (?*Error) void, "LLVMCantFail"),
            .get_error_message = try need(lib, *fn (?*Error) ?[*:0]u8, "LLVMGetErrorMessage"),
            .dispose_error_message = try need(lib, *fn (?[*]u8) void, "LLVMDisposeErrorMessage"),
            .create_string_error = try need(lib, *fn (?[*:0]const u8) ?*Error, "LLVMCreateStringError"),
            .load_library_permanently = try need(lib, *fn (?[*:0]const u8) i32, "LLVMLoadLibraryPermanently"),
            .parse_command_line_options = try need(
                lib, *fn (i32, ?*const ?[*:0]const u8, ?[*:0]const u8) void, "LLVMParseCommandLineOptions"
            ),
            .search_for_address_of_symbol = try need(
                lib, *fn (?[*:0]const u8) ?*anyopaque, "LLVMSearchForAddressOfSymbol"
            ),
            .add_symbol = try need(lib, *fn (?[*:0]const u8, ?*anyopaque) void, "LLVMAddSymbol"),
            .run_passes = try need(
                lib, *fn (?*Module, ?[*:0]const u8, ?*TargetMachine, ?*PassBuilderOptions) ?*Error, "LLVMRunPasses"
            ),
            .run_passes_on_function = try need(
                lib, *fn (?*Value, ?[*:0]const u8, ?*TargetMachine, ?*PassBuilderOptions) ?*Error,
                "LLVMRunPassesOnFunction"
            ),
            .create_pass_builder_options = try need(lib, *fn () *PassBuilderOptions, "LLVMCreatePassBuilderOptions"),
            .pass_builder_options_set_verify_each = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetVerifyEach"
            ),
            .pass_builder_options_set_debug_logging = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetDebugLogging"
            ),
            .pass_builder_options_set_aa_pipeline = try need(
                lib, *fn (?*PassBuilderOptions, ?[*:0]const u8) void, "LLVMPassBuilderOptionsSetAAPipeline"
            ),
            .pass_builder_options_set_loop_interleaving = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetLoopInterleaving"
            ),
            .pass_builder_options_set_loop_vectorization = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetLoopVectorization"
            ),
            .pass_builder_options_set_slp_vectorization = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetSLPVectorization"
            ),
            .pass_builder_options_set_loop_unrolling = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetLoopUnrolling"
            ),
            .pass_builder_options_set_forget_all_scev_in_loop_unroll = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetForgetAllSCEVInLoopUnroll"
            ),
            .pass_builder_options_set_licm_mssa_opt_cap = try need(
                lib, *fn (?*PassBuilderOptions, u32) void, "LLVMPassBuilderOptionsSetLicmMssaOptCap"
            ),
            .pass_builder_options_set_licm_mssa_no_acc_for_promotion_cap = try need(
                lib, *fn (?*PassBuilderOptions, u32) void, "LLVMPassBuilderOptionsSetLicmMssaNoAccForPromotionCap"
            ),
            .pass_builder_options_set_call_graph_profile = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetCallGraphProfile"
            ),
            .pass_builder_options_set_merge_functions = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetMergeFunctions"
            ),
            .pass_builder_options_set_inliner_threshold = try need(
                lib, *fn (?*PassBuilderOptions, i32) void, "LLVMPassBuilderOptionsSetInlinerThreshold"
            ),
            .dispose_pass_builder_options = try need(
                lib, *fn (?*PassBuilderOptions) void, "LLVMDisposePassBuilderOptions"
            ),
            .orc_execution_session_set_error_reporter = try need(
                lib, *fn (?*OrcExecutionSession, ?*anyopaque, ?*anyopaque) void,
                "LLVMOrcExecutionSessionSetErrorReporter"
            ),
            .orc_execution_session_get_symbol_string_pool = try need(
                lib, *fn (?*OrcExecutionSession) *OrcSymbolStringPool, "LLVMOrcExecutionSessionGetSymbolStringPool"
            ),
            .orc_symbol_string_pool_clear_dead_entries = try need(
                lib, *fn (?*OrcSymbolStringPool) void, "LLVMOrcSymbolStringPoolClearDeadEntries"
            ),
            .orc_execution_session_intern = try need(
                lib, *fn (?*OrcExecutionSession, ?[*:0]const u8) *OrcSymbolStringPoolEntry,
                "LLVMOrcExecutionSessionIntern"
            ),
            .orc_execution_session_lookup = try need(
                lib,
                *fn (
                    ?*OrcExecutionSession, OrcLookupKind, ?[*]OrcCjitDylibSearchOrderElement, usize,
                    ?[*]OrcCLookupSetElement, usize, ?*anyopaque, ?*anyopaque
                ) void,
                "LLVMOrcExecutionSessionLookup"
            ),
            .orc_retain_symbol_string_pool_entry = try need(
                lib, *fn (?*OrcSymbolStringPoolEntry) void, "LLVMOrcRetainSymbolStringPoolEntry"
            ),
            .orc_release_symbol_string_pool_entry = try need(
                lib, *fn (?*OrcSymbolStringPoolEntry) void, "LLVMOrcReleaseSymbolStringPoolEntry"
            ),
            .orc_symbol_string_pool_entry_str = try need(
                lib, *fn (?*OrcSymbolStringPoolEntry) ?[*:0]const u8, "LLVMOrcSymbolStringPoolEntryStr"
            ),
            .orc_release_resource_tracker = try need(
                lib, *fn (?*OrcResourceTracker) void, "LLVMOrcReleaseResourceTracker"
            ),
            .orc_resource_tracker_transfer_to = try need(
                lib, *fn (?*OrcResourceTracker, ?*OrcResourceTracker) void, "LLVMOrcResourceTrackerTransferTo"
            ),
            .orc_resource_tracker_remove = try need(
                lib, *fn (?*OrcResourceTracker) ?*Error, "LLVMOrcResourceTrackerRemove"
            ),
            .orc_dispose_definition_generator = try need(
                lib, *fn (?*OrcDefinitionGenerator) void, "LLVMOrcDisposeDefinitionGenerator"
            ),
            .orc_dispose_materialization_unit = try need(
                lib, *fn (?*OrcMaterializationUnit) void, "LLVMOrcDisposeMaterializationUnit"
            ),
            .orc_create_custom_materialization_unit = try need(
                lib,
                *fn (
                    ?[*:0]const u8, ?*anyopaque, ?[*]OrcCSymbolFlagsMapPair, usize, ?*OrcSymbolStringPoolEntry,
                    ?*anyopaque, ?*anyopaque, ?*anyopaque
                ) *OrcMaterializationUnit,
                "LLVMOrcCreateCustomMaterializationUnit"
            ),
            .orc_absolute_symbols = try need(
                lib, *fn (?[*]OrcCSymbolMapPair, usize) *OrcMaterializationUnit, "LLVMOrcAbsoluteSymbols"
            ),
            .orc_lazy_reexports = try need(
                lib,
                *fn (
                    ?*OrcLazyCallThroughManager, ?*OrcIndirectStubsManager, ?*OrcJitDylib, ?[*]OrcCSymbolAliasMapPair,
                    usize
                ) *OrcMaterializationUnit,
                "LLVMOrcLazyReexports"
            ),
            .orc_dispose_materialization_responsibility = try need(
                lib, *fn (?*OrcMaterializationResponsibility) void, "LLVMOrcDisposeMaterializationResponsibility"
            ),
            .orc_materialization_responsibility_get_target_dylib = try need(
                lib, *fn (?*OrcMaterializationResponsibility) *OrcJitDylib,
                "LLVMOrcMaterializationResponsibilityGetTargetDylib"
            ),
            .orc_materialization_responsibility_get_execution_session = try need(
                lib, *fn (?*OrcMaterializationResponsibility) *OrcExecutionSession,
                "LLVMOrcMaterializationResponsibilityGetExecutionSession"
            ),
            .orc_materialization_responsibility_get_symbols = try need(
                lib, *fn (?*OrcMaterializationResponsibility, ?*usize) ?[*]OrcCSymbolFlagsMapPair,
                "LLVMOrcMaterializationResponsibilityGetSymbols"
            ),
            .orc_dispose_c_symbol_flags_map = try need(
                lib, *fn (?*OrcCSymbolFlagsMapPair) void, "LLVMOrcDisposeCSymbolFlagsMap"
            ),
            .orc_materialization_responsibility_get_initializer_symbol = try need(
                lib, *fn (?*OrcMaterializationResponsibility) ?*OrcSymbolStringPoolEntry,
                "LLVMOrcMaterializationResponsibilityGetInitializerSymbol"
            ),
            .orc_materialization_responsibility_get_requested_symbols = try need(
                lib, *fn (?*OrcMaterializationResponsibility, ?*usize) ?[*]?*OrcSymbolStringPoolEntry,
                "LLVMOrcMaterializationResponsibilityGetRequestedSymbols"
            ),
            .orc_dispose_symbols = try need(lib, *fn (?*?*OrcSymbolStringPoolEntry) void, "LLVMOrcDisposeSymbols"),
            .orc_materialization_responsibility_notify_resolved = try need(
                lib, *fn (?*OrcMaterializationResponsibility, ?[*]OrcCSymbolMapPair, usize) ?*Error,
                "LLVMOrcMaterializationResponsibilityNotifyResolved"
            ),
            .orc_materialization_responsibility_define_materializing = try need(
                lib, *fn (?*OrcMaterializationResponsibility, ?[*]OrcCSymbolFlagsMapPair, usize) ?*Error,
                "LLVMOrcMaterializationResponsibilityDefineMaterializing"
            ),
            .orc_materialization_responsibility_fail_materialization = try need(
                lib, *fn (?*OrcMaterializationResponsibility) void,
                "LLVMOrcMaterializationResponsibilityFailMaterialization"
            ),
            .orc_materialization_responsibility_replace = try need(
                lib, *fn (?*OrcMaterializationResponsibility, ?*OrcMaterializationUnit) ?*Error,
                "LLVMOrcMaterializationResponsibilityReplace"
            ),
            .orc_materialization_responsibility_delegate = try need(
                lib,
                *fn (
                    ?*OrcMaterializationResponsibility, ?[*]?*OrcSymbolStringPoolEntry, usize,
                    ?*?*OrcMaterializationResponsibility
                ) ?*Error,
                "LLVMOrcMaterializationResponsibilityDelegate"
            ),
            .orc_execution_session_create_bare_jit_dylib = try need(
                lib, *fn (?*OrcExecutionSession, ?[*:0]const u8) *OrcJitDylib,
                "LLVMOrcExecutionSessionCreateBareJITDylib"
            ),
            .orc_execution_session_create_jit_dylib = try need(
                lib, *fn (?*OrcExecutionSession, ?*?*OrcJitDylib, ?[*:0]const u8) ?*Error,
                "LLVMOrcExecutionSessionCreateJITDylib"
            ),
            .orc_execution_session_get_jit_dylib_by_name = try need(
                lib, *fn (?*OrcExecutionSession, ?[*:0]const u8) *OrcJitDylib,
                "LLVMOrcExecutionSessionGetJITDylibByName"
            ),
            .orc_jit_dylib_create_resource_tracker = try need(
                lib, *fn (?*OrcJitDylib) *OrcResourceTracker, "LLVMOrcJITDylibCreateResourceTracker"
            ),
            .orc_jit_dylib_get_default_resource_tracker = try need(
                lib, *fn (?*OrcJitDylib) *OrcResourceTracker, "LLVMOrcJITDylibGetDefaultResourceTracker"
            ),
            .orc_jit_dylib_define = try need(
                lib, *fn (?*OrcJitDylib, ?*OrcMaterializationUnit) ?*Error, "LLVMOrcJITDylibDefine"
            ),
            .orc_jit_dylib_clear = try need(lib, *fn (?*OrcJitDylib) ?*Error, "LLVMOrcJITDylibClear"),
            .orc_jit_dylib_add_generator = try need(
                lib, *fn (?*OrcJitDylib, ?*OrcDefinitionGenerator) void, "LLVMOrcJITDylibAddGenerator"
            ),
            .orc_create_custom_capi_definition_generator = try need(
                lib, *fn (?*anyopaque, ?*anyopaque, ?*anyopaque) *OrcDefinitionGenerator,
                "LLVMOrcCreateCustomCAPIDefinitionGenerator"
            ),
            .orc_lookup_state_continue_lookup = try need(
                lib, *fn (?*OrcLookupState, ?*Error) void, "LLVMOrcLookupStateContinueLookup"
            ),
            .orc_create_dynamic_library_search_generator_for_process = try need(
                lib, *fn (?*?*OrcDefinitionGenerator, u8, ?*anyopaque, ?*anyopaque) ?*Error,
                "LLVMOrcCreateDynamicLibrarySearchGeneratorForProcess"
            ),
            .orc_create_dynamic_library_search_generator_for_path = try need(
                lib, *fn (?*?*OrcDefinitionGenerator, ?[*:0]const u8, u8, ?*anyopaque, ?*anyopaque) ?*Error,
                "LLVMOrcCreateDynamicLibrarySearchGeneratorForPath"
            ),
            .orc_create_static_library_search_generator_for_path = try need(
                lib, *fn (?*?*OrcDefinitionGenerator, ?*OrcObjectLayer, ?[*:0]const u8) ?*Error,
                "LLVMOrcCreateStaticLibrarySearchGeneratorForPath"
            ),
            .orc_create_new_thread_safe_context = try need(
                lib, *fn () *OrcThreadSafeContext, "LLVMOrcCreateNewThreadSafeContext"
            ),
            .orc_create_new_thread_safe_context_from_llvm_context = try need(
                lib, *fn (?*Context) *OrcThreadSafeContext, "LLVMOrcCreateNewThreadSafeContextFromLLVMContext"
            ),
            .orc_dispose_thread_safe_context = try need(
                lib, *fn (?*OrcThreadSafeContext) void, "LLVMOrcDisposeThreadSafeContext"
            ),
            .orc_create_new_thread_safe_module = try need(
                lib, *fn (?*Module, ?*OrcThreadSafeContext) *OrcThreadSafeModule, "LLVMOrcCreateNewThreadSafeModule"
            ),
            .orc_dispose_thread_safe_module = try need(
                lib, *fn (?*OrcThreadSafeModule) void, "LLVMOrcDisposeThreadSafeModule"
            ),
            .orc_thread_safe_module_with_module_do = try need(
                lib, *fn (?*OrcThreadSafeModule, ?*anyopaque, ?*anyopaque) ?*Error,
                "LLVMOrcThreadSafeModuleWithModuleDo"
            ),
            .orc_jit_target_machine_builder_detect_host = try need(
                lib, *fn (?*?*OrcJitTargetMachineBuilder) ?*Error, "LLVMOrcJITTargetMachineBuilderDetectHost"
            ),
            .orc_jit_target_machine_builder_create_from_target_machine = try need(
                lib, *fn (?*TargetMachine) *OrcJitTargetMachineBuilder,
                "LLVMOrcJITTargetMachineBuilderCreateFromTargetMachine"
            ),
            .orc_dispose_jit_target_machine_builder = try need(
                lib, *fn (?*OrcJitTargetMachineBuilder) void, "LLVMOrcDisposeJITTargetMachineBuilder"
            ),
            .orc_jit_target_machine_builder_get_target_triple = try need(
                lib, *fn (?*OrcJitTargetMachineBuilder) ?[*:0]u8, "LLVMOrcJITTargetMachineBuilderGetTargetTriple"
            ),
            .orc_jit_target_machine_builder_set_target_triple = try need(
                lib, *fn (?*OrcJitTargetMachineBuilder, ?[*:0]const u8) void,
                "LLVMOrcJITTargetMachineBuilderSetTargetTriple"
            ),
            .orc_object_layer_add_object_file = try need(
                lib, *fn (?*OrcObjectLayer, ?*OrcJitDylib, ?*MemoryBuffer) ?*Error, "LLVMOrcObjectLayerAddObjectFile"
            ),
            .orc_object_layer_add_object_file_with_rt = try need(
                lib, *fn (?*OrcObjectLayer, ?*OrcResourceTracker, ?*MemoryBuffer) ?*Error,
                "LLVMOrcObjectLayerAddObjectFileWithRT"
            ),
            .orc_object_layer_emit = try need(
                lib, *fn (?*OrcObjectLayer, ?*OrcMaterializationResponsibility, ?*MemoryBuffer) void,
                "LLVMOrcObjectLayerEmit"
            ),
            .orc_dispose_object_layer = try need(lib, *fn (?*OrcObjectLayer) void, "LLVMOrcDisposeObjectLayer"),
            .orc_ir_transform_layer_emit = try need(
                lib, *fn (?*OrcIrTransformLayer, ?*OrcMaterializationResponsibility, ?*OrcThreadSafeModule) void,
                "LLVMOrcIRTransformLayerEmit"
            ),
            .orc_ir_transform_layer_set_transform = try need(
                lib, *fn (?*OrcIrTransformLayer, ?*anyopaque, ?*anyopaque) void, "LLVMOrcIRTransformLayerSetTransform"
            ),
            .orc_object_transform_layer_set_transform = try need(
                lib, *fn (?*OrcObjectTransformLayer, ?*anyopaque, ?*anyopaque) void,
                "LLVMOrcObjectTransformLayerSetTransform"
            ),
            .orc_create_local_indirect_stubs_manager = try need(
                lib, *fn (?[*:0]const u8) *OrcIndirectStubsManager, "LLVMOrcCreateLocalIndirectStubsManager"
            ),
            .orc_dispose_indirect_stubs_manager = try need(
                lib, *fn (?*OrcIndirectStubsManager) void, "LLVMOrcDisposeIndirectStubsManager"
            ),
            .orc_create_local_lazy_call_through_manager = try need(
                lib, *fn (?[*:0]const u8, ?*OrcExecutionSession, u64, ?*?*OrcLazyCallThroughManager) ?*Error,
                "LLVMOrcCreateLocalLazyCallThroughManager"
            ),
            .orc_dispose_lazy_call_through_manager = try need(
                lib, *fn (?*OrcLazyCallThroughManager) void, "LLVMOrcDisposeLazyCallThroughManager"
            ),
            .orc_create_dump_objects = try need(
                lib, *fn (?[*:0]const u8, ?[*:0]const u8) *OrcDumpObjects, "LLVMOrcCreateDumpObjects"
            ),
            .orc_dispose_dump_objects = try need(lib, *fn (?*OrcDumpObjects) void, "LLVMOrcDisposeDumpObjects"),
            .orc_dump_objects_call_operator = try need(
                lib, *fn (?*OrcDumpObjects, ?*?*MemoryBuffer) ?*Error, "LLVMOrcDumpObjects_CallOperator"
            ),
            .orc_create_lljit_builder = try need(lib, *fn () *OrcLljitBuilder, "LLVMOrcCreateLLJITBuilder"),
            .orc_dispose_lljit_builder = try need(lib, *fn (?*OrcLljitBuilder) void, "LLVMOrcDisposeLLJITBuilder"),
            .orc_lljit_builder_set_jit_target_machine_builder = try need(
                lib, *fn (?*OrcLljitBuilder, ?*OrcJitTargetMachineBuilder) void,
                "LLVMOrcLLJITBuilderSetJITTargetMachineBuilder"
            ),
            .orc_lljit_builder_set_object_linking_layer_creator = try need(
                lib, *fn (?*OrcLljitBuilder, ?*anyopaque, ?*anyopaque) void,
                "LLVMOrcLLJITBuilderSetObjectLinkingLayerCreator"
            ),
            .orc_create_lljit = try need(lib, *fn (?*?*OrcLljit, ?*OrcLljitBuilder) ?*Error, "LLVMOrcCreateLLJIT"),
            .orc_dispose_lljit = try need(lib, *fn (?*OrcLljit) ?*Error, "LLVMOrcDisposeLLJIT"),
            .orc_lljit_get_execution_session = try need(
                lib, *fn (?*OrcLljit) *OrcExecutionSession, "LLVMOrcLLJITGetExecutionSession"
            ),
            .orc_lljit_get_main_jit_dylib = try need(lib, *fn (?*OrcLljit) *OrcJitDylib, "LLVMOrcLLJITGetMainJITDylib"),
            .orc_lljit_get_triple_string = try need(
                lib, *fn (?*OrcLljit) ?[*:0]const u8, "LLVMOrcLLJITGetTripleString"
            ),
            .orc_lljit_get_global_prefix = try need(lib, *fn (?*OrcLljit) u8, "LLVMOrcLLJITGetGlobalPrefix"),
            .orc_lljit_mangle_and_intern = try need(
                lib, *fn (?*OrcLljit, ?[*:0]const u8) *OrcSymbolStringPoolEntry, "LLVMOrcLLJITMangleAndIntern"
            ),
            .orc_lljit_add_object_file = try need(
                lib, *fn (?*OrcLljit, ?*OrcJitDylib, ?*MemoryBuffer) ?*Error, "LLVMOrcLLJITAddObjectFile"
            ),
            .orc_lljit_add_object_file_with_rt = try need(
                lib, *fn (?*OrcLljit, ?*OrcResourceTracker, ?*MemoryBuffer) ?*Error, "LLVMOrcLLJITAddObjectFileWithRT"
            ),
            .orc_lljit_add_llvmir_module = try need(
                lib, *fn (?*OrcLljit, ?*OrcJitDylib, ?*OrcThreadSafeModule) ?*Error, "LLVMOrcLLJITAddLLVMIRModule"
            ),
            .orc_lljit_add_llvmir_module_with_rt = try need(
                lib, *fn (?*OrcLljit, ?*OrcResourceTracker, ?*OrcThreadSafeModule) ?*Error,
                "LLVMOrcLLJITAddLLVMIRModuleWithRT"
            ),
            .orc_lljit_lookup = try need(lib, *fn (?*OrcLljit, ?*u64, ?[*:0]const u8) ?*Error, "LLVMOrcLLJITLookup"),
            .orc_lljit_get_obj_linking_layer = try need(
                lib, *fn (?*OrcLljit) *OrcObjectLayer, "LLVMOrcLLJITGetObjLinkingLayer"
            ),
            .orc_lljit_get_obj_transform_layer = try need(
                lib, *fn (?*OrcLljit) *OrcObjectTransformLayer, "LLVMOrcLLJITGetObjTransformLayer"
            ),
            .orc_lljit_get_ir_transform_layer = try need(
                lib, *fn (?*OrcLljit) *OrcIrTransformLayer, "LLVMOrcLLJITGetIRTransformLayer"
            ),
            .orc_lljit_get_data_layout_str = try need(
                lib, *fn (?*OrcLljit) ?[*:0]const u8, "LLVMOrcLLJITGetDataLayoutStr"
            ),
            .initialize_x86_target_info = try need(lib, *fn () void, "LLVMInitializeX86TargetInfo"),
            .initialize_x86_target = try need(lib, *fn () void, "LLVMInitializeX86Target"),
            .initialize_x86_target_mc = try need(lib, *fn () void, "LLVMInitializeX86TargetMC"),
            .initialize_x86_asm_printer = try need(lib, *fn () void, "LLVMInitializeX86AsmPrinter"),
            .initialize_x86_asm_parser = try need(lib, *fn () void, "LLVMInitializeX86AsmParser"),
            .initialize_x86_disassembler = try need(lib, *fn () void, "LLVMInitializeX86Disassembler"),
            .initialize_aarch64_target_info = try need(lib, *fn () void, "LLVMInitializeAArch64TargetInfo"),
            .initialize_aarch64_target = try need(lib, *fn () void, "LLVMInitializeAArch64Target"),
            .initialize_aarch64_target_mc = try need(lib, *fn () void, "LLVMInitializeAArch64TargetMC"),
            .initialize_aarch64_asm_printer = try need(lib, *fn () void, "LLVMInitializeAArch64AsmPrinter"),
            .initialize_aarch64_asm_parser = try need(lib, *fn () void, "LLVMInitializeAArch64AsmParser"),
            .initialize_aarch64_disassembler = try need(lib, *fn () void, "LLVMInitializeAArch64Disassembler"),
            .initialize_riscv_target_info = lib.symbol(*fn () void, "LLVMInitializeRISCVTargetInfo"),
            .initialize_riscv_target = lib.symbol(*fn () void, "LLVMInitializeRISCVTarget"),
            .initialize_riscv_target_mc = lib.symbol(*fn () void, "LLVMInitializeRISCVTargetMC"),
            .initialize_riscv_asm_printer = lib.symbol(*fn () void, "LLVMInitializeRISCVAsmPrinter"),
            .initialize_riscv_asm_parser = lib.symbol(*fn () void, "LLVMInitializeRISCVAsmParser"),
            .initialize_riscv_disassembler = lib.symbol(*fn () void, "LLVMInitializeRISCVDisassembler"),
            .initialize_loong_arch_target_info = lib.symbol(*fn () void, "LLVMInitializeLoongArchTargetInfo"),
            .initialize_loong_arch_target = lib.symbol(*fn () void, "LLVMInitializeLoongArchTarget"),
            .initialize_loong_arch_target_mc = lib.symbol(*fn () void, "LLVMInitializeLoongArchTargetMC"),
            .initialize_loong_arch_asm_printer = lib.symbol(*fn () void, "LLVMInitializeLoongArchAsmPrinter"),
            .initialize_loong_arch_asm_parser = lib.symbol(*fn () void, "LLVMInitializeLoongArchAsmParser"),
            .initialize_loong_arch_disassembler = lib.symbol(*fn () void, "LLVMInitializeLoongArchDisassembler"),
            .initialize_power_pc_target_info = lib.symbol(*fn () void, "LLVMInitializePowerPCTargetInfo"),
            .initialize_power_pc_target = lib.symbol(*fn () void, "LLVMInitializePowerPCTarget"),
            .initialize_power_pc_target_mc = lib.symbol(*fn () void, "LLVMInitializePowerPCTargetMC"),
            .initialize_power_pc_asm_printer = lib.symbol(*fn () void, "LLVMInitializePowerPCAsmPrinter"),
            .initialize_power_pc_asm_parser = lib.symbol(*fn () void, "LLVMInitializePowerPCAsmParser"),
            .initialize_power_pc_disassembler = lib.symbol(*fn () void, "LLVMInitializePowerPCDisassembler"),
            .initialize_system_z_target_info = lib.symbol(*fn () void, "LLVMInitializeSystemZTargetInfo"),
            .initialize_system_z_target = lib.symbol(*fn () void, "LLVMInitializeSystemZTarget"),
            .initialize_system_z_target_mc = lib.symbol(*fn () void, "LLVMInitializeSystemZTargetMC"),
            .initialize_system_z_asm_printer = lib.symbol(*fn () void, "LLVMInitializeSystemZAsmPrinter"),
            .initialize_system_z_asm_parser = lib.symbol(*fn () void, "LLVMInitializeSystemZAsmParser"),
            .initialize_system_z_disassembler = lib.symbol(*fn () void, "LLVMInitializeSystemZDisassembler"),
            .initialize_mips_target_info = lib.symbol(*fn () void, "LLVMInitializeMipsTargetInfo"),
            .initialize_mips_target = lib.symbol(*fn () void, "LLVMInitializeMipsTarget"),
            .initialize_mips_target_mc = lib.symbol(*fn () void, "LLVMInitializeMipsTargetMC"),
            .initialize_mips_asm_printer = lib.symbol(*fn () void, "LLVMInitializeMipsAsmPrinter"),
            .initialize_mips_asm_parser = lib.symbol(*fn () void, "LLVMInitializeMipsAsmParser"),
            .initialize_mips_disassembler = lib.symbol(*fn () void, "LLVMInitializeMipsDisassembler"),
            .initialize_arm_target_info = lib.symbol(*fn () void, "LLVMInitializeARMTargetInfo"),
            .initialize_arm_target = lib.symbol(*fn () void, "LLVMInitializeARMTarget"),
            .initialize_arm_target_mc = lib.symbol(*fn () void, "LLVMInitializeARMTargetMC"),
            .initialize_arm_asm_printer = lib.symbol(*fn () void, "LLVMInitializeARMAsmPrinter"),
            .initialize_arm_asm_parser = lib.symbol(*fn () void, "LLVMInitializeARMAsmParser"),
            .initialize_arm_disassembler = lib.symbol(*fn () void, "LLVMInitializeARMDisassembler"),
            .initialize_spirv_target_info = lib.symbol(*fn () void, "LLVMInitializeSPIRVTargetInfo"),
            .initialize_spirv_target = lib.symbol(*fn () void, "LLVMInitializeSPIRVTarget"),
            .initialize_spirv_target_mc = lib.symbol(*fn () void, "LLVMInitializeSPIRVTargetMC"),
            .initialize_spirv_asm_printer = lib.symbol(*fn () void, "LLVMInitializeSPIRVAsmPrinter"),
            .initialize_web_assembly_target_info = lib.symbol(*fn () void, "LLVMInitializeWebAssemblyTargetInfo"),
            .initialize_web_assembly_target = lib.symbol(*fn () void, "LLVMInitializeWebAssemblyTarget"),
            .initialize_web_assembly_target_mc = lib.symbol(*fn () void, "LLVMInitializeWebAssemblyTargetMC"),
            .initialize_web_assembly_asm_printer = lib.symbol(*fn () void, "LLVMInitializeWebAssemblyAsmPrinter"),
            .initialize_web_assembly_asm_parser = lib.symbol(*fn () void, "LLVMInitializeWebAssemblyAsmParser"),
            .initialize_web_assembly_disassembler = lib.symbol(*fn () void, "LLVMInitializeWebAssemblyDisassembler"),
            .initialize_amdgpu_target_info = lib.symbol(*fn () void, "LLVMInitializeAMDGPUTargetInfo"),
            .initialize_amdgpu_target = lib.symbol(*fn () void, "LLVMInitializeAMDGPUTarget"),
            .initialize_amdgpu_target_mc = lib.symbol(*fn () void, "LLVMInitializeAMDGPUTargetMC"),
            .initialize_amdgpu_asm_printer = lib.symbol(*fn () void, "LLVMInitializeAMDGPUAsmPrinter"),
            .initialize_amdgpu_asm_parser = lib.symbol(*fn () void, "LLVMInitializeAMDGPUAsmParser"),
            .initialize_amdgpu_disassembler = lib.symbol(*fn () void, "LLVMInitializeAMDGPUDisassembler"),
        };
    }
};
