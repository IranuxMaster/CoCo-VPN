find_package(Qt6 REQUIRED COMPONENTS Test)

include(CTest)

set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
set(CMAKE_AUTOUIC ON)

qt6_add_resources(TEST_QRC
    ../server_scripts/serverScripts.qrc
)

set(_main_cpp "${CMAKE_CURRENT_SOURCE_DIR}/../main.cpp")
get_filename_component(_main_cpp "${_main_cpp}" REALPATH)

set(TEST_SOURCES ${SOURCES})
list(REMOVE_ITEM TEST_SOURCES "${_main_cpp}")

add_library(test_common OBJECT
    ${TEST_SOURCES}
    ${HEADERS}
    ../ui/utils/pageEnum.h
    utils/testUtils.cpp
    ${TEST_QRC}
)

qt_add_repc_replicas(test_common
    ../../ipc/ipc_interface.rep
    ../../ipc/ipc_process_interface.rep
)

target_link_libraries(test_common PUBLIC
    ${LIBS}
)

target_include_directories(test_common PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/..
    ${CMAKE_CURRENT_BINARY_DIR}/..
    ${CMAKE_CURRENT_BINARY_DIR}
)

if(NOT ANDROID)
    add_executable(test_multiple_imports
        testMultipleImports.cpp
    )

    target_link_libraries(test_multiple_imports PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_server_edit
        testServerEdit.cpp
    )

    target_link_libraries(test_server_edit PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_default_server_change
        testDefaultServerChange.cpp
    )

    target_link_libraries(test_default_server_change PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_server_edge_cases
        testServerEdgeCases.cpp
    )

    target_link_libraries(test_server_edge_cases PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_signal_order
        testSignalOrder.cpp
    )

    target_link_libraries(test_signal_order PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_servers_model_sync
        testServersModelSync.cpp
    )

    target_link_libraries(test_servers_model_sync PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_server_rename
        testServerRename.cpp
    )

    target_link_libraries(test_server_rename PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_settings_signals
        testSettingsSignals.cpp
    )

    target_link_libraries(test_settings_signals PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_ui_servers_model_and_controller
        testUiServersModelAndController.cpp
    )

    target_link_libraries(test_ui_servers_model_and_controller PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_config_format_version
        testConfigFormatVersion.cpp
    )

    target_link_libraries(test_config_format_version PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_xray_serialization
        testXraySerialization.cpp
    )

    target_link_libraries(test_xray_serialization PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_ui_language_model_and_controller
        testUiLanguageModelAndController.cpp
    )

    target_link_libraries(test_ui_language_model_and_controller PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_ui_ip_model_and_controller
        testUiIpModelAndController.cpp
    )

    target_link_libraries(test_ui_ip_model_and_controller PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_ui_app_st_model_and_controller
        testUiAppSTModelAndController.cpp
    )

    target_link_libraries(test_ui_app_st_model_and_controller PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_ui_allowed_dns_model_and_controller
        testUiAllowedDnsModelAndController.cpp
    )

    target_link_libraries(test_ui_allowed_dns_model_and_controller PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_backup_export_import
        testBackupExportImport.cpp
    )

    target_link_libraries(test_backup_export_import PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_connection
        testConnection.cpp
    )

    target_link_libraries(test_connection PRIVATE
        Qt6::Test
        test_common
    )

    add_executable(test_openssl_library
        testOpenSSLLibrary.cpp
    )

    target_link_libraries(test_openssl_library PRIVATE
        Qt6::Test
        test_common
    )

    # Tests run from a bare artifact directory on CI, so the OpenSSL runtime we
    # compiled against must sit next to the binary (PATH / LD_LIBRARY_PATH /
    # DYLD_LIBRARY_PATH point there). Otherwise the loader picks up the system
    # library and the version checks in testOpenSSLLibrary fail.
    foreach(_ssl_tgt OpenSSL::Crypto OpenSSL::SSL)
        if(NOT TARGET "${_ssl_tgt}")
            continue()
        endif()
        set(_ssl_loc "")
        foreach(_prop IMPORTED_LOCATION IMPORTED_LOCATION_RELEASE IMPORTED_LOCATION_DEBUG
                      IMPORTED_LOCATION_MINSIZEREL IMPORTED_LOCATION_RELWITHDEBINFO
                      IMPORTED_LOCATION_NOCONFIG)
            get_target_property(_candidate "${_ssl_tgt}" "${_prop}")
            if(_candidate AND NOT _candidate MATCHES "-NOTFOUND")
                set(_ssl_loc "${_candidate}")
                break()
            endif()
        endforeach()
        if(NOT _ssl_loc)
            continue()
        endif()
        set(_ssl_files "")
        if(WIN32)
            if(_ssl_loc MATCHES "\\.dll$")
                set(_ssl_files "${_ssl_loc}")
            endif()
        else()
            get_filename_component(_ssl_dir "${_ssl_loc}" DIRECTORY)
            get_filename_component(_ssl_name "${_ssl_loc}" NAME)
            string(REGEX REPLACE "\\..*$" "" _ssl_stem "${_ssl_name}")
            file(GLOB _ssl_files
                "${_ssl_dir}/${_ssl_stem}.so*"
                "${_ssl_dir}/${_ssl_stem}.dylib"
                "${_ssl_dir}/${_ssl_stem}.*.dylib")
        endif()
        if(NOT _ssl_files)
            message(STATUS "No shared runtime found for ${_ssl_tgt} (${_ssl_loc}) - skipping copy")
        endif()
        foreach(_ssl_file ${_ssl_files})
            add_custom_command(TARGET test_openssl_library POST_BUILD
                COMMAND ${CMAKE_COMMAND} -E copy_if_different
                    "${_ssl_file}" "$<TARGET_FILE_DIR:test_openssl_library>"
            )
        endforeach()
    endforeach()
