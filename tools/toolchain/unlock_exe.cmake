# 链接或复制前（Windows）：basalt.exe 正被跑着（编辑器开着的 basalt lsp、常驻进程）、basalt.dll / mimalloc.dll 被它载着时写不进去。
# Windows 允许给正在跑的程序、载着的 DLL 改名：先把它改个名，跑着的进程照旧用改了名的文件（插件看到 basalt.exe 变了会重启服务）；
# 没人跑着的当场删掉，删不掉的留到下次再删。
# 用法：cmake -DEXE=<要写的文件> -P tools/toolchain/unlock_exe.cmake（链接前）；
#       cmake -DSRC=<源文件> -DEXE=<目标> -P tools/toolchain/unlock_exe.cmake（复制：和源文件一样就不动，不一样先改名再复制）
file(TO_CMAKE_PATH "${EXE}" EXE) # build.ps1 给的是反斜杠的路径：不换的话下面的 GLOB 一个也匹配不上，旧文件越攒越多（2026-12-21 攒了 263 个、5.4 GB）
file(GLOB stale "${EXE}.old-*")
foreach(f IN LISTS stale)
    execute_process(COMMAND ${CMAKE_COMMAND} -E rm -f "${f}" RESULT_VARIABLE ignored ERROR_QUIET)
endforeach()
if(DEFINED SRC AND EXISTS "${EXE}")
    file(SHA256 "${SRC}" src_hash)
    file(SHA256 "${EXE}" exe_hash)
    if(src_hash STREQUAL exe_hash)
        return()
    endif()
endif()
if(EXISTS "${EXE}")
    string(TIMESTAMP stamp "%Y%m%d%H%M%S")
    string(RANDOM LENGTH 6 salt)
    set(old "${EXE}.old-${stamp}-${salt}")
    file(RENAME "${EXE}" "${old}" RESULT renamed)
    if(renamed EQUAL 0)
        execute_process(COMMAND ${CMAKE_COMMAND} -E rm -f "${old}" RESULT_VARIABLE ignored ERROR_QUIET)
    endif()
endif()
if(DEFINED SRC)
    file(COPY_FILE "${SRC}" "${EXE}")
endif()
