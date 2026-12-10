# basalt 编译器（C++23，链 LLVM / clang 的库；docs/compiler.md）。用 CMakePresets.json 的预设配：build.ps1 / build.sh 就是调它们。
cmake_minimum_required(VERSION 3.28)
project(basalt LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

set(BASALT_LLVM_SDK "" CACHE PATH "LLVM / clang 的头文件和库：Windows 是 tools/toolchain.ps1 -Sdk 打出的目录，Linux 是 /usr/lib/llvm-23")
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
    foreach(dll libLLVM-23.dll libclang-cpp.dll libc++.dll libunwind.dll)
        add_custom_command(TARGET basalt POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different ${BASALT_TOOLCHAIN_BIN}/${dll} $<TARGET_FILE_DIR:basalt>)
    endforeach()
else()
    # apt.llvm.org 的 libclang-cpp 没装 -dev 时只有带版本号的 .so：按路径链
    file(GLOB BASALT_CLANG_CPP ${BASALT_LLVM_SDK}/lib/libclang-cpp.so*)
    list(GET BASALT_CLANG_CPP 0 BASALT_CLANG_CPP)
    target_link_libraries(basalt PRIVATE ${BASALT_CLANG_CPP} ${BASALT_LLVM_SDK}/lib/libLLVM.so)
    set_target_properties(basalt PROPERTIES BUILD_RPATH ${BASALT_LLVM_SDK}/lib)
endif()

if(BASALT_ASAN)
    target_compile_options(basalt PRIVATE -fsanitize=address -fno-omit-frame-pointer)
    target_link_options(basalt PRIVATE -fsanitize=address)
endif()
