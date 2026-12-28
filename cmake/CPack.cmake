set(CPACK_PACKAGE_VENDOR            "CoCo VPN")
set(CPACK_PACKAGE_NAME              "CoCo VPN")
set(CPACK_PACKAGE_VERSION           ${AMNEZIAVPN_VERSION})
if(WIN32)
    set(CPACK_PACKAGE_FILE_NAME "CoCoVPN_${AMNEZIAVPN_VERSION}_windows_x64")
elseif(APPLE AND NOT IOS AND NOT MACOS_NE)
    set(CPACK_PACKAGE_FILE_NAME "AmneziaVPN_${AMNEZIAVPN_VERSION}_macos_x64")
elseif(LINUX AND NOT ANDROID)
    set(CPACK_PACKAGE_FILE_NAME "AmneziaVPN_${AMNEZIAVPN_VERSION}_linux_x64")
endif()
if(WIN32)
    set(CPACK_PACKAGE_INSTALL_DIRECTORY "CoCo VPN")
else()
    set(CPACK_PACKAGE_INSTALL_DIRECTORY AmneziaVPN)
endif()
if(WIN32)
    set(CPACK_PACKAGE_EXECUTABLES       CoCoVPN "CoCo VPN")
else()
    set(CPACK_PACKAGE_EXECUTABLES       AmneziaVPN "CoCo VPN")
endif()
set(CPACK_PRE_BUILD_SCRIPTS         ${CMAKE_CURRENT_LIST_DIR}/sign_binaries.cmake)
set(CPACK_POST_BUILD_SCRIPTS        ${CMAKE_CURRENT_LIST_DIR}/sign_packages.cmake)
set(CPACK_PROJECT_CONFIG_FILE       ${CMAKE_CURRENT_LIST_DIR}/CPackOptions.cmake)
set(CPACK_RESOURCE_FILE_LICENSE     ${CMAKE_SOURCE_DIR}/deploy/data/LICENSE.txt)

list(PREPEND CPACK_COMPONENTS_ALL AmneziaVPN)

if(APPLE)
    set(CPACK_GENERATOR productbuild)
else()
    set(CPACK_GENERATOR IFW)
endif()

# === CPack IFW generator settings ===
set(CPACK_IFW_PACKAGE_NAME                          CoCoVPN)
set(CPACK_IFW_PACKAGE_TITLE                         "CoCo VPN")
set(CPACK_IFW_PACKAGE_WIZARD_DEFAULT_WIDTH          600)
set(CPACK_IFW_PACKAGE_WIZARD_DEFAULT_HEIGHT         380)
set(CPACK_IFW_PACKAGE_WIZARD_STYLE                  Modern)
set(CPACK_IFW_PACKAGE_REMOVE_TARGET_DIR             ON)
set(CPACK_IFW_PACKAGE_ALLOW_SPACE_IN_PATH           ON)
set(CPACK_IFW_PACKAGE_ALLOW_NON_ASCII_CHARACTERS    ON)
# controlscript.js carries a copy of post_uninstall.cmd, for older CoCo builds
file(READ ${CMAKE_SOURCE_DIR}/deploy/data/windows/post_uninstall.cmd COCO_POST_UNINSTALL_HEX HEX)
configure_file(${CMAKE_SOURCE_DIR}/deploy/installer/qif/controlscript.js ${CMAKE_BINARY_DIR}/controlscript.js @ONLY)
set(CPACK_IFW_PACKAGE_CONTROL_SCRIPT                ${CMAKE_BINARY_DIR}/controlscript.js)
# componentscript.js carries protect-folders.ps1 and the folders that the framework has built in. Not with
# configure_file: the script has names between @ for the installer.
set(_COCO_FIXED_FOLDERS "")
if(WIN32)
    file(GLOB _coco_installer_base "$ENV{QIF_ROOT_PATH}/bin/installerbase.exe")
    if(_coco_installer_base)
        file(STRINGS "${_coco_installer_base}" _coco_lines REGEX "(OPENSSLDIR|ENGINESDIR|MODULESDIR): \"[^\"]+\"")
        foreach(_coco_line IN LISTS _coco_lines)
            string(REGEX REPLACE ".*(OPENSSLDIR|ENGINESDIR|MODULESDIR): \"([^\"]+)\".*" "\\2" _coco_folder "${_coco_line}")
            string(REPLACE "\\" "/" _coco_folder "${_coco_folder}")
            list(APPEND _COCO_FIXED_FOLDERS "\"${_coco_folder}\"")
        endforeach()
        list(REMOVE_DUPLICATES _COCO_FIXED_FOLDERS)
    else()
        message(WARNING "QIF_ROOT_PATH does not lead to the installer framework: its built-in folders are not known")
    endif()
endif()
list(JOIN _COCO_FIXED_FOLDERS ", " _COCO_FIXED_FOLDERS)
file(READ ${CMAKE_SOURCE_DIR}/deploy/installer/qif/protect-folders.ps1 _coco_protect HEX)
file(READ ${CMAKE_SOURCE_DIR}/deploy/installer/qif/componentscript.js _coco_component)
string(REPLACE "COCO_PROTECT_FOLDERS_HEX" "${_coco_protect}" _coco_component "${_coco_component}")
string(REPLACE "COCO_FIXED_FOLDERS" "${_COCO_FIXED_FOLDERS}" _coco_component "${_coco_component}")
file(WRITE ${CMAKE_BINARY_DIR}/componentscript.js "${_coco_component}")

