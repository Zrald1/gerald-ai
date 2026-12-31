# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(gerald_overlay LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "gerald_overlay")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd4100)
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the hook/build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)

# === Gerald local computer tools (Python MCP daemon) ===
# The Dart side resolves `data/tools/gerald_mcp_server.py` next to the
# executable in release builds (see lib/agent/mcp_tool_runtime.dart), so the
# whole `tools/` tree is bundled under `data/tools/` here.
set(GERALD_TOOLS_SOURCE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../tools")
set(GERALD_TOOLS_DEST_DIR "${INSTALL_BUNDLE_DATA_DIR}/tools")
if(EXISTS "${GERALD_TOOLS_SOURCE_DIR}")
  # Fully re-copy on each build so removed modules do not linger in the bundle.
  install(CODE "
    file(REMOVE_RECURSE \"${GERALD_TOOLS_DEST_DIR}\")
    " COMPONENT Runtime)
  install(DIRECTORY "${GERALD_TOOLS_SOURCE_DIR}/"
    DESTINATION "${GERALD_TOOLS_DEST_DIR}"
    COMPONENT Runtime
    PATTERN "__pycache__" EXCLUDE
    PATTERN ".venv" EXCLUDE
    PATTERN ".pytest_cache" EXCLUDE
    PATTERN "tests" EXCLUDE
    PATTERN "*.pyc" EXCLUDE
    PATTERN "*.pyo" EXCLUDE
    PATTERN "*.jsonl" EXCLUDE
    PATTERN "*.log" EXCLUDE)
endif()

# === Gerald browser extension (MV3, load-unpacked) ===
# The extension is shipped beside the Python daemon so the user can point
# Chrome/Edge at `data/browser_extension/` via "Load unpacked". The pairing
# token is NOT bundled here: the Python bridge generates it locally at runtime.
set(GERALD_BROWSER_EXTENSION_SOURCE_DIR
  "${CMAKE_CURRENT_SOURCE_DIR}/../browser_extension")
set(GERALD_BROWSER_EXTENSION_DEST_DIR
  "${INSTALL_BUNDLE_DATA_DIR}/browser_extension")
if(EXISTS "${GERALD_BROWSER_EXTENSION_SOURCE_DIR}")
  # Fully re-copy on each build so removed scripts do not linger in the bundle.
  install(CODE "
    file(REMOVE_RECURSE \"${GERALD_BROWSER_EXTENSION_DEST_DIR}\")
    " COMPONENT Runtime)
  install(DIRECTORY "${GERALD_BROWSER_EXTENSION_SOURCE_DIR}/"
    DESTINATION "${GERALD_BROWSER_EXTENSION_DEST_DIR}"
    COMPONENT Runtime
    PATTERN "__pycache__" EXCLUDE
    PATTERN ".git" EXCLUDE
    PATTERN "node_modules" EXCLUDE
    PATTERN ".pytest_cache" EXCLUDE
    PATTERN "test" EXCLUDE
    PATTERN "tests" EXCLUDE
    PATTERN "*.pyc" EXCLUDE
    PATTERN "*.pyo" EXCLUDE
    PATTERN "*.map" EXCLUDE
    PATTERN "*.log" EXCLUDE
    PATTERN "*.jsonl" EXCLUDE
    PATTERN ".DS_Store" EXCLUDE)
endif()

# === Gerald local speech-to-text (TinyASR native bridge) ===
# `tools/tinyasr_bridge` is a Rust cdylib wrapping the pinned TinyASR C API (see its README). Build
# it with `cargo build --release` in that directory; the app loads `gerald_tinyasr_bridge.dll` with
# dart:ffi from beside `gerald_overlay.exe`. The DLL is OPTIONAL: it is installed only when a
# prebuilt copy exists, so an AssemblyAI-only build/run never fails on a missing Rust toolchain.
# Selecting TinyASR local in settings without the DLL reports a clear error instead.
set(GERALD_TINYASR_BRIDGE_DIR
  "${CMAKE_CURRENT_SOURCE_DIR}/../tools/tinyasr_bridge")
set(GERALD_TINYASR_BRIDGE_DLL_CANDIDATES
  "${GERALD_TINYASR_BRIDGE_DIR}/target/x86_64-pc-windows-msvc/release/gerald_tinyasr_bridge.dll"
  "${GERALD_TINYASR_BRIDGE_DIR}/target/release/gerald_tinyasr_bridge.dll")
set(GERALD_TINYASR_BRIDGE_DLL "")
foreach(CANDIDATE IN LISTS GERALD_TINYASR_BRIDGE_DLL_CANDIDATES)
  if(EXISTS "${CANDIDATE}")
    set(GERALD_TINYASR_BRIDGE_DLL "${CANDIDATE}")
    break()
  endif()
endforeach()
if(GERALD_TINYASR_BRIDGE_DLL)
  message(STATUS "TinyASR bridge: installing ${GERALD_TINYASR_BRIDGE_DLL}")
  install(FILES "${GERALD_TINYASR_BRIDGE_DLL}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
else()
  message(STATUS
    "TinyASR bridge: no prebuilt gerald_tinyasr_bridge.dll found; "
    "local STT stays unavailable (AssemblyAI cloud is unaffected). "
    "Build it with `cargo build --release` in tools/tinyasr_bridge.")
endif()
