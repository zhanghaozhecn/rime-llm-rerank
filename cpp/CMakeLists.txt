cmake_minimum_required(VERSION 3.16)
project(rime_llm LANGUAGES C CXX)

set(LLAMA_ROOT "D:/llama.cpp-mirror" CACHE PATH "llama.cpp mirror root")

# llm_ctx_common.h 与源码仓副本逐字节一致（相邻源码仓存在时校验）
set(_ctx_common_src "${CMAKE_CURRENT_SOURCE_DIR}/../../rime-llm-ime/librime/src/rime/gear/llm_ctx_common.h")
if(EXISTS "${_ctx_common_src}")
    file(SHA1 "${_ctx_common_src}" _ctx_sha_src)
    file(SHA1 "${CMAKE_CURRENT_SOURCE_DIR}/llm_ctx_common.h" _ctx_sha_pk)
    if(NOT _ctx_sha_src STREQUAL _ctx_sha_pk)
        message(FATAL_ERROR "llm_ctx_common.h differs from source repo copy")
    endif()
endif()

# Lua 5.4 source (embedded, in lua/ subdirectory)
file(GLOB LUA_SRCS "${CMAKE_CURRENT_SOURCE_DIR}/lua/l*.c")
list(FILTER LUA_SRCS EXCLUDE REGEX "lua\\.c$")
list(FILTER LUA_SRCS EXCLUDE REGEX "luac\\.c$")

add_library(rime_llm SHARED rime_llm.cpp ngram.cpp llm_beam.cc llm_dict_lex.cc llm_algebra.cc ${LUA_SRCS})

target_include_directories(rime_llm PRIVATE
    "${LLAMA_ROOT}/include"
    "${LLAMA_ROOT}/ggml/include"
    "${LLAMA_ROOT}/common"
    "${CMAKE_CURRENT_SOURCE_DIR}/lua"
    "${CMAKE_CURRENT_SOURCE_DIR}"
)

target_compile_definitions(rime_llm PRIVATE LUA_USE_WINDOWS)

# Link llama.cpp static libs（build/ = /MD 动态运行时，与插件 /MD 一致；
# build-mt 是 /MT——源码版 librime 用，插件链它必 LNK2038 运行时不匹配。
# 2026-12-14：build/ 已随 mirror LLAMA_MAX_SEQ 256→1024 重编，池 768 可用）
add_library(llama_cpu STATIC IMPORTED)
set_target_properties(llama_cpu PROPERTIES
    IMPORTED_LOCATION "${LLAMA_ROOT}/build/src/Release/llama.lib"
)
add_library(ggml_cpu STATIC IMPORTED)
set_target_properties(ggml_cpu PROPERTIES
    IMPORTED_LOCATION "${LLAMA_ROOT}/build/ggml/src/Release/ggml.lib"
)
add_library(ggml_base STATIC IMPORTED)
set_target_properties(ggml_base PROPERTIES
    IMPORTED_LOCATION "${LLAMA_ROOT}/build/ggml/src/Release/ggml-base.lib"
)
add_library(ggml_cpu_impl STATIC IMPORTED)
set_target_properties(ggml_cpu_impl PROPERTIES
    IMPORTED_LOCATION "${LLAMA_ROOT}/build/ggml/src/Release/ggml-cpu.lib"
)

target_link_libraries(rime_llm PRIVATE
    llama_cpu ggml_cpu ggml_base ggml_cpu_impl
)

if(MSVC)
    target_compile_options(rime_llm PRIVATE /O2 /arch:AVX2 /utf-8)
    target_link_options(rime_llm PRIVATE /OPT:REF /OPT:ICF)
    set_target_properties(rime_llm PROPERTIES SUFFIX ".dll" PREFIX "")
    # Post-build: copy DLL to cpp/user/
    add_custom_command(TARGET rime_llm POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "$<TARGET_FILE:rime_llm>"
            "${CMAKE_SOURCE_DIR}/../user/rime_llm.dll"
    )

    # Thread count sweep benchmark (用户 cpu_cores 实测工具；重排效果研究评测器
    # sim_rerank/test_core/bench_sweep2/bench_single_char 已迁研究库
    # ..\llm-rerank-research\cpp\（同级研究库，构建产物在其 build_sim\），2026-09-02)
    # 本仓库构建树 = cpp\build\（2026-09-30 重组后改名，原 build_sim 名字留给研究库）
    add_executable(bench_thr bench_threads.cpp)
    target_include_directories(bench_thr PRIVATE
        "${LLAMA_ROOT}/include"
        "${LLAMA_ROOT}/ggml/include"
        "${LLAMA_ROOT}/common"
    )
    target_link_libraries(bench_thr PRIVATE
        llama_cpu ggml_cpu ggml_base ggml_cpu_impl
    )
    target_compile_options(bench_thr PRIVATE /O2 /arch:AVX2 /utf-8 /std:c++17)

    # GPU production DLL (CUDA backend, same layered algorithm as CPU)
    add_library(rime_llm_cuda SHARED rime_llm_cuda.cpp ${LUA_SRCS})
    target_include_directories(rime_llm_cuda PRIVATE
        "${LLAMA_ROOT}/include" "${LLAMA_ROOT}/ggml/include" "${LLAMA_ROOT}/common" "${CMAKE_CURRENT_SOURCE_DIR}/lua" "${CMAKE_CURRENT_SOURCE_DIR}")
    target_compile_definitions(rime_llm_cuda PRIVATE LUA_USE_WINDOWS)
    target_link_libraries(rime_llm_cuda PRIVATE
        "${LLAMA_CUDA_ROOT}/src/llama.lib"
        "${LLAMA_CUDA_ROOT}/ggml/src/ggml.lib"
        "${LLAMA_CUDA_ROOT}/ggml/src/ggml-base.lib"
        "${LLAMA_CUDA_ROOT}/ggml/src/ggml-cpu.lib"
        "${LLAMA_CUDA_ROOT}/ggml/src/ggml-cuda/ggml-cuda.lib")
    target_compile_options(rime_llm_cuda PRIVATE /O2 /arch:AVX2 /utf-8)
    set_target_properties(rime_llm_cuda PROPERTIES SUFFIX ".dll" PREFIX "")
    add_custom_command(TARGET rime_llm_cuda POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "$<TARGET_FILE:rime_llm_cuda>"
            "${CMAKE_SOURCE_DIR}/../user/rime_llm_cuda.dll"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${LLAMA_CUDA_ROOT}/bin/ggml.dll"
            "$<TARGET_FILE_DIR:rime_llm_cuda>/ggml.dll"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${LLAMA_CUDA_ROOT}/bin/ggml-base.dll"
            "$<TARGET_FILE_DIR:rime_llm_cuda>/ggml-base.dll"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${LLAMA_CUDA_ROOT}/bin/ggml-cpu.dll"
            "$<TARGET_FILE_DIR:rime_llm_cuda>/ggml-cpu.dll"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${LLAMA_CUDA_ROOT}/bin/ggml-cuda.dll"
            "$<TARGET_FILE_DIR:rime_llm_cuda>/ggml-cuda.dll"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${LLAMA_CUDA_ROOT}/bin/llama.dll"
            "$<TARGET_FILE_DIR:rime_llm_cuda>/llama.dll")
endif()
