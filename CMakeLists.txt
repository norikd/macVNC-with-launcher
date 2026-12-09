cmake_minimum_required(VERSION 3.18)
# Optimise by default: the server touches every pixel of every captured frame.
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()
project(macVNC VERSION 0.1.0 LANGUAGES C)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
if(CMAKE_GENERATOR MATCHES "Unix Makefiles|Ninja")
# some LSP servers expect compile_commands.json in the project root
add_custom_target(
    macvnc-copy-compile-commands ALL
    ${CMAKE_COMMAND} -E copy_if_different
        ${CMAKE_BINARY_DIR}/compile_commands.json
        ${CMAKE_CURRENT_SOURCE_DIR}
    )
endif(CMAKE_GENERATOR MATCHES "Unix Makefiles|Ninja")

#
# Dependencies
#
find_package(LibVNCServer REQUIRED)
find_package(Threads REQUIRED)
find_library(CARBON_LIBRARY Carbon REQUIRED)
find_library(IOKIT_LIBRARY IOKit REQUIRED)
find_library(SCREEN_CAPTURE_KIT ScreenCaptureKit REQUIRED)
find_library(CORE_MEDIA CoreMedia)
find_library(CORE_VIDEO CoreVideo)
find_library(FOUNDATION Foundation)
find_library(APPKIT AppKit REQUIRED)
find_library(SECURITY Security REQUIRED)

set(APP ${CMAKE_CURRENT_BINARY_DIR}/${PROJECT_NAME}.app)

#
# The server: a plain command-line executable inside the app bundle. It is run
# from Terminal, by hand or by the launcher, so that Terminal's privacy
# permissions apply to it.
#
set(SERVER_SOURCES
    src/ScreenCapturer.h
    src/ScreenCapturer.m
    src/mac.m
    src/ard.h
    src/ard.m
)
add_executable(macvnc-server ${SERVER_SOURCES})
set_target_properties(macvnc-server PROPERTIES RUNTIME_OUTPUT_DIRECTORY ${APP}/Contents/Helpers)
find_package(ZLIB REQUIRED)
target_link_libraries(macvnc-server LibVNCServer::vncserver ZLIB::ZLIB ${CMAKE_THREAD_LIBS_INIT} ${CARBON_LIBRARY} ${IOKIT_LIBRARY}
  ${SCREEN_CAPTURE_KIT}
  ${CORE_MEDIA}
  ${CORE_VIDEO}
  ${FOUNDATION}
  ${APPKIT})

#
# The clickable app: a settings window that starts the server in Terminal.
#
set(LAUNCHER_SOURCES
    src/launcher/main.m
    src/icon.icns
)
set(MACOSX_BUNDLE_GUI_IDENTIFIER net.christianbeier.macVNC)
set(MACOSX_BUNDLE_BUNDLE_NAME ${PROJECT_NAME})
set(MACOSX_BUNDLE_COPYRIGHT "© 2024 Christian Beier (macvnc@christianbeier.net)")
set(MACOSX_BUNDLE_SHORT_VERSION_STRING ${PROJECT_VERSION})
# The bundle version is the git commit, shown in the window's footer. CMake re-runs
# after every commit or checkout (they append to .git/logs/HEAD) to keep it current.
set(MACOSX_BUNDLE_BUNDLE_VERSION "")
find_package(Git QUIET)
if(GIT_FOUND AND EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/.git/logs/HEAD)
  execute_process(COMMAND ${GIT_EXECUTABLE} rev-parse --short=8 HEAD
                  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
                  OUTPUT_VARIABLE MACOSX_BUNDLE_BUNDLE_VERSION
                  OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/.git/logs/HEAD)
endif()
set(MACOSX_BUNDLE_ICON_FILE icon.icns)
set_source_files_properties(src/icon.icns PROPERTIES MACOSX_PACKAGE_LOCATION Resources)

add_executable(${PROJECT_NAME} MACOSX_BUNDLE ${LAUNCHER_SOURCES})
target_compile_options(${PROJECT_NAME} PRIVATE -fobjc-arc)
target_link_libraries(${PROJECT_NAME} LibVNCServer::vncserver ${APPKIT} ${SECURITY} ${FOUNDATION})
add_dependencies(${PROJECT_NAME} macvnc-server)

#
# Install, i.e. finalise bundle
#
set(DIRS "")   # directories to search for prerequisites
INSTALL(CODE "
set(BU_CHMOD_BUNDLE_ITEMS ON) # as per https://cmake.org/Bug/view.php?id=13833
include(BundleUtilities)
fixup_bundle(\"${APP}\"   \"\"   \"${DIRS}\")
   " COMPONENT Runtime)
# Not the bundle root: codesign refuses to seal loose files there.
INSTALL(FILES README.md DESTINATION ${APP}/Contents/Resources)
# fixup_bundle rewrites install names with install_name_tool, which invalidates
# the copied dylibs' signatures, and arm64 kills a process that maps such code
# at launch. Re-sign the finished bundle, last. Ad hoc ("-") is the default, but
# macOS ties its privacy permissions to an ad hoc signature's exact code, so every
# rebuild needs them granted again; a real or self-signed certificate keeps them.
set(MACVNC_CODESIGN_IDENTITY "-" CACHE STRING "codesign identity for the app bundle (- for ad hoc)")
INSTALL(CODE "
execute_process(COMMAND codesign --force --deep --sign \"${MACVNC_CODESIGN_IDENTITY}\" \"${APP}\" RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR \"codesign of ${APP} failed\")
endif()
   " COMPONENT Runtime)