# === CPack WIX generator settings ===
set(CPACK_WIX_VERSION               4)
set(CPACK_WIX_UPGRADE_GUID          "{60C9428E-ECB7-4193-8217-6D63CF43265E}")
set(CPACK_WIX_PRODUCT_ICON          ${CMAKE_SOURCE_DIR}/client/images/app.ico)
set(CPACK_WIX_CUSTOM_XMLNS          "util=http://wixtoolset.org/schemas/v4/wxs/util")
set(_AMNEZIA_WIX_PATCH_SERVICE      ${CMAKE_SOURCE_DIR}/deploy/installer/wix/service_install_patch.xml)
set(_AMNEZIA_WIX_PATCH_CLOSE_APP    ${CMAKE_SOURCE_DIR}/deploy/installer/wix/close_client_patch.xml)
file(TO_CMAKE_PATH                  "${_AMNEZIA_WIX_PATCH_SERVICE}" _AMNEZIA_WIX_PATCH_SERVICE_CMAKE)
file(TO_CMAKE_PATH                  "${_AMNEZIA_WIX_PATCH_CLOSE_APP}" _AMNEZIA_WIX_PATCH_CLOSE_APP_CMAKE)
list(APPEND CPACK_WIX_PATCH_FILE    "${_AMNEZIA_WIX_PATCH_SERVICE_CMAKE}" "${_AMNEZIA_WIX_PATCH_CLOSE_APP_CMAKE}")
list(APPEND CPACK_WIX_EXTENSIONS    "WixToolset.Util.wixext")

# === CPack productbuild generator settings ===
set(CPACK_PRODUCTBUILD_IDENTIFIER       org.amneziavpn)
set(CPACK_PREFLIGHT_AMNEZIAVPN_SCRIPT   ${CMAKE_SOURCE_DIR}/deploy/data/macos/post_uninstall.sh)
set(CPACK_POSTFLIGHT_AMNEZIAVPN_SCRIPT  ${CMAKE_SOURCE_DIR}/deploy/data/macos/post_install.sh)
set(CPACK_POSTFLIGHT_UNINSTALL_SCRIPT   ${CMAKE_SOURCE_DIR}/deploy/data/macos/post_uninstall.sh)
# provide custom CPack.distribution.dist.in
list(APPEND CMAKE_MODULE_PATH           ${CMAKE_SOURCE_DIR}/deploy/data/macos)

if(LINUX AND NOT ANDROID)
    install(FILES
        ${CMAKE_SOURCE_DIR}/deploy/data/linux/AmneziaVPN.service
        ${CMAKE_SOURCE_DIR}/deploy/data/linux/AmneziaVPN.png
        ${CMAKE_SOURCE_DIR}/deploy/data/linux/AmneziaVPN.desktop
        ${CMAKE_SOURCE_DIR}/deploy/data/linux/post_install.sh
        ${CMAKE_SOURCE_DIR}/deploy/data/linux/post_uninstall.sh
        DESTINATION "."
        COMPONENT AmneziaVPN
    )
endif()

if(WIN32)
    install(FILES
        ${CMAKE_SOURCE_DIR}/deploy/data/windows/post_install.cmd
        ${CMAKE_SOURCE_DIR}/deploy/data/windows/post_uninstall.cmd
        ${CMAKE_SOURCE_DIR}/THIRD_PARTY_LICENSES.md
        ${CMAKE_SOURCE_DIR}/deploy/licenses/GO-LICENSES.txt
        ${CMAKE_SOURCE_DIR}/deploy/licenses/OTHER-LICENSES.txt
        DESTINATION "."
        COMPONENT AmneziaVPN
    )
    # The file itself: deploy/data/LICENSE.txt is a link, which Git on Windows can check out as one line of text
    install(FILES ${CMAKE_SOURCE_DIR}/LICENSE DESTINATION "." RENAME LICENSE.txt COMPONENT AmneziaVPN)

    set(CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS_SKIP TRUE)
    include(InstallRequiredSystemLibraries)
    if(CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS)
        install(PROGRAMS ${CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS}
            DESTINATION "."
            COMPONENT AmneziaVPN
        )
    else()
        message(WARNING "MSVC runtime libraries were not found, packages will not ship them")
    endif()
endif()

if (APPLE AND NOT IOS AND NOT MACOS_NE)
    install(FILES ${CMAKE_SOURCE_DIR}/deploy/data/macos/AmneziaVPN.plist
        DESTINATION "AmneziaVPN.app/Contents/Resources"
        COMPONENT AmneziaVPN
    )
endif()

include(CPackIFW)
cpack_ifw_configure_component(AmneziaVPN
    VERSION ${AMNEZIAVPN_VERSION}
    RELEASE_DATE ${RELEASE_DATE}
    REQUIRES_ADMIN_RIGHTS
    FORCED_INSTALLATION
    SCRIPT ${CMAKE_BINARY_DIR}/componentscript.js
)

include(CPack)
cpack_add_component(Uninstall
    DISPLAY_NAME "Uninstall CoCo VPN"
    REQUIRES_ADMIN_RIGHTS
    DISABLED
)