endif() # NOT ANDROID

if(ANDROID)
    set(ANDROID_TEST_PACKAGE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/android_test_package")

    # Qt 6.x for Android ships its TLS plugin linked against libcrypto_3.so / libssl_3.so
    # (Android convention: use underscore instead of dots for versioned sonames).
    # Conan provides libcrypto.so.3 / libssl.so.3 with SONAME=libcrypto.so.3.
    # We copy them with the _3.so suffix and patch the SONAME in-place.
    # Both old ("libcrypto.so.3") and new ("libcrypto_3.so") are 14 bytes � exact fit.
    find_package(Python3 REQUIRED COMPONENTS Interpreter)
    find_package(OpenSSL REQUIRED)

    function(_get_openssl_lib target outvar)
        foreach(_prop IMPORTED_LOCATION IMPORTED_LOCATION_RELEASE IMPORTED_LOCATION_DEBUG IMPORTED_LOCATION_NOCONFIG)
            get_target_property(_loc "${target}" "${_prop}")
            if(_loc AND NOT _loc MATCHES "NOTFOUND")
                set(${outvar} "${_loc}" PARENT_SCOPE)
                return()
            endif()
        endforeach()
    endfunction()

    _get_openssl_lib(OpenSSL::Crypto _openssl_crypto_src)
    _get_openssl_lib(OpenSSL::SSL    _openssl_ssl_src)

    message(STATUS "OpenSSL Crypto src: ${_openssl_crypto_src}")
    message(STATUS "OpenSSL SSL src:    ${_openssl_ssl_src}")

    set(_openssl_crypto_dst "${CMAKE_CURRENT_BINARY_DIR}/libcrypto_3.so")
    set(_openssl_ssl_dst    "${CMAKE_CURRENT_BINARY_DIR}/libssl_3.so")

    configure_file("${_openssl_crypto_src}" "${_openssl_crypto_dst}" COPYONLY)
    configure_file("${_openssl_ssl_src}"    "${_openssl_ssl_dst}"    COPYONLY)

    # Patch SONAME bytes in our copies (in-place string replacement in .dynstr).
    # libcrypto.so.3 → libcrypto_3.so  (14 chars each, no padding needed)
    # libssl.so.3    → libssl_3.so     (11 chars each, no padding needed)
    file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/patch_soname.py" [=[
import sys

def patch_all(path, old, new):
    assert len(old) == len(new), f"SONAME lengths differ: {old!r} vs {new!r}"
    old_b = old.encode() + b'\x00'
    new_b = new.encode() + b'\x00'
    with open(path, 'rb') as f:
        data = bytearray(f.read())
    count, idx = 0, 0
    while True:
        idx = data.find(old_b, idx)
        if idx < 0:
            break
        data[idx:idx + len(old_b)] = new_b
        count += 1
        idx += len(new_b)
    if count:
        with open(path, 'wb') as f:
            f.write(data)
        print(f'  patched {count}x "{old}" -> "{new}" in {path}')
    else:
        print(f'  WARNING: "{old}" not found in {path} (already patched?)')

# libcrypto: SONAME libcrypto.so.3 → libcrypto_3.so  (both 14 chars)
patch_all(sys.argv[1], 'libcrypto.so.3', 'libcrypto_3.so')
# libssl: SONAME libssl.so.3 → libssl_3.so  (both 11 chars)
patch_all(sys.argv[2], 'libssl.so.3',    'libssl_3.so')
# libssl DT_NEEDED on libcrypto: libcrypto.so.3 → libcrypto_3.so
patch_all(sys.argv[2], 'libcrypto.so.3', 'libcrypto_3.so')
print('SONAME patch done.')
]=])
    execute_process(
        COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_BINARY_DIR}/patch_soname.py"
            "${_openssl_crypto_dst}" "${_openssl_ssl_dst}"
        RESULT_VARIABLE _patch_result
        OUTPUT_VARIABLE _patch_output
        ERROR_VARIABLE  _patch_error
    )
    message(STATUS "SONAME patch output: ${_patch_output}")
    if(NOT _patch_result EQUAL 0)
        message(FATAL_ERROR "SONAME patch failed:\n${_patch_error}")
    endif()

    # Redirect all link targets so tests get DT_NEEDED:libcrypto_3.so, not libcrypto.so.3.
    # Must override every config-specific variant because CMake prefers
    # IMPORTED_LOCATION_DEBUG over IMPORTED_LOCATION for Debug builds.
    foreach(_ssl_target OpenSSL::Crypto OpenSSL::SSL)
        if(_ssl_target STREQUAL "OpenSSL::Crypto")
            set(_ssl_dst "${_openssl_crypto_dst}")
        else()
            set(_ssl_dst "${_openssl_ssl_dst}")
        endif()
        foreach(_prop IMPORTED_LOCATION IMPORTED_LOCATION_DEBUG IMPORTED_LOCATION_RELEASE
                      IMPORTED_LOCATION_MINSIZEREL IMPORTED_LOCATION_RELWITHDEBINFO
                      IMPORTED_LOCATION_NOCONFIG)
            get_target_property(_cur "${_ssl_target}" "${_prop}")
            if(_cur AND NOT _cur MATCHES "NOTFOUND")
                set_property(TARGET "${_ssl_target}" PROPERTY "${_prop}" "${_ssl_dst}")
            endif()
        endforeach()
    endforeach()

    qt_add_executable(test_android_openssl
        testAndroidOpenSSL.cpp
    )

    target_link_libraries(test_android_openssl PRIVATE
        Qt6::Core
        Qt6::Test
        Qt6::Gui
        Qt6::Network
    )

    target_include_directories(test_android_openssl PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}
        ${CMAKE_CURRENT_SOURCE_DIR}/..
    )

    set_target_properties(test_android_openssl PROPERTIES
        QT_ANDROID_PACKAGE_SOURCE_DIR "${ANDROID_TEST_PACKAGE_DIR}"
        QT_ANDROID_EXTRA_LIBS         "${_openssl_crypto_dst};${_openssl_ssl_dst}"
    )

    qt_add_executable(test_android_restore_backup
        testAndroidRestoreBackup.cpp
    )

    target_link_libraries(test_android_restore_backup PRIVATE
        Qt6::Test
        test_common
    )

    set_target_properties(test_android_restore_backup PROPERTIES
        QT_ANDROID_PACKAGE_SOURCE_DIR "${ANDROID_TEST_PACKAGE_DIR}"
        QT_ANDROID_EXTRA_LIBS         "${_openssl_crypto_dst};${_openssl_ssl_dst}"
    )
