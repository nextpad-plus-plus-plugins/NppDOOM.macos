cmake_minimum_required(VERSION 3.20)
project(NppDOOM VERSION 1.0.0 LANGUAGES C CXX OBJCXX)

set(CMAKE_C_STANDARD 17)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes)
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

# ── MJDOOM engine: its own dylib, dlopen'd per session (Doom keeps its state
#    in globals; a fresh module per run restores restartability, as the
#    Windows build gets from reloading MJDOOM.dll). ──
file(GLOB MJDOOM_SOURCES engine/mjdoom/*.c)
add_library(MJDOOM SHARED ${MJDOOM_SOURCES})
target_include_directories(MJDOOM PRIVATE engine/mjdoom)
target_compile_definitions(MJDOOM PRIVATE MJDOOM)
target_compile_options(MJDOOM PRIVATE
    "-include${CMAKE_SOURCE_DIR}/engine/mjdoom/mj_crt.h"
    -Wno-deprecated-declarations)
set_target_properties(MJDOOM PROPERTIES PREFIX "" SUFFIX ".dylib")

# exported MJ_* API only
target_link_options(MJDOOM PRIVATE
    "-Wl,-exported_symbol,_MJ_GetApiVersion"
    "-Wl,-exported_symbol,_MJ_Create"
    "-Wl,-exported_symbol,_MJ_Tick"
    "-Wl,-exported_symbol,_MJ_PostKey")

# ── the plugin ──
add_library(NppDOOM SHARED src/NppDOOM.mm src/rasterizer.cc)
target_include_directories(NppDOOM PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE} src engine)
target_link_libraries(NppDOOM PRIVATE "-framework Cocoa")
target_compile_options(NppDOOM PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(NppDOOM PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(NppDOOM PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/NppDOOM")
install(TARGETS NppDOOM MJDOOM LIBRARY DESTINATION "${PLUGIN_INSTALL_DIR}")
install(FILES resources/freedoom1.wad resources/COPYING.txt resources/CREDITS.txt
        DESTINATION "${PLUGIN_INSTALL_DIR}/freedoom")
