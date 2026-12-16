cmake_minimum_required(VERSION 3.14)
project(ggwave LANGUAGES CXX)

option(GGWAVE_APPLE_STATIC "Build ggwave as a static library for Apple embedding" OFF)

if(GGWAVE_APPLE_STATIC)
  add_library(ggwave STATIC
    src/ggwave.cpp
  )
else()
  add_library(ggwave SHARED
    src/ggwave.cpp
  )
endif()

target_include_directories(ggwave PUBLIC
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
  "${CMAKE_CURRENT_SOURCE_DIR}/src"
)

target_compile_features(ggwave PRIVATE cxx_std_17)

target_compile_definitions(ggwave
  PUBLIC
    GGWAVE_SHARED
  PRIVATE
    GGWAVE_BUILD
    _CRT_SECURE_NO_WARNINGS
)

if(MSVC)
  target_compile_options(ggwave PRIVATE /EHsc $<$<CONFIG:Release,Profile>:/O2>)
else()
  target_compile_options(ggwave PRIVATE -O2)
endif()

if(APPLE)
  set_target_properties(ggwave PROPERTIES
    MACOSX_RPATH ON
    INSTALL_NAME_DIR "@rpath"
  )
endif()

if(ANDROID)
  target_link_libraries(ggwave PRIVATE m)
endif()
