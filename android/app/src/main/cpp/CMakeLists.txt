# The JNI glue between the app and leaf-ffi. libleaf.so and libleafgo.so are
# prebuilt by build-native.sh into src/main/jniLibs/<abi>/, with the headers
# in include/.
cmake_minimum_required(VERSION 3.22.1)
project(pluginlab C)

set(JNILIBS ${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI})
add_library(leaf SHARED IMPORTED)
set_target_properties(leaf PROPERTIES IMPORTED_LOCATION ${JNILIBS}/libleaf.so)
add_library(leafgo SHARED IMPORTED)
set_target_properties(leafgo PROPERTIES IMPORTED_LOCATION ${JNILIBS}/libleafgo.so)

add_library(pluginlab SHARED pluginlab.c)
target_include_directories(pluginlab PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/include)
target_link_libraries(pluginlab leaf leafgo log)