endif()

if(NOT ANDROID)
    add_subdirectory(selfHostedAdmin)
    add_subdirectory(api)
endif()

enable_testing()

if(NOT ANDROID)
    # CoCo: webpack.ir integration (client/core/controllers/webpack). No network: fakeNetwork.h.
    foreach(_webpack_test Api Keys Shop ShopOff)
        string(TOLOWER "${_webpack_test}" _webpack_lower)
        add_executable(test_webpack_${_webpack_lower}
            webpack/testWebpack${_webpack_test}.cpp
            webpack/fakeNetwork.h
        )
        target_link_libraries(test_webpack_${_webpack_lower} PRIVATE
            Qt6::Test
            test_common
        )
        add_test(NAME Webpack${_webpack_test}Test COMMAND test_webpack_${_webpack_lower})
    endforeach()

    # CoCo: DNS tunnel rules (client/core/utils/dnstt), docs/plans/D1-dns-tunnel.md
    add_executable(test_dnstt_utils dnstt/testDnsttUtils.cpp)
    target_link_libraries(test_dnstt_utils PRIVATE Qt6::Test test_common)
    add_test(NAME DnsttUtilsTest COMMAND test_dnstt_utils)

    # CoCo: the DNS tunnel when dnstt-client exits, with a fake inner protocol
    add_executable(test_dnstt_protocol dnstt/testDnsttProtocol.cpp)
    target_link_libraries(test_dnstt_protocol PRIVATE Qt6::Test test_common)
    add_test(NAME DnsttProtocolTest COMMAND test_dnstt_protocol)

    # CoCo: whether the server behind XRay's local port answers, with a stand-in for that port
    add_executable(test_server_answer_check testServerAnswerCheck.cpp)
    target_link_libraries(test_server_answer_check PRIVATE Qt6::Test test_common)
    add_test(NAME ServerAnswerCheckTest COMMAND test_server_answer_check)

    # CoCo: the service side of the app's channel, for tests with a stand-in for the background service. One target,
    # because the same generated files cannot belong to two in one folder.
    add_library(test_ipc_source STATIC)
    qt_add_repc_sources(test_ipc_source
        ../../ipc/ipc_interface.rep
        ../../ipc/ipc_process_interface.rep
    )
    target_include_directories(test_ipc_source PUBLIC ${CMAKE_CURRENT_BINARY_DIR})
    target_link_libraries(test_ipc_source PUBLIC test_common)

    # CoCo: XrayProtocol with a stand-in for the background service and for XRay's local port
    add_executable(test_xray_protocol testXrayProtocol.cpp)
    target_link_libraries(test_xray_protocol PRIVATE Qt6::Test test_ipc_source)
    add_test(NAME XrayProtocolTest COMMAND test_xray_protocol)

    # CoCo: automatic reconnect (VpnConnection), with a fake protocol
    add_executable(test_reconnect testReconnect.cpp)
    target_link_libraries(test_reconnect PRIVATE Qt6::Test test_common)
    add_test(NAME ReconnectTest COMMAND test_reconnect)

    # CoCo: connecting while the kill switch blocks the internet
    add_executable(test_blocked_connect testBlockedConnect.cpp)
    target_link_libraries(test_blocked_connect PRIVATE Qt6::Test test_common)
    add_test(NAME BlockedConnectTest COMMAND test_blocked_connect)

    # CoCo: the strict kill switch, which this version does not offer, stays off; with a fake background service
    add_executable(test_strict_option_off testStrictOptionOff.cpp)
    target_link_libraries(test_strict_option_off PRIVATE Qt6::Test test_ipc_source)
    add_test(NAME StrictOptionOffTest COMMAND test_strict_option_off)

    # CoCo: restoring a backup does not turn the kill switch off
    add_executable(test_restore_kill_switch testRestoreKillSwitch.cpp)
    target_link_libraries(test_restore_kill_switch PRIVATE Qt6::Test test_common)
    add_test(NAME RestoreKillSwitchTest COMMAND test_restore_kill_switch)

    # CoCo: the question before the kill switch is turned off, in the real app window; without a background service
    qt_add_executable(test_kill_switch_question testKillSwitchQuestion.cpp
        ../ui/qml/qml.qrc ../images/images.qrc ../images/flagKit.qrc)
    qt_add_lrelease(LRELEASE_TARGET test_kill_switch_question_lrelease TS_FILES ../translations/amneziavpn_fa_IR.ts
        QM_FILES_OUTPUT_VARIABLE test_kill_switch_question_qm)
    qt_add_resources(test_kill_switch_question test_kill_switch_question_translations PREFIX "/translations"
        BASE "${CMAKE_CURRENT_BINARY_DIR}" FILES ${test_kill_switch_question_qm})
    target_link_libraries(test_kill_switch_question PRIVATE Qt6::Test test_common)
    add_test(NAME KillSwitchQuestionTest COMMAND test_kill_switch_question)

    # CoCo: the list of allowed DNS servers after a backup is restored and after a reset
    add_executable(test_allowed_dns_restore testAllowedDnsRestore.cpp)
    target_link_libraries(test_allowed_dns_restore PRIVATE Qt6::Test test_common)
    add_test(NAME AllowedDnsRestoreTest COMMAND test_allowed_dns_restore)

    # CoCo: the page of that list, in the real app window
    qt_add_executable(test_allowed_dns_page testAllowedDnsPage.cpp
        ../ui/qml/qml.qrc ../images/images.qrc ../images/flagKit.qrc)
    qt_add_lrelease(LRELEASE_TARGET test_allowed_dns_page_lrelease TS_FILES ../translations/amneziavpn_fa_IR.ts
        QM_FILES_OUTPUT_VARIABLE test_allowed_dns_page_qm)
    qt_add_resources(test_allowed_dns_page test_allowed_dns_page_translations PREFIX "/translations"
        BASE "${CMAKE_CURRENT_BINARY_DIR}" FILES ${test_allowed_dns_page_qm})
    target_link_libraries(test_allowed_dns_page PRIVATE Qt6::Test test_common SortFilterProxyModel)
    add_test(NAME AllowedDnsPageTest COMMAND test_allowed_dns_page)

    # CoCo: what the user is told when a WireGuard server does not answer, with a fake background service
    add_executable(test_no_answer testNoAnswer.cpp)
    target_link_libraries(test_no_answer PRIVATE Qt6::Test test_common)
    add_test(NAME NoAnswerTest COMMAND test_no_answer)

    # CoCo: which SSH host keys are trusted; the connection tests start a local sshd and skip without one
    add_executable(test_ssh_host_key_trust ssh/testSshHostKeyTrust.cpp)
    target_link_libraries(test_ssh_host_key_trust PRIVATE Qt6::Test test_common)
    add_test(NAME SshHostKeyTrustTest COMMAND test_ssh_host_key_trust)

    # CoCo: how long the first OpenVPN connection waits for a server
    add_executable(test_openvpn_answer_limit testOpenVpnAnswerLimit.cpp)
    target_link_libraries(test_openvpn_answer_limit PRIVATE Qt6::Test test_common)
    add_test(NAME OpenVpnAnswerLimitTest COMMAND test_openvpn_answer_limit)

    # CoCo: which OpenVPN profiles get a fixed address instead of DHCP on Windows
    add_executable(test_openvpn_fixed_address testOpenVpnFixedAddress.cpp)
    target_link_libraries(test_openvpn_fixed_address PRIVATE Qt6::Test test_common)
    add_test(NAME OpenVpnFixedAddressTest COMMAND test_openvpn_fixed_address)

    # CoCo: a step that can fail for a moment is tried again for a short time
    add_executable(test_retry_for testRetryFor.cpp)
    target_link_libraries(test_retry_for PRIVATE Qt6::Test test_common)
    add_test(NAME RetryForTest COMMAND test_retry_for)

    # CoCo: makes the backup file that BackupExportImportTest restores
    add_executable(test_backup_fixture testBackupFixture.cpp)
    target_link_libraries(test_backup_fixture PRIVATE Qt6::Test test_common)
    add_test(NAME BackupFixtureTest COMMAND test_backup_fixture)

    # CoCo: text from other programs before it goes to a log; needs only Qt Core
    add_executable(test_log_mask testLogMask.cpp)
    target_link_libraries(test_log_mask PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME LogMaskTest COMMAND test_log_mask)

    # CoCo: how the settings of a tunnel are given to the tunnel service on Windows; needs only Qt Core
    add_executable(test_tunnel_settings testTunnelSettings.cpp ../core/utils/tunnelSettings.cpp)
    target_include_directories(test_tunnel_settings PRIVATE ${CMAKE_CURRENT_LIST_DIR}/..)
    target_link_libraries(test_tunnel_settings PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME TunnelSettingsTest COMMAND test_tunnel_settings)

    # CoCo: what the background service accepts from the app and from a profile
    add_executable(test_service_input testServiceInput.cpp ../../ipc/serviceInput.cpp ${TEST_QRC})
    target_include_directories(test_service_input PRIVATE ../../ipc)
    target_link_libraries(test_service_input PRIVATE Qt6::Core Qt6::Network Qt6::Test)
    add_test(NAME ServiceInputTest COMMAND test_service_input)

    # CoCo: who may use the pipes of the Windows background service
    add_executable(test_caller_rule testCallerRule.cpp)
    target_link_libraries(test_caller_rule PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME CallerRuleTest COMMAND test_caller_rule)

    # CoCo: which DNS servers the Windows kill switch allows outside the tunnel; needs only Qt Network
    add_executable(test_dns_server_rule testDnsServerRule.cpp
        ../daemon/interfaceconfig.cpp ../mozilla/shared/ipaddress.cpp)
    target_include_directories(test_dns_server_rule PRIVATE .. ../daemon ../mozilla/shared)
    target_link_libraries(test_dns_server_rule PRIVATE Qt6::Network Qt6::Test)
    add_test(NAME DnsServerRuleTest COMMAND test_dns_server_rule)

    # CoCo: which old OpenVPN routes count as the user's own permanent ones on Windows; needs only Qt Core
    add_executable(test_permanent_routes testPermanentRoutes.cpp)
    target_include_directories(test_permanent_routes PRIVATE ../../service/server)
    target_link_libraries(test_permanent_routes PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME PermanentRoutesTest COMMAND test_permanent_routes)

    add_executable(test_old_log testOldLog.cpp)
    target_link_libraries(test_old_log PRIVATE Qt6::Test test_common)
    add_test(NAME OldLogTest COMMAND test_old_log)

    # CoCo: several threads write to one log file
    add_executable(test_log_threads testLogThreads.cpp)
    target_link_libraries(test_log_threads PRIVATE Qt6::Test test_common)
    add_test(NAME LogThreadsTest COMMAND test_log_threads)

    # CoCo: texts that two threads ask for at the same time are both translated
    qt_add_executable(test_translator_threads testTranslatorThreads.cpp)
    qt_add_lrelease(LRELEASE_TARGET test_translator_threads_lrelease TS_FILES ../translations/amneziavpn_fa_IR.ts
        QM_FILES_OUTPUT_VARIABLE test_translator_threads_qm)
    qt_add_resources(test_translator_threads test_translator_threads_translations PREFIX "/translations"
        BASE "${CMAKE_CURRENT_BINARY_DIR}" FILES ${test_translator_threads_qm})
    target_link_libraries(test_translator_threads PRIVATE Qt6::Test test_common)
    add_test(NAME TranslatorThreadsTest COMMAND test_translator_threads)

    # CoCo: a double click on the connect button is one press
    add_executable(test_press_guard testPressGuard.cpp)
    target_link_libraries(test_press_guard PRIVATE Qt6::Test test_common)
    add_test(NAME PressGuardTest COMMAND test_press_guard)

    # CoCo: Amnezia's services are off (client/core/utils/amneziaApiPolicy.h)
    add_executable(test_amnezia_api_off testAmneziaApiOff.cpp)
    target_link_libraries(test_amnezia_api_off PRIVATE Qt6::Test test_common)
    add_test(NAME AmneziaApiOffTest COMMAND test_amnezia_api_off)

    # CoCo: the links to the website are off (client/core/utils/websiteLinksPolicy.h)
    add_executable(test_website_links_off testWebsiteLinksOff.cpp ../images/images.qrc)
    target_link_libraries(test_website_links_off PRIVATE Qt6::Test test_common)
    add_test(NAME WebsiteLinksOffTest COMMAND test_website_links_off)

    add_test(NAME MultipleImportsTest              COMMAND test_multiple_imports)
    add_test(NAME ServerEditTest                   COMMAND test_server_edit)
    add_test(NAME DefaultServerChangeTest          COMMAND test_default_server_change)
    add_test(NAME ServerEdgeCasesTest              COMMAND test_server_edge_cases)
    add_test(NAME SignalOrderTest                  COMMAND test_signal_order)
    add_test(NAME ServersModelSyncTest             COMMAND test_servers_model_sync)
    add_test(NAME ServerRenameTest                 COMMAND test_server_rename)
    add_test(NAME SettingsSignalsTest              COMMAND test_settings_signals)
    add_test(NAME UiServersModelAndControllerTest  COMMAND test_ui_servers_model_and_controller)
    add_test(NAME XraySerializationTest            COMMAND test_xray_serialization)
    add_test(NAME ConfigFormatVersionTest          COMMAND test_config_format_version)
    add_test(NAME UiLanguageModelAndControllerTest COMMAND test_ui_language_model_and_controller)
    add_test(NAME UiIpModelAndControllerTest       COMMAND test_ui_ip_model_and_controller)
    add_test(NAME UiAppSTModelAndControllerTest    COMMAND test_ui_app_st_model_and_controller)
    add_test(NAME UiAllowedDnsModelAndControllerTest COMMAND test_ui_allowed_dns_model_and_controller)
    add_test(NAME BackupExportImportTest           COMMAND test_backup_export_import)
    add_test(NAME ConnectionTest                   COMMAND test_connection)
    add_test(NAME OpenSSLLibraryTest               COMMAND test_openssl_library)
endif()

# Android tests are executed on-device via androidtestrunner (client/tests/run_android_tests.sh); no CI job does that yet.
# CTest cannot run Android binaries on the host machine, so no add_test() entries are registered here.
