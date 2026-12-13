# basalt 的 C++ 薄层（docs/compiler.md 第 1 节；用户 2026-12-12 定删掉 C++ 版的前端、检查器、后端，只留这层）：
# llvm-c 没有的几样包成 C 函数（include/basalt.h，实现在 native/），编成 basalt.dll / libbasalt.so，自举的编译器（selfhost/）载它。
# 编译器本身是 basalt 写的：build.ps1 / build.sh 先编这个库，再用种子（上一次编好的 basalt，tools/seed.ps1）编 selfhost/。
cmake_minimum_required(VERSION 3.28)
project(basalt LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

set(BASALT_LLVM_SDK "" CACHE PATH "LLVM 的头文件和库：Windows 是 tools/toolchain.ps1 -Sdk 打出的目录，Linux 是 tools/toolchain.sh 装的官方包")
option(BASALT_ASAN "debug 档开 AddressSanitizer" OFF)
if(NOT BASALT_LLVM_SDK)
    message(FATAL_ERROR "BASALT_LLVM_SDK 没设：用 cmake --preset win-debug / linux-debug（见 CMakePresets.json）")
endif()

file(GLOB BASALT_SOURCES CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/native/*.cpp)
add_library(basalt_lib SHARED ${BASALT_SOURCES})
set_target_properties(basalt_lib PROPERTIES OUTPUT_NAME basalt POSITION_INDEPENDENT_CODE ON CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN ON)
target_compile_definitions(basalt_lib PRIVATE BASALT_BUILDING_LIB)
target_include_directories(basalt_lib PRIVATE ${CMAKE_SOURCE_DIR}/native ${CMAKE_SOURCE_DIR}/include)
target_include_directories(basalt_lib SYSTEM PRIVATE ${BASALT_LLVM_SDK}/include)
# 和 LLVM 一致：不用 RTTI、不用异常
target_compile_options(basalt_lib PRIVATE -fno-rtti -fno-exceptions -Wall -Wextra -Werror -Wno-unused-parameter)

if(WIN32)
    set_target_properties(basalt_lib PROPERTIES PREFIX "") # basalt.dll（mingw 默认加 lib）
    # llvm-mingw 只带 DLL：导入库是 tools/toolchain.ps1 -Sdk 从 DLL 生成的
    target_link_libraries(basalt_lib PRIVATE ${BASALT_LLVM_SDK}/lib/libLLVM-23.dll.a)
    # 编辑器开着 basalt lsp 时它载着 basalt.dll：链接前改个名再写（tools/unlock_exe.cmake）
    add_custom_command(TARGET basalt_lib PRE_LINK COMMAND ${CMAKE_COMMAND} -DEXE=$<TARGET_FILE:basalt_lib> -P ${CMAKE_SOURCE_DIR}/tools/unlock_exe.cmake VERBATIM)
    # basalt.exe（自举的编译器，编到同一个目录）要的几个 DLL 拷过来：直接跑、调试器里起都找得到
    get_filename_component(BASALT_TOOLCHAIN_BIN ${CMAKE_CXX_COMPILER} DIRECTORY)
    foreach(dll libLLVM-23.dll libc++.dll libunwind.dll)
        add_custom_command(TARGET basalt_lib POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different ${BASALT_TOOLCHAIN_BIN}/${dll} $<TARGET_FILE_DIR:basalt_lib>)
    endforeach()
elseif(APPLE)
    enable_language(C) # LLVM 的 CMake 包在 macOS 上要查 C 的头文件（FindLibEdit 的 check_include_file）
    # LLVM 官方的 macOS 包同 Linux 的：静态链 LLVM 的库（libbasalt.dylib）；ld64 没有版本脚本，用 -u 把绑定用到的 LLVM C 接口链进来
    # （C 的符号在 Mach-O 里前面多一个下划线），符号照默认的都露出（自举的编译器按名字取）
    find_package(LLVM REQUIRED CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/llvm NO_DEFAULT_PATH)
    llvm_map_components_to_libnames(BASALT_LLVM_LIBS X86 AArch64 passes coroutines instrumentation ipo coverage profiledata bitwriter irreader
                                    asmparser frontendopenmp symbolize debuginfodwarf debuginfopdb orcjit)
    target_link_libraries(basalt_lib PRIVATE ${BASALT_LLVM_LIBS})
    file(STRINGS ${CMAKE_SOURCE_DIR}/native/llvm_c_symbols.txt BASALT_LLVM_C)
    list(TRANSFORM BASALT_LLVM_C PREPEND "LINKER:-u,_")
    target_link_options(basalt_lib PRIVATE ${BASALT_LLVM_C})
else()
    # LLVM 官方的 Linux 包（tools/toolchain.sh）没有 libLLVM.so：静态链 LLVM 的库；用包里的 CMake 包算依赖
    find_package(LLVM REQUIRED CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/llvm NO_DEFAULT_PATH)
    llvm_map_components_to_libnames(BASALT_LLVM_LIBS X86 AArch64 passes coroutines instrumentation ipo coverage profiledata bitwriter irreader
                                    asmparser frontendopenmp symbolize debuginfodwarf debuginfopdb orcjit)
    target_link_libraries(basalt_lib PRIVATE ${BASALT_LLVM_LIBS})
    target_link_options(basalt_lib PRIVATE -fuse-ld=lld) # 包里的 lld：静态链几百个 .a，GNU ld 慢得多
    # 库露出 basalt.h 的函数和自举的编译器用到的 LLVM C 接口（selfhost/codegen/llvm.bsl 照名字取；Windows 上它们在 libLLVM-23.dll 里）：
    # tools/gen_llvm_c.py 写的 native/llvm_c_symbols.txt 每个加 --undefined（静态库里没人引用的不链进来），
    # 版本脚本只露出 bs_* 和 LLVM*，别的（静态链进来的 C++ 符号）都藏起来
    file(STRINGS ${CMAKE_SOURCE_DIR}/native/llvm_c_symbols.txt BASALT_LLVM_C)
    list(TRANSFORM BASALT_LLVM_C PREPEND "LINKER:--undefined=")
    target_link_options(basalt_lib PRIVATE ${BASALT_LLVM_C} LINKER:--version-script=${CMAKE_SOURCE_DIR}/native/basalt_lib.map)
endif()

if(BASALT_ASAN) # 预设 win-asan / linux-asan
    target_compile_options(basalt_lib PRIVATE -fsanitize=address -fno-omit-frame-pointer)
    target_link_options(basalt_lib PRIVATE -fsanitize=address)
endif()
