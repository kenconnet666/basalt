# basalt 的 C++ 薄层（docs/compiler.md 第 1 节；用户 2026-12-12 定删掉 C++ 版的前端、检查器、后端，只留这层）：
# llvm-c 没有的几样包成 C 函数（native/basalt.h，实现在 native/），编成 basalt.dll / libbasalt.so，自举的编译器（selfhost/）载它。
# 编译器本身是 basalt 写的：build.ps1 / build.sh 先编这个库，再用种子（上一次编好的 basalt，tools/toolchain/seed.ps1）编 selfhost/。
cmake_minimum_required(VERSION 3.28)
project(basalt LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

set(BASALT_LLVM_SDK "" CACHE PATH "LLVM 的头文件和库：Windows 是 tools/toolchain/toolchain.ps1 -Sdk 打出的目录，Linux 是 tools/toolchain/toolchain.sh 装的官方包")
option(BASALT_ASAN "debug 档开 AddressSanitizer" OFF)
if(NOT BASALT_LLVM_SDK)
    message(FATAL_ERROR "BASALT_LLVM_SDK 没设：用 cmake --preset win-debug / linux-debug（见 CMakePresets.json）")
endif()

file(GLOB BASALT_SOURCES CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/native/*.cpp)
add_library(basalt_lib SHARED ${BASALT_SOURCES})
set_target_properties(basalt_lib PROPERTIES OUTPUT_NAME basalt POSITION_INDEPENDENT_CODE ON CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN ON)
target_compile_definitions(basalt_lib PRIVATE BASALT_BUILDING_LIB)
target_include_directories(basalt_lib PRIVATE ${CMAKE_SOURCE_DIR}/native)
target_include_directories(basalt_lib SYSTEM PRIVATE ${BASALT_LLVM_SDK}/include)
# 和 LLVM 一致：不用 RTTI、不用异常
target_compile_options(basalt_lib PRIVATE -fno-rtti -fno-exceptions -Wall -Wextra -Werror -Wno-unused-parameter)

if(WIN32)
    set_target_properties(basalt_lib PROPERTIES PREFIX "") # basalt.dll（mingw 默认加 lib）
    # llvm-mingw 只带 DLL：导入库是 tools/toolchain/toolchain.ps1 -Sdk 从 DLL 生成的
    target_link_libraries(basalt_lib PRIVATE ${BASALT_LLVM_SDK}/lib/libLLVM-23.dll.a)
    # 编辑器开着 basalt lsp 时它载着 basalt.dll：链接前改个名再写（tools/toolchain/unlock_exe.cmake）
    add_custom_command(TARGET basalt_lib PRE_LINK COMMAND ${CMAKE_COMMAND} -DEXE=$<TARGET_FILE:basalt_lib> -P ${CMAKE_SOURCE_DIR}/tools/toolchain/unlock_exe.cmake VERBATIM)
    # basalt.exe（自举的编译器，编到同一个目录）要的几个 DLL 拷过来：直接跑、调试器里起都找得到
    get_filename_component(BASALT_TOOLCHAIN_BIN ${CMAKE_CXX_COMPILER} DIRECTORY)
    # libLLVM-23.dll 用 SDK 里带全部目标的那份（tools/toolchain/toolchain.ps1 -Sdk 下的：出 SPIR-V 这些目标要；llvm-mingw 自带的只有几个目标）
    foreach(dll libLLVM-23.dll libc++.dll libunwind.dll)
        set(from ${BASALT_TOOLCHAIN_BIN}/${dll})
        if(dll STREQUAL "libLLVM-23.dll" AND EXISTS ${BASALT_LLVM_SDK}/bin/libLLVM-23.dll)
            set(from ${BASALT_LLVM_SDK}/bin/libLLVM-23.dll)
        endif()
        # 经 unlock_exe.cmake 拷：常驻进程、编辑器的 basalt lsp 载着旧的 DLL 时直接写不进去（换成带全部目标的 libLLVM 时撞上过）
        add_custom_command(TARGET basalt_lib POST_BUILD COMMAND ${CMAKE_COMMAND} -DSRC=${from} -DEXE=$<TARGET_FILE_DIR:basalt_lib>/${dll} -P ${CMAKE_SOURCE_DIR}/tools/toolchain/unlock_exe.cmake VERBATIM)
    endforeach()
    # LLVM 用的分配器换成 mimalloc（用户 2026-12-13 定；VTune 量过：selfhost 不用缓存时 CPU 23 s 里 ucrt 的堆分配占 3.7 s）：
    # 编 mimalloc.dll（override），旁边放它自带的 mimalloc-redirect.dll；basalt.exe 链接时把导入库放在最前面（build.ps1 的 --preload），
    # 进程一起来就把 ucrtbase 的 malloc / free 换掉——后载的 libLLVM、libclang 的分配都走它（启动以后再载 mimalloc 不行，redirect 不接）
    enable_language(C)
    include(FetchContent)
    set(MI_BUILD_SHARED ON CACHE BOOL "" FORCE)
    set(MI_BUILD_STATIC OFF CACHE BOOL "" FORCE)
    set(MI_BUILD_OBJECT OFF CACHE BOOL "" FORCE)
    set(MI_BUILD_TESTS OFF CACHE BOOL "" FORCE)
    set(MI_OVERRIDE ON CACHE BOOL "" FORCE)
    set(MI_WIN_REDIRECT ON CACHE BOOL "" FORCE)
    set(MI_NO_LIB_SUFFIX ON CACHE BOOL "" FORCE) # debug 预设下也叫 mimalloc.dll（不加 -debug）
    set(MI_NO_DEBUG ON CACHE BOOL "" FORCE) # 不开它自己的断言：要的是快的分配器，查的是我们的代码
    # 编出来的编译器总是 x64 的（llvm-mingw 的 clang 默认的目标）：Windows 11 ARM 的机器上 CMake 按宿主认出 ARM64，
    # mimalloc 照它挑架构（-mcpu=armv8.1-a、链 mimalloc-redirect-arm64），和 x64 的编译、链接对不上——按目标改回 AMD64
    if(WIN32 AND CMAKE_SYSTEM_PROCESSOR MATCHES "ARM64")
        set(CMAKE_SYSTEM_PROCESSOR AMD64)
    endif()
    FetchContent_Declare(mimalloc
        URL https://github.com/microsoft/mimalloc/archive/refs/tags/v3.7.2.tar.gz
        URL_HASH SHA256=17dc88504eeb6afd06608fb3ee9ded73e1b482a8a606fbccf195a0fd3200b7eb)
    FetchContent_MakeAvailable(mimalloc)
    target_compile_options(mimalloc PRIVATE -O2) # debug 预设也按优化的编（放在后面，盖掉 -O0）
    target_link_options(mimalloc PRIVATE -Wl,--no-insert-timestamp) # 重编了字节不变：下面的复制不白白改名、覆盖
    add_dependencies(basalt_lib mimalloc)
    # 放到 basalt.dll 旁边：编辑器开着的 basalt lsp 载着它们时先改名再复制（tools/toolchain/unlock_exe.cmake）
    set(BASALT_DLL_DIR $<TARGET_FILE_DIR:basalt_lib>)
    add_custom_command(TARGET basalt_lib POST_BUILD
        COMMAND ${CMAKE_COMMAND} -DSRC=$<TARGET_FILE:mimalloc> -DEXE=${BASALT_DLL_DIR}/mimalloc.dll -P ${CMAKE_SOURCE_DIR}/tools/toolchain/unlock_exe.cmake
        COMMAND ${CMAKE_COMMAND} -DSRC=${mimalloc_SOURCE_DIR}/bin/mimalloc-redirect.dll -DEXE=${BASALT_DLL_DIR}/mimalloc-redirect.dll -P ${CMAKE_SOURCE_DIR}/tools/toolchain/unlock_exe.cmake
        COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_LINKER_FILE:mimalloc> ${BASALT_DLL_DIR}
        VERBATIM)
elseif(APPLE)
    enable_language(C) # LLVM 的 CMake 包在 macOS 上要查 C 的头文件（FindLibEdit 的 check_include_file）
    # LLVM 官方的 macOS 包同 Linux 的：静态链 LLVM 的库（libbasalt.dylib）；ld64 没有版本脚本，用 -u 把绑定用到的 LLVM C 接口链进来
    # （C 的符号在 Mach-O 里前面多一个下划线），符号照默认的都露出（自举的编译器按名字取）
    find_package(LLVM REQUIRED CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/llvm NO_DEFAULT_PATH)
    llvm_map_components_to_libnames(BASALT_LLVM_LIBS X86 AArch64 RISCV LoongArch PowerPC SystemZ Mips ARM SPIRV passes coroutines instrumentation ipo coverage profiledata bitwriter irreader
                                    asmparser frontendopenmp symbolize debuginfodwarf debuginfopdb orcjit)
    target_link_libraries(basalt_lib PRIVATE ${BASALT_LLVM_LIBS})
    file(STRINGS ${CMAKE_SOURCE_DIR}/native/llvm_c_symbols.txt BASALT_LLVM_C)
    list(TRANSFORM BASALT_LLVM_C PREPEND "LINKER:-u,_")
    target_link_options(basalt_lib PRIVATE ${BASALT_LLVM_C})
else()
    # LLVM 官方的 Linux 包（tools/toolchain/toolchain.sh）没有 libLLVM.so：静态链 LLVM 的库；用包里的 CMake 包算依赖
    find_package(LLVM REQUIRED CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/llvm NO_DEFAULT_PATH)
    llvm_map_components_to_libnames(BASALT_LLVM_LIBS X86 AArch64 RISCV LoongArch PowerPC SystemZ Mips ARM SPIRV passes coroutines instrumentation ipo coverage profiledata bitwriter irreader
                                    asmparser frontendopenmp symbolize debuginfodwarf debuginfopdb orcjit)
    target_link_libraries(basalt_lib PRIVATE ${BASALT_LLVM_LIBS})
    target_link_options(basalt_lib PRIVATE -fuse-ld=lld) # 包里的 lld：静态链几百个 .a，GNU ld 慢得多
    # 库露出 basalt.h 的函数和自举的编译器用到的 LLVM C 接口（selfhost/llvm/llvm.bsl 照名字取；Windows 上它们在 libLLVM-23.dll 里）：
    # tools/gen/llvm_c.py 写的 native/llvm_c_symbols.txt 每个加 --undefined（静态库里没人引用的不链进来），
    # 版本脚本只露出 bs_* 和 LLVM*，别的（静态链进来的 C++ 符号）都藏起来
    file(STRINGS ${CMAKE_SOURCE_DIR}/native/llvm_c_symbols.txt BASALT_LLVM_C)
    list(TRANSFORM BASALT_LLVM_C PREPEND "LINKER:--undefined=")
    target_link_options(basalt_lib PRIVATE ${BASALT_LLVM_C} LINKER:--version-script=${CMAKE_SOURCE_DIR}/native/basalt_lib.map)
endif()

# 进程内的 lld（native/lld.cpp）：只链宿主的驱动（Windows 是 MinGW + COFF，Linux 是 ELF，macOS 是 Mach-O）。
# Linux / macOS 用官方包里的 lld 库（它的 CMake 包带着依赖；Linux 不链 lldCOFF：它经 LLVMWindowsManifest 要系统的 libxml2，不是 PIC 的）；
# Windows 的 llvm-mingw 没带，用 .github/workflows/llvm-libs.yml 编的（tools/toolchain/toolchain.ps1 -Sdk 放进 SDK 目录）。找不到时 bs_lld_link 返回 -1，编译器照旧起 lld 进程
if(WIN32)
    set(BASALT_LLD_LIBS lldMinGW lldCOFF lldCommon)
elseif(APPLE)
    set(BASALT_LLD_LIBS lldMachO lldCommon)
else()
    set(BASALT_LLD_LIBS lldELF lldCommon)
endif()
if(WIN32)
    if(EXISTS ${BASALT_LLVM_SDK}/lib/liblldCOFF.a AND EXISTS ${BASALT_LLVM_SDK}/include/lld/Common/Driver.h)
        list(TRANSFORM BASALT_LLD_LIBS PREPEND ${BASALT_LLVM_SDK}/lib/lib)
        list(TRANSFORM BASALT_LLD_LIBS APPEND .a)
        target_link_libraries(basalt_lib PRIVATE ${BASALT_LLD_LIBS})
        target_compile_definitions(basalt_lib PRIVATE BASALT_HAS_LLD)
    endif()
else()
    find_package(LLD CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/lld NO_DEFAULT_PATH)
    if(LLD_FOUND)
        target_include_directories(basalt_lib SYSTEM PRIVATE ${LLD_INCLUDE_DIRS})
        target_link_libraries(basalt_lib PRIVATE ${BASALT_LLD_LIBS})
        target_compile_definitions(basalt_lib PRIVATE BASALT_HAS_LLD)
    endif()
endif()

# 进程内的 clang（native/clang.cpp，用户 2026-12-19 定 clang 整个进程内）：Linux / macOS 用工具链包里 clang 的库（它的 CMake 包带着依赖），
# Windows 等带 SDK 的 llvm-mingw 包（--full-llvm）。找不到时 bs_clang_main 返回 -1，编译器照旧起 clang 进程
if(NOT WIN32)
    find_package(Clang CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/clang NO_DEFAULT_PATH)
    if(Clang_FOUND)
        target_include_directories(basalt_lib SYSTEM PRIVATE ${CLANG_INCLUDE_DIRS})
        target_link_libraries(basalt_lib PRIVATE clangFrontendTool clangCodeGen clangDriver clangFrontend clangSerialization clangOptions)
        target_compile_definitions(basalt_lib PRIVATE BASALT_HAS_CLANG)
    endif()
endif()

if(BASALT_ASAN) # 预设 win-asan / linux-asan
    target_compile_options(basalt_lib PRIVATE -fsanitize=address -fno-omit-frame-pointer)
    target_link_options(basalt_lib PRIVATE -fsanitize=address)
endif()
