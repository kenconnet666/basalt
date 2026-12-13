# 链接前（Windows）：basalt.exe 正被跑着（编辑器开着的 basalt lsp、常驻进程）、basalt.dll 被它载着时链接器写不进去。
# Windows 允许给正在跑的程序、载着的 DLL 改名：先把它改个名，跑着的进程照旧用改了名的文件（插件看到 basalt.exe 变了会重启服务）；
# 没人跑着的当场删掉，删不掉的留到下次链接前再删。用法：cmake -DEXE=<basalt.exe> -P tools/unlock_exe.cmake
file(GLOB stale "${EXE}.old-*")
foreach(f IN LISTS stale)
    execute_process(COMMAND ${CMAKE_COMMAND} -E rm -f "${f}" RESULT_VARIABLE ignored ERROR_QUIET)
endforeach()
if(EXISTS "${EXE}")
    string(TIMESTAMP stamp "%Y%m%d%H%M%S")
    string(RANDOM LENGTH 6 salt)
    set(old "${EXE}.old-${stamp}-${salt}")
    file(RENAME "${EXE}" "${old}" RESULT renamed)
    if(renamed EQUAL 0)
        execute_process(COMMAND ${CMAKE_COMMAND} -E rm -f "${old}" RESULT_VARIABLE ignored ERROR_QUIET)
    endif()
endif()
