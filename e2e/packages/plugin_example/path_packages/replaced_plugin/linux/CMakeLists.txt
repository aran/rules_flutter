# The library rules_flutter would generate from this plugin's C++ cannot be
# built: the plugin ships a library its CMake build makes.
cmake_minimum_required(VERSION 3.10)
set(PROJECT_NAME "replaced_plugin")
project(${PROJECT_NAME} LANGUAGES CXX)
add_library(${PROJECT_NAME}_plugin SHARED "replaced_plugin.cc")
set(replaced_plugin_bundled_libraries "${CMAKE_CURRENT_BINARY_DIR}/libnative.so" PARENT_SCOPE)
