cmake_minimum_required(VERSION 3.24)

# Optimized with symbols unless asked otherwise: an unoptimized dynarmic
# compiles and dispatches guest code slowly enough that games stutter.
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE RelWithDebInfo CACHE STRING "Build type" FORCE)
endif()
project(Bridge32 LANGUAGES C CXX OBJC OBJCXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

# The guest architecture: arm (armv6/armv7 iOS apps, run by dynarmic), i386
# (32-bit Intel Mac apps, run by Unicorn) or ppc (32-bit PowerPC Mac apps, run
# by Unicorn; so far only the CPU). One build serves one guest.
set(B32_GUEST_ARCH "arm" CACHE STRING "Guest architecture: arm, i386 or ppc")
set_property(CACHE B32_GUEST_ARCH PROPERTY STRINGS arm i386 ppc)
if(NOT B32_GUEST_ARCH STREQUAL "arm" AND NOT B32_GUEST_ARCH STREQUAL "i386" AND NOT B32_GUEST_ARCH STREQUAL "ppc")
    message(FATAL_ERROR "B32_GUEST_ARCH must be arm, i386 or ppc, not ${B32_GUEST_ARCH}")
endif()

# The JIT: dynarmic (A32 frontend, arm64 backend) for arm, Unicorn (QEMU's
# TCG) for i386 and ppc. Without the engine only the loader tools build.
set(B32_HAVE_ENGINE OFF)
if(B32_GUEST_ARCH STREQUAL "arm")
    set(B32_DYNARMIC_DIR "${CMAKE_SOURCE_DIR}/external/dynarmic" CACHE PATH "dynarmic source tree")
    if(EXISTS "${B32_DYNARMIC_DIR}/CMakeLists.txt")
        set(B32_HAVE_ENGINE ON)
        set(DYNARMIC_TESTS OFF CACHE BOOL "" FORCE)
        set(DYNARMIC_FRONTENDS "A32" CACHE STRING "" FORCE)
        add_subdirectory("${B32_DYNARMIC_DIR}" dynarmic EXCLUDE_FROM_ALL)
    endif()
else()
    set(B32_UNICORN_DIR "${CMAKE_SOURCE_DIR}/external/unicorn" CACHE PATH "Unicorn source tree")
    if(EXISTS "${B32_UNICORN_DIR}/CMakeLists.txt")
        set(B32_HAVE_ENGINE ON)
        # Unicorn never sets CF_PARALLEL, so lock-prefixed instructions would
        # compile to plain loads and stores; guest threads share memory here,
        # so the first patch makes them real atomics. The second runs the ones
        # the host can't do atomically, rather than retrying them forever. The
        # next two are for speed: writes only take the slow path on pages
        # with translated code, and the exit check is inline, once per block;
        # and on an arm64 host, SSE's scalar add, subtract, multiply and divide
        # run on the host's FPU when softfloat would give the same answer (see
        # the patch). unicorn-ram-offset keeps RAM blocks from sharing ram addresses, which made
        # heap writes throw away translated code. unicorn-env gives Bridge32 the CPU
        # state's address, to read and write the general registers in place
        # (uc_reg_read and uc_reg_write cost more than a short host call);
        # unicorn-sysenter lets its sysenter hook serve short calls inside a block.
        # unicorn-temps-limit ends a block before its temporaries fill TCG's array, whose
        # overflow wrecked the op lists beside it. unicorn-rotl-zero makes the arm64 host's
        # rotation left by a constant 0 a rotation by 0 (it was one by the register's width,
        # an encoding the host refuses with SIGILL). unicorn-jr-cache lets translated i386 code
        # find where a return goes in a table of its CPU's, with no call to the helper.
        # unicorn-inline-fop2 adds SSE's scalar minimum, maximum, compare and conversion from an
        # integer to unicorn-inline-fop. unicorn-fop-zero has exact zero results stay
        # inline too. unicorn-direct-memory reads and writes plain pages at
        # the guest's base plus the address, after a look at one byte for the page, where the TLB
        # lookup took eleven instructions and four loads. unicorn-stack-order leaves out the
        # barrier that keeps x86's order between threads for i386 accesses to the thread's own
        # stack. unicorn-code-pages shows Bridge32 which pages have translated code.
        # unicorn-empty-block stops an endless loop over the pages of a block without instructions.
        # unicorn-guest-sysenter ends a block after a sysenter of the program. The last
        # is the PowerPC target's: a running time base, the AltiVec registers, XER's
        # carry, and a per-target helper name.
        set(B32_UNICORN_PATCHES unicorn-parallel:B32_CF_PARALLEL:qemu/include/exec/exec-all.h
                                unicorn-step-atomic:B32_STEP_ATOMIC:qemu/accel/tcg/cpu-exec.c
                                unicorn-fast-writes:B32_FAST_WRITES:qemu/accel/tcg/cputlb.c
                                unicorn-inline-exit-check:B32_INLINE_EXIT_CHECK:qemu/include/exec/gen-icount.h
                                unicorn-inline-fop:B32_FOP:qemu/include/tcg/tcg-opc.h
                                unicorn-ram-offset:B32_RAM_OFFSET:qemu/exec.c
                                unicorn-env:B32_ENV_PTR:uc.c
                                unicorn-sysenter:B32_SYSENTER:qemu/target/i386/seg_helper.c
                                unicorn-temps-limit:B32_TEMPS_LIMIT:qemu/accel/tcg/translator.c
                                unicorn-rotl-zero:B32_ROTL_ZERO:qemu/tcg/aarch64/tcg-target.inc.c
                                unicorn-jr-cache:B32_JR_CACHE:qemu/include/hw/core/cpu.h
                                unicorn-inline-fop2:B32_FOP2:qemu/target/i386/translate.c
                                unicorn-fop-zero:B32_FOP_ZERO:qemu/target/i386/translate.c
                                unicorn-direct-memory:B32_DIRECT_MEMORY:qemu/accel/tcg/cputlb.c
                                unicorn-stack-order:B32_STACK_ORDER:qemu/tcg/tcg-op.c
                                unicorn-code-pages:B32_CODE_PAGES:uc.c
                                unicorn-empty-block:B32_EMPTY_BLOCK:qemu/accel/tcg/cputlb.c
                                unicorn-guest-sysenter:B32_GUEST_SYSENTER:qemu/target/i386/translate.c)
        if(B32_GUEST_ARCH STREQUAL "ppc")
            list(APPEND B32_UNICORN_PATCHES unicorn-ppc:B32_PPC:qemu/target/ppc/timebase_helper.c)
        endif()
        foreach(patch ${B32_UNICORN_PATCHES})
            string(REPLACE ":" ";" B32_PATCH_FIELDS "${patch}")
            list(GET B32_PATCH_FIELDS 0 B32_PATCH_NAME)
            list(GET B32_PATCH_FIELDS 1 B32_PATCH_MARKER)
            list(GET B32_PATCH_FIELDS 2 B32_PATCH_FILE)
            execute_process(COMMAND grep -q "${B32_PATCH_MARKER}" "${B32_UNICORN_DIR}/${B32_PATCH_FILE}"
                RESULT_VARIABLE B32_UNICORN_UNPATCHED)
            if(B32_UNICORN_UNPATCHED)
                execute_process(COMMAND git -C "${B32_UNICORN_DIR}" apply "${CMAKE_SOURCE_DIR}/external/${B32_PATCH_NAME}.patch"
                    RESULT_VARIABLE B32_PATCH_FAILED)
                if(B32_PATCH_FAILED)
                    message(FATAL_ERROR "Could not apply external/${B32_PATCH_NAME}.patch to ${B32_UNICORN_DIR}")
                endif()
            endif()
        endforeach()
        if(B32_GUEST_ARCH STREQUAL "ppc")
            set(UNICORN_ARCH "ppc" CACHE STRING "" FORCE)
        else()
            set(UNICORN_ARCH "x86" CACHE STRING "" FORCE)
        endif()
        set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
        set(UNICORN_BUILD_TESTS OFF CACHE BOOL "" FORCE)
        set(UNICORN_INSTALL OFF CACHE BOOL "" FORCE)
        set(UNICORN_LEGACY_STATIC_ARCHIVE OFF CACHE BOOL "" FORCE)
        add_subdirectory("${B32_UNICORN_DIR}" unicorn EXCLUDE_FROM_ALL)
    endif()
endif()

# The PowerPC guest's CPU: the engine, the calling convention and big-endian
# guest memory, tested without a loader (tests/ppc). The runtime around it
# (b32core, b32-run, b32-inspect) is built with -DB32_PPC_RUNTIME=ON; it isn't
# finished (docs/ppc-mac-plan.md, Phases 1-3), so it's off until it compiles.
option(B32_PPC_RUNTIME "Build the PowerPC runtime and tools (not complete)" OFF)
if(B32_GUEST_ARCH STREQUAL "ppc")
    if(NOT B32_HAVE_ENGINE)
        message(FATAL_ERROR "The ppc guest needs Unicorn in external/unicorn")
    endif()
    add_library(b32cpu OBJECT core/Log.cpp core/mem/GuestMemory.cpp core/cpu/Cpu.cpp
        core/arch/ppc/PowerCpu.cpp core/cpu/UnicornPowerCpu.cpp)
    target_compile_definitions(b32cpu PUBLIC B32_GUEST_PPC=1 B32_GUEST_BIG_ENDIAN=1)
    target_include_directories(b32cpu PUBLIC "${CMAKE_SOURCE_DIR}" "${B32_UNICORN_DIR}/include")
    target_compile_options(b32cpu PRIVATE -Wall -Wextra -Wno-unused-parameter)
    target_link_libraries(b32cpu PUBLIC unicorn)

    add_executable(b32-ppc-cpu-test tests/ppc/cpu-test.cpp)
    target_link_libraries(b32-ppc-cpu-test PRIVATE b32cpu)
    enable_testing()
    add_test(NAME ppc-cpu COMMAND b32-ppc-cpu-test)
    set_tests_properties(ppc-cpu PROPERTIES PASS_REGULAR_EXPRESSION "ppc cpu passed" FAIL_REGULAR_EXPRESSION "FAIL")
    if(NOT B32_PPC_RUNTIME)
        return()
    endif()
endif()

# An OBJECT library so the B32_THUNK registrars in every file are linked in.
add_library(b32core OBJECT
    core/Device.cpp
    core/Log.cpp
    core/Runtime.cpp
    core/cpu/Cpu.cpp
    core/loader/MachO.cpp
    core/mem/GuestHeap.cpp
    core/mem/GuestMemory.cpp
    core/thunks/Format.cpp
    core/thunks/Thunks.cpp
    core/thunks/CTable.mm
    core/thunks/compiler_rt.cpp
    core/thunks/cxxabi.cpp
    core/thunks/corefoundation.mm
    core/thunks/coregraphics.mm
    core/thunks/coretext.mm
    core/thunks/darwin.cpp core/thunks/dispatch.mm core/thunks/libc.cpp core/thunks/libcxx.cpp core/thunks/locale.cpp core/thunks/network.cpp core/thunks/security.mm core/thunks/zlib.cpp
    core/thunks/libstdcxx.cpp
    core/thunks/libsystem.cpp
    core/thunks/posix.cpp
    core/thunks/pthread.cpp
    core/thunks/sqlite.cpp
    core/thunks/icu.cpp
    core/thunks/systemconfiguration.mm
    core/thunks/forwarded_calls.mm
    core/objc/arc.mm core/objc/Blocks.mm core/objc/Bridge.mm core/objc/sdkstubs.mm core/objc/reflection.mm
    core/objc/Dispatch.mm
    core/objc/Encoding.cpp
    core/objc/objc_thunks.mm
    core/objc/overrides.mm
)
if(B32_GUEST_ARCH STREQUAL "arm")
    target_sources(b32core PRIVATE core/arch/arm/ArmCpu.cpp)
    target_compile_definitions(b32core PUBLIC B32_GUEST_ARM=1)
elseif(B32_GUEST_ARCH STREQUAL "ppc")
    # No guest Objective-C yet (the legacy runtime reader is i386's), and none
    # of the wide-character C++ (wstring, the locale facets): the Mac's
    # libSystem and libstdc++ thunks are shared with the i386 guest otherwise.
    # B32_GUEST_MAC is what both Mac guests have in common.
    target_sources(b32core PRIVATE core/arch/ppc/PowerCpu.cpp core/arch/ppc/setjmp.cpp core/loader/Pef.cpp core/thunks/cfm.cpp core/objc/LegacyImage.mm core/objc/legacy_thunks.mm core/thunks/crt.cpp core/thunks/curl.cpp core/thunks/macos.cpp core/thunks/spawn.cpp core/thunks/machlink.cpp core/thunks/Discs.mm core/thunks/libxml.cpp core/thunks/libcrypto.cpp core/thunks/libstdcxx_string.cpp core/thunks/libstdcxx_stream.cpp)
    target_compile_definitions(b32core PUBLIC B32_GUEST_PPC=1 B32_GUEST_BIG_ENDIAN=1 B32_GUEST_MAC=1)
    target_link_libraries(b32core PUBLIC "-framework IOKit" "-framework CoreServices")
else()
    target_sources(b32core PRIVATE core/arch/i386/X86Cpu.cpp core/loader/Packed.cpp core/objc/LegacyImage.mm core/objc/legacy_thunks.mm core/thunks/macos.cpp core/thunks/spawn.cpp core/thunks/machlink.cpp core/thunks/Discs.mm core/thunks/libxml.cpp core/thunks/libcrypto.cpp core/thunks/libstdcxx_string.cpp core/thunks/libstdcxx_wstring.cpp core/thunks/libstdcxx_stream.cpp core/thunks/libstdcxx_locale.cpp core/thunks/javascriptcore.mm core/thunks/steam.mm core/thunks/java.mm core/thunks/eon.cpp core/thunks/opcode_tree.cpp)
    target_link_libraries(b32core PUBLIC "-framework JavaScriptCore")
    target_compile_definitions(b32core PUBLIC B32_GUEST_I386=1 B32_GUEST_MAC=1)
    target_link_libraries(b32core PUBLIC "-framework IOKit" "-framework CoreServices")
endif()
target_include_directories(b32core PUBLIC "${CMAKE_SOURCE_DIR}")
# The Mac guests' libxml2 is the host's (core/thunks/libxml.cpp).
if(NOT B32_GUEST_ARCH STREQUAL "arm")
    find_package(LibXml2 REQUIRED)
    target_include_directories(b32core PRIVATE ${LIBXML2_INCLUDE_DIR})
    target_link_libraries(b32core PUBLIC ${LIBXML2_LIBRARIES})
endif()
target_compile_options(b32core PRIVATE -Wall -Wextra -Wno-unused-parameter)
# The bridge manages host object lifetimes by hand.
target_compile_options(b32core PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fno-objc-arc>)
target_link_libraries(b32core PUBLIC "-framework Foundation" "-framework CoreGraphics" "-framework CFNetwork" "-framework Accelerate" "-framework CoreText"
    "-framework SystemConfiguration" "-framework Security" sqlite3 z ffi iconv icucore)

if(B32_HAVE_ENGINE)
    if(B32_GUEST_ARCH STREQUAL "arm")
        target_sources(b32core PRIVATE core/cpu/DynarmicCpu.cpp)
        target_link_libraries(b32core PUBLIC dynarmic)
        target_compile_definitions(b32core PUBLIC B32_HAVE_DYNARMIC=1)
    elseif(B32_GUEST_ARCH STREQUAL "ppc")
        target_sources(b32core PRIVATE core/cpu/UnicornPowerCpu.cpp)
        target_link_libraries(b32core PUBLIC unicorn)
        target_include_directories(b32core PUBLIC "${B32_UNICORN_DIR}/include")
    else()
        target_sources(b32core PRIVATE core/cpu/UnicornCpu.cpp)
        target_link_libraries(b32core PUBLIC unicorn)
        target_include_directories(b32core PUBLIC "${B32_UNICORN_DIR}/include")
    endif()

    add_executable(b32-run cli/b32-run.cpp)
    target_link_libraries(b32-run PRIVATE b32core)
endif()

add_executable(b32-inspect cli/b32-inspect.cpp)
target_link_libraries(b32-inspect PRIVATE b32core)

# The Mac Catalyst shell (configure with -DCMAKE_TOOLCHAIN_FILE=cmake/catalyst.cmake).
# Games are wrapped into copies of it by tools/make-app.sh.
if(B32_CATALYST)
    if(NOT B32_GUEST_ARCH STREQUAL "arm" OR NOT B32_HAVE_ENGINE)
        message(FATAL_ERROR "The Catalyst shell is the arm guest's and needs dynarmic in external/dynarmic")
    endif()
    target_sources(b32core PRIVATE core/objc/foundation.mm core/uikit/UIKitSupport.mm core/uikit/AlertView.mm core/uikit/MoviePlayer.mm core/uikit/frameworks.mm core/uikit/images.mm core/uikit/Controller.mm core/uikit/GameControllerCompat.mm core/uikit/eventloop.mm core/games/CodZombies.mm core/gl/gles.mm core/gl/renderscale.mm
        core/audio/audio.mm core/audio/openal.mm core/audio/audioqueue.mm core/audio/audiounit.mm)
    target_link_libraries(b32core PUBLIC "-framework UIKit" "-framework AudioToolbox" "-framework MapKit" "-framework MediaPlayer" "-framework ImageIO" "-framework QuartzCore" "-framework CoreMedia" "-framework CoreData" "-framework Security" "-framework GameController"
        "-framework CoreLocation")

    add_executable(Bridge32 MACOSX_BUNDLE app/main.mm)
    target_link_libraries(Bridge32 PRIVATE b32core)
    target_compile_options(Bridge32 PRIVATE -fno-objc-arc)
    set_target_properties(Bridge32 PROPERTIES
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_SOURCE_DIR}/app/Info.plist"
        OUTPUT_NAME Bridge32)
    add_custom_command(TARGET Bridge32 POST_BUILD
        COMMAND codesign --force --sign - --entitlements "${CMAKE_SOURCE_DIR}/app/Bridge32.entitlements"
                "$<TARGET_BUNDLE_DIR:Bridge32>"
        COMMENT "Signing Bridge32.app (ad hoc)")
