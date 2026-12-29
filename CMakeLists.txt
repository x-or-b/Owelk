cmake_minimum_required(VERSION 3.24)
project(Owelk VERSION 0.1.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
# Qt's printing module finds the CUPS headers once and keeps the path. When the Mac's developer tools change
# (Command Line Tools <-> Xcode, xcode-select), a kept path from the other SDK comes before the C++ headers and
# nothing compiles ("<cmath> tried including <math.h>"): it follows the SDK in use instead.
if(APPLE)
    execute_process(COMMAND xcrun --show-sdk-path OUTPUT_VARIABLE OWELK_SDK OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
    if(OWELK_SDK AND EXISTS "${OWELK_SDK}/usr/include/cups")
        set(CUPS_INCLUDE_DIR "${OWELK_SDK}/usr/include" CACHE PATH "CUPS headers, from the SDK in use" FORCE)
        set(CUPS_LIBRARIES "${OWELK_SDK}/usr/lib/libcups.tbd" CACHE FILEPATH "CUPS library, from the SDK in use" FORCE)
    endif()
endif()
find_package(Qt6 6.9 REQUIRED COMPONENTS Quick QuickControls2 Pdf PdfQuick Sql Concurrent PrintSupport Widgets Network)
# Web tabs run on Qt WebEngine, which every desktop has. iPadOS and Android have none: their builds leave the
# web engine out (OWELK_HAVE_WEBENGINE unset), and qml/mobile/ stands in for the parts that use it.
if(IOS OR ANDROID)
    find_package(Qt6 QUIET COMPONENTS WebEngineQuick)
else()
    find_package(Qt6 REQUIRED COMPONENTS WebEngineQuick)
endif()
qt_standard_project_setup(REQUIRES 6.9)

qt_add_library(owelk_core STATIC src/ResearchStore.cpp src/ResearchStoreHighlights.cpp src/ResearchStoreRelink.cpp src/ResearchStoreSearch.cpp src/ResearchStoreDocuments.cpp src/ResearchStoreLibrary.cpp src/ResearchStoreNotes.cpp src/ResearchStoreAi.cpp src/ResearchStoreBackup.cpp src/ResearchStoreExport.cpp src/ResearchStoreAnchors.cpp src/ResearchStoreHistory.cpp src/ResearchStoreCitations.cpp src/ResearchStoreReading.cpp src/ResearchStoreWords.cpp src/ReadingClock.cpp src/ReadingClock.h src/LibrarySync.cpp src/LibrarySync.h src/LibraryInsights.cpp src/LibraryInsights.h src/ArxivVersions.cpp src/ArxivVersions.h src/ForYou.cpp src/ForYou.h src/PaperIntake.cpp src/PaperIntake.h src/ResearchStorePapers.cpp src/ResearchStoreTrash.cpp src/MathRenderer.cpp src/MathRenderer.h src/PaperMetadata.cpp src/PaperMetadata.h src/MetadataLookup.cpp src/MetadataLookup.h src/ai/AiService.cpp src/ai/AiService.h src/ai/AiProviders.cpp src/ai/AiProviders.h src/ai/ChatGptAccount.cpp src/ai/ChatGptAccount.h src/ai/AiContext.cpp src/ai/CodeRepository.cpp src/ai/AiContext.h src/ai/Keychain.cpp src/ai/Keychain.h src/ResearchStore.h src/SelectionGeometry.cpp src/SelectionGeometry.h src/PaperIndex.cpp src/PaperIndex.h src/ReferenceFinder.cpp src/ReferenceRepositories.cpp src/ReferenceFinder.h src/AppInstance.cpp src/AppInstance.h src/LoginItem.cpp src/LoginItem.h src/SemanticIndex.cpp src/SemanticIndex.h src/PdfPrinting.cpp src/PdfPrinting.h src/PdfAccess.cpp src/PdfAccess.h src/AnnotatedPdf.cpp src/AnnotatedPdf.h src/FileFingerprint.cpp src/FileFingerprint.h src/FileCopy.cpp src/FileCopy.h src/FileReveal.cpp src/FileReveal.h src/CitationStyle.cpp src/CitationStyle.h src/SchemaMigration.h src/WorkerConnection.h src/DocumentMerge.h src/FileNames.h src/ui/Theme.cpp src/ui/Theme.h src/ui/ImagePalette.cpp src/ui/ImagePalette.h src/ui/DesktopPet.cpp src/ui/DesktopPet.h src/ui/UiLanguage.cpp src/ui/UiLanguage.h src/UiText.h src/ui/AppIcon.cpp src/ui/AppIcon.h src/ui/TitleBar.h src/ui/TitleBar.cpp src/ui/SwipeNavigation.h src/ui/SwipeNavigation.cpp src/ui/Pencil.h src/ui/Pencil.cpp)
target_link_libraries(owelk_core PUBLIC Qt6::Core Qt6::Qml Qt6::Gui Qt6::Pdf Qt6::Sql Qt6::Concurrent Qt6::PrintSupport Qt6::Widgets Qt6::Network)
target_include_directories(owelk_core PUBLIC src src/ai src/ui)
# Annotated PDF export writes real PDF annotations with qpdf (brew qpdf, apt libqpdf-dev, vcpkg qpdf); not looked for
# on iPadOS and Android, where a desktop qpdf found on the prefix path would not link.
if(NOT IOS AND NOT ANDROID)
    find_package(qpdf CONFIG QUIET)
endif()
if(TARGET qpdf::libqpdf)
    target_link_libraries(owelk_core PUBLIC qpdf::libqpdf)
    # POINTERHOLDER_TRANSITION=4: use std::shared_ptr; silences qpdf 11's transition warning.
    target_compile_definitions(owelk_core PUBLIC OWELK_HAVE_QPDF POINTERHOLDER_TRANSITION=4)
else()
    message(STATUS "qpdf not found: annotated PDF export is disabled")
endif()
target_sources(owelk_core PRIVATE src/AnnotationImage.cpp src/AnnotationImage.h)
# LaTeX math as images (MicroTeX with its Qt painter back end and TeX fonts; see third_party/README.md).
file(GLOB_RECURSE owelk_microtex_sources CONFIGURE_DEPENDS third_party/microtex/src/*.cpp)
add_library(owelk_microtex STATIC ${owelk_microtex_sources} third_party/tinyxml2/tinyxml2.cpp)
target_include_directories(owelk_microtex PUBLIC third_party/microtex/src PRIVATE third_party/tinyxml2)
target_compile_definitions(owelk_microtex PUBLIC BUILD_QT)
target_link_libraries(owelk_microtex PRIVATE Qt6::Gui)
set_target_properties(owelk_microtex PROPERTIES AUTOMOC OFF AUTOUIC OFF AUTORCC OFF)
if(MSVC)
    target_compile_options(owelk_microtex PRIVATE /utf-8 /W0)
else()
    target_compile_options(owelk_microtex PRIVATE -w)
endif()
target_link_libraries(owelk_core PRIVATE owelk_microtex)
file(GLOB_RECURSE owelk_math_fonts RELATIVE ${CMAKE_CURRENT_SOURCE_DIR}/third_party/microtex CONFIGURE_DEPENDS third_party/microtex/res/fonts/*.ttf)
list(TRANSFORM owelk_math_fonts PREPEND third_party/microtex/)
qt_add_resources(owelk_core "math_fonts" PREFIX "/" BASE third_party/microtex FILES ${owelk_math_fonts})
# The icon font (a Lucide subset, see tools/icons.py), loaded once by Theme.
qt_add_resources(owelk_core "icons" PREFIX "/owelk" BASE resources FILES resources/icons/lucide.ttf resources/app/owelk.png resources/app/owelk-white.png resources/app/owelk-navy.png)
# Optional: the interface spelled out in Hangul (translations/, made by tools/hangul.py), when Qt's
# Linguist tools are there at build time.
find_package(Qt6 QUIET COMPONENTS LinguistTools)
if(TARGET Qt6::lrelease)
    qt_add_lrelease(owelk_core TS_FILES translations/owelk_hangul.ts QM_FILES_OUTPUT_VARIABLE owelk_qm_files)
    qt_add_resources(owelk_core "translations" PREFIX "/owelk/i18n" BASE ${CMAKE_CURRENT_BINARY_DIR} FILES ${owelk_qm_files})
else()
    message(STATUS "Qt Linguist tools not found: the Hangul interface option is hidden")
endif()
# Optional: dark (inverted) PDF pages need a compiled shader (Qt ShaderTools at build time only).
find_package(Qt6 QUIET COMPONENTS ShaderTools)
if(TARGET Qt6::ShaderTools)
    qt_add_shaders(owelk_core "shaders" PREFIX "/owelk" FILES shaders/invert.frag)
    target_compile_definitions(owelk_core PUBLIC OWELK_HAVE_SHADERS)
else()
    message(STATUS "Qt ShaderTools not found: the invert-pages option is hidden")
endif()
if(APPLE AND NOT IOS)
    enable_language(OBJCXX)
    target_sources(owelk_core PRIVATE src/AppInstanceMac.mm src/LoginItemMac.mm src/ui/AppIconMac.mm src/ui/TitleBarMac.mm src/ui/DesktopPetMac.mm src/ui/SwipeNavigationMac.mm src/FileRevealMac.mm)
    target_link_libraries(owelk_core PUBLIC "-framework ImageIO" "-framework CoreGraphics" "-framework CoreFoundation" "-framework Security" "-framework AppKit" "-framework ServiceManagement")
elseif(IOS)
    # Keys in the iPadOS Keychain and Apple Pencil's gestures; the macOS window, Dock and login-item code has no
    # counterpart there.
    enable_language(OBJCXX)
    target_sources(owelk_core PRIVATE src/ui/PencilIos.mm)
    target_link_libraries(owelk_core PUBLIC "-framework CoreFoundation" "-framework Security" "-framework UIKit")
elseif(WIN32)
    target_sources(owelk_core PRIVATE src/ui/TitleBarWin.cpp)
    target_link_libraries(owelk_core PUBLIC Advapi32 Dwmapi Ole32 Shell32)
else()
    # Keys go to the desktop keyring when libsecret is available; otherwise to an owner-only file.
    find_package(PkgConfig QUIET)
    if(PKG_CONFIG_FOUND)
        pkg_check_modules(LIBSECRET IMPORTED_TARGET libsecret-1)
    endif()
    if(LIBSECRET_FOUND)
        target_link_libraries(owelk_core PUBLIC PkgConfig::LIBSECRET)
        target_compile_definitions(owelk_core PUBLIC OWELK_HAVE_LIBSECRET)
    endif()
    # Show in Folder asks the desktop's file manager to select the file (org.freedesktop.FileManager1).
    find_package(Qt6 QUIET COMPONENTS DBus)
    if(TARGET Qt6::DBus)
        target_link_libraries(owelk_core PUBLIC Qt6::DBus)
        target_compile_definitions(owelk_core PUBLIC OWELK_HAVE_DBUS)
    endif()
endif()

add_subdirectory(style)

# The app icon (tools/app_icon.cpp makes these from resources/app/owelk-mark.png).
set(owelk_icon_sources)
if(APPLE AND NOT IOS)
    set(owelk_icon_sources resources/app/owelk.icns)
    set_source_files_properties(resources/app/owelk.icns PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
elseif(WIN32)
    set(owelk_icon_sources resources/app/owelk.rc)
endif()
qt_add_executable(owelk MACOSX_BUNDLE src/main.cpp ${owelk_icon_sources})
# The web tab and its shared profile: Qt WebEngine's, or stand-ins that open pages in the system browser.
if(TARGET Qt6::WebEngineQuick)
    set(owelk_web_qml qml/WebPane.qml qml/WebProfile.qml)
else()
    set(owelk_web_qml qml/mobile/WebPane.qml qml/mobile/WebProfile.qml)
    set_source_files_properties(qml/mobile/WebPane.qml PROPERTIES QT_RESOURCE_ALIAS qml/WebPane.qml)
    set_source_files_properties(qml/mobile/WebProfile.qml PROPERTIES QT_RESOURCE_ALIAS qml/WebProfile.qml)
endif()
qt_add_qml_module(owelk
    URI Owelk VERSION 1.0
    QML_FILES qml/SearchFilters.qml qml/AnnotationColors.qml qml/AnnotationEditor.qml
    QML_FILES qml/Main.qml qml/ReaderPane.qml qml/PdfCanvas.qml qml/CommandPalette.qml qml/FilePanel.qml qml/DockSidebar.qml qml/HomeView.qml qml/StatusIcon.qml qml/DocumentWorkspace.qml qml/DocumentGroup.qml qml/WorkspaceTree.js qml/WebSearch.js qml/RecentPaperDelegate.qml qml/PaperMenu.qml qml/AnnotationList.qml qml/TabsPanel.qml qml/TabStripMenu.qml qml/ConfirmDialog.qml qml/PaletteMatch.js qml/StrokePath.js qml/SearchPalette.qml qml/PdfNavigationPanel.qml qml/ResearchSearch.qml qml/SearchResultDelegate.qml qml/IndexStatus.qml qml/RelinkDialog.qml qml/PaperDetailsDialog.qml ${owelk_web_qml} qml/SettingsDialog.qml qml/SettingsGroup.qml qml/SettingsRow.qml qml/SettingsGeneral.qml qml/SettingsAppearance.qml qml/SettingsPicture.qml qml/SettingsReading.qml qml/ThemePreview.qml qml/ThemeGalleryDialog.qml qml/ThemeGallery.js qml/ThemeMakerDialog.qml qml/AddColorButton.qml qml/LinkReporter.qml qml/SettingsLibrary.qml qml/SettingsForYou.qml qml/SettingsWeb.qml qml/SettingsSearch.qml qml/SettingsAi.qml qml/SettingsShortcuts.qml qml/SettingsSync.qml qml/LibraryView.qml qml/NotePane.qml qml/LinkToNoteDialog.qml qml/PrintOptionsDialog.qml qml/AiController.qml qml/AiRuns.qml qml/AiTab.qml qml/AiPanel.qml qml/ThreadsPanel.qml qml/GlossPopup.qml qml/AiNames.js qml/Platform.js qml/Shortcuts.js qml/SettingsIndex.js qml/OrganizeTabsDialog.qml qml/OrganizePapersDialog.qml qml/GroupEditor.qml qml/ComparePapersDialog.qml qml/AiNotice.qml qml/WebSearchRow.qml qml/TopBar.qml qml/FollowAuthorDialog.qml qml/ForYouFollowing.qml qml/SearchBox.qml qml/PictureLayer.qml qml/PetWindow.qml qml/PreviewContent.qml qml/PinnedCard.qml qml/WordsView.qml qml/HomeLayout.js qml/PencilPalette.qml qml/FloatingPanel.qml
)
target_link_libraries(owelk PRIVATE owelk_core owelk_styleplugin Qt6::Quick Qt6::QuickControls2 Qt6::PdfQuick)
if(TARGET Qt6::WebEngineQuick)
    target_link_libraries(owelk PRIVATE Qt6::WebEngineQuick)
    target_compile_definitions(owelk PRIVATE OWELK_HAVE_WEBENGINE)
endif()
set_target_properties(owelk PROPERTIES
    MACOSX_BUNDLE_BUNDLE_NAME Owelk
    MACOSX_BUNDLE_GUI_IDENTIFIER org.owelk.reader
    MACOSX_BUNDLE_BUNDLE_VERSION ${PROJECT_VERSION}
    MACOSX_BUNDLE_SHORT_VERSION_STRING ${PROJECT_VERSION}
    WIN32_EXECUTABLE TRUE
)
# The Mac app's own Info.plist and icon; an iPadOS build uses Qt's until it has its own.
if(APPLE AND NOT IOS)
    set_target_properties(owelk PROPERTIES MACOSX_BUNDLE_ICON_FILE owelk.icns
        MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/resources/app/Info.plist.in)
endif()

# Install with the Qt runtime it needs (QML modules, Pdf, WebEngine): `cmake --install build`.
include(GNUInstallDirs)
install(TARGETS owelk BUNDLE DESTINATION . RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
qt_generate_deploy_qml_app_script(TARGET owelk OUTPUT_SCRIPT owelk_deploy_script NO_UNSUPPORTED_PLATFORM_ERROR)
install(SCRIPT ${owelk_deploy_script})
if(UNIX AND NOT APPLE)
    install(FILES resources/app/owelk.desktop DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
    install(FILES resources/app/owelk.png DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/512x512/apps)
endif()

include(CTest)
# The tests run on the computer that builds them, so not in iPadOS and Android builds.
if(BUILD_TESTING AND NOT IOS AND NOT ANDROID)
    # Each run also leaves its results in build/test-results/<test>.txt (CI prints them on failure).
    # Tests run without windows (offscreen); OWELK_TEST_PLATFORM=windows uses the desktop instead.
    set(OWELK_TEST_PLATFORM offscreen CACHE STRING "Qt platform the tests run on")
    set(owelk_test_output ${CMAKE_BINARY_DIR}/test-results)
    file(MAKE_DIRECTORY ${owelk_test_output})
    find_package(Qt6 REQUIRED COMPONENTS Test QuickTest)
    qt_add_executable(owelk_tests tests/ResearchStoreTest.cpp)
    target_link_libraries(owelk_tests PRIVATE owelk_core Qt6::Test)
    target_compile_definitions(owelk_tests PRIVATE TEST_DATA_DIR="${CMAKE_CURRENT_SOURCE_DIR}/tests/data"
        TEST_SOURCE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/tests")
    add_test(NAME store_and_pdf COMMAND owelk_tests -o ${owelk_test_output}/store_and_pdf.txt,txt -o -,txt)
    set_tests_properties(store_and_pdf PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM}")
    # Show in Folder on Linux, asking a file manager on a session bus of the test's own (no display, so the
    # desktop's file manager is never started).
    if(TARGET Qt6::DBus)
        find_program(OWELK_DBUS_RUN_SESSION dbus-run-session)
        if(OWELK_DBUS_RUN_SESSION)
            add_test(NAME file_manager_dbus COMMAND ${OWELK_DBUS_RUN_SESSION} -- $<TARGET_FILE:owelk_tests>
                fileManagerSelectsTheFileOverDBus -o ${owelk_test_output}/file_manager_dbus.txt,txt -o -,txt)
            set_tests_properties(file_manager_dbus PROPERTIES
                ENVIRONMENT "QT_QPA_PLATFORM=offscreen;OWELK_TEST_PRIVATE_BUS=1;DISPLAY=;WAYLAND_DISPLAY=")
        endif()
    endif()
    qt_add_executable(owelk_index_tests tests/PaperIndexTest.cpp)
    target_link_libraries(owelk_index_tests PRIVATE owelk_core Qt6::Test)
    add_test(NAME paper_index COMMAND owelk_index_tests -o ${owelk_test_output}/paper_index.txt,txt -o -,txt)
    set_tests_properties(paper_index PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM}")
    qt_add_executable(owelk_relink_tests tests/RelinkTest.cpp)
    target_link_libraries(owelk_relink_tests PRIVATE owelk_core Qt6::Test)
    add_test(NAME source_relink COMMAND owelk_relink_tests -o ${owelk_test_output}/source_relink.txt,txt -o -,txt)
    set_tests_properties(source_relink PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM}")
    qt_add_executable(owelk_annotation_tests tests/AnnotationTest.cpp)
    target_link_libraries(owelk_annotation_tests PRIVATE owelk_core Qt6::Test)
    add_test(NAME annotations COMMAND owelk_annotation_tests -o ${owelk_test_output}/annotations.txt,txt -o -,txt)
    set_tests_properties(annotations PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM}")
    qt_add_executable(owelk_ai_tests tests/AiTest.cpp)
    target_link_libraries(owelk_ai_tests PRIVATE owelk_core Qt6::Test)
    # One test runs the app itself (owelk --add).
    add_dependencies(owelk_ai_tests owelk)
    target_compile_definitions(owelk_ai_tests PRIVATE QUICK_TEST_SOURCE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/tests"
        OWELK_PROGRAM="$<TARGET_FILE:owelk>")
    add_test(NAME ai_providers COMMAND owelk_ai_tests -o ${owelk_test_output}/ai_providers.txt,txt -o -,txt)
    set_tests_properties(ai_providers PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM}")
    qt_add_executable(owelk_semantic_tests tests/SemanticTest.cpp)
    target_link_libraries(owelk_semantic_tests PRIVATE owelk_core Qt6::Test)
    add_test(NAME semantic_search COMMAND owelk_semantic_tests -o ${owelk_test_output}/semantic_search.txt,txt -o -,txt)
    set_tests_properties(semantic_search PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM}")
    qt_add_executable(owelk_insights_tests tests/LibraryInsightsTest.cpp)
    target_link_libraries(owelk_insights_tests PRIVATE owelk_core Qt6::Test)
    add_test(NAME library_insights COMMAND owelk_insights_tests -o ${owelk_test_output}/library_insights.txt,txt -o -,txt)
    set_tests_properties(library_insights PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM}")
    # Files shared with the iPad app's tests (ios/OwelkTests), so the two sync implementations stay the same.
    qt_add_executable(owelk_sync_tests tests/SyncConformanceTest.cpp)
    target_link_libraries(owelk_sync_tests PRIVATE owelk_core Qt6::Test)
    target_compile_definitions(owelk_sync_tests PRIVATE TEST_SOURCE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/tests")
    add_test(NAME sync_conformance COMMAND owelk_sync_tests -o ${owelk_test_output}/sync_conformance.txt,txt -o -,txt)
    set_tests_properties(sync_conformance PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM}")
    qt_add_executable(owelk_fixtures tests/fixtures.cpp)
    target_link_libraries(owelk_fixtures PRIVATE Qt6::Gui)
    qt_add_executable(owelk_ui_tests tests/ReaderUiTest.cpp)
    target_link_libraries(owelk_ui_tests PRIVATE owelk_core owelk_styleplugin Qt6::QuickTest Qt6::QuickControls2 Qt6::PdfQuick Qt6::WebEngineQuick Qt6::Network)
    target_compile_definitions(owelk_ui_tests PRIVATE QUICK_TEST_SOURCE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/tests")
    add_test(NAME reader_interactions COMMAND owelk_ui_tests -o ${owelk_test_output}/reader_interactions.txt,txt -o -,txt)
    set_tests_properties(reader_interactions PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=${OWELK_TEST_PLATFORM};QT_QUICK_BACKEND=software")
    # Console programs on Windows (qt_add_executable makes GUI ones), so results reach CTest and the terminal.
    set_target_properties(owelk_tests owelk_index_tests owelk_relink_tests owelk_annotation_tests owelk_ai_tests
        owelk_semantic_tests owelk_insights_tests owelk_sync_tests owelk_fixtures owelk_ui_tests PROPERTIES WIN32_EXECUTABLE FALSE)
endif()
