cmake_minimum_required(VERSION 3.20)

set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0" CACHE STRING "Minimum macOS version")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Universal binary")

project(CalcStudioEPM VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)

if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

# Host headers (NppPluginInterfaceMac.h + Scintilla), read-only.
set(NPP_HOST_DIR "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos" CACHE PATH "Nextpad++ host repo")

set(CORE_SOURCES
    src/core/CseUtil.mm
    src/core/CseXml.mm
    src/core/CseJson.mm
    src/core/CseZip.mm
    src/core/PathConstants.mm
    src/core/EpmCore.mm
    src/core/GraphicalRule.mm
    src/core/RuleSet.mm
    src/core/PackageBuilder.mm
    src/core/Ipm.mm
    src/core/Validation.mm
    src/core/GroovySupport.mm
    src/core/ConfigStore.mm
    src/core/CalcScriptCatalogData.mm
    src/core/CalcScriptLanguage.mm
)

set(NET_SOURCES
    src/net/EpmClient.mm
    src/net/EpmServices.mm
)

set(PLUGIN_SOURCES
    src/plugin/Plugin.mm
    src/plugin/PluginCommands.mm
    src/plugin/AutoComplete.mm
    src/plugin/Forms.mm
    src/plugin/ProgressWindow.mm
)

# ---- core library (Foundation only; shared by the plugin and the tests) ----
add_library(cse_core STATIC ${CORE_SOURCES})
target_include_directories(cse_core PUBLIC src/core)
target_compile_options(cse_core PRIVATE -fobjc-arc -Wall)
target_link_libraries(cse_core PUBLIC "-framework Foundation" "-framework Security" z)

# ---- offline tests ----
add_executable(core_tests tests/core_tests.mm)
target_compile_options(core_tests PRIVATE -fobjc-arc -Wall)
target_include_directories(core_tests PRIVATE src/core src/net)
target_link_libraries(core_tests PRIVATE cse_core)
target_compile_definitions(core_tests PRIVATE
    "CSE_FIXTURES_DIR=\"${CMAKE_SOURCE_DIR}/tests/Fixtures\"")

# ---- the plugin ----
add_library(CalcStudioEPM SHARED ${NET_SOURCES} ${PLUGIN_SOURCES})
target_include_directories(CalcStudioEPM PRIVATE
    src/core src/net src/plugin
    "${NPP_HOST_DIR}/src"
    "${NPP_HOST_DIR}/scintilla/include")
target_compile_options(CalcStudioEPM PRIVATE -fobjc-arc -Wall)
target_link_libraries(CalcStudioEPM PRIVATE cse_core "-framework Cocoa")
set_target_properties(CalcStudioEPM PROPERTIES
    OUTPUT_NAME "CalcStudioEPM"
    PREFIX ""
    SUFFIX ".dylib")
target_link_options(CalcStudioEPM PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# ---- install layout: plugins/CalcStudioEPM/CalcStudioEPM.dylib (+ resources) ----
set(PLUGIN_INSTALL_DIR "CalcStudioEPM")
install(TARGETS CalcStudioEPM DESTINATION "${PLUGIN_INSTALL_DIR}")
install(FILES
    resources/groovy_api.json
    DESTINATION "${PLUGIN_INSTALL_DIR}/resources")
install(DIRECTORY assets/ DESTINATION "${PLUGIN_INSTALL_DIR}"
    FILES_MATCHING PATTERN "*.png")

enable_testing()
add_test(NAME core_tests COMMAND core_tests)

# Probe-slot helper: writes the Calc Script UDL files into a settings dir.
add_executable(gen_udl EXCLUDE_FROM_ALL tools/gen_udl.mm)
target_compile_options(gen_udl PRIVATE -fobjc-arc)
target_include_directories(gen_udl PRIVATE src/core)
target_link_libraries(gen_udl PRIVATE cse_core)