endif()

# The AppKit shell for i386 and PowerPC Mac apps (configure with -DB32_MAC=ON).
# Apps are wrapped into copies of it by tools/make-app.sh.
option(B32_MAC "Build the AppKit shell for i386 and PowerPC Mac apps" OFF)
if(B32_MAC)
    if(NOT (B32_GUEST_ARCH STREQUAL "i386" OR B32_GUEST_ARCH STREQUAL "ppc") OR NOT B32_HAVE_ENGINE)
        message(FATAL_ERROR "The AppKit shell is the Mac guests' and needs Unicorn in external/unicorn")
    endif()
    target_sources(b32core PRIVATE core/objc/foundation.mm core/objc/legacytables.mm core/objc/nxmaptable.mm core/appkit/appkit.mm core/appkit/compat.mm
        core/appkit/macsys.mm core/appkit/testpanels.mm core/appkit/carbon.mm core/appkit/carbon_ui.mm core/appkit/databrowser.mm core/appkit/icons.mm core/appkit/toolbox2.mm core/appkit/qdtheme.mm core/appkit/drag.mm core/appkit/pasteboard.mm core/appkit/carbon_files.mm core/appkit/quickdraw.mm core/appkit/qddraw.mm core/appkit/listmgr.mm core/appkit/classicui.mm core/appkit/ats.mm core/appkit/appleevents.mm core/appkit/apps.mm core/appkit/hitheme.mm core/appkit/agl.mm core/appkit/glut.mm core/appkit/movies.mm core/appkit/moviewriter.mm core/appkit/moviecompress.mm core/appkit/movieexport.mm core/appkit/soundconverter.mm core/appkit/soundsettings.mm core/appkit/atoms.mm core/appkit/imagedescription.mm core/appkit/movieedit.mm core/appkit/speech.mm core/appkit/graphicsexport.mm core/appkit/controller.mm core/gl/opengl.mm core/gl/retina.mm core/gl/anaglyph.mm core/audio/hal.mm core/audio/qtmusic.mm core/audio/vdsp.mm core/audio/midi.mm)
    # The PowerPC guest's values are converted to and from big-endian field by field; its sample data passes as
    # it is, in the byte order its stream format names.
    target_sources(b32core PRIVATE core/audio/audiounit.mm core/audio/audioqueue.mm core/audio/openal.mm core/audio/soundmanager.mm)
    # GLUT's shapes, teapot and fonts (core/appkit/glut.mm), freeglut 2.8.0's files as they are, against the stand-in
    # headers in external/freeglut/b32.
    set(B32_FREEGLUT external/freeglut/freeglut_geometry.c external/freeglut/freeglut_teapot.c
        external/freeglut/freeglut_font.c external/freeglut/freeglut_font_data.c external/freeglut/freeglut_stroke_roman.c
        external/freeglut/freeglut_stroke_mono_roman.c)
    target_sources(b32core PRIVATE ${B32_FREEGLUT})
    set_source_files_properties(${B32_FREEGLUT} PROPERTIES
        INCLUDE_DIRECTORIES "${CMAKE_SOURCE_DIR}/external/freeglut/b32" COMPILE_OPTIONS "-w")
    target_link_libraries(b32core PUBLIC "-framework AppKit" "-framework AVFoundation" "-framework CoreMedia" "-framework VideoToolbox" "-framework CoreLocation"
        "-framework QuartzCore" "-framework CoreData" "-framework OpenGL" "-framework ImageIO"
        "-framework AudioToolbox" "-framework AudioUnit" "-framework CoreAudio" "-framework CoreMIDI" "-framework ApplicationServices" "-framework CoreVideo" "-framework GameController" "-framework Carbon" "-framework CoreServices" "-framework IOKit")

    # The Carbon the host has nothing to forward to (QuickDraw's regions so far)
    # comes from Graphite, a Swift package: core/graphite-bridge exports it as C
    # functions, built by SwiftPM into a static library. B32_GRAPHITE_PATH builds
    # against a local Graphite checkout instead of the revision it pins.
    set(B32_GRAPHITE_PATH "" CACHE PATH "A local Graphite checkout to build against instead of the pinned revision")
    # More arguments for swift build, a list: "--build-system;native" where SwiftPM's default build system fails
    # (on one Mac it stopped with "Unknown error parsing property list" for every package).
    set(B32_SWIFTPM_FLAGS "" CACHE STRING "More arguments for swift build, as a list")
    execute_process(COMMAND xcrun --find swift OUTPUT_VARIABLE B32_SWIFT OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    execute_process(COMMAND xcrun --show-sdk-path OUTPUT_VARIABLE B32_SDK OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    get_filename_component(B32_SWIFT_TOOLCHAIN "${B32_SWIFT}/../.." ABSOLUTE)
    set(B32_GRAPHITE_BUILD "${CMAKE_BINARY_DIR}/graphite-bridge")
    set(B32_GRAPHITE_LIB "${B32_GRAPHITE_BUILD}/release/libB32Graphite.a")
    # Always run: SwiftPM knows when Graphite or the bridge changed, and does nothing when neither has.
    add_custom_target(b32graphite
        COMMAND ${CMAKE_COMMAND} -E env "B32_GRAPHITE_PATH=${B32_GRAPHITE_PATH}"
                "${B32_SWIFT}" build -c release --product B32Graphite
                --package-path "${CMAKE_SOURCE_DIR}/core/graphite-bridge" --scratch-path "${B32_GRAPHITE_BUILD}"
                ${B32_SWIFTPM_FLAGS}
        BYPRODUCTS "${B32_GRAPHITE_LIB}"
        COMMENT "Building Graphite's Carbon with SwiftPM"
        USES_TERMINAL)
    add_dependencies(b32core b32graphite)
    # The library's objects name the Swift runtime and overlays they need; these are where the linker finds them.
    target_link_libraries(b32core PUBLIC "${B32_GRAPHITE_LIB}" "-L${B32_SDK}/usr/lib/swift"
        "-L${B32_SWIFT_TOOLCHAIN}/lib/swift/macosx")

    add_executable(Bridge32 MACOSX_BUNDLE app/mac/main.mm)
    target_link_libraries(Bridge32 PRIVATE b32core)
    target_compile_options(Bridge32 PRIVATE -fno-objc-arc)
    set_target_properties(Bridge32 PROPERTIES MACOSX_BUNDLE_INFO_PLIST "${CMAKE_SOURCE_DIR}/app/mac/Info.plist")
    # AppKit keeps old behaviors for executables linked against an old SDK
    # (no forced layer-backing, Auto Layout or dark appearance), which is what
    # the guests were written for, so the shell claims the 10.14 SDK.
    add_custom_command(TARGET Bridge32 POST_BUILD
        COMMAND xcrun vtool -set-build-version macos 14.0 10.14 -replace -output $<TARGET_FILE:Bridge32> $<TARGET_FILE:Bridge32>
        COMMAND ${CMAKE_COMMAND} -E copy "${CMAKE_BINARY_DIR}/libB32JavaView.dylib" $<TARGET_FILE_DIR:Bridge32>
        COMMAND codesign --force --sign - $<TARGET_BUNDLE_DIR:Bridge32>
        COMMENT "Marking Bridge32.app as built for the 10.14 SDK")
    # For the Java process, which is x86_64 (Java 8, with a game's x86_64 libraries) or arm64.
    add_custom_command(OUTPUT "${CMAKE_BINARY_DIR}/libB32JavaView.dylib"
        COMMAND xcrun clang -arch x86_64 -arch arm64 -mmacosx-version-min=11.0 -dynamiclib -O2 -fno-objc-arc -Wall -Wno-deprecated-declarations
            -install_name @rpath/libB32JavaView.dylib -framework AppKit -framework QuartzCore
            -o "${CMAKE_BINARY_DIR}/libB32JavaView.dylib" "${CMAKE_SOURCE_DIR}/app/mac/java_view.m"
        COMMAND codesign --force --sign - "${CMAKE_BINARY_DIR}/libB32JavaView.dylib"
        DEPENDS "${CMAKE_SOURCE_DIR}/app/mac/java_view.m")
    add_custom_target(b32-java-view DEPENDS "${CMAKE_BINARY_DIR}/libB32JavaView.dylib")
    add_dependencies(Bridge32 b32-java-view)
    set_property(TARGET Bridge32 APPEND PROPERTY LINK_DEPENDS "${CMAKE_BINARY_DIR}/libB32JavaView.dylib")
endif()

# Guest tests: binaries built by tests/guest/Makefile (ARCH=arm or i386).
enable_testing()
if(B32_GUEST_ARCH STREQUAL "arm")
    set(B32_GUEST_DIR "${CMAKE_SOURCE_DIR}/build/guest")
elseif(B32_GUEST_ARCH STREQUAL "ppc")
    set(B32_GUEST_DIR "${CMAKE_SOURCE_DIR}/build/guest-ppc")
else()
    set(B32_GUEST_DIR "${CMAKE_SOURCE_DIR}/build/guest-i386")
endif()
add_test(NAME inspect-hello COMMAND b32-inspect "${B32_GUEST_DIR}/hello")
set_tests_properties(inspect-hello PROPERTIES PASS_REGULAR_EXPRESSION "unimplemented imports: 0")
if(B32_HAVE_ENGINE AND B32_GUEST_ARCH STREQUAL "i386")
    add_test(NAME run-hello COMMAND b32-run "${B32_GUEST_DIR}/hello")
    set_tests_properties(run-hello PROPERTIES PASS_REGULAR_EXPRESSION
        "hello from i386, argc=1.*guest heap len=10.*fib\\(20\\)=6765.*double=6\\.283.*strtod=2\\.500")
    add_test(NAME run-rbtree COMMAND b32-run "${B32_GUEST_DIR}/rbtree")
    set_tests_properties(run-rbtree PROPERTIES PASS_REGULAR_EXPRESSION "rbtree passed")
    add_test(NAME run-threads COMMAND b32-run "${B32_GUEST_DIR}/threads")
    set_tests_properties(run-threads PROPERTIES PASS_REGULAR_EXPRESSION "threads passed")
    add_test(NAME run-ipc COMMAND b32-run "${B32_GUEST_DIR}/ipc")
    set_tests_properties(run-ipc PROPERTIES PASS_REGULAR_EXPRESSION "ipc passed")
    add_test(NAME run-stdio COMMAND b32-run "${B32_GUEST_DIR}/stdio")
    set_tests_properties(run-stdio PROPERTIES PASS_REGULAR_EXPRESSION "stdio passed")
    add_test(NAME run-smc COMMAND b32-run "${B32_GUEST_DIR}/smc")
    set_tests_properties(run-smc PROPERTIES PASS_REGULAR_EXPRESSION "smc passed")
    add_test(NAME run-hostinfo COMMAND b32-run "${B32_GUEST_DIR}/hostinfo")
    set_tests_properties(run-hostinfo PROPERTIES PASS_REGULAR_EXPRESSION "hostinfo passed")
    add_test(NAME run-order COMMAND b32-run "${B32_GUEST_DIR}/order")
    set_tests_properties(run-order PROPERTIES PASS_REGULAR_EXPRESSION "order passed" FAIL_REGULAR_EXPRESSION "stale")
    # The same hash with SSE arithmetic inline on the host FPU and all through softfloat.
    add_test(NAME run-sse COMMAND b32-run "${B32_GUEST_DIR}/sse")
    set_tests_properties(run-sse PROPERTIES PASS_REGULAR_EXPRESSION "sse hash D32BEC13DF8BA698\nsse passed")
    add_test(NAME run-sse-softfloat COMMAND b32-run "${B32_GUEST_DIR}/sse")
    set_tests_properties(run-sse-softfloat PROPERTIES ENVIRONMENT B32_NO_INLINE_FOP=1
        PASS_REGULAR_EXPRESSION "sse hash D32BEC13DF8BA698\nsse passed")
    add_test(NAME run-fault COMMAND b32-run "${B32_GUEST_DIR}/fault")
    set_tests_properties(run-fault PROPERTIES PASS_REGULAR_EXPRESSION "fault passed")
    add_test(NAME run-cxx COMMAND b32-run "${B32_GUEST_DIR}/cxx")
    set_tests_properties(run-cxx PROPERTIES PASS_REGULAR_EXPRESSION
        "area=42.*array\\[3\\]=9.*static init ran.*counter=2.*try=42")
    add_test(NAME run-abi COMMAND b32-run "${B32_GUEST_DIR}/abi")
    set_tests_properties(run-abi PROPERTIES PASS_REGULAR_EXPRESSION "abi passed")
    add_test(NAME run-objcabi COMMAND b32-run "${B32_GUEST_DIR}/objcabi")
    set_tests_properties(run-objcabi PROPERTIES PASS_REGULAR_EXPRESSION "objcabi passed")
    add_test(NAME run-objc COMMAND b32-run "${B32_GUEST_DIR}/objc")
    set_tests_properties(run-objc PROPERTIES PASS_REGULAR_EXPRESSION
        "count=102 name=pac.*formatted=<Counter pac: 102> / 7 / 2\\.5.*array count=3 joined=abc csv=a,b,c.*number=42.*shout=WAKA!.*class=Counter super=NSObject.*dealloc pac.*done")
    add_test(NAME run-objclegacy COMMAND b32-run "${B32_GUEST_DIR}/objclegacy")
    set_tests_properties(run-objclegacy PROPERTIES PASS_REGULAR_EXPRESSION "objclegacy passed")
    if(B32_MAC)
        # QuickDraw's regions, which the Mac shell's Carbon has from Graphite.
        add_test(NAME run-atoms COMMAND b32-run "${B32_GUEST_DIR}/atoms")
        set_tests_properties(run-atoms PROPERTIES PASS_REGULAR_EXPRESSION "atoms passed")
        # A muted run, whose speech goes into a file in the build's test home.
        add_test(NAME run-exports COMMAND b32-run "${B32_GUEST_DIR}/exports")
        set_tests_properties(run-exports PROPERTIES PASS_REGULAR_EXPRESSION "exports passed"
            ENVIRONMENT "B32_MUTE=1;CFFIXED_USER_HOME=${CMAKE_BINARY_DIR}/test-home")
        add_test(NAME run-quickdraw COMMAND b32-run "${B32_GUEST_DIR}/quickdraw")
        set_tests_properties(run-quickdraw PROPERTIES PASS_REGULAR_EXPRESSION "quickdraw passed")
        # A Carbon control's reference, TimeString and the local clock (a window made, never shown).
        add_test(NAME run-carbon COMMAND b32-run "${B32_GUEST_DIR}/carbon")
        set_tests_properties(run-carbon PROPERTIES PASS_REGULAR_EXPRESSION "carbon passed")
        # A sample of the calls generated from the SDK headers (core/thunks/forwarded_calls.mm).
        add_test(NAME run-forwarded COMMAND b32-run "${B32_GUEST_DIR}/forwarded")
        set_tests_properties(run-forwarded PROPERTIES PASS_REGULAR_EXPRESSION "forwarded passed")
        # CoreGraphics calls with arguments the table forwarder does not convert.
        add_test(NAME run-coregraphics COMMAND b32-run "${B32_GUEST_DIR}/coregraphics")
        set_tests_properties(run-coregraphics PROPERTIES PASS_REGULAR_EXPRESSION "coregraphics passed")
        # Opens a window for a moment, so it needs a logged-in session.
        add_test(NAME wrap-appkit COMMAND sh "${CMAKE_SOURCE_DIR}/tools/make-app.sh" "${B32_GUEST_DIR}/AppKitTest.app")
        set_tests_properties(wrap-appkit PROPERTIES FIXTURES_SETUP AppKitTestApp)
        add_test(NAME run-appkit COMMAND "${CMAKE_SOURCE_DIR}/build/apps/AppKitTest.app/Contents/MacOS/Bridge32")
        set_tests_properties(run-appkit PROPERTIES FIXTURES_REQUIRED AppKitTestApp ENVIRONMENT "B32_LOG_TO_STDERR=1"
            TIMEOUT 60 PASS_REGULAR_EXPRESSION "appkit passed")
    endif()
    add_test(NAME run-classic COMMAND b32-run "${B32_GUEST_DIR}/classic" "${B32_GUEST_DIR}/libclassic.dylib")
    set_tests_properties(run-classic PROPERTIES PASS_REGULAR_EXPRESSION "classic passed")
endif()
if(B32_HAVE_ENGINE AND B32_GUEST_ARCH STREQUAL "ppc")
    # Built by `make -C tests/guest ARCH=ppc`: assembly in the Darwin ABI.
    add_test(NAME run-hello COMMAND b32-run "${B32_GUEST_DIR}/hello")
    set_tests_properties(run-hello PROPERTIES PASS_REGULAR_EXPRESSION
        "hello from ppc, argc=1.*long long=81985529216486895 hex=cafef00d.*double=3\\.142.*pow=1024\\.0.*strlen=5.*ppc hello passed")
    # Sockets as on a Mac with no network (ENETDOWN 50, ENOTSOCK 38), and inet_addr in network order.
    add_test(NAME run-network COMMAND b32-run "${B32_GUEST_DIR}/network")
    set_tests_properties(run-network PROPERTIES PASS_REGULAR_EXPRESSION
        "socket=-1 errno=50.*connect=-1 errno=38.*gethostbyname=0\n.*inet_addr=01020304.*ppc network done")
endif()
if(B32_HAVE_ENGINE AND B32_GUEST_ARCH STREQUAL "arm")
    add_test(NAME run-hello COMMAND b32-run "${B32_GUEST_DIR}/hello")
    set_tests_properties(run-hello PROPERTIES PASS_REGULAR_EXPRESSION
        "hello from armv7, argc=1.*guest heap len=10.*fib\\(20\\)=6765.*double=6\\.283")
    add_test(NAME run-cxx COMMAND b32-run "${B32_GUEST_DIR}/cxx")
    set_tests_properties(run-cxx PROPERTIES PASS_REGULAR_EXPRESSION
        "area=42.*array\\[3\\]=9.*static init ran.*counter=2.*try=42.*div=-3 mod=-2 udiv=3 ldiv=-3333333333.*fadd=3\\.75 fdiv=0\\.25 flt=1 fix=-3 dmul=-6\\.0")
    add_test(NAME run-rbtree COMMAND b32-run "${B32_GUEST_DIR}/rbtree")
    set_tests_properties(run-rbtree PROPERTIES PASS_REGULAR_EXPRESSION "rbtree passed")
    add_test(NAME run-objc COMMAND b32-run "${B32_GUEST_DIR}/objc")
    set_tests_properties(run-objc PROPERTIES PASS_REGULAR_EXPRESSION
        "count=102 name=pac.*formatted=<Counter pac: 102> / 7 / 2\\.5.*array count=3 joined=abc csv=a,b,c.*number=42.*shout=WAKA!.*class=Counter super=NSObject.*dealloc pac.*done")
endif()
