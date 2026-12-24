set(CEF_VERSION "156.0.35+gee5e2fa+chromium-156.0.8078.149")
set(CEF_SHA256 "97cfc0203daef493db706a177155d45ff086f6f34c6cf7dda9869c11f8cae663")
set(CEF_NAME "cef_binary_${CEF_VERSION}_linux64_minimal")

if(DEFINED ENV{XDG_CACHE_HOME})
  set(CEF_CACHE "$ENV{XDG_CACHE_HOME}/canvelis-build")
else()
  set(CEF_CACHE "$ENV{HOME}/.cache/canvelis-build")
endif()
set(CEF_ROOT "${CEF_CACHE}/${CEF_NAME}")

file(MAKE_DIRECTORY "${CEF_CACHE}")
file(LOCK "${CEF_CACHE}/lock" GUARD FILE)
if(NOT EXISTS "${CEF_ROOT}")
  string(REPLACE "+" "%2B" CEF_URL "https://cef-builds.spotifycdn.com/${CEF_NAME}.tar.xz")
  set(CEF_UNPACKED "${CEF_CACHE}/unpacked")
  message(STATUS "Downloading the web engine, 250 MB, once")
  file(DOWNLOAD "${CEF_URL}" "${CEF_CACHE}/cef.tar.xz" EXPECTED_HASH "SHA256=${CEF_SHA256}")
  file(REMOVE_RECURSE "${CEF_UNPACKED}")
  file(ARCHIVE_EXTRACT INPUT "${CEF_CACHE}/cef.tar.xz" DESTINATION "${CEF_UNPACKED}")
  find_program(STRIP_TOOL NAMES strip llvm-strip REQUIRED)
  execute_process(COMMAND "${STRIP_TOOL}" "${CEF_UNPACKED}/${CEF_NAME}/Release/libcef.so" COMMAND_ERROR_IS_FATAL ANY)
  file(RENAME "${CEF_UNPACKED}/${CEF_NAME}" "${CEF_ROOT}")
  file(REMOVE_RECURSE "${CEF_UNPACKED}" "${CEF_CACHE}/cef.tar.xz")
endif()

include(ExternalProject)
ExternalProject_Add(canvelis_web
  SOURCE_DIR "${CMAKE_CURRENT_LIST_DIR}"
  INSTALL_DIR "${CMAKE_BINARY_DIR}/web"
  CMAKE_ARGS
    -DCEF_ROOT=${CEF_ROOT}
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_CXX_COMPILER=${CMAKE_CXX_COMPILER}
    -DCMAKE_INSTALL_PREFIX=<INSTALL_DIR>
  BUILD_ALWAYS TRUE
)
add_dependencies(${BINARY_NAME} canvelis_web)
