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

# 编译器的代码编一次（OBJECT 库），可执行文件 basalt 和 C 接口的库 basalt_lib（include/basalt.h，basalt.dll / libbasalt.so）都用它
file(GLOB_RECURSE BASALT_SOURCES CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/compiler/*.cpp)
list(REMOVE_ITEM BASALT_SOURCES ${CMAKE_SOURCE_DIR}/compiler/main.cpp)
add_library(basalt_obj OBJECT ${BASALT_SOURCES})
# 库只露出 basalt.h 里标了 BASALT_API 的（Linux 默认全露出）；进 .so 的代码要能重定位
set_target_properties(basalt_obj PROPERTIES POSITION_INDEPENDENT_CODE ON CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN ON)
target_include_directories(basalt_obj PUBLIC ${CMAKE_SOURCE_DIR}/compiler)
target_include_directories(basalt_obj SYSTEM PUBLIC ${BASALT_LLVM_SDK}/include)
# 和 LLVM 一致：不用 RTTI、不用异常
target_compile_options(basalt_obj PUBLIC -fno-rtti -fno-exceptions -Wall -Wextra -Werror -Wno-unused-parameter)
add_executable(basalt ${CMAKE_SOURCE_DIR}/compiler/main.cpp)
target_link_libraries(basalt PRIVATE basalt_obj) # 直接链 OBJECT 库：带上它的目标文件和编译选项
# C++ 版是引导用的第 0 级（basalt-stage0）：build.ps1 / build.sh 拿它编 selfhost/，编出来的才是 basalt（第十三批“自举”）
set_target_properties(basalt PROPERTIES OUTPUT_NAME basalt-stage0)
add_library(basalt_lib SHARED)
target_link_libraries(basalt_lib PRIVATE basalt_obj)
set_target_properties(basalt_lib PROPERTIES OUTPUT_NAME basalt)
if(WIN32)
    set_target_properties(basalt_lib PROPERTIES PREFIX "") # basalt.dll（mingw 默认加 lib）
endif()

if(WIN32)
    # llvm-mingw 只带 DLL：导入库是 tools/toolchain.ps1 -Sdk 从 DLL 生成的
    foreach(t basalt basalt_lib)
        target_link_libraries(${t} PRIVATE ${BASALT_LLVM_SDK}/lib/libclang-cpp.dll.a ${BASALT_LLVM_SDK}/lib/libLLVM-23.dll.a psapi)
    endforeach()
    # 运行时要的几个 DLL 拷到 exe 旁边（直接跑、调试器里起都找得到）
    get_filename_component(BASALT_TOOLCHAIN_BIN ${CMAKE_CXX_COMPILER} DIRECTORY)
    # 编辑器的 basalt lsp 开着时 basalt.exe 和它载进来的 basalt.dll 被占着：链接前改个名再写（tools/unlock_exe.cmake）
    foreach(t basalt basalt_lib)
        add_custom_command(TARGET ${t} PRE_LINK COMMAND ${CMAKE_COMMAND} -DEXE=$<TARGET_FILE:${t}> -P ${CMAKE_SOURCE_DIR}/tools/unlock_exe.cmake VERBATIM)
    endforeach()
    foreach(dll libLLVM-23.dll libclang-cpp.dll libc++.dll libunwind.dll)
        add_custom_command(TARGET basalt POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different ${BASALT_TOOLCHAIN_BIN}/${dll} $<TARGET_FILE_DIR:basalt>)
    endforeach()
else()
    # LLVM 官方的 Linux 包（tools/toolchain.sh）：没有 libLLVM.so，静态链 LLVM 和 clang 的库（不混用包里的 libclang-cpp.so，
    # 免得进程里有两份 LLVM 的全局变量）；用包里的 CMake 包算依赖
    find_package(LLVM REQUIRED CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/llvm NO_DEFAULT_PATH)
    find_package(Clang REQUIRED CONFIG PATHS ${BASALT_LLVM_SDK}/lib/cmake/clang NO_DEFAULT_PATH)
    llvm_map_components_to_libnames(BASALT_LLVM_LIBS X86 passes coroutines instrumentation ipo coverage profiledata bitwriter irreader
                                    asmparser option frontendopenmp symbolize debuginfodwarf debuginfopdb orcjit)
    foreach(t basalt basalt_lib)
        target_link_libraries(${t} PRIVATE clangFrontend clangCodeGen clangDriver clangSerialization clangSema clangAST clangLex clangBasic
                                           ${BASALT_LLVM_LIBS})
        target_link_options(${t} PRIVATE -fuse-ld=lld) # 包里的 lld：静态链几百个 .a，GNU ld 慢得多
    endforeach()
    # 库露出 basalt.h 的函数和自举的编译器用到的 LLVM C 接口（selfhost/codegen/llvm.bsl 照名字取；Windows 上它们在 libLLVM-23.dll 里，
    # Linux 的官方包没有 libLLVM.so）：tools/gen_llvm_c.py 写的 compiler/capi/llvm_c_symbols.txt 每个加 --undefined（静态库里没人引用的不链进来），
    # 版本脚本只露出 bs_* 和 LLVM*，别的（静态链进来的 C++ 符号）都藏起来
    file(STRINGS ${CMAKE_SOURCE_DIR}/compiler/capi/llvm_c_symbols.txt BASALT_LLVM_C)
    list(TRANSFORM BASALT_LLVM_C PREPEND "LINKER:--undefined=")
    target_link_options(basalt_lib PRIVATE ${BASALT_LLVM_C} LINKER:--version-script=${CMAKE_SOURCE_DIR}/compiler/capi/basalt_lib.map)
endif()

if(BASALT_ASAN) # 预设 win-asan / linux-asan
    target_compile_options(basalt_obj PUBLIC -fsanitize=address -fno-omit-frame-pointer)
    target_link_options(basalt PRIVATE -fsanitize=address)
    target_link_options(basalt_lib PRIVATE -fsanitize=address)
    if(WIN32) # mingw 只有动态的 ASan 运行时：也拷到 exe 旁边
        add_custom_command(TARGET basalt POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different
                           ${BASALT_TOOLCHAIN_BIN}/libclang_rt.asan_dynamic-x86_64.dll $<TARGET_FILE_DIR:basalt>)
    endif()
endif()
