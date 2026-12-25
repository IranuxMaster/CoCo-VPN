find_program(CONAN_COMMAND "conan" REQUIRED
    HINTS
		"${CMAKE_SOURCE_DIR}/.venv/Scripts"
        "${CMAKE_SOURCE_DIR}/.venv/bin"
        "/opt/homebrew/bin"
)

file(GLOB_RECURSE LOCAL_RECIPES "${CMAKE_SOURCE_DIR}/recipes/*/conanfile.py")
list(REMOVE_ITEM LOCAL_RECIPES "${CMAKE_SOURCE_DIR}/recipes/go/conanfile.py")
foreach(RECIPE ${LOCAL_RECIPES})
    get_filename_component(RECIPE_DIR ${RECIPE} DIRECTORY)
    execute_process(
        COMMAND ${CONAN_COMMAND} export ${RECIPE_DIR}
    )
endforeach()

# FIXME(ygurov): export all versions declared on recipies_bootstrap call
execute_process(
    COMMAND ${CONAN_COMMAND} export "${CMAKE_SOURCE_DIR}/recipes/go" --version 1.26.0
)
execute_process(
    COMMAND ${CONAN_COMMAND} export "${CMAKE_SOURCE_DIR}/recipes/go" --version 1.23.12
)

# CoCo: COCO_CONAN_NO_PREBUILTS=1 leaves out Amnezia's package server, so every recipe builds from source
if("$ENV{COCO_CONAN_NO_PREBUILTS}")
    message(STATUS "Amnezia's Conan remote is off: recipes build from source")
    execute_process(
        COMMAND ${CONAN_COMMAND} remote remove amnezia
        OUTPUT_QUIET ERROR_QUIET
    )
    # OpenVPN 2.7.0 turns warnings into errors, and MSVC 19.52 has new warnings about it. cl.exe reads _CL_ after its
    # own arguments. Not done in the recipe: that would also replace the prebuilt OpenVPN in ordinary builds.
    set(ENV{_CL_} "$ENV{_CL_} /WX-")
else()
    execute_process(
        COMMAND ${CONAN_COMMAND} remote add amnezia "https://artifactory.amnezia.org/artifactory/api/conan/client-prebuilts" --force
    )
endif()
