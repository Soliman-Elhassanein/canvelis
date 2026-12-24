cmake_minimum_required(VERSION 3.21)
project(canvelis_web LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
list(APPEND CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)
ADD_LOGICAL_TARGET("libcef_lib" "${CEF_LIB_DEBUG}" "${CEF_LIB_RELEASE}")

add_executable(canvelis_web canvelis_web.cc)
SET_EXECUTABLE_TARGET_PROPERTIES(canvelis_web)
target_link_libraries(canvelis_web libcef_lib libcef_dll_wrapper ${CEF_STANDARD_LIBS} rt)
set_target_properties(canvelis_web PROPERTIES INSTALL_RPATH "$ORIGIN" BUILD_WITH_INSTALL_RPATH TRUE)

install(TARGETS canvelis_web RUNTIME DESTINATION .)
install(PROGRAMS
  "${CEF_ROOT}/Release/libcef.so"
  "${CEF_ROOT}/Release/libvk_swiftshader.so"
  "${CEF_ROOT}/Release/libvulkan.so.1"
  DESTINATION .)
install(FILES
  "${CEF_ROOT}/Release/v8_context_snapshot.bin"
  "${CEF_ROOT}/Release/vk_swiftshader_icd.json"
  "${CEF_ROOT}/Resources/chrome_100_percent.pak"
  "${CEF_ROOT}/Resources/chrome_200_percent.pak"
  "${CEF_ROOT}/Resources/icudtl.dat"
  "${CEF_ROOT}/Resources/resources.pak"
  "${CEF_ROOT}/LICENSE.txt"
  "${CEF_ROOT}/CREDITS.html"
  DESTINATION .)
install(FILES "${CEF_ROOT}/Resources/locales/en-US.pak" DESTINATION locales)
