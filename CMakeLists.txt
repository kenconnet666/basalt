# basalt 编译器（C++23，链 LLVM / clang 的库；docs/compiler.md）。用 CMakePresets.json 的预设配：build.ps1 / build.sh 就是调它们。
cmake_minimum_required(VERSION 3.28)
project(basalt LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

set(BASALT_LLVM_SDK "" CACHE PATH "LLVM / clang 的头文件和库：Windows 是 tools/toolchain.ps1 -Sdk 打出的目录，Linux 是 tools/toolchain.sh 装的官方包")
option(BASALT_ASAN "debug 档开 AddressSanitizer" OFF)
if(NOT BASALT_LLVM_SDK)
    message(FATAL_ERROR "BASALT_LLVM_SDK 没设：用 cmake --preset win-debug / linux-debug（见 CMakePresets.json）")
endif()

file(GLOB_RECURSE BASALT_SOURCES CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/compiler/*.cpp)
add_executable(basalt ${BASALT_SOURCES})
target_include_directories(basalt PRIVATE ${CMAKE_SOURCE_DIR}/compiler)
target_include_directories(basalt SYSTEM PRIVATE ${BASALT_LLVM_SDK}/include)
# 和 LLVM 一致：不用 RTTI、不用异常
target_compile_options(basalt PRIVATE -fno-rtti -fno-exceptions -Wall -Wextra -Werror -Wno-unused-parameter)

if(WIN32)
    # llvm-mingw 只带 DLL：导入库是 tools/toolchain.ps1 -Sdk 从 DLL 生成的
    target_link_libraries(basalt PRIVATE ${BASALT_LLVM_SDK}/lib/libclang-cpp.dll.a ${BASALT_LLVM_SDK}/lib/libLLVM-23.dll.a psapi)
    # 运行时要的几个 DLL 拷到 exe 旁边（直接跑、调试器里起都找得到）
    get_filename_component(BASALT_TOOLCHAIN_BIN ${CMAKE_CXX_COMPILER} DIRECTORY)
    # 编辑器的 basalt lsp 开着时 basalt.exe 被占着：链接前改个名再写（tools/unlock_exe.cmake）
    add_custom_command(TARGET basalt PRE_LINK COMMAND ${CMAKE_COMMAND} -DEXE=$<TARGET_FILE:basalt> -P ${CMAKE_SOURCE_DIR}/tools/unlock_exe.cmake VERBATIM)
    foreach(dll libLLVM-23.dll libclang-cpp.dll libc++.dll libunwind.dll)
        add_custom_command(TARGET basalt POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different ${BASALT_TOOLCHAIN_BIN}/${dll} $<TARGET_FILE_DIR:basalt>)
    endforeach()
else()
    # LLVM 官方的 Linux 包（tools/toolchain.sh）：没有 libLLVM.so，静态链 LLVM 和 clang 的库（不混用包里的 libclang-cpp.so，
    # 免得进程里有两份 LLVM 的全局变量）；用包里的 CMake 包算依赖
    find_package(LLVM REQUIRED CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/llvm NO_DEFAULT_PATH)
    find_package(Clang REQUIRED CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/clang NO_DEFAULT_PATH)
    llvm_map_components_to_libnames(BASALT_LLVM_LIBS X86 passes coroutines instrumentation ipo coverage profiledata bitwriter irreader
                                    asmparser option frontendopenmp symbolize debuginfodwarf debuginfopdb)
    target_link_libraries(basalt PRIVATE clangFrontend clangCodeGen clangDriver clangSerialization clangSema clangAST clangLex clangBasic
                                         ${BASALT_LLVM_LIBS})
    target_link_options(basalt PRIVATE -fuse-ld=lld) # 包里的 lld：静态链几百个 .a，GNU ld 慢得多
endif()

if(BASALT_ASAN) # 预设 win-asan / linux-asan
    target_compile_options(basalt PRIVATE -fsanitize=address -fno-omit-frame-pointer)
    target_link_options(basalt PRIVATE -fsanitize=address)
    if(WIN32) # mingw 只有动态的 ASan 运行时：也拷到 exe 旁边
        add_custom_command(TARGET basalt POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different
                           ${BASALT_TOOLCHAIN_BIN}/libclang_rt.asan_dynamic-x86_64.dll $<TARGET_FILE_DIR:basalt>)
    endif()
endif()
